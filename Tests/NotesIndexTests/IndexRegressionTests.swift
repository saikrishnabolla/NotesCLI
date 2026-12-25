import Foundation
import NotesCore
import SQLite3
import XCTest
@testable import NotesIndex

final class IndexRegressionTests: XCTestCase {
    private func temporaryDirectory() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeIndex() -> LocalNotesIndex {
        LocalNotesIndex(url: temporaryDirectory().appendingPathComponent("index.sqlite"))
    }

    func testBulkRefreshKeepsEachBodyAndClearsOldFieldsAndDeletedRows() throws {
        let index = makeIndex(), sample = InMemoryNotes.sample()
        let original = try sample.note("welcome")
        var notes = (0..<12).map { number in
            var note = original
            note.summary.id = NoteID(uuid: "fixture-\(number)")
            note.summary.title = "Entry \(number)"
            note.summary.tags = ["label\(number)"]
            note.document = NoteDocument(text: "firstword\(number)", runs: [])
            return note
        }
        try index.update(from: InMemoryNotes(notes: notes))
        notes.removeAll { $0.summary.id.uuid.hasSuffix("-3") || $0.summary.id.uuid.hasSuffix("-7") }
        for i in notes.indices {
            notes[i].summary.title = "Revised \(i)"
            notes[i].document = NoteDocument(text: "newword\(i)", runs: [])
            if i.isMultiple(of: 2) {
                notes[i].summary.tags = []
                notes[i].summary.created = nil
                notes[i].summary.modified = nil
            }
        }
        XCTAssertEqual(try index.update(from: InMemoryNotes(notes: notes)).noteCount, notes.count)
        for (i, note) in notes.enumerated() {
            let page = try index.searchPage("\"newword\(i)\"", groupBy: .tag)
            XCTAssertEqual(page.hits.map(\.noteID), [note.summary.id.uuid])
            XCTAssertEqual(page.hits.first?.modified, note.summary.modified)
            XCTAssertEqual(page.groups, Dictionary(uniqueKeysWithValues: note.summary.tags.map { ($0, 1) }))
        }
        for i in 0..<12 { XCTAssertTrue(try index.search("\"firstword\(i)\"").isEmpty) }
        XCTAssertEqual(try index.update(from: InMemoryNotes()).noteCount, 0)
        XCTAssertTrue(try index.search("tag:label1 OR title:Revised").isEmpty)
    }

    func testIndexUsesKnownIdentifiersWhenAnotherTitleMatches() throws {
        let sample = InMemoryNotes.sample()
        var original = try sample.note("shopping"), other = try sample.note("welcome")
        original.summary.snippet = "Short preview"
        original.document = NoteDocument(text: "bodyonlyterm", runs: [])
        other.summary.title = original.summary.id.uuid
        let reader = InMemoryNotes(notes: [original, other])
        XCTAssertThrowsError(try reader.note("shopping"))
        let index = makeIndex()
        try index.update(from: reader)
        let page = try index.searchPage("bodyonlyterm")
        XCTAssertEqual(page.coverage.unavailableBodies, 0)
        XCTAssertEqual(page.hits.map(\.noteID), ["shopping"])
    }

    private func fingerprint(at url: URL) throws -> String {
        var db: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT fingerprint FROM notes WHERE locked=1", -1, &statement, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        return String(cString: try XCTUnwrap(sqlite3_column_text(statement, 0)))
    }

