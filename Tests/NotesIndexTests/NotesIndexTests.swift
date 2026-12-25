import Foundation
import XCTest
import SQLite3
import NotesCore
import NotesStore
@testable import NotesIndex

final class NotesIndexTests: XCTestCase {
    func testRebuildRepairsDamagedIndexOnlyWhenRequested() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("index.sqlite")
        try Data(repeating: 0x42, count: 4096).write(to: url)
        let index = LocalNotesIndex(url: url)
        XCTAssertThrowsError(try index.update(from: InMemoryNotes.sample()))
        XCTAssertEqual(try index.update(from: InMemoryNotes.sample(), rebuild: true).noteCount, 2)
        XCTAssertEqual(try index.search("coffee").first?.noteID, "shopping")
    }

    func testLateBestMatchPagingAndLiveRefresh() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.sqlite")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_open(source.path, &db), SQLITE_OK)
        func sql(_ text: String) { XCTAssertEqual(sqlite3_exec(db, text, nil, nil, nil), SQLITE_OK) }
        sql("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE Z_PRIMARYKEY(Z_ENT,Z_NAME,Z_SUPER);
            INSERT INTO Z_PRIMARYKEY VALUES(1,'ICNote',NULL);
            CREATE TABLE Z_METADATA(Z_UUID);
            INSERT INTO Z_METADATA VALUES('test');
            CREATE TABLE ZICCLOUDSYNCINGOBJECT(Z_PK INTEGER PRIMARY KEY,Z_ENT,ZIDENTIFIER,ZTITLE1,ZISPASSWORDPROTECTED,ZMODIFICATIONDATE);
            CREATE TABLE ZICNOTEDATA(Z_PK INTEGER PRIMARY KEY,ZNOTE,ZDATA);
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<5001)
            INSERT INTO ZICCLOUDSYNCINGOBJECT SELECT i,1,'note-'||i,'shared',1,i FROM n;
            UPDATE ZICCLOUDSYNCINGOBJECT SET ZTITLE1='shared shared unusual' WHERE Z_PK=1;
            """)
        let live = try LiveSQLiteNotesStore(databaseURL: source, deferred: true)
        let index = LocalNotesIndex(url: root.appendingPathComponent("index.sqlite"))
        let first = try index.update(from: live)
        XCTAssertEqual(first.noteCount, 5001)
        XCTAssertEqual(try index.update(from: live).lastIndexed, first.lastIndexed)
        let page = try index.searchPage("shared", limit: 2)
        XCTAssertEqual(page.hits.map(\.noteID), ["note-1", "note-5001"])
        XCTAssertEqual(try index.searchPage("shared", cursor: XCTUnwrap(page.nextCursor), limit: 1).hits.first?.noteID, "note-5000")
        XCTAssertEqual(try index.search("unusua", limit: 1).first?.noteID, "note-1")
        sql("UPDATE ZICCLOUDSYNCINGOBJECT SET ZTITLE1='renamed' WHERE Z_PK=1; DELETE FROM ZICCLOUDSYNCINGOBJECT WHERE Z_PK=2")
        XCTAssertEqual(try index.update(from: live).noteCount, 5000)
        var cache: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("index.sqlite").path, &cache), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(cache, "VACUUM", nil, nil, nil), SQLITE_OK)
        sqlite3_close(cache)
        XCTAssertEqual(try index.search("renamed").first?.noteID, "note-1")
        XCTAssertTrue(try index.search("title:unusual").isEmpty)
        XCTAssertEqual(try index.search("shared", limit: 6000).count, 4999)
        // A cloud download can fill an empty body without changing the title or date.
        sql("UPDATE ZICCLOUDSYNCINGOBJECT SET ZISPASSWORDPROTECTED=0 WHERE Z_PK=1")
        _ = try index.update(from: live)
        sql("INSERT INTO ZICNOTEDATA VALUES(1,1,X'120D1A0B120962656E63686D61726B')")
        _ = try index.update(from: live)
        XCTAssertEqual(try index.search("benchmark").map(\.noteID), ["note-1"])
        sql("UPDATE ZICCLOUDSYNCINGOBJECT SET ZISPASSWORDPROTECTED=1 WHERE Z_PK=1")
        _ = try index.update(from: live)
        XCTAssertTrue(try index.search("benchmark AND title:renamed").isEmpty)
    }

    func testBackgroundJobReportsProgressAndCancels() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("notes-index-job-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let progress = directory.appendingPathComponent("progress.json")
        setenv("NOTESCLI_INDEX_PROGRESS_PATH", progress.path, 1)
        defer { unsetenv("NOTESCLI_INDEX_PROGRESS_PATH") }

        let started = try NotesIndexJobs.start(executable: "/bin/sleep", arguments: ["30"])
        XCTAssertEqual(started.state, "running")
        XCTAssertNotNil(started.pid)
        NotesIndexJobs.report(current: 1, total: 2)
        let running = NotesIndexJobs.status()
        XCTAssertEqual(running.current, 1)
        XCTAssertEqual(running.total, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: progress.path))
        let cancelled = try NotesIndexJobs.cancel()
        XCTAssertEqual(cancelled.state, "cancelled")
    }

    func testIncrementalBooleanFieldAndTypoSearch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("notes-index-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = LocalNotesIndex(url: directory.appendingPathComponent("index.sqlite"))
        let sample = InMemoryNotes.sample()
        let welcome = try sample.note("welcome")
        var shopping = try sample.note("shopping")
        shopping.attachments = [Attachment(id: "image", typeUTI: "public.png", ocrText: "receipt")]
        shopping.summary.attachmentCount = 1
        let reader = InMemoryNotes(accounts: try sample.accounts(), folders: try sample.folders(account: nil), notes: [welcome, shopping])
        var progress: [(Int, Int)] = []
        let first = try index.update(from: reader, rebuild: true, progress: { progress.append(($0, $1)) })
        XCTAssertEqual(first.noteCount, 2)
        XCTAssertEqual(progress.first?.0, 0)
        XCTAssertEqual(progress.last?.0, 2)
        XCTAssertGreaterThan(first.fileSize, 4_096)
        let fileMode = try XCTUnwrap((FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("index.sqlite").path)[.posixPermissions] as? NSNumber)?.intValue)
        let directoryMode = try XCTUnwrap((FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)?.intValue)
        XCTAssertEqual(fileMode & 0o777, 0o600)
        XCTAssertEqual(directoryMode & 0o777, 0o700)
        XCTAssertEqual(try index.update(from: reader).noteCount, 2)
        XCTAssertEqual(try index.search("title:Welcome AND tag:demo").map(\.noteID), ["welcome"])
        XCTAssertEqual(try index.search("(coffee OR bread) NOT title:Welcome").map(\.noteID), ["shopping"])
        XCTAssertEqual(try index.search("has:attachment AND has:image").map(\.noteID), ["shopping"])
        XCTAssertEqual(try index.search("coffee", folder: "Notes").map(\.noteID), ["shopping"])
        XCTAssertTrue(try index.search("coffee", folder: "Missing").isEmpty)
        XCTAssertEqual(try index.search("Welcom").first?.noteID, "welcome")
        XCTAssertEqual(try index.search("Aples cofee").first?.noteID, "shopping")
        XCTAssertFalse(try index.search("\"Apples, coffee\"").first?.highlights.isEmpty ?? true)
    }

    func testChecklistWordsDatesGroupingAndSavedQueries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = LocalNotesIndex(url: root.appendingPathComponent("index.sqlite"))
        let now = Date(), sample = InMemoryNotes.sample()
        var a = try sample.note("welcome"), b = try sample.note("shopping")
        a.summary.modified = Calendar.current.date(byAdding: .day, value: -1, to: now)
        a.summary.hasChecklist = true
        a.summary.hasChecklistInProgress = true
        b.summary.modified = now; b.summary.hasChecklist = true; b.summary.hasChecklistInProgress = false
        let reader = InMemoryNotes(accounts: try sample.accounts(), folders: try sample.folders(account: nil), notes: [a, b])
        try index.update(from: reader)
        let query = "checklist:open AND words:>=1 AND modified:yesterday"
        XCTAssertEqual(try index.search(query, now: now).map(\.noteID), ["welcome"])
        XCTAssertEqual(try index.search("checklist:complete AND modified:today", now: now).map(\.noteID), ["shopping"])
        let page = try index.searchPage("words:>0", limit: 1, groupBy: .folder)
        XCTAssertEqual(page.coverage.indexedNotes, 2); XCTAssertEqual(page.coverage.matchingNotes, 2)
        XCTAssertEqual(page.groups?.values.reduce(0,+), 2); XCTAssertNotNil(page.nextCursor)
        XCTAssertThrowsError(try index.search("words:>=hello"))
        let saved = SavedSearches(directory: root)
        try saved.set("Today", query: query)
        try index.update(from: reader, rebuild: true)
        XCTAssertEqual(try saved.query(named: "Today"), query)
        try saved.set("Today", query: nil)
        XCTAssertThrowsError(try saved.query(named: "Today"))
    }

    func testLiveIndexCountsAndTiming() throws {
        guard ProcessInfo.processInfo.environment["NOTESCLI_LIVE_TESTS"] == "1" else { throw XCTSkip("Set NOTESCLI_LIVE_TESTS=1 for read-only library verification") }
        let reader = try SQLiteNotesStore(refresh: true), index = LocalNotesIndex()
        let started = Date(), status = try index.update(from: reader, rebuild: true), buildSeconds = Date().timeIntervalSince(started)
        let queryStart = Date(), hits = try index.search("pinned:true OR locked:true", limit: 500), querySeconds = Date().timeIntervalSince(queryStart)
        print("NOTESCLI_INDEX notes=\(status.noteCount) bytes=\(status.fileSize) build_seconds=\(buildSeconds) query_seconds=\(querySeconds) shape_hits=\(hits.count)")
        XCTAssertGreaterThan(status.noteCount, 0)
        XCTAssertGreaterThan(status.fileSize, 0)
        XCTAssertLessThanOrEqual(hits.count, status.noteCount)
    }
}
