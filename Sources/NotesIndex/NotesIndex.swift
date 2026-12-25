import CryptoKit
import Darwin
import Foundation
import SQLite3
import NotesCore

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct NotesIndexStatus: Codable, Sendable {
    public var path: String
    public var noteCount: Int
    public var fileSize: Int64
    public var lastIndexed: Date?
}

public struct NotesSearchHit: Codable, Sendable {
    public var noteID: String
    public var shortID: String?
    public var number: Int?
    public var title: String
    public var folder: String
    public var snippet: String
    public var highlights: [String]
    public var score: Double
    public var modified: Date?

    public func cursor() throws -> String {
        try StableCursor.encode(.init(sort: "search", key: String(score), secondary: String(modified?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude), id: noteID))
    }
}

public struct SearchHitPage: Encodable, Sendable {
    public var hits: [NotesSearchHit]
    public var nextCursor: String?
    public var coverage: SearchCoverage
    public var groups: [String: Int]?
}

public struct SearchCoverage: Codable, Sendable {
    public let indexedNotes: Int
    public let lockedBodies: Int
    public let unavailableBodies: Int
    public let matchingNotes: Int
    public let usedTypoFallback: Bool
}

public enum SearchGrouping: String, CaseIterable, Sendable { case folder, tag, kind }