    func testLockRemovesPrivateFieldsAndExcludesThemFromFingerprint() throws {
        let url = temporaryDirectory().appendingPathComponent("index.sqlite")
        let index = LocalNotesIndex(url: url)
        var note = try InMemoryNotes.sample().note("shopping")
        note.summary.snippet = "secretpreview"
        note.summary.tags = ["secrettag"]
        note.summary.hasChecklist = true
        note.summary.hasChecklistInProgress = true
        note.document = NoteDocument(text: "secretbody", runs: [])
        note.attachments = [Attachment(id: "image", typeUTI: "public.png", ocrText: "secretimage")]
        try index.update(from: InMemoryNotes(notes: [note]))
        XCTAssertEqual(try index.search("secretbody AND secretimage AND tag:secrettag").count, 1)

        note.summary.isLocked = true
        try index.update(from: InMemoryNotes(notes: [note]))
        let first = try fingerprint(at: url)
        XCTAssertFalse(first.contains("secret"))
        let page = try index.searchPage("locked AND title:Shopping", groupBy: .tag)
        XCTAssertEqual(page.coverage.lockedBodies, 1)
        XCTAssertEqual(page.coverage.unavailableBodies, 0)
        XCTAssertEqual(page.hits.first?.snippet, "Shopping")
        XCTAssertEqual(page.groups, [:])
        XCTAssertTrue(try index.search("secretbody OR secretimage OR secretpreview OR tag:secrettag").isEmpty)
        XCTAssertTrue(try index.search("has:attachment OR has:checklist OR checklist:open OR words:>=0").isEmpty)
        XCTAssertTrue(try index.search("secrettg").isEmpty)

        note.summary.snippet = "different preview"
        note.summary.tags = ["other"]
        note.summary.attachmentCount += 1
        note.summary.hasChecklistInProgress = false
        try index.update(from: InMemoryNotes(notes: [note]))
        XCTAssertEqual(try fingerprint(at: url), first)
    }

    func testPreviousIndexIsRebuiltEvenForAnUnchangedSource() throws {
        let url = temporaryDirectory().appendingPathComponent("index.sqlite")
        let index = LocalNotesIndex(url: url)
        let reader = LockedSnapshot(summary: try InMemoryNotes.sample().note("welcome").summary)
        try index.update(from: reader)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            UPDATE notes SET fingerprint='plaintext preview';
            UPDATE metadata SET key='source_v4' WHERE key LIKE 'source_v%';
            UPDATE metadata SET value='4' WHERE key='schema';
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        XCTAssertThrowsError(try index.search("locked")) { XCTAssertEqual(($0 as? NotesError)?.code, "index_outdated") }
        try index.update(from: reader)
        XCTAssertFalse(try fingerprint(at: url).contains("plaintext preview"))
        XCTAssertEqual(try index.search("locked").count, 1)
    }

    func testOnlyCreationDateChangesIncludingMissingAndEpoch() throws {
        let index = makeIndex()
        var note = try InMemoryNotes.sample().note("welcome")
        note.summary.created = nil
        try index.update(from: InMemoryNotes(notes: [note]))
        XCTAssertTrue(try index.search("created:<2001-01-01").isEmpty)
        note.summary.created = Date(timeIntervalSince1970: 0)
        try index.update(from: InMemoryNotes(notes: [note]))
        XCTAssertEqual(try index.search("created:<2001-01-01").map(\.noteID), ["welcome"])
        note.summary.created = Date(timeIntervalSince1970: 1_800_000_000)
        try index.update(from: InMemoryNotes(notes: [note]))
        XCTAssertTrue(try index.search("created:<2001-01-01").isEmpty)
    }

    func testSnippetClampsToEndOfLongUnicodeBody() throws {
        let index = makeIndex()
        var note = try InMemoryNotes.sample().note("welcome")
        note.document = NoteDocument(text: "Beginning " + String(repeating: "🍎", count: 400) + " trailingneedle", runs: [])
        try index.update(from: InMemoryNotes(notes: [note]))
        let last = try XCTUnwrap(index.search("trailingneedle").first)
        XCTAssertTrue(last.snippet.hasPrefix("…🍎"))
        XCTAssertTrue(last.snippet.hasSuffix("trailingneedle"))
        XCTAssertEqual(last.highlights, ["trailingneedle"])
        XCTAssertTrue(try XCTUnwrap(index.search("Beginning").first).snippet.hasSuffix("…"))
        XCTAssertEqual(try XCTUnwrap(index.search("pinned").first).snippet.count, 151)
    }

