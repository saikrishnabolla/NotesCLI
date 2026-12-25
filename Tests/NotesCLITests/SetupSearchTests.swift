import Foundation
import NotesCore
import NotesHost
import XCTest
@testable import notescli

final class SetupSearchTests: XCTestCase {
    func testAutomationFailureIsSeparateFromReadingAndRedactsRawErrors() throws {
        let error = try NotePresentation.json(NotesError("automation_denied", "Private title"))
        let result = SetupSearch.failure(stderr: error)
        XCTAssertEqual(result.code, "automation_denied")
        XCTAssertTrue(result.message.contains("Privacy & Security > Automation"))
        XCTAssertFalse(result.message.contains("Private title"))
        for other in [nil, Data("Private title".utf8), try NotePresentation.json(NotesError("unexpected", "Private title"))] {
            let fallback = SetupSearch.failure(stderr: other)
            XCTAssertEqual(fallback.code, "search_failed")
            XCTAssertFalse(fallback.message.contains("Private title"))
        }
    }

    func testBlankQueryListsRecentNotesReadOnly() throws {
        for text in ["", " \t\n "] {
            let arguments = try SetupSearch.arguments(for: text)
            XCTAssertEqual(arguments, ["list", "--read-only", "--json", "--backend", "default", "--limit", "20"])
            XCTAssertTrue(CapabilityHostPolicy.allows(arguments))
            let command = try XCTUnwrap(NotesCLI.parseAsRoot(arguments) as? ReadList)
            XCTAssertTrue(command.options.readOnly)
            XCTAssertTrue(command.options.json)
            XCTAssertEqual(command.options.backend, "default")
            XCTAssertEqual(command.limit, SetupSearch.limit)
            XCTAssertEqual(command.sort, .modified)
            XCTAssertFalse(command.includeDeleted)
        }
    }

    func testSearchPreservesPhrasesAndTreatsFlagsAsLiteralText() throws {
        for query in ["Café  plans", "--index", "--backend=fake", "--limit=1", "--forget=example", "--file", "--output=example"] {
            let arguments = try SetupSearch.arguments(for: " \n\(query)\t ")
            XCTAssertEqual(arguments, ["search", "--read-only", "--json", "--backend", "default", "--limit", "20", "--", query])
            XCTAssertTrue(CapabilityHostPolicy.allows(arguments), query)
            let command = try XCTUnwrap(NotesCLI.parseAsRoot(arguments) as? IndexedSearch)
            XCTAssertEqual(command.query, query)
            XCTAssertTrue(command.options.readOnly)
            XCTAssertTrue(command.options.json)
            XCTAssertEqual(command.options.backend, "default")
            XCTAssertEqual(command.limit, SetupSearch.limit)
            XCTAssertFalse(command.index)
            XCTAssertNil(command.forget)
        }
        XCTAssertFalse(CapabilityHostPolicy.allows(["search", "--file", "--", "query"]))
        XCTAssertFalse(CapabilityHostPolicy.allows(["search", "--output=example"]))
        XCTAssertFalse(CapabilityHostPolicy.allows(["add", "--body", "text", "--", "--attach"]))
    }

    func testSearchLimitsTrimmedUTF8BytesAndRejectsEmbeddedNulls() throws {
        let limit = String(repeating: "é", count: 512)
        XCTAssertEqual(try SetupSearch.arguments(for: " \(limit)\n").last, limit)
        for text in [limit + "x", "a\0b"] {
            XCTAssertThrowsError(try SetupSearch.arguments(for: text)) {
                XCTAssertEqual(($0 as? NotesError)?.code, "invalid_search")
            }
        }
    }

