import Darwin
import Foundation
import NotesCore
import NotesIndex
import SQLite3
import XCTest

final class IndexWorkerTests: XCTestCase {
    func testCancelRollsBackRebuildAndRemovesSnapshot() throws {
        try checkCancellation { _, progress in
            XCTAssertEqual(try NotesIndexJobs.cancel(at: progress).state, "cancelled")
        }
    }

    func testWorkerCanRecordCancellationBeforeCallerWritesStatus() throws {
        try checkCancellation { worker, _ in worker.terminate() }
    }

    private func checkCancellation(_ cancel: (Process, URL) throws -> Void) throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: home) }
        let source = home.appendingPathComponent("Library/Group Containers/group.com.apple.notes/NoteStore.sqlite")
        try fm.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        guard sqlite3_open(source.path, &db) == SQLITE_OK else { return XCTFail("Cannot create synthetic store") }
        let result = sqlite3_exec(db, """
            CREATE TABLE Z_PRIMARYKEY(Z_ENT,Z_NAME,Z_SUPER);
            INSERT INTO Z_PRIMARYKEY VALUES(1,'ICNote',NULL);
            CREATE TABLE Z_METADATA(Z_UUID);
            INSERT INTO Z_METADATA VALUES('synthetic');
            CREATE TABLE ZICNOTEDATA(Z_PK INTEGER PRIMARY KEY,ZDATA);
            CREATE TABLE ZICCLOUDSYNCINGOBJECT(Z_PK INTEGER PRIMARY KEY,Z_ENT,ZIDENTIFIER,ZTITLE1,ZISPASSWORDPROTECTED);
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<5000)
            INSERT INTO ZICCLOUDSYNCINGOBJECT SELECT i,1,'note-'||i,'Replacement',1 FROM n;
            """, nil, nil, nil)
        sqlite3_close(db)
        guard result == SQLITE_OK, fm.isReadableFile(atPath: source.path) else { return XCTFail("Cannot read synthetic store") }

        let index = LocalNotesIndex(url: home.appendingPathComponent("Library/Caches/NotesCLI/index.sqlite"))
        let original = try index.update(from: InMemoryNotes.sample())
        let progress = home.appendingPathComponent("progress.json")
        let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("notescli").resolvingSymlinksInPath()
        let worker = Process()
        worker.executableURL = cli
        worker.arguments = ["index", "--background-worker", "--rebuild"]
        worker.environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path,
                              "NOTESCLI_CAPABILITY_HOST": "direct", "NOTESCLI_INDEX_PROGRESS_PATH": progress.path]
        try worker.run()
        defer { if worker.isRunning { worker.terminate(); worker.waitUntilExit() } }
        let job = NotesIndexJobStatus(state: "running", pid: worker.processIdentifier, executablePath: cli.path)
        try JSONEncoder().encode(job).write(to: progress, options: .atomic)

        let deadline = ContinuousClock.now + .seconds(10)
        while worker.isRunning, NotesIndexJobs.status(at: progress).total == 0, .now < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        guard worker.isRunning, NotesIndexJobs.status(at: progress).total == 5000 else {
            return XCTFail("The worker did not start rebuilding the synthetic index")
        }
        let snapshot = try XCTUnwrap(snapshotFile(of: worker.processIdentifier))
        guard fm.contentsEqual(atPath: source.path, andPath: snapshot.path) else { return XCTFail("Expected the synthetic snapshot") }
        let snapshotRoot = snapshot.deletingLastPathComponent().deletingLastPathComponent()
        addTeardownBlock { try? FileManager.default.removeItem(at: snapshotRoot) }
        try cancel(worker, progress)
        worker.waitUntilExit()
        XCTAssertEqual(worker.terminationReason, .exit)
        XCTAssertEqual(worker.terminationStatus, 0)
        let status = NotesIndexJobs.status(at: progress)
        XCTAssertEqual(status.state, "cancelled")
        XCTAssertNil(status.errorCode)
        XCTAssertNotNil(status.finishedAt)
        XCTAssertEqual(try index.status().lastIndexed, original.lastIndexed)
        XCTAssertEqual(try index.search("coffee").map(\.noteID), ["shopping"])
        XCTAssertFalse(fm.fileExists(atPath: snapshotRoot.path))
    }

    // Inspect only this child. Foundation can ignore TMPDIR on macOS.
    private func snapshotFile(of pid: pid_t) -> URL? {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return nil }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var files = [proc_fdinfo](repeating: .init(), count: Int(size) / stride)
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, size)
        for file in files.prefix(Int(bytes) / stride) where file.proc_fdtype == PROX_FDTYPE_VNODE {
            var info = vnode_fdinfowithpath()
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout.size(ofValue: info))) > 0 else { continue }
            let path = withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let url = URL(fileURLWithPath: path)
            if url.lastPathComponent == "NoteStore.sqlite",
               url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent.hasPrefix("notescli-snapshots-") { return url }
        }
        return nil
    }
}
