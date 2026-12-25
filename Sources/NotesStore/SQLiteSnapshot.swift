import Darwin
import Foundation
import SQLite3
import NotesCore

struct StoreRow: Sendable {
    var integers: [String: Int64] = [:]
    var numbers: [String: Double] = [:]
    var strings: [String: String] = [:]
    var blobs: [String: Data] = [:]
    var deferredColumns: [String] = []
    func int(_ names: String...) -> Int64? { names.lazy.compactMap { integers[$0] }.first }
    func double(_ names: String...) -> Double? { names.lazy.compactMap { numbers[$0] ?? integers[$0].map(Double.init) }.first }
    func string(_ names: String...) -> String? { names.lazy.compactMap { strings[$0] }.first }
    func data(_ names: String...) -> Data? { names.lazy.compactMap { blobs[$0] }.first }
    func date(_ names: String...) -> Date? {
        names.lazy.compactMap { numbers[$0] ?? integers[$0].map(Double.init) }.first.map(Date.init(timeIntervalSinceReferenceDate:))
    }
}

struct StoreLibrary: Sendable {
    let entities: [String: Set<Int64>]
    let objects: [Int64: StoreRow]
    let locations: [Int64: StoreRow]
    let payloads: SnapshotPayloads
    let revision: String
    let bodyRows: [Int64: StoreRow]
    let participants: [Int64: [NoteParticipant]]
    let cloudStates: [Int64: StoreCloudState]
    let storeUUID: String
    func rows(_ entity: String) -> [StoreRow] {
        let ids = entities[entity] ?? []
        return objects.values.filter { ids.contains($0.int("Z_ENT") ?? -1) }.sorted { ($0.int("Z_PK") ?? 0) < ($1.int("Z_PK") ?? 0) }
    }
}

struct StoreCloudState: Sendable {
    var currentLocalVersion: Int?
    var latestVersionSyncedToCloud: Int?
    var isInCloud: Bool?
}

/// A sandbox can deny later page reads on an unlinked database (SQLITE_IOERR_VNODE).
/// Keep the copy through sqlite3_close, including for readers retained across a refresh.
final class SnapshotDirectory: Sendable {
    // The process cache can outlive main(). Register one cleanup for its remaining copies.
    private static let root: Result<URL, Error> = Result {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("notescli-snapshots-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard atexit_b({ try? FileManager.default.removeItem(at: root) }) == 0 else {
            try? FileManager.default.removeItem(at: root)
            throw NotesError("snapshot_open_failed", "Cannot register cleanup for Notes snapshots.")
        }
        return root
    }

    let url: URL