public final class LocalNotesIndex: @unchecked Sendable {
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/NotesCLI/index.sqlite")
    }
    private let url: URL
    private let lock = NSLock()

    public init(url: URL = LocalNotesIndex.defaultURL) { self.url = url }

    public static func validateQuery(_ query: String) throws {
        var parser = try QueryParser(query), values = [Value]()
        _ = try LocalNotesIndex().compile(parser.parse(), values: &values, now: Date(), key: "rowid")
    }

    /// Quote user-provided names as a single value, even if they contain operators.
    public static func folderFilter(_ folder: String) -> String { "folder:" + quoted(folder) }
    public static func tagFilter(_ tag: String) -> String { "tag:" + quoted(tag) }

    private static func quoted(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\", options: .literal)
            .replacingOccurrences(of: "\"", with: "\\\"", options: .literal)
        return "\"\(escaped)\""
    }

    // Version 5 removes locked previews from old fingerprints and stores tag boundaries.
    private static let schemaVersion = "5"

    @discardableResult
    public func update(from reader: any NotesReading, rebuild: Bool = false,
                       checkCancellation: (() throws -> Void)? = nil,
                       progress: ((Int, Int) -> Void)? = nil) throws -> NotesIndexStatus {
        try checkCancellation?()
        lock.lock(); defer { lock.unlock() }
        try checkCancellation?()
        let db = try open(rebuild: rebuild); defer { sqlite3_close(db) }
        let source = reader as? any IndexSnapshotSource
        if !rebuild, let source, try scalar(db, "SELECT value FROM metadata WHERE key='source_v\(Self.schemaVersion)'") == source.indexRevision() {
            let result = try status(db)
            progress?(result.noteCount, result.noteCount)
            try checkCancellation?()
            return result
        }
        try exec(db, "BEGIN IMMEDIATE")
        do {
            if try rebuild || scalar(db, "SELECT value FROM metadata WHERE key='schema'") != Self.schemaVersion {
                try exec(db, "DROP TABLE IF EXISTS notes_fts; DROP TABLE IF EXISTS notes; DROP TABLE IF EXISTS metadata")
                try exec(db, Self.schema)
                try exec(db, "CREATE INDEX notes_coverage ON notes(locked,words)")
                try exec(db, "INSERT INTO metadata VALUES('schema','\(Self.schemaVersion)')")
                if sqlite3_libversion_number() >= 3_042_000 {
                    // Remove old terms on edit or lock, without waiting for an FTS merge.
                    try exec(db, "INSERT INTO notes_fts(notes_fts,rank) VALUES('secure-delete',1)")
                }
            }
            try checkCancellation?()
            let snapshot = try source?.indexSnapshot()
            let reader: any NotesReading = (snapshot as (any NotesReading)?) ?? reader
            try checkCancellation?()
            let summaries = try reader.notes(NoteQuery(includeDeleted: false))
            progress?(0, summaries.count)
            var existing: [String: String] = [:]
            try visit(db, "SELECT id, fingerprint FROM notes", []) { statement in
                try checkCancellation?()
                if let id = Self.text(statement, 0) { existing[id] = Self.text(statement, 1) }
            }
            var complete = true
            var lastReport = ContinuousClock.now
            // Reuse these statements for one transaction. Recompiling the same
            // inserts twice per note dominates a large first-time index build.
            let insertNote = try prepare(db, """
                INSERT OR REPLACE INTO notes(id,short_id,fingerprint,title,body,folder,tags,kinds,created,modified,
                    pinned,locked,ocr,handwriting,transcript,pdf,words,open_items,done_items)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """)
            defer { sqlite3_finalize(insertNote) }
            let insertText = try prepare(db, """
                INSERT INTO notes_fts(rowid,id,title,body,ocr,handwriting,transcript,pdf,tags)
                VALUES(last_insert_rowid(),?,?,?,?,?,?,?,?)
                """)
            defer { sqlite3_finalize(insertText) }
            let removeText = try prepare(db, "DELETE FROM notes_fts WHERE rowid=(SELECT rowid FROM notes WHERE id=?)")
            defer { sqlite3_finalize(removeText) }
            let removeNote = try prepare(db, "DELETE FROM notes WHERE id=?")
            defer { sqlite3_finalize(removeNote) }
            let encoder = JSONEncoder()
            let current = Set(summaries.map { $0.id.uuid })
            for stale in Set(existing.keys).subtracting(current) {
                try checkCancellation?()
                try run(removeText, [.text(stale)])
                try run(removeNote, [.text(stale)])
            }
            for (position, summary) in summaries.enumerated() {
                try checkCancellation?()
                defer {
                    if progress != nil, position + 1 == summaries.count || lastReport.duration(to: .now) >= .milliseconds(250) {
                        progress?(position + 1, summaries.count)
                        lastReport = .now
                    }
                }
                // Tags and checklist state can come from the body. Keep only public
                // metadata for locked notes and never ask the reader for their contents.
                let tags = summary.isLocked ? [] : summary.tags
                let tagsJSON = tags.isEmpty ? "[]" : String(decoding: try encoder.encode(tags), as: UTF8.self)
                let details = summary.isLocked ? nil : snapshot?.indexDetails(summary)
                var fingerprint = try Self.fingerprint(summary, tags: tagsJSON, details: details, encoder: encoder)
                if existing[summary.id.uuid] == fingerprint { continue }
                let note: Note?
                do { note = summary.isLocked ? nil : try snapshot?.note(for: summary) ?? reader.note("id:" + summary.id.uuid) }
                catch let error as CancellationError { throw error }
                catch {
                    note = nil
                    // A download will change the source revision. Retry other failures
                    // next time even if the database itself hasn't changed.
                    fingerprint = "pending"
                    if (error as? NotesError)?.code != "body_unavailable" { complete = false }
                }
                try checkCancellation?()
                let attachments = summary.isLocked ? [] : note?.attachments ?? (try? reader.attachments("id:" + summary.id.uuid)) ?? []
                let document = note?.document
                let body = document?.plainText(attachments: attachments) ?? (summary.isLocked ? "" : summary.snippet)
                let words = document.map { _ in Double(body.split(whereSeparator: \.isWhitespace).count) }
                let checks = document?.runs.compactMap(\.paragraph).filter { $0.kind == .checklist } ?? []
                let hasChecklist = !summary.isLocked && summary.hasChecklist
                let open = checks.isEmpty ? !summary.isLocked && summary.hasChecklistInProgress == true : checks.contains { $0.checked != true }
                let done = checks.isEmpty ? hasChecklist && summary.hasChecklistInProgress == false : checks.contains { $0.checked == true }
                let ocr = attachments.compactMap { [$0.ocrText, $0.additionalIndexableText, $0.imageClassification, $0.imageSummary].compactMap { $0 }.joined(separator: "\n") }.joined(separator: "\n")
                let handwriting = attachments.compactMap(\.handwritingText).joined(separator: "\n")
                let transcript = attachments.compactMap { [$0.transcriptText, $0.recording?.summary, $0.recording?.topLineSummary].compactMap { $0 }.joined(separator: "\n") }.joined(separator: "\n")
                let pdf = attachments.compactMap(\.pdfText).joined(separator: "\n")
                let attachmentKinds = attachments.map(\.kind)
                let kinds = Array(Set(attachmentKinds + (attachmentKinds.contains("note-link") ? ["link"] : [])
                    + (attachments.isEmpty ? [] : ["attachment"]) + (hasChecklist || !checks.isEmpty ? ["checklist"] : []))).sorted().joined(separator: ",")
                let folder = summary.folderPath.joined(separator: " > ")
                if existing[summary.id.uuid] != nil { try run(removeText, [.text(summary.id.uuid)]) }
                try run(insertNote, [
                    .text(summary.id.uuid), .text(summary.id.shortID ?? ""), .text(fingerprint), .text(summary.title), .text(body), .text(folder), .text(tagsJSON), .text(kinds),
                    .double(summary.created?.timeIntervalSince1970), .double(summary.modified?.timeIntervalSince1970), .integer(summary.isPinned ? 1 : 0), .integer(summary.isLocked ? 1 : 0),
                    .text(ocr), .text(handwriting), .text(transcript), .text(pdf), .double(words), .integer(open ? 1 : 0), .integer(done ? 1 : 0)
                ])
                try run(insertText, [
                    .text(summary.id.uuid), .text(summary.title), .text(body), .text(ocr), .text(handwriting), .text(transcript), .text(pdf), .text(tags.joined(separator: " "))
                ])
            }
            try exec(db, "DELETE FROM metadata WHERE key='source_v\(Self.schemaVersion)'")
            if complete, let snapshot {
                try run(db, "INSERT INTO metadata VALUES('source_v\(Self.schemaVersion)',?)", [.text(try snapshot.indexRevision())])
            }
            try run(db, "INSERT OR REPLACE INTO metadata(key,value) VALUES('last_indexed',?)", [.text(String(Date().timeIntervalSince1970))])
            try checkCancellation?()
            try exec(db, "COMMIT")
        } catch {
            try? exec(db, "ROLLBACK"); throw error
        }
        return try status(db)
    }

    public func status() throws -> NotesIndexStatus {
        lock.lock(); defer { lock.unlock() }
        let db = try open(); defer { sqlite3_close(db) }
        return try status(db)
    }

    public func search(_ query: String, folder: String? = nil, limit: Int = 50, now: Date = Date()) throws -> [NotesSearchHit] {
        try searchPage(query, folder: folder, limit: limit, now: now).hits
    }

    public func searchPage(_ query: String, folder: String? = nil, cursor: String? = nil, limit: Int = 50,
                           now: Date = Date(), groupBy: SearchGrouping? = nil,
                           checkCancellation: (() throws -> Void)? = nil) throws -> SearchHitPage {
        try checkCancellation?()
        guard limit >= 0 else { throw NotesError("invalid_limit", "The limit must be zero or greater.") }
        var parser = try QueryParser(query)
        let expression = try parser.parse()
        var values: [Value] = []
        var whereSQL = try compile(expression, values: &values, now: now, key: "rowid")
        var folderValues: [Value] = []
        if let folder, !folder.isEmpty {
            guard !folder.utf8.contains(0) else { throw NotesError("invalid_query", "Invalid folder name.") }
            whereSQL = "(\(whereSQL)) AND \(Self.folderCondition)"
            folderValues = [.text(folder)]
            values += folderValues
        }
        typealias Rank = (Double, Double, String)
        let boundary: Rank? = try cursor.map {
            let after = try StableCursor.decode($0)
            guard after.sort == "search", let score = Double(after.key), score.isFinite,
                  let date = Double(after.secondary ?? ""), date.isFinite else {
                throw NotesError("invalid_cursor", "The cursor is not a search cursor.")
            }
            return (score, date, after.id)
        }
        lock.lock(); defer { lock.unlock() }
        try checkCancellation?()
        let db = try open(); defer { sqlite3_close(db) }
        try exec(db, "BEGIN")
        defer { try? exec(db, "ROLLBACK") }
        let schema = try scalar(db, "SELECT value FROM metadata WHERE key='schema'")
        if schema != Self.schemaVersion {
            guard schema == nil, try scalar(db, "SELECT 1 FROM notes LIMIT 1") == nil else {
                throw NotesError("index_outdated", "Run notescli index to refresh the search index.")
            }
        }
        let select = """
            SELECT id,modified,title,short_id,folder,
                   rtrim(body || char(10) || ocr || char(10) || handwriting || char(10) || transcript || char(10) || pdf, char(10)),
                   body,tags,kinds FROM notes
            """
        let terms = expression.terms
        var best: [(rank: Rank, hit: NotesSearchHit, body: String)] = []
        var matched = 0, groups = [String: Int](), usedTypo = false
        // Keep at most two pages, even for very common terms. Score every candidate
        // before limiting; only render snippets for the final page.
        let capacity = min(limit, Int.max / 2 - 1) + 1
        func reducePage() {
            best.sort { $0.rank > $1.rank }
            if best.count > capacity { best.removeLast(best.count - capacity) }
        }
        func consider(_ statement: OpaquePointer, typoTerms: [TypoTerm]? = nil) throws {
            try checkCancellation?()
            func text(_ column: Int32) -> String { Self.text(statement, column) ?? "" }
            let title = text(2)
            let typo = typoTerms != nil
            let tags = try (typo || groupBy == .tag) ? JSONDecoder().decode([String].self, from: Data(text(7).utf8)) : []
            if let typoTerms {
                let searchable = ([title, text(6)] + tags).joined(separator: " ")
                guard try Self.fuzzyMatch(typoTerms, in: searchable, checkCancellation: checkCancellation) else { return }
            }
            matched += 1
            switch groupBy {
            case .folder: groups[text(4), default: 0] += 1
            case .tag: for tag in Set(tags) { groups[tag, default: 0] += 1 }
            case .kind: for kind in text(8).split(separator: ",") { groups[String(kind), default: 0] += 1 }
            case nil: break
            }
            let body = text(5)
            let titleMatches = typo ? 0 : terms.reduce(0) { $0 + Self.occurrences($1, in: title) }
            let bodyMatches = typo ? 0 : terms.reduce(0) { $0 + Self.occurrences($1, in: body) }
            let score = typo ? 1 : Double(titleMatches * 100 + bodyMatches * 10 + terms.count)
            let modified = sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 1))
            let rank: Rank = (score, modified?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude, text(0))
            if let boundary, rank >= boundary { return }
            if best.count >= capacity && rank <= best[capacity - 1].rank { return }
            let shortID = Self.text(statement, 3).flatMap { $0.isEmpty ? nil : $0 }
            let hit = NotesSearchHit(noteID: rank.2, shortID: shortID, number: NoteReference.number(fromShortID: shortID), title: title, folder: text(4), snippet: "", highlights: [], score: score, modified: modified)
            best.append((rank, hit, body))
            if best.count == capacity || best.count == 2 * capacity { reducePage() }
        }
        try visit(db, select + " WHERE " + whereSQL, values) { try consider($0) }
        if matched == 0, expression.isPlainText {
            try checkCancellation?()
            usedTypo = true
            let typoTerms = terms.map(TypoTerm.init)
            try visit(db, select + (folderValues.isEmpty ? "" : " WHERE \(Self.folderCondition)"), folderValues) {
                try consider($0, typoTerms: typoTerms)
            }
        }
        try checkCancellation?()
        reducePage()
        let hits = try best.prefix(limit).map { candidate in
            try checkCancellation?()
            var hit = candidate.hit
            let snippet = Self.snippet(candidate.body.isEmpty ? hit.title : candidate.body, terms: terms)
            hit.snippet = snippet.plain; hit.highlights = snippet.highlights
            return hit
        }
        let counts = try rows(db, "SELECT count(*) AS total,sum(locked) AS locked,sum(locked=0 AND words IS NULL) AS missing FROM notes").first ?? [:]
        try checkCancellation?()
        let coverage = SearchCoverage(indexedNotes: Int(counts["total"] ?? "") ?? 0, lockedBodies: Int(counts["locked"] ?? "") ?? 0,
                                      unavailableBodies: Int(counts["missing"] ?? "") ?? 0, matchingNotes: matched, usedTypoFallback: usedTypo)
        return SearchHitPage(hits: hits, nextCursor: best.count > limit ? try hits.last?.cursor() : nil, coverage: coverage, groups: groupBy == nil ? nil : groups)
    }

    // An explicit integer primary key keeps the FTS mapping stable across VACUUM.
    private static let schema = """
        CREATE TABLE IF NOT EXISTS metadata(key TEXT PRIMARY KEY,value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS notes(
            rowid INTEGER PRIMARY KEY,id TEXT NOT NULL UNIQUE,short_id TEXT NOT NULL DEFAULT '',
            fingerprint TEXT NOT NULL,title TEXT NOT NULL,body TEXT NOT NULL,folder TEXT NOT NULL,
            tags TEXT NOT NULL,kinds TEXT NOT NULL,created REAL,modified REAL,pinned INTEGER NOT NULL,
            locked INTEGER NOT NULL,ocr TEXT NOT NULL,handwriting TEXT NOT NULL,transcript TEXT NOT NULL,pdf TEXT NOT NULL,
            words INTEGER,open_items INTEGER NOT NULL,done_items INTEGER NOT NULL);
        CREATE VIRTUAL TABLE IF NOT EXISTS notes_fts USING fts5(
            id UNINDEXED,title,body,ocr,handwriting,transcript,pdf,tags,tokenize='unicode61 remove_diacritics 2');
        """

    private func open(rebuild: Bool = false) throws -> OpaquePointer {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dir = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw NotesError("index_open_failed", "Cannot open the search index directory.") }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), fchmod(dir, 0o700) == 0 else {
            throw NotesError("index_open_failed", "Cannot make the search index directory private.")
        }
        var db: OpaquePointer?
        // Foundation abbreviates /private/var as /var, which SQLite rejects with NOFOLLOW.
        guard let resolved = realpath(directory.path, nil) else { throw NotesError("index_open_failed", "Cannot locate the search index directory.") }
        defer { free(resolved) }
        let path = String(cString: resolved) + "/" + url.lastPathComponent
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }; throw NotesError("index_open_failed", "Cannot open the Notes search index.")
        }
        do {
            sqlite3_busy_timeout(db, 5000)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA secure_delete=ON")
            if rebuild { return db }
            try exec(db, Self.schema)
            let columns = Set(try rows(db, "PRAGMA table_info(notes)").compactMap { $0["name"] })
            if !columns.contains("short_id") { try exec(db, "ALTER TABLE notes ADD COLUMN short_id TEXT NOT NULL DEFAULT ''") }
        } catch {
            let code = sqlite3_errcode(db)
            sqlite3_close(db)
            // An unreadable file cannot be rebuilt in a transaction. Never unlink
            // a valid database just because a different process holds its lock.
            guard rebuild, code == SQLITE_NOTADB || code == SQLITE_CORRUPT else { throw error }
            for path in [url.path, url.path + "-wal", url.path + "-shm"] where FileManager.default.fileExists(atPath: path) {
                try FileManager.default.removeItem(atPath: path)
            }
            return try open()
        }
        return db
    }

    private func status(_ db: OpaquePointer) throws -> NotesIndexStatus {
        let count = Int(try scalar(db, "SELECT count(*) FROM notes") ?? "0") ?? 0
        let indexed = try scalar(db, "SELECT value FROM metadata WHERE key='last_indexed'").flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
        let size = [url.path, url.path + "-wal", url.path + "-shm"].reduce(Int64(0)) { total, path in
            total + (((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.int64Value ?? 0)
        }
        return NotesIndexStatus(path: url.path, noteCount: count, fileSize: size, lastIndexed: indexed)
    }

    private static func fingerprint(_ summary: NoteSummary, tags: String, details: String?, encoder: JSONEncoder) throws -> String {
        // Preserve field boundaries and distinguish missing dates from the Unix epoch.
        var parts: [String?] = [summary.created.map { String($0.timeIntervalSince1970) },
                                summary.modified.map { String($0.timeIntervalSince1970) }, summary.id.shortID,
                                summary.title, summary.folderPath.joined(separator: " > "), String(summary.isPinned), String(summary.isLocked)]
        if !summary.isLocked {
            parts += [summary.snippet, tags, String(summary.hasChecklist), String(summary.attachmentCount),
                      String(summary.syncState?.needsInitialFetch ?? false), String(summary.syncState?.needsFetch ?? false),
                      summary.hasChecklistInProgress.map(String.init), details]
        }
        return Data(SHA256.hash(data: try encoder.encode(parts))).base64EncodedString()
    }
}

private extension LocalNotesIndex {
    enum Value { case text(String), integer(Int64), double(Double?) }
    func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw NotesError("index_sql_failed", "The Notes search index operation failed.") }
    }
    func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw NotesError("index_sql_failed", "The Notes search index query failed.") }
        return statement
    }
    func run(_ db: OpaquePointer, _ sql: String, _ values: [Value]) throws {
        let statement = try prepare(db, sql)
        defer { sqlite3_finalize(statement) }
        try run(statement, values)
    }
    func run(_ statement: OpaquePointer, _ values: [Value]) throws {
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        try bind(values, to: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw NotesError("index_sql_failed", "The Notes search index update failed.") }
    }
    func scalar(_ db: OpaquePointer, _ sql: String) throws -> String? { try rows(db, sql).first?.values.first ?? nil }
    func rows(_ db: OpaquePointer, _ sql: String) throws -> [[String: String]] { try queryRows(db, sql, []) }
    func queryRows(_ db: OpaquePointer, _ sql: String, _ values: [Value]) throws -> [[String: String]] {
        var output: [[String: String]] = []
        var keys: [String] = []
        try visit(db, sql, values) { statement in
            if keys.isEmpty { keys = (0..<sqlite3_column_count(statement)).map { String(cString: sqlite3_column_name(statement, $0)) } }
            var row: [String: String] = [:]
            for (index, key) in keys.enumerated() { row[key] = Self.text(statement, Int32(index)) }
            output.append(row)
        }
        return output
    }
    static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard let text = sqlite3_column_text(statement, column) else { return nil }
        return String(decoding: UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(statement, column))), as: UTF8.self)
    }
    func visit(_ db: OpaquePointer, _ sql: String, _ values: [Value], _ consume: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw NotesError("invalid_query", "The search query could not be prepared.") }
        defer { sqlite3_finalize(statement) }
        try bind(values, to: statement)
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return }
            guard step == SQLITE_ROW else { throw NotesError("index_sql_failed", "Cannot read search results.") }
            try consume(statement)
        }
    }
    func bind(_ values: [Value], to statement: OpaquePointer) throws {
        guard sqlite3_bind_parameter_count(statement) == values.count else {
            throw NotesError("index_sql_failed", "The search index query has missing values.")
        }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let status: Int32 = switch value {
            case .text(let text): sqlite3_bind_text(statement, index, text, -1, sqliteTransient)
            case .integer(let number): sqlite3_bind_int64(statement, index, number)
            case .double(let number?): sqlite3_bind_double(statement, index, number)
            case .double(nil): sqlite3_bind_null(statement, index)
            }
            guard status == SQLITE_OK else { throw NotesError("index_sql_failed", "Cannot bind a search index value.") }
        }
    }
}