    func testTypoThresholdsAndLongWords() throws {
        let cases: [(String, String, Bool)] = [
            ("APPLE", "apple", true), ("apple", "aple", true), ("apple", "apples", true),
            ("apple", "ample", true), ("apple", "aplpe", false), ("café", "cafe", true),
            ("coffee", "coee", true), ("coffee", "coffeesz", true), ("coffee", "cfffee", true),
            ("coffee", "cfofee", true), ("coffee", "cafee", true), ("coffee", "cafes", false),
            ("coffee", "tea", false), ("coffee", "toffee", true), ("coffee", "coffffee", true)
        ]
        for (query, word, expected) in cases {
            XCTAssertEqual(TypoTerm(query).matches(word[...], length: word.count), expected, "\(query) / \(word)")
        }
        // A full edit-distance matrix for these inputs would visit over a billion cells.
        let long = String(repeating: "b", count: 7_000)
        let body = String(repeating: "a", count: 160_000) + " " + long + "x"
        let index = makeIndex()
        var note = try InMemoryNotes.sample().note("shopping")
        note.document = NoteDocument(text: body, runs: [])
        try index.update(from: InMemoryNotes(notes: [note]))
        let page = try index.searchPage(long + "y shoppin")
        XCTAssertTrue(page.coverage.usedTypoFallback)
        XCTAssertEqual(page.hits.map(\.noteID), ["shopping"])
        XCTAssertTrue(try index.search(long + "zzz").isEmpty)
        XCTAssertTrue(try index.search("\"shoppin\"").isEmpty)
    }

    func testCalendarRangesIncludeStartAndExcludeNextPeriod() throws {
        let calendar = Calendar.current, index = makeIndex()
        let now = Date(timeIntervalSince1970: 1_710_936_000)
        let periods: [(Calendar.Component, String, String)] = [(.day, "today", "yesterday"), (.weekOfYear, "this week", "last week"), (.month, "this month", "last month")]
        for (component, currentName, previousName) in periods {
            let current = try XCTUnwrap(calendar.dateInterval(of: component, for: now))
            let previous = try XCTUnwrap(calendar.dateInterval(of: component, for: current.start.addingTimeInterval(-1)))
            let dates = [previous.start.addingTimeInterval(-1), previous.start, previous.end.addingTimeInterval(-1),
                         current.start, current.end.addingTimeInterval(-1), current.end]
            let notes = try dates.enumerated().map { offset, date in
                var note = try InMemoryNotes.sample().note("welcome")
                note.summary.id = NoteID(uuid: "item-\(offset)")
                note.summary.created = date
                note.summary.modified = date
                return note
            }
            try index.update(from: InMemoryNotes(notes: notes))
            func ids(_ query: String) throws -> [String] { try index.search(query, now: now).map(\.noteID).sorted() }
            for (name, expected) in [(previousName, ["item-1", "item-2"]), (currentName, ["item-3", "item-4"])] {
                let simple = name.replacingOccurrences(of: " ", with: "-")
                XCTAssertEqual(try ids("modified:\(simple)"), expected, name)
                XCTAssertEqual(try ids("modified:\"\(name)\""), expected, name)
                XCTAssertEqual(try ids("created:=\"\(name)\""), expected, name)
            }
            XCTAssertEqual(try ids("modified:>\"\(currentName)\""), ["item-5"])
            XCTAssertEqual(try ids("modified:<\"\(previousName)\""), ["item-0"])
            XCTAssertEqual(try ids("modified:>=\"\(currentName)\" AND created:<=\"\(currentName)\""), ["item-3", "item-4"])
        }
    }

