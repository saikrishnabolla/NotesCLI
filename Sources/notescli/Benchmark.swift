import ArgumentParser
import Foundation
import NotesCore
import NotesIndex
import NotesStore
import SQLite3

struct Benchmark: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Time reads and searches against a temporary synthetic Notes library.")
    @Option(help: "Number of synthetic notes (1–50000).") var count = 1000
    @OptionGroup var options: GlobalOptions

    func validate() throws {
        guard (1...50_000).contains(count) else { throw ValidationError("Use --count 1 through 50000.") }
    }

    func run() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("fixture.sqlite")
        try makeFixture(source)
        var metrics = ["notes": Double(count)]
        func time<T>(_ key: String, _ work: () throws -> T) rethrows -> T {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = try work()
            metrics[key + "_ms"] = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            return result
        }
        try time("startup") {
            let process = Process()
            process.executableURL = Bundle.main.executableURL
            process.arguments = ["--version"]
            process.standardOutput = FileHandle.nullDevice
            let finished = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in finished.signal() }
            try process.run()
            finished.wait()
            guard process.terminationStatus == 0 else { throw NotesError("benchmark_failed", "Cannot measure startup.") }
        }
        let page = try time("direct_list") { try SQLiteNotesStore.directRecent(5, databaseURL: source) }
        let note = try time("direct_show") { try SQLiteNotesStore.directNote("n1", databaseURL: source) }
        let store = try time("snapshot") { try SQLiteNotesStore(databaseURL: source, refresh: true) }
        let first = try time("list") { try store.notes(NoteQuery(limit: 5), sort: .modified) }
        let index = LocalNotesIndex(url: directory.appendingPathComponent("index.sqlite"))
        let status = try time("index") { try index.update(from: store) }
        _ = try time("unchanged_index") { try index.update(from: store) }
        let hits = try time("search") { try index.search("benchmark", limit: 10) }
        guard page?.notes.map(\.id.uuid) == first.map(\.id.uuid), note?.document?.text == "benchmark",
              first.count == min(5, count), status.noteCount == count, hits.count == min(10, count) else {
            throw NotesError("benchmark_failed", "Synthetic library returned an unexpected result count.")
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        metrics["peak_memory_bytes"] = Double(usage.ru_maxrss)
        if options.json { try Output.json(metrics) }
        else { Output.table(["METRIC", "VALUE"], metrics.keys.sorted().map { [$0, String(format: "%.3f", metrics[$0]!)] }) }
    }

    private func makeFixture(_ url: URL) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        // A minimal Notes protobuf with the text "benchmark" in the body only.
        let sql = """
        CREATE TABLE Z_PRIMARYKEY(Z_ENT INTEGER,Z_NAME TEXT,Z_SUPER INTEGER);
        INSERT INTO Z_PRIMARYKEY VALUES(1,'ICNote',NULL);
        CREATE TABLE Z_METADATA(Z_UUID TEXT);
        INSERT INTO Z_METADATA VALUES('BENCHMARK');
        CREATE TABLE ZICCLOUDSYNCINGOBJECT(Z_PK INTEGER PRIMARY KEY,Z_ENT INTEGER,ZIDENTIFIER TEXT,ZTITLE1 TEXT,ZMODIFICATIONDATE REAL,ZNOTEDATA INTEGER);
        CREATE TABLE ZICNOTEDATA(Z_PK INTEGER PRIMARY KEY,ZNOTE INTEGER,ZDATA BLOB);
        WITH RECURSIVE series(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM series WHERE i<\(count))
        INSERT INTO ZICCLOUDSYNCINGOBJECT SELECT i,1,printf('00000000-0000-4000-8000-%012d',i),'Note '||i,i,i FROM series;
        INSERT INTO ZICNOTEDATA SELECT Z_PK,Z_PK,X'120D1A0B120962656E63686D61726B' FROM ZICCLOUDSYNCINGOBJECT;
        """
        guard sqlite3_open(url.path, &db) == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NotesError("benchmark_failed", "Cannot create the synthetic library.")
        }
    }
}