private indirect enum QueryExpression {
    case predicate(String?, String, String?, quoted: Bool)
    case and(QueryExpression, QueryExpression), or(QueryExpression, QueryExpression), not(QueryExpression)
    var terms: [String] {
        switch self { case .predicate(let field, let value, _, _): return ["folder", "has", "created", "modified", "pinned", "locked", "words", "checklist"].contains(field ?? "") ? [] : [value]
        case .and(let a, let b), .or(let a, let b): return a.terms + b.terms; case .not: return [] }
    }
    var isPlainText: Bool {
        switch self {
        case .predicate(nil, _, nil, false): return true
        case .and(let left, let right): return left.isPlainText && right.isPlainText
        default: return false
        }
    }
}

private struct QueryParser {
    private enum Token { case value(String), phrase(prefix: String, value: String), left, right, and, or, not }
    private var tokens: [Token] = []
    private var position = 0
    init(_ source: String) throws {
        guard source.utf8.count <= 8192, !source.utf8.contains(0) else { throw NotesError("invalid_query", "Use a query of up to 8 KB without null characters.") }
        var current = ""
        func emit() {
            guard !current.isEmpty else { return }
            switch current.uppercased() {
            case "AND": tokens.append(.and)
            case "OR": tokens.append(.or)
            case "NOT": tokens.append(.not)
            default: tokens.append(.value(current))
            }
            current = ""
        }
        let input = Array(source.unicodeScalars)
        var i = 0
        while i < input.count {
            let character = input[i]
            i += 1
            if character == "\"" {
                let prefix = current
                current = ""
                var closed = false
                while i < input.count {
                    let scalar = input[i]
                    i += 1
                    if scalar == "\\", i < input.count, input[i] == "\\" || input[i] == "\"" {
                        current.unicodeScalars.append(input[i]); i += 1
                    } else if scalar == "\"" {
                        if i < input.count, input[i] == "\"" { current.append("\""); i += 1 }
                        else { closed = true; break }
                    } else { current.unicodeScalars.append(scalar) }
                }
                guard closed else { throw NotesError("invalid_query", "The query has an unterminated quote.") }
                guard !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw NotesError("invalid_query", "A quoted value cannot be empty.") }
                guard i == input.count || input[i].properties.isWhitespace || input[i] == "(" || input[i] == ")" else {
                    throw NotesError("invalid_query", "Separate quoted values from the next term.")
                }
                tokens.append(.phrase(prefix: prefix, value: current))
                current = ""
            } else if character == "(" || character == ")" { emit(); tokens.append(character == "(" ? .left : .right) }
            else if character.properties.isWhitespace { emit() }
            else { current.unicodeScalars.append(character) }
        }
        emit()
        guard !tokens.isEmpty else { throw NotesError("invalid_query", "The search query is empty.") }
        guard tokens.count <= 256 else { throw NotesError("invalid_query", "Use at most 256 search terms and operators.") }
    }
    mutating func parse() throws -> QueryExpression {
        let expression = try parseOr()
        guard position == tokens.count else { throw NotesError("invalid_query", "Unexpected search query token.") }
        return expression
    }
    private mutating func parseOr() throws -> QueryExpression {
        var result = try parseAnd()
        while position < tokens.count, case .or = tokens[position] { position += 1; result = .or(result, try parseAnd()) }
        return result
    }
    private mutating func parseAnd() throws -> QueryExpression {
        var result = try parseUnary()
        while position < tokens.count {
            if case .or = tokens[position] { break }
            if case .right = tokens[position] { break }
            if case .and = tokens[position] { position += 1 }
            result = .and(result, try parseUnary())
        }
        return result
    }
    private mutating func parseUnary() throws -> QueryExpression {
        guard position < tokens.count else { throw NotesError("invalid_query", "The query ends unexpectedly.") }
        if case .not = tokens[position] { position += 1; return .not(try parseUnary()) }
        if case .left = tokens[position] {
            position += 1; let value = try parseOr()
            guard position < tokens.count, case .right = tokens[position] else { throw NotesError("invalid_query", "The query has an unmatched parenthesis.") }
            position += 1; return value
        }
        let token = tokens[position]; position += 1
        let raw: String, quoted: String?
        switch token {
        case .value(let value): raw = value; quoted = nil
        case .phrase(let prefix, let value):
            if prefix.isEmpty { return .predicate(nil, value, nil, quoted: true) }
            raw = prefix; quoted = value
        default: throw NotesError("invalid_query", "Expected a search term.")
        }
        if let colon = raw.firstIndex(of: ":") {
            let field = String(raw[..<colon]).lowercased(), rest = String(raw[raw.index(after: colon)...])
            let comparison = [">=", "<=", ">", "<", "="].first { rest.hasPrefix($0) }
            if comparison != nil && !["words", "created", "modified"].contains(field) {
                throw NotesError("invalid_query", "Only word counts and dates accept comparisons.")
            }
            let suffix = String(rest.dropFirst(comparison?.count ?? 0))
            guard quoted == nil || suffix.isEmpty else { throw NotesError("invalid_query", "Quote the entire filter value.") }
            let value = quoted ?? suffix
            guard !value.isEmpty else { throw NotesError("invalid_query", "A field predicate is missing its value.") }
            return .predicate(field, value, comparison, quoted: quoted != nil)
        }
        guard quoted == nil else { throw NotesError("invalid_query", "Expected a field name before the quoted value.") }
        if ["pinned", "locked"].contains(raw.lowercased()) { return .predicate(raw.lowercased(), "true", nil, quoted: false) }
        return .predicate(nil, raw, nil, quoted: false)
    }
}