    func testDecodesPlainAndLimitedNotePagesAndRejectsUnexpectedResults() throws {
        struct LimitedOutput: Encodable {
            let schemaVersion = 1
            let fidelity = "limited"
            let unavailableFields = ["tags"]
            let result: NotePage
        }
        let page = try ReadCursorPaging.page(InMemoryNotes.sample(), query: .init(), sort: .modified, cursor: nil, limit: 1)
        XCTAssertNotNil(page.nextCursor)
        for data in [try NotePresentation.json(page), try NotePresentation.json(LimitedOutput(result: page))] {
            XCTAssertEqual(try PaletteClient.catalog(data), page.notes)
        }
        XCTAssertEqual(try PaletteClient.catalog(Data(#"{"notes":[]}"#.utf8)), [])
        XCTAssertThrowsError(try PaletteClient.catalog(Data(#"{"hits":[]}"#.utf8)))
        XCTAssertThrowsError(try PaletteClient.catalog(Data(#"{"result":{"notes":[{}]}}"#.utf8)))
    }

    func testSearchAndOpenEachVerifyAndUseTheProbedProcess() throws {
        func run(_ arguments: [String], pid: pid_t, response: Data) throws -> Data {
            var calls: [String] = []
            let data = try SetupSearch.run(arguments, preview: false, verify: {
                calls.append("verify"); return true
            }, job: {
                calls.append("job"); return pid
            }, probe: { peer in
                calls.append("probe")
                XCTAssertEqual(peer, pid)
                return true
            }, capture: { request, peer in
                calls.append("capture")
                XCTAssertEqual(peer, pid)
                XCTAssertEqual(request, arguments)
                XCTAssertTrue(CapabilityHostPolicy.allows(request))
                return response
            })
            XCTAssertEqual(calls, ["verify", "job", "probe", "capture"])
            return data
        }

        let arguments = try SetupSearch.arguments(for: "coffee")
        let search = try XCTUnwrap(NotesCLI.parseAsRoot(arguments) as? IndexedSearch)
        let page = try ReadCursorPaging.page(InMemoryNotes.sample(), query: .init(text: search.query),
                                             sort: .modified, cursor: nil, limit: search.limit)
        let data = try run(arguments, pid: 41, response: NotePresentation.json(page))
        let note = try XCTUnwrap(PaletteClient.catalog(data).first)
        XCTAssertEqual(note.id.uuid, "shopping")

        // The service may have restarted since the user submitted the search.
        let open = ["open", "--read-only", "--json", "--backend", "default", "--", PaletteClient.reference(to: note)]
        let command = try XCTUnwrap(NotesCLI.parseAsRoot(open) as? Open)
        XCTAssertEqual(command.ref, "id:shopping")
        XCTAssertTrue(command.options.readOnly)
        let reply = Data(#"{"opened":"n2"}"#.utf8)
        XCTAssertEqual(try run(open, pid: 42, response: reply), reply)
    }

    func testFailedChecksStopBeforeSendingTheQuery() throws {
        let arguments = try SetupSearch.arguments(for: "coffee")
        func check(preview: Bool = false, verified: Bool = true, pid: pid_t? = 41, access: Bool? = true, code: String) {
            XCTAssertThrowsError(try SetupSearch.run(arguments, preview: preview, verify: {
                XCTAssertFalse(preview); return verified
            }, job: {
                XCTAssertTrue(verified); return pid
            }, probe: { peer in
                XCTAssertEqual(peer, pid); return access
            }, capture: { _, _ in
                XCTFail("Sent a request after \(code)"); return Data()
            })) { XCTAssertEqual(($0 as? NotesError)?.code, code) }
        }
        check(preview: true, code: "preview_only")
        check(verified: false, code: "invalid_host_release")
        check(pid: nil, code: "host_probe_unavailable")
        check(access: nil, code: "host_probe_unavailable")
        check(access: false, code: "host_not_ready")
    }

    @MainActor func testVerifiedPreviewKeepsSearchAndOpenInTheSampleLibrary() throws {
        let model = SetupModel(preview: true, previewPage: .finish)
        XCTAssertTrue(model.notesVerified)
        model.focusSearch()
        XCTAssertEqual(model.page, .search)
        XCTAssertFalse(model.useLiveSearch)
        XCTAssertNil(model.busy)
        model.query = "pasta"
        let sample = try XCTUnwrap(model.results.first)
        model.liveQuery = "coffee"
        XCTAssertNil(model.busy)
        model.searchNotes()
        model.openNote(try InMemoryNotes.sample().summary("id:shopping"))
        model.openSearch()
        XCTAssertNil(model.busy)
        XCTAssertNil(model.liveResults)
        XCTAssertNil(model.alert)
        XCTAssertEqual(model.results.map(\.id), [sample.id])
        model.openSample(sample)
        XCTAssertEqual(model.page, .sample)
        XCTAssertEqual(model.sample.id, sample.id)
        XCTAssertEqual(model.liveQuery, "")
    }

    @MainActor func testLosingAccessClearsTheSearchAndRequiresAnotherCheck() {
        for page in [SetupModel.Page.finish, .search] {
            let model = SetupModel(preview: true, previewPage: .finish)
            model.page = page
            model.liveQuery = "coffee"
            model.handleFailure(NotesError("host_not_ready", "Check access again."))
            XCTAssertEqual(model.page, .access)
            XCTAssertFalse(model.notesVerified)
            XCTAssertEqual(model.liveQuery, "")
            XCTAssertNil(model.liveResults)
            XCTAssertEqual(model.notice, "Check access again.")
        }
    }
}