    init() throws {
        url = try Self.root.get().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// Pins a single read transaction, including for lazily loaded payloads.
/// Only private copies may enter SnapshotCache; direct reads end with the request.
final class SnapshotPayloads: @unchecked Sendable {
    static let objectColumns: Set<String> = ["ZMERGEABLEDATA", "ZMERGEABLEDATA1", "ZMERGEABLEDATA2", "ZMARKUPMODELDATA", "ZOUTLINESTATEDATA"]
    let directory: SnapshotDirectory
    private let db: OpaquePointer
    private let lock = NSLock()
    private var statement: OpaquePointer?

    init(_ db: OpaquePointer, directory: SnapshotDirectory) {
        self.db = db
        self.directory = directory
    }
    deinit { sqlite3_finalize(statement); sqlite3_close(db) }

    func materialize(_ row: StoreRow) throws -> StoreRow {
        let columns = row.deferredColumns
        guard !columns.isEmpty, let key = row.int("Z_PK") else { return row }
        return try lock.withLock {
            var query: OpaquePointer?
            defer { sqlite3_finalize(query) }
            let sql = "SELECT \(columns.joined(separator: ",")) FROM ZICCLOUDSYNCINGOBJECT WHERE Z_PK=?"
            guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK,
                  sqlite3_bind_int64(query, 1, key) == SQLITE_OK, sqlite3_step(query) == SQLITE_ROW else {
                throw NotesError("snapshot_read_failed", "Cannot read an attachment or note outline.")
            }
            var result = row
            result.deferredColumns = []
            for (index, name) in columns.enumerated() {
                let bytes = sqlite3_column_blob(query, Int32(index))
                let count = Int(sqlite3_column_bytes(query, Int32(index)))
                result.blobs[name] = bytes.map { Data(bytes: $0, count: count) } ?? Data()
            }
            return result
        }
    }

    func body(_ key: Int64?) throws -> Data? {
        guard let key else { return nil }
        return try lock.withLock {
            if statement == nil {
                guard sqlite3_prepare_v2(db, "SELECT ZDATA FROM ZICNOTEDATA WHERE Z_PK=?", -1, &statement, nil) == SQLITE_OK else {
                    throw NotesError("snapshot_read_failed", "Cannot query note bodies.")
                }
            }
            defer { sqlite3_reset(statement) }
            guard sqlite3_bind_int64(statement, 1, key) == SQLITE_OK else {
                throw NotesError("snapshot_read_failed", "Cannot select the note body.")
            }
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { throw NotesError("snapshot_read_failed", "The note body is missing from the snapshot.") }
            guard status == SQLITE_ROW else {
                throw NotesError("snapshot_read_failed", "Cannot read the note body (SQLite \(sqlite3_extended_errcode(db)), system \(sqlite3_system_errno(db))).")
            }
            guard let bytes = sqlite3_column_blob(statement, 0) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
        }
    }
}

/// Bound the number of open snapshots when callers switch between databases.
final class SnapshotCache: @unchecked Sendable {
    static let shared = SnapshotCache()
    private let lock = NSLock()
    private var libraries: [String: StoreLibrary] = [:]
    func load(_ source: URL, refresh: Bool) throws -> StoreLibrary {
        lock.lock(); defer { lock.unlock() }
        let key = source.standardizedFileURL.path
        if !refresh, let library = libraries[key], library.revision == (try LiveSQLiteNotesStore.revision(source)) {
            return library
        }
        let library = try SQLiteSnapshot.load(source)
        if libraries.count >= 4, libraries[key] == nil { libraries.removeAll() }
        libraries[key] = library
        return library
    }
}

enum SQLiteSnapshot {
    enum Scope {
        case recent(Int)
        case note(value: String, number: Int?, matchTitle: Bool)

        // Decide whether the scoped query can find every candidate before copying the database.
        init?(noteReference ref: String) {
            let value: String, number: Int?, matchTitle: Bool
            switch NoteReference.parse(ref) {
            case .identifier(let id, let n): (value, number, matchTitle) = (id, n ?? NoteReference.explicitNumber(id), false)
            case .numberOrTitle(let n): (value, number, matchTitle) = (ref, n, true)
            case .text(let text) where UUID(uuidString: text) != nil: (value, number, matchTitle) = (text, nil, true)
            default: return nil
            }
            guard value.utf8.allSatisfy({ $0 > 0 && $0 < 128 }), !value.lowercased().hasPrefix("x-coredata:") else { return nil }
            self = .note(value: value, number: number, matchTitle: matchTitle)
        }
    }

    static func direct(_ source: URL, scope: Scope) throws -> StoreLibrary {
        // Even SQLITE_OPEN_READONLY can create or modify WAL sidecars. Open only
        // a private copy, including for requests that select just a handful of rows.
        try load(source, scope: scope)
    }

    static func load(_ source: URL, scope: Scope? = nil) throws -> StoreLibrary {
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: source.path) else {
            throw NotesError("full_disk_access_denied", "Cannot read the Notes database.", hint: "Grant Full Disk Access to the terminal or app running notescli.")
        }
        let directory = try SnapshotDirectory()
        let destination = directory.url.appendingPathComponent("NoteStore.sqlite")
        func fingerprint() throws -> [String] {
            try ["", "-wal", "-shm"].map { suffix in
                let path = source.path + suffix
                guard fm.fileExists(atPath: path) else { return "missing" }
                let a = try fm.attributesOfItem(atPath: path)
                let modified = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                return "\(a[.size] ?? 0):\(modified):\(a[.systemFileNumber] ?? 0)"
            }
        }
        var revision: String?
        for _ in 0..<3 {
            let token = try LiveSQLiteNotesStore.revision(source)
            let before = try fingerprint()
            for suffix in ["", "-wal", "-shm"] {
                let target = destination.path + suffix
                if fm.fileExists(atPath: target) { try fm.removeItem(atPath: target) }
                if fm.fileExists(atPath: source.path + suffix) {
                    guard try fm.attributesOfItem(atPath: source.path + suffix)[.type] as? FileAttributeType == .typeRegular else {
                        throw NotesError("snapshot_copy_failed", "The Notes database and its journals must be regular files.")
                    }
                    try fm.copyItem(atPath: source.path + suffix, toPath: target)
                    guard try fm.attributesOfItem(atPath: target)[.type] as? FileAttributeType == .typeRegular else {
                        throw NotesError("snapshot_copy_failed", "The Notes database changed while it was copied.")
                    }
                    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target)
                }
            }
            if before == (try fingerprint()), token == (try LiveSQLiteNotesStore.revision(source)) { revision = token; break }
        }
        guard let revision else { throw NotesError("snapshot_busy", "Notes changed while the snapshot was copied. Try again.") }
        return try read(destination, directory: directory, revision: revision, scope: scope)
    }