private extension LocalNotesIndex {
    // A folder name is a literal substring in both normal and typo searches.
    static let folderCondition = "instr(lower(folder),lower(?)) > 0"
    static let kinds: Set<String> = ["attachment", "audio", "checklist", "divider", "drawing", "file", "hashtag",
                                     "image", "link", "math", "mention", "note-link", "pdf", "scan", "table"]

    func compile(_ expression: QueryExpression, values: inout [Value], now: Date, key: String) throws -> String {
        switch expression {
        case .and(let a, let b): return "(\(try compile(a, values: &values, now: now, key: key)) AND \(try compile(b, values: &values, now: now, key: key)))"
        case .or(let a, let b): return "(\(try compile(a, values: &values, now: now, key: key)) OR \(try compile(b, values: &values, now: now, key: key)))"
        case .not(let value): return "NOT (\(try compile(value, values: &values, now: now, key: key)))"
        case .predicate(let field, let value, let comparison, let quoted):
            if field == "tag" && quoted {
                // A quoted tag must match one tag, including its punctuation and spaces.
                values.append(.text(value))
                return "EXISTS (SELECT 1 FROM json_each(notes.tags) WHERE value = ? COLLATE NOCASE)"
            }
            if field == nil || field == "title" || field == "tag" {
                let column = field == "title" ? "title:" : field == "tag" ? "tags:" : ""
                values.append(.text(column + "\"" + value.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""))
                return "\(key) IN (SELECT \(key) FROM notes_fts WHERE notes_fts MATCH ?)"
            }
            switch field {
            case "words":
                guard value.utf8.allSatisfy({ (48...57).contains($0) }), let count = Int64(value) else { throw NotesError("invalid_query", "Use a word count such as words:>250.") }
                values.append(.integer(count)); return "words \(comparison ?? "=") ?"
            case "checklist":
                switch value.lowercased() {
                case "open": return "open_items=1"
                case "done", "completed": return "done_items=1"
                case "complete": return "done_items=1 AND open_items=0"
                default: throw NotesError("invalid_query", "Use checklist:open, checklist:completed or checklist:complete.")
                }
            case "folder": values.append(.text(value)); return Self.folderCondition
            case "has":
                let names = value.lowercased().split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                guard names.allSatisfy(Self.kinds.contains) else { throw NotesError("invalid_query", "Use an attachment kind such as has:image or has:pdf|scan.") }
                let options = Set(names).sorted()
                values += options.map { .text("%,\($0),%") }
                return "(" + options.map { _ in "(',' || kinds || ',') LIKE ?" }.joined(separator: " OR ") + ")"
            case "pinned", "locked":
                guard ["true", "false"].contains(value.lowercased()) else { throw NotesError("invalid_query", "\(field!) must be true or false.") }
                values.append(.integer(value.lowercased() == "true" ? 1 : 0)); return "\(field!) = ?"
            case "created", "modified":
                return try Self.dateCondition(field!, value: value, comparison: comparison, now: now, values: &values)
            default: throw NotesError("invalid_query", "Unknown search field: \(field ?? "")")
            }
        }
    }