    func testQuotedFiltersAndLiteralSuggestions() throws {
        let index = makeIndex(), sample = InMemoryNotes.sample()
        var welcome = try sample.note("welcome"), shopping = try sample.note("shopping")
        let folder = "Plans 100%_ \" OR pinned OR folder:\"drafts\\v1"
        let tag = "R&D: \" OR pinned OR tag:\"x_y%\"\u{0301}\\"
        shopping.summary.folderPath = [folder]
        welcome.summary.folderPath = [folder.replacingOccurrences(of: "%_", with: "XX")]
        shopping.summary.tags = [tag, "red blue", "a_b", "=foo"]
        welcome.summary.tags = ["red", "blue", "a-b"]
        shopping.document = NoteDocument(text: "locked:true and a quoted word", runs: [])
        try index.update(from: InMemoryNotes(notes: [welcome, shopping]))
        for filter in [LocalNotesIndex.folderFilter(folder), LocalNotesIndex.tagFilter(tag), "tag:\"red blue\"", "tag:\"a_b\"", "tag:\"=foo\"",
                       "\"locked:true\"", "title:\"Shopping\" AND \"quoted word\"", "\"a \"\"quoted\"\" word\""] {
            try LocalNotesIndex.validateQuery(filter)
            XCTAssertEqual(try index.search(filter).map(\.noteID), ["shopping"], filter)
        }
        XCTAssertEqual(try index.search("pinned:false OR pinned:true", folder: "100%_").map(\.noteID), ["shopping"])
        XCTAssertTrue(try index.search("welcom", folder: "100%_").isEmpty)
        let groups = try index.searchPage("title:Shopping", groupBy: .tag).groups
        XCTAssertEqual(groups?[tag], 1)
        XCTAssertEqual(groups?["red blue"], 1)
        XCTAssertNil(groups?["red"])
    }