    private static func read(_ destination: URL, directory: SnapshotDirectory, revision: String, scope: Scope?) throws -> StoreLibrary {
        var db: OpaquePointer?
        // A checkpointed WAL database may have no sidecars. SQLite on macOS
        // needs to create them before it can read the schema. Only the private
        // copy is opened here; query_only below forbids changes to its tables.
        guard sqlite3_open_v2(destination.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let connection = db else {
            if let db { sqlite3_close(db) }
            throw NotesError("snapshot_open_failed", "Cannot open the Notes snapshot.")
        }
        let payloads = SnapshotPayloads(connection, directory: directory)
        defer { withExtendedLifetime(payloads) {} }
        func query(_ sql: String, reference: String? = nil) throws -> [StoreRow] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw NotesError("unsupported_schema", "Cannot query the Notes snapshot.") }
            defer { sqlite3_finalize(statement) }
            if let reference {
                guard sqlite3_bind_text(statement, 1, reference, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else {
                    throw NotesError("snapshot_read_failed", "Cannot bind the note reference.")
                }
            }
            let names = (0..<sqlite3_column_count(statement)).map { String(cString: sqlite3_column_name(statement, $0)) }
            let deferred = names.map(SnapshotPayloads.objectColumns.contains)
            var rows: [StoreRow] = []
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { return rows }
                guard result == SQLITE_ROW else { throw NotesError("snapshot_read_failed", "Cannot read the Notes snapshot.") }
                var row = StoreRow()
                for i in 0..<sqlite3_column_count(statement) {
                    let name = names[Int(i)]
                    switch sqlite3_column_type(statement, i) {
                    case SQLITE_INTEGER:
                        if deferred[Int(i)] { row.deferredColumns.append(name) }
                        else { row.integers[name] = sqlite3_column_int64(statement, i) }
                    case SQLITE_FLOAT: row.numbers[name] = sqlite3_column_double(statement, i)
                    case SQLITE_TEXT:
                        if let text = sqlite3_column_text(statement, i) {
                            row.strings[name] = String(decoding: UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(statement, i))), as: UTF8.self)
                        }
                    case SQLITE_BLOB:
                        let count = Int(sqlite3_column_bytes(statement, i))
                        if let bytes = sqlite3_column_blob(statement, i) { row.blobs[name] = Data(bytes: bytes, count: count) }
                        else { row.blobs[name] = Data() }
                    default: break
                    }
                }
                rows.append(row)
            }
        }
        _ = try query("PRAGMA query_only=ON")
        _ = try query("BEGIN")
        if scope == nil, try query("PRAGMA quick_check").first?.string("quick_check") != "ok" { throw NotesError("snapshot_inconsistent", "The Notes snapshot failed its integrity check.") }
        let primary = try query("SELECT Z_ENT, Z_NAME, Z_SUPER FROM Z_PRIMARYKEY")
        var entities: [String: Set<Int64>] = [:]
        for row in primary {
            if let name = row.string("Z_NAME"), let id = row.int("Z_ENT") { entities[name] = [id] }
        }
        // Include subclasses by walking Z_SUPER, without relying on entity numbers.
        for _ in primary.indices {
            for row in primary {
                guard let id = row.int("Z_ENT"), let parent = row.int("Z_SUPER") else { continue }
                for key in Array(entities.keys) where entities[key]?.contains(parent) == true { entities[key]?.insert(id) }
            }
        }
        guard entities["ICNote"] != nil else { throw NotesError("unsupported_schema", "This database has no ICNote entity.") }
        let objectColumns = try query("PRAGMA table_info(ZICCLOUDSYNCINGOBJECT)").compactMap { $0.string("name") }
        let exact: Set<String> = ["Z_PK", "Z_ENT", "ZIDENTIFIER", "ZNAME", "ZSNIPPET", "ZWIDGETSNIPPET", "ZFOLDER", "ZPARENT", "ZPARENTATTACHMENT", "ZPARENTATTACHMENT1", "ZOWNER", "ZNOTEDATA", "ZOUTLINESTATEDATA", "ZISPASSWORDPROTECTED", "ZCRYPTOSALT", "ZCRYPTOITERATIONCOUNT", "ZCRYPTOWRAPPEDKEY", "ZCRYPTOVERIFIER", "ZCRYPTOINITIALIZATIONVECTOR", "ZCRYPTOTAG", "ZENCRYPTEDVALUESJSON", "ZASSETCRYPTOINITIALIZATIONVECTOR", "ZASSETCRYPTOTAG", "ZFALLBACKIMAGECRYPTOINITIALIZATIONVECTOR", "ZFALLBACKIMAGECRYPTOTAG", "ZFALLBACKPDFCRYPTOINITIALIZATIONVECTOR", "ZFALLBACKPDFCRYPTOTAG", "ZUNAPPLIEDENCRYPTEDRECORD", "ZUNAPPLIEDENCRYPTEDRECORDDATA", "ZMARKEDFORDELETION", "ZISPINNED", "ZHASCHECKLIST", "ZHASCHECKLISTINPROGRESS", "ZISSYSTEMPAPER", "ZACCOUNTTYPE", "ZFOLDERTYPE", "ZDATEHEADERSTYPE", "ZSMARTFOLDERQUERYJSON", "ZISSYSTEMFOLDER", "ZISRECENTLYDELETED", "ZISTRASH", "ZMEDIA", "ZLOCATION", "ZFILENAME", "ZFALLBACKTITLE", "ZFALLBACKIMAGEGENERATION", "ZFALLBACKPDFGENERATION", "ZURLSTRING", "ZREMOTEFILEURLSTRING", "ZOCRSUMMARY", "ZOCRSUMMARYVERSION", "ZHANDWRITINGSUMMARY", "ZADDITIONALINDEXABLETEXT", "ZIMAGECLASSIFICATIONSUMMARY", "ZIMAGECLASSIFICATIONSUMMARYVERSION", "ZSUMMARY", "ZDISPLAYTEXT", "ZALTTEXT", "ZSTANDARDIZEDCONTENT", "ZTOKENCONTENTIDENTIFIER", "ZTYPE", "ZMERGEABLEDATA", "ZMERGEABLEDATA1", "ZMERGEABLEDATA2", "ZMARKUPMODELDATA", "ZDURATION", "ZFILESIZE", "ZNEEDSINITIALFETCHFROMCLOUD", "ZNEEDSTOBEFETCHEDFROMCLOUD", "ZNEEDSTOFETCHUSERSPECIFICRECORDASSETS", "ZNEEDSTOSAVEUSERSPECIFICRECORD", "ZNOTEHASCHANGES", "ZVERSIONOUTOFDATE", "ZCLOUDSTATE", "ZLASTSYNCDATE", "ZLASTOPENEDDATE", "ZSORTORDER", "ZCUSTOMNOTESORTTYPEVALUE", "ZISSHAREDIRTY", "ZSERVERSHAREDATA", "ZUSERRECORDNAME", "ZUSERTITLE", "ZIMAGEFILTERTYPE", "ZORIENTATION", "ZHASMARKUPDATA", "ZCROPPINGQUADBOTTOMLEFTX", "ZCROPPINGQUADBOTTOMLEFTY", "ZCROPPINGQUADBOTTOMRIGHTX", "ZCROPPINGQUADBOTTOMRIGHTY", "ZCROPPINGQUADTOPLEFTX", "ZCROPPINGQUADTOPLEFTY", "ZCROPPINGQUADTOPRIGHTX", "ZCROPPINGQUADTOPRIGHTY"]
        let families = ["ZACCOUNT", "ZTITLE", "ZTYPEUTI", "ZNOTE", "ZATTACHMENT", "ZGENERATION", "ZCREATIONDATE", "ZMODIFICATIONDATE"]
        let selected = objectColumns.filter { name in
            name == "Z_OPT" || exact.contains(name) || families.contains { prefix in name.hasPrefix(prefix) && name.dropFirst(prefix.count).allSatisfy(\.isNumber) }
        }
        guard ["Z_PK", "Z_ENT", "ZIDENTIFIER"].allSatisfy(selected.contains) else { throw NotesError("unsupported_schema", "Required Notes columns are missing.") }
        var objectExpressions = selected.map { name in
            SnapshotPayloads.objectColumns.contains(name) ? "length(\"\(name)\") AS \"\(name)\"" : "\"\(name)\""
        }
        if objectColumns.contains("ZSYNAPSEDATA") {
            objectExpressions.append("length(\"ZSYNAPSEDATA\") AS \"ZSYNAPSEDATABYTES\"")
        }
        if objectColumns.contains("ZLINKPRESENTATIONARCHIVEDMETADATA") {
            objectExpressions.append("length(\"ZLINKPRESENTATIONARCHIVEDMETADATA\") AS \"ZLINKPRESENTATIONARCHIVEDMETADATABYTES\"")
        }
        // Select keys first. Reuse the normal folder, deletion, tag and sharing logic
        // below. Only integer keys from SQLite and known column names enter the SQL.
        func ids(_ values: some Sequence<Int64>) -> String {
            let keys = values.map(String.init)
            return keys.isEmpty ? "NULL" : keys.joined(separator: ",")
        }
        var objectFilter = "", bodyFilter = "", noteKeys: String?
        if let scope {
            let base = "SELECT Z_PK FROM ZICCLOUDSYNCINGOBJECT WHERE Z_ENT IN (\(ids(entities["ICNote"] ?? []))) AND ZIDENTIFIER IS NOT NULL"
            func column(_ candidates: [String]) -> String {
                let columns = candidates.filter(selected.contains)
                return columns.isEmpty ? "NULL" : columns.count == 1 ? columns[0] : "coalesce(\(columns.joined(separator: ",")))"
            }
            let keys: [StoreRow]
            switch scope {
            case .recent(let count):
                let date = column(["ZMODIFICATIONDATE1", "ZMODIFICATIONDATE"])
                var sql = base
                for flag in ["ZNEEDSINITIALFETCHFROMCLOUD", "ZMARKEDFORDELETION"] where selected.contains(flag) {
                    sql += " AND \(flag) IS NOT 1"
                }
                keys = try query(sql + " ORDER BY \(date) DESC,ZIDENTIFIER ASC LIMIT \(count)")
                bodyFilter = " AND 0"
            case .note(let value, let number, let matchTitle):
                var matches = ["ZIDENTIFIER = ?1 COLLATE NOCASE"]
                if let number { matches.append("Z_PK = \(number)") }
                if matchTitle { matches.append(column(["ZTITLE1", "ZTITLE2", "ZTITLE"]) + " = ?1") }
                keys = try query(base + " AND (" + matches.joined(separator: " OR ") + ")", reference: value)
            }
            let list = ids(keys.compactMap { $0.int("Z_PK") })
            noteKeys = list
            let folders = (entities["ICFolder"] ?? []).union(entities["ICAccount"] ?? [])
            let attachments = (entities["ICAttachment"] ?? []).union(entities["ICInlineAttachment"] ?? [])
            let owner = column(["ZNOTE1", "ZNOTE"])
            objectFilter = " WHERE Z_PK IN (\(list)) OR Z_ENT IN (\(ids(folders))) OR (Z_ENT IN (\(ids(attachments))) AND \(owner) IN (\(list)))"
        }
        let objectRows = try query("SELECT " + objectExpressions.joined(separator: ",") + " FROM ZICCLOUDSYNCINGOBJECT" + objectFilter)
        var objects: [Int64: StoreRow] = [:]
        for row in objectRows { if let pk = row.int("Z_PK") { objects[pk] = row } }
        let bodyColumns = Set(try query("PRAGMA table_info(ZICNOTEDATA)").compactMap { $0.string("name") })
        guard bodyColumns.contains("ZDATA"), bodyColumns.contains("Z_PK") else { throw NotesError("unsupported_schema", "Note body columns are missing.") }
        let selectedBodyColumns = ["Z_PK", "Z_OPT", "ZNOTE", "ZCRYPTOINITIALIZATIONVECTOR", "ZCRYPTOTAG"]
            .filter(bodyColumns.contains)
        if case .note = scope, let noteKeys {
            let bodyIDs = ids(objectRows.compactMap { $0.int("ZNOTEDATA") })
            let owner = bodyColumns.contains("ZNOTE") ? " OR ZNOTE IN (\(noteKeys))" : ""
            bodyFilter = " AND (Z_PK IN (\(bodyIDs))\(owner))"
        }
        let bodyRows = try query("SELECT " + selectedBodyColumns.joined(separator: ",") + " FROM ZICNOTEDATA WHERE ZDATA IS NOT NULL" + bodyFilter)
        var bodyByPK: [Int64: StoreRow] = [:]
        var bodyRowsByNote: [Int64: StoreRow] = [:]
        for row in bodyRows {
            if let pk = row.int("Z_PK") { bodyByPK[pk] = row }
            if let note = row.int("ZNOTE") { bodyRowsByNote[note] = row }
        }
        for (pk, row) in objects {
            if let body = row.int("ZNOTEDATA"), let bodyRow = bodyByPK[body] {
                bodyRowsByNote[pk] = bodyRow
            }
        }
        var participants: [Int64: [NoteParticipant]] = [:]
        let tables = Set(try query("SELECT name FROM sqlite_master WHERE type='table'").compactMap { $0.string("name") })
        if tables.contains("ZICNOTEPARTICIPANT") {
            for row in try query("SELECT ZNOTE, ZPARTICIPANTID, ZUSERID FROM ZICNOTEPARTICIPANT" + (noteKeys.map { " WHERE ZNOTE IN (\($0))" } ?? "")) {
                guard let note = row.int("ZNOTE") else { continue }
                participants[note, default: []].append(NoteParticipant(participantID: row.string("ZPARTICIPANTID"), userID: row.string("ZUSERID")))
            }
        }
        var cloudStates: [Int64: StoreCloudState] = [:]
        if tables.contains("ZICCLOUDSTATE") {
            let columns = Set(try query("PRAGMA table_info(ZICCLOUDSTATE)").compactMap { $0.string("name") })
            let relation = columns.contains("ZCLOUDSYNCINGOBJECT") ? "ZCLOUDSYNCINGOBJECT" : "Z3_CLOUDSYNCINGOBJECT"
            if columns.contains(relation) {
                let selected = [relation, "ZCURRENTLOCALVERSION", "ZLATESTVERSIONSYNCEDTOCLOUD", "ZINCLOUD"].filter(columns.contains)
                for row in try query("SELECT " + selected.joined(separator: ",") + " FROM ZICCLOUDSTATE" + (noteKeys.map { " WHERE \(relation) IN (\($0))" } ?? "")) {
                    guard let object = row.int(relation) else { continue }
                    cloudStates[object] = StoreCloudState(
                        currentLocalVersion: row.int("ZCURRENTLOCALVERSION").map(Int.init),
                        latestVersionSyncedToCloud: row.int("ZLATESTVERSIONSYNCEDTOCLOUD").map(Int.init),
                        isInCloud: row.int("ZINCLOUD").map { $0 == 1 })
                }
            }
        }
        var locations: [Int64: StoreRow] = [:]
        if scope == nil, tables.contains("ZICLOCATION") {
            let columns = Set(try query("PRAGMA table_info(ZICLOCATION)").compactMap { $0.string("name") })
            let selected = ["Z_PK", "ZLATITUDE", "ZLONGITUDE", "ZPLACEUPDATED", "ZPLACEMARKDATA"].filter(columns.contains)
            if selected.contains("Z_PK") {
                for row in try query("SELECT " + selected.joined(separator: ",") + " FROM ZICLOCATION") {
                    if let pk = row.int("Z_PK") { locations[pk] = row }
                }
            }
        }
        let metadataColumns = Set(try query("PRAGMA table_info(Z_METADATA)").compactMap { $0.string("name") })
        var uuid: String?
        if metadataColumns.contains("Z_UUID") { uuid = try query("SELECT Z_UUID FROM Z_METADATA").first?.string("Z_UUID") }
        if uuid == nil, metadataColumns.contains("Z_PLIST"), let data = try query("SELECT Z_PLIST FROM Z_METADATA").first?.data("Z_PLIST"),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] { uuid = plist["NSStoreUUID"] as? String }
        guard let uuid, !uuid.isEmpty else { throw NotesError("unsupported_schema", "The Notes store UUID is missing.") }
        return StoreLibrary(entities: entities, objects: objects, locations: locations, payloads: payloads, revision: revision, bodyRows: bodyRowsByNote, participants: participants,
                            cloudStates: cloudStates, storeUUID: uuid)
    }

}