    static func dateCondition(_ field: String, value: String, comparison: String?, now: Date, values: inout [Value]) throws -> String {
        let calendar = Calendar.current
        let name = value.lowercased().replacingOccurrences(of: " ", with: "-")
        let invalid = NotesError("invalid_query", "Invalid date predicate: \(value)")
        if name.hasSuffix("d") {
            let amount = name.dropLast()
            let parts = amount.split(separator: ".", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  let days = Double(amount), (days * 86_400).isFinite else { throw invalid }
            let cutoff = now.addingTimeInterval(-days * 86_400)
            let op = ["<": ">", ">": "<", "<=": ">=", ">=": "<="][comparison ?? ""] ?? ">="
            values.append(.double(cutoff.timeIntervalSince1970))
            return "\(field) \(op) ?"
        }

        let component: Calendar.Component
        var anchor = now
        switch name {
        case "today", "yesterday": component = .day
        case "this-week", "last-week": component = .weekOfYear
        case "this-month", "last-month": component = .month
        default:
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate]
            formatter.timeZone = calendar.timeZone
            guard let date = formatter.date(from: value), formatter.string(from: date) == value else { throw invalid }
            component = .day
            anchor = date
        }
        guard var interval = calendar.dateInterval(of: component, for: anchor) else { throw invalid }
        if name == "yesterday" || name.hasPrefix("last-") {
            guard let previous = calendar.dateInterval(of: component, for: interval.start.addingTimeInterval(-1)) else { throw invalid }
            interval = previous
        }
        // Use half-open ranges, including when the local day is 23 or 25 hours long.
        if comparison == nil || comparison == "=" {
            values += [.double(interval.start.timeIntervalSince1970), .double(interval.end.timeIntervalSince1970)]
            return "(\(field) >= ? AND \(field) < ?)"
        }
        let boundary = comparison == "<=" || comparison == ">" ? interval.end : interval.start
        values.append(.double(boundary.timeIntervalSince1970))
        return "\(field) \(comparison == "<=" || comparison == "<" ? "<" : ">=") ?"
    }