    func testMalformedQueriesFailBeforeOpeningIndex() throws {
        let root = temporaryDirectory(), index = LocalNotesIndex(url: root.appendingPathComponent("index.sqlite"))
        let malformed = ["", " ", "\"\"", "folder:\" \"", "tag:", "title:>", "folder:>=x", "pinned:>true", "locked:yes",
                         "checklist:>=open", "checklist:any", "words:>=", "words:1.5", "words:+1", "words:-1", "words:==5",
                         "has:|pdf", "has:pdf|", "has:pdf||image", "has:%", "has:unknown", "modified:>no", "modified:-1d",
                         "modified:infd", "modified:1e2d", "created:2024-02-30", "modified:\"last year\"", "modified:<=",
                         "title:a\"b\"", "\"foo\"bar", "folder:\"unterminated", "NOT", "(pinned", "a AND OR b", "x\0y",
                         String(repeating: "x", count: 8193), String(repeating: "x ", count: 257)]
        for query in malformed {
            XCTAssertThrowsError(try LocalNotesIndex.validateQuery(query)) { XCTAssertEqual(($0 as? NotesError)?.code, "invalid_query", query) }
            XCTAssertThrowsError(try index.searchPage(query)) { XCTAssertEqual(($0 as? NotesError)?.code, "invalid_query", query) }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testCancellationRollsBackRefreshAndRebuildAndStopsSearch() throws {
        enum Stop: Error { case requested }
        let index = makeIndex(), sample = InMemoryNotes.sample()
        let original = try index.update(from: sample)
        var changed = try sample.note("welcome")
        changed.summary.title = "Replacement"
        for rebuild in [false, true] {
            var finished = false
            XCTAssertThrowsError(try index.update(from: InMemoryNotes(notes: [changed]), rebuild: rebuild, checkCancellation: {
                if finished { throw Stop.requested }
            }) { current, total in finished = current == total }) { XCTAssertTrue($0 is Stop) }
            XCTAssertTrue(finished)
            XCTAssertEqual(try index.status().lastIndexed, original.lastIndexed)
            XCTAssertEqual(try index.search("coffee").map(\.noteID), ["shopping"])
            XCTAssertEqual(try index.search("title:welcome").map(\.noteID), ["welcome"])
            XCTAssertTrue(try index.search("title:replacement").isEmpty)
        }
        for query in ["locked:false", "welcom"] {
            var checks = 0
            XCTAssertThrowsError(try index.searchPage(query, checkCancellation: {
                checks += 1
                if checks == 4 { throw Stop.requested }
            })) { XCTAssertTrue($0 is Stop) }
            XCTAssertEqual(try index.search("coffee").count, 1)
        }
        XCTAssertEqual(try index.update(from: InMemoryNotes(notes: [changed])).noteCount, 1)
        XCTAssertEqual(try index.search("title:replacement").count, 1)
    }

    func testSavedSearchesUsePrivateFilesAndAtomicReplacement() throws {
        let root = temporaryDirectory(), fm = FileManager.default
        let saved = SavedSearches(directory: root), file = root.appendingPathComponent("searches.json")
        XCTAssertEqual(try saved.list(), [:])
        XCTAssertThrowsError(try saved.set("bad", query: "has:%"))
        XCTAssertFalse(fm.fileExists(atPath: root.path))
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        try saved.set("My search", query: "modified:today")
        let original = try FileHandle(forReadingFrom: file)
        defer { try? original.close() }
        try saved.set("My search", query: "modified:last-week")
        let old = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(original.readToEnd()))
        XCTAssertEqual(old["My search"], "modified:today")
        XCTAssertEqual(try saved.query(named: "My search"), "modified:last-week")
        for (url, expected) in [(root, 0o700), (file, 0o600), (root.appendingPathComponent("searches.lock"), 0o600)] {
            let mode = try XCTUnwrap(fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
            XCTAssertEqual(mode.intValue & 0o777, expected)
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path).sorted(), ["searches.json", "searches.lock"])
    }

    func testConcurrentSavedSearchUpdatesKeepEveryName() throws {
        let saved = SavedSearches(directory: temporaryDirectory())
        try saved.set("initial", query: "locked")
        DispatchQueue.concurrentPerform(iterations: 8) { i in
            do { try saved.set("item \(i)", query: "words:>\(i)") }
            catch { XCTFail("Could not save search \(i): \(error)") }
        }
        let result = try saved.list()
        XCTAssertEqual(result.count, 9)
        for i in 0..<8 { XCTAssertEqual(result["item \(i)"], "words:>\(i)") }
    }

    func testIndexRebuildRefusesSymbolicLink() throws {
        let root = temporaryDirectory(), fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let target = root.appendingPathComponent("other.sqlite"), link = root.appendingPathComponent("index.sqlite")
        let original = Data(repeating: 0x42, count: 4096)
        try original.write(to: target)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        let index = LocalNotesIndex(url: link)
        XCTAssertThrowsError(try index.update(from: InMemoryNotes.sample(), rebuild: true))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), target.path)
        XCTAssertEqual(try Data(contentsOf: target), original)
    }

    func testSavedSearchesRefuseLinksAndPreserveUnreadableData() throws {
        let root = temporaryDirectory(), fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let saved = SavedSearches(directory: root), target = root.appendingPathComponent("other.json")
        let original = Data(#"{"other":"private"}"#.utf8)
        try original.write(to: target)
        for name in ["searches.lock", "searches.json"] {
            let link = root.appendingPathComponent(name)
            try fm.createSymbolicLink(at: link, withDestinationURL: target)
            if name == "searches.json" { XCTAssertThrowsError(try saved.list()) }
            XCTAssertThrowsError(try saved.set("another", query: "welcome"))
            XCTAssertEqual(try Data(contentsOf: target), original)
            try fm.removeItem(at: link)
        }
        let file = root.appendingPathComponent("searches.json"), broken = Data("broken".utf8)
        try broken.write(to: file)
        XCTAssertThrowsError(try saved.set("another", query: "welcome"))
        XCTAssertEqual(try Data(contentsOf: file), broken)
    }
}

private struct LockedSnapshot: IndexSnapshot {
    var summary: NoteSummary
    func indexRevision() -> String { "same-source" }
    func indexSnapshot() -> any IndexSnapshot { self }
    func indexDetails(_ summary: NoteSummary) -> String { XCTFail("Read locked attachment details"); return "" }
    func note(for summary: NoteSummary) throws -> Note { XCTFail("Read locked body"); throw CancellationError() }
    func note(_ ref: String) throws -> Note { XCTFail("Read locked body"); throw CancellationError() }
    func accounts() throws -> [Account] { [] }
    func folders(account: String?) throws -> [Folder] { [] }
    func tags() throws -> [String: Int] { [:] }
    func notes(_ query: NoteQuery) throws -> [NoteSummary] {
        var locked = summary
        locked.isLocked = true
        return [locked]
    }
}