    static func occurrences(_ term: String, in text: String) -> Int {
        guard !term.isEmpty else { return 0 }; var count = 0, range = text.startIndex..<text.endIndex
        while let found = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: range) { count += 1; range = found.upperBound..<text.endIndex }
        return count
    }
    static func snippet(_ text: String, terms: [String]) -> (plain: String, highlights: [String]) {
        let flat = text.replacingOccurrences(of: "\n", with: " ⏎ ")
        let found = terms.compactMap { flat.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) }.min { $0.lowerBound < $1.lowerBound }
        let start = found.flatMap { flat.index($0.lowerBound, offsetBy: -50, limitedBy: flat.startIndex) } ?? flat.startIndex
        let end = flat.index(found?.upperBound ?? flat.startIndex, offsetBy: found == nil ? 150 : 100, limitedBy: flat.endIndex) ?? flat.endIndex
        let plain = (start > flat.startIndex ? "…" : "") + flat[start..<end] + (end < flat.endIndex ? "…" : "")
        return (String(plain), terms.filter { flat.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil })
    }
    static func fuzzyMatch(_ terms: [TypoTerm], in text: String, checkCancellation: (() throws -> Void)?) throws -> Bool {
        // Scan one word at a time so a large note can match without splitting its entire body.
        let lower = text.lowercased()
        var missing = terms, start = lower.startIndex, length = 0, scanned = 0
        for index in lower.indices {
            if scanned.isMultiple(of: 4096) { try checkCancellation?() }
            scanned += 1
            let letter = lower[index]
            if letter.isLetter || letter.isNumber { length += 1; continue }
            if length > 0 {
                let word = lower[start..<index]
                missing.removeAll { $0.matches(word, length: length) }
                if missing.isEmpty { return true }
            }
            start = lower.index(after: index)
            length = 0
        }
        return length > 0 && missing.allSatisfy { $0.matches(lower[start...], length: length) }
    }
}

/// Only edit distances up to one or two matter. Cells farther from the diagonal
/// already require too many insertions or deletions to reach a match.
struct TypoTerm {
    private let letters: [Character]
    private let limit: Int

    init(_ term: String) {
        letters = Array(term.lowercased())
        limit = letters.count >= 6 ? 2 : 1
    }

    func matches(_ word: Substring, length: Int) -> Bool {
        let count = letters.count
        guard abs(count - length) <= limit else { return false }
        if count == 0 || length == 0 { return true }
        var previous = Array(0...count)
        var current = Array(repeating: limit + 1, count: count + 1)
        for (offset, letter) in word.enumerated() {
            let row = offset + 1
            let first = max(1, row - limit), last = min(count, row + limit)
            current[first - 1] = first == 1 ? row : limit + 1
            if last < count { current[last + 1] = limit + 1 }
            var best = limit + 1
            for j in first...last {
                current[j] = min(current[j - 1] + 1, previous[j] + 1, previous[j - 1] + (letters[j - 1] == letter ? 0 : 1))
                best = min(best, current[j])
            }
            if best > limit { return false }
            swap(&previous, &current)
        }
        return previous[count] <= limit
    }
}
