import Foundation
import NotesCore
import NotesNative
import NotesSafety
import XCTest
@testable import NotesMCP

final class WorkspaceProtocolTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private typealias Object = [String: Any]

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func request(_ server: MCPServer, _ method: String, _ params: Object = [:], apps: Bool = true, tasks: Bool = false, files: Bool = false) throws -> Object {
        var extensions = Object()
        if apps { extensions[MCPProtocol.appsExtension] = ["mimeTypes": [MCPProtocol.appsMIMEType]] }
        if tasks { extensions[MCPProtocol.tasksExtension] = Object() }
        if files { extensions[MCPProtocol.filesExtension] = ["upload": Object()] }
        var args = params
        args["_meta"] = [MCPProtocol.protocolVersionKey: MCPProtocol.modernVersion, MCPProtocol.clientCapabilitiesKey: ["extensions": extensions]] as Object
        let response = try XCTUnwrap(server.handle(["jsonrpc": "2.0", "id": UUID().uuidString, "method": method, "params": args]))
        XCTAssertTrue(JSONSerialization.isValidJSONObject(response))
        return response
    }

    private func call(_ server: MCPServer, _ name: String, _ arguments: Object = [:]) throws -> Object {
        let response = try request(server, "tools/call", ["name": name, "arguments": arguments])
        let result = try XCTUnwrap(response["result"] as? Object, "\(response)")
        return try XCTUnwrap(result["structuredContent"] as? Object, "\(result)")
    }

    private func names(_ server: MCPServer, apps: Bool = true) throws -> Set<String> {
        let result = try XCTUnwrap(request(server, "tools/list", apps: apps)["result"] as? Object)
        return Set(try XCTUnwrap(result["tools"] as? [Object]).compactMap { $0["name"] as? String })
    }

    func testToolModesEnforceAccessEvenOnDirectCalls() throws {
        let sample = InMemoryNotes.sample()
        for profile in [MCPToolExposureProfile.local, .remote] {
            let servers = MCPToolMode.allCases.map { MCPServer(reader: sample, writer: sample, allowNative: true, stateRoot: directory, exposureProfile: profile, toolMode: $0) }
            let sets = try servers.map { try names($0) }
            XCTAssertTrue((15...20).contains(sets[0].count))
            XCTAssertTrue((35...45).contains(sets[1].count))
            XCTAssertTrue(sets[0].isStrictSubset(of: sets[1])); XCTAssertTrue(sets[1].isStrictSubset(of: sets[2]))
            XCTAssertTrue(sets[1].contains("checklist_toggle"))
            XCTAssertEqual(sets[2].contains("attach_file"), profile == .local)
            let denied = try request(servers[0], "tools/call", ["name": "delete_note", "arguments": ["ref": "welcome"]])
            XCTAssertEqual((denied["error"] as? Object)?["code"] as? Int, -32602)
            XCTAssertFalse(try sample.note("welcome").summary.isDeleted)
        }
        let read = MCPServer(reader: sample, readOnly: true, toolMode: .essential)
        let visible = try names(read)
        XCTAssertTrue(visible.contains("workspace_overview"))
        XCTAssertTrue(visible.isDisjoint(with: ["save_search", "move_note", "update_note", "attach_upload"]))
        XCTAssertFalse(try names(read, apps: false).contains("workspace_overview"))
        XCTAssertNotNil(try request(read, "tools/call", ["name": "save_search", "arguments": ["name": "Q", "query": "pinned"]])["error"])
    }

    func testOverviewSavedFiltersAndSearchCoverage() throws {
        let sample = InMemoryNotes.sample()
        let server = MCPServer(reader: sample, writer: sample, stateRoot: directory, toolMode: .essential)
        let query = "pinned:true AND words:>2"
        let invalid = try call(server, "save_search", ["name": "Bad", "query": "words:no"])
        XCTAssertNotNil(invalid["error"])
        let preview = try call(server, "save_search", ["name": "Saved", "query": query, "dry_run": true])
        XCTAssertEqual(preview["saved"] as? [String: String], [:])
        _ = try call(server, "save_search", ["name": "Saved", "query": query])
        let overview = try call(server, "workspace_overview")
        XCTAssertEqual(overview["saved"] as? [String: String], ["Saved": query])
        XCTAssertEqual(overview["total"] as? Int, 2)
        XCTAssertEqual((overview["folders"] as? [Object])?.first?["name"] as? String, "Notes")
        XCTAssertEqual(overview["mode"] as? String, "essential")
        XCTAssertNotNil(overview["activity"] as? Object)
        let result = try call(server, "query_notes", ["query": query, "group_by": "folder"])
        XCTAssertEqual((result["groups"] as? [String: Int])?["Notes"], 1)
        XCTAssertEqual((result["coverage"] as? Object)?["indexedNotes"] as? Int, 2)
        XCTAssertEqual((result["hits"] as? [Object])?.first?["noteID"] as? String, "welcome")
        let removed = try call(server, "save_search", ["name": "Saved", "remove": true])
        XCTAssertEqual(removed["saved"] as? [String: String], [:])
    }

    func testToolCountsByModeAndClientFeatures() throws {
        let sample = InMemoryNotes.sample()
        for profile in [MCPToolExposureProfile.local, .remote] {
            for readOnly in [false, true] {
                for mode in MCPToolMode.allCases {
                    let server = MCPServer(reader: sample, writer: readOnly ? nil : sample, readOnly: readOnly,
                                           allowNative: !readOnly, nativeHandler: { _, _ in throw MCPRequestCancelled() },
                                           stateRoot: directory, exposureProfile: profile, toolMode: mode)
                    let basic = try names(server, apps: false)
                    let ui = try names(server, apps: true)
                    let result = try XCTUnwrap(request(server, "tools/list", files: true)["result"] as? Object)
                    let extended = Set(try XCTUnwrap(result["tools"] as? [Object]).compactMap { $0["name"] as? String })
                    XCTAssertEqual(ui.subtracting(basic), readOnly ? ["workspace_overview"] : ["workspace_overview", "save_search"])
                    XCTAssertEqual(extended.subtracting(ui), readOnly ? [] : ["attach_upload"])
                    XCTAssertTrue(basic.isSubset(of: ui)); XCTAssertTrue(ui.isSubset(of: extended))
                    print("Tool counts: \(profile) \(mode.rawValue) readOnly=\(readOnly) basic=\(basic.count) apps=\(ui.count) apps+files=\(extended.count)")
                    if !readOnly && mode == .essential { XCTAssertTrue((15...20).contains(extended.count)) }
                    if !readOnly && mode == .standard { XCTAssertTrue((35...45).contains(extended.count)) }
                }
            }
        }
    }

    func testWeeklyReviewUsesToolsAvailableInAllModes() throws {
        let server = MCPServer(reader: InMemoryNotes.sample(), readOnly: true, toolMode: .essential)
        let prompt = try XCTUnwrap(try request(server, "prompts/get", ["name": "weekly_review"])["result"] as? Object)
        let message = try XCTUnwrap((prompt["messages"] as? [Object])?.first?["content"] as? Object)
        XCTAssertTrue((message["text"] as? String)?.contains("list_notes with since=7d") == true)
        XCTAssertNotNil(try call(server, "list_notes", ["since": "7d"])["notes"])
    }

    func testWorkspaceEditPreservesSingleLineBreaksThroughTheWriter() throws {
        let sample = InMemoryNotes.sample()
        let original = "First line\nSecond line"
        let updated = "Revised line\nSecond line"
        _ = try sample.replaceBody("welcome", markdown: original)
        let server = MCPServer(reader: sample, writer: sample, allowNative: true, nativeHandler: { name, args in
            XCTAssertEqual(name, "update_note")
            let markdown = NotesMarkdownDocument(parsing: try XCTUnwrap(args["body"] as? String))
            let saved = markdown.paragraphs.map(\.plainText).joined(separator: "\n")
            XCTAssertEqual(markdown.html, "<p>Revised line<br>Second line</p>")
            return try MCPNativeResult(result: sample.replaceBody("welcome", markdown: saved), value: ["ok": true])
        }, stateRoot: directory)
        let before = try call(server, "get_note", ["ref": "welcome"])
        var edit: Object = ["ref": "id:welcome", "body": updated, "preserve_line_breaks": true,
                            "expect_revision": try XCTUnwrap(before["revision"]), "dry_run": true]
        let preview = try call(server, "update_note", edit)
        XCTAssertEqual((preview["preview"] as? Object)?["before"] as? String, original)
        XCTAssertEqual((preview["preview"] as? Object)?["after"] as? String, updated)
        XCTAssertEqual(try sample.note("welcome").document?.text, original)
        edit.removeValue(forKey: "dry_run")
        let result = try call(server, "update_note", edit)
        XCTAssertEqual((result["result"] as? Object)?["outcome"] as? String, "verified")
        XCTAssertEqual(try sample.note("welcome").document?.text, updated)
        XCTAssertEqual(NotesMarkdownDocument(parsing: updated).paragraphs.first?.plainText, "Revised line Second line")
    }

    func testLongDraftPreviewKeepsItsRevisionAndVerifiableTextWithinTheResponseLimit() throws {
        let sample = InMemoryNotes.sample()
        let server = MCPServer(reader: sample, writer: sample, stateRoot: directory)
        let original = try XCTUnwrap(sample.note("welcome").document?.text)
        let revision = try ConcurrencyGuard.revision(sample.note("welcome"))
        for body in [String(repeating: "長い文字😀", count: 5_000), String(repeating: "\"", count: 13_000)] {
            let response = try call(server, "update_note", ["ref": "id:welcome", "body": body, "dry_run": true])
            XCTAssertEqual(response["dry_run"] as? Bool, true)
            XCTAssertEqual(response["revision"] as? String, revision)
            let preview = try XCTUnwrap(response["preview"] as? Object)
            XCTAssertEqual(preview["before_sha256"] as? String, FrozenAttachmentInput.hash(Data(original.utf8)))
            XCTAssertEqual(preview["body_sha256"] as? String, FrozenAttachmentInput.hash(Data(body.utf8)))
            XCTAssertNil((response["arguments"] as? Object)?["body"])
            XCTAssertLessThan(try JSONSerialization.data(withJSONObject: response).count, MCPServer.textLimit)
        }
        XCTAssertEqual(try sample.note("welcome").document?.text, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testPrependPreviewKeepsFirstLineAboveEdit() throws {
        let sample = InMemoryNotes.sample()
        let server = MCPServer(reader: sample, writer: sample, allowNative: true, nativeHandler: { _, _ in
            XCTFail("A preview must not invoke the native writer")
            throw MCPRequestCancelled()
        }, stateRoot: directory)
        for text in ["Heading", "Heading\nOld paragraph\nMore text"] {
            _ = try sample.replaceBody("welcome", markdown: text)
            let preview = try call(server, "prepend_to_note", ["ref": "welcome", "body": "New paragraph", "dry_run": true])
            let changes = try XCTUnwrap(preview["preview"] as? Object)
            XCTAssertEqual(changes["after"] as? String, text.replacingOccurrences(of: "Heading", with: "Heading\nNew paragraph"))
            XCTAssertEqual(try sample.note("welcome").document?.text, text)
        }
    }

    func testScriptingPrependPreviewUsesFirstTitleOrBeginning() throws {
        var note = try InMemoryNotes.sample().note("welcome")
        for kind in [ParagraphStyle.Kind.body, .title] {
            note.document = NoteDocument(text: "Intro\nHeading\nText", runs: [
                AttributeRun(length: 6), AttributeRun(length: 8, paragraph: ParagraphStyle(kind: kind)), AttributeRun(length: 4)
            ])
            let reader = InMemoryNotes(notes: [note])
            let server = MCPServer(reader: reader, writer: reader, stateRoot: directory)
            let result = try call(server, "prepend_to_note", ["ref": "welcome", "body": "New", "dry_run": true])
            let after = try XCTUnwrap((result["preview"] as? Object)?["after"] as? String)
            XCTAssertEqual(after, kind == .title ? "Intro\n# Heading\nNew\nText" : "New\nIntro\nHeading\nText")
        }
    }

    func testGetNoteRendersNativeTablesAndMarksAttachmentsForTheWorkspace() throws {
        var note = try InMemoryNotes.sample().note("welcome")
        let table = InlineRef(id: "schedule", typeUTI: "com.apple.notes.table")
        note.document = NoteDocument(text: "Itinerary\n\u{fffc}\nEnd", runs: [
            AttributeRun(length: 10), AttributeRun(length: 1, attachment: table), AttributeRun(length: 4)
        ])
        note.document?.tables = [table.id: [["Day", "Plan"], ["Tue", "Walk | café"]]]
        note.attachments = [Attachment(id: table.id, typeUTI: table.typeUTI, filePath: "/private/schedule")]
        let server = MCPServer(reader: InMemoryNotes(notes: [note]), readOnly: true, stateRoot: directory)
        let result = try call(server, "get_note", ["ref": "welcome"])
        XCTAssertEqual(result["has_attachments"] as? Bool, true)
        XCTAssertEqual(result["body"] as? String, "Itinerary\n| Day | Plan |\n| --- | --- |\n| Tue | Walk \\| café |\nEnd")
        let plain = try call(server, "get_note", ["ref": "welcome", "attachments": false])
        XCTAssertEqual(plain["body"] as? String, "Itinerary\n\nEnd")
    }

    func testBodyPagingAdvancesByWholeCharactersAndNeverRepeatsAnOffset() throws {
        let sample = InMemoryNotes.sample()
        _ = try sample.replaceBody("welcome", markdown: "a😀c")
        let server = MCPServer(reader: sample, readOnly: true, stateRoot: directory)
        let first = try call(server, "get_note", ["ref": "welcome", "limit": 4])
        XCTAssertEqual(first["body"] as? String, "a")
        XCTAssertEqual(first["next_offset"] as? Int, 1)
        let tooSmall = try call(server, "get_note", ["ref": "welcome", "offset": 1, "limit": 1])
        XCTAssertEqual((tooSmall["error"] as? Object)?["code"] as? String, "page_too_small")
        let tail = try call(server, "get_note", ["ref": "welcome", "offset": 1, "limit": 5])
        XCTAssertEqual(tail["body"] as? String, "😀c")
        XCTAssertEqual(tail["truncated"] as? Bool, false)
        let jsonTail = try call(server, "get_note", ["ref": "welcome", "offset": 1, "format": "json"])
        XCTAssertNil(jsonTail["note"])
    }

    func testOverviewPaginatesLongFolderLists() throws {
        let sample = InMemoryNotes.sample()
        for i in 0..<230 { _ = try sample.createFolder(name: "Folder \(i)", parent: nil, account: nil) }
        let server = MCPServer(reader: sample, readOnly: true, stateRoot: directory)
        var offset = 0, ids = Set<String>()
        repeat {
            let result = try call(server, "workspace_overview", ["offset": offset])
            let folders = try XCTUnwrap(result["folders"] as? [Object])
            ids.formUnion(folders.compactMap { $0["id"] as? String })
            guard let next = result["next_offset"] as? Int else { break }
            guard next > offset else { return XCTFail("Paging must advance") }
            offset = next
        } while offset < 1000
        XCTAssertEqual(ids.count, 231)
    }

    func testMovePreviewResolvesDestinationAndConfirmationRespectsFolderPolicy() throws {
        let sample = InMemoryNotes.sample()
        _ = try sample.createFolder(name: "Work", parent: nil, account: nil)
        let id = try XCTUnwrap(sample.createFolder(name: "Archive", parent: "Work", account: nil).folderID)
        let server = MCPServer(reader: sample, writer: sample, writeFolders: "Notes,Work", stateRoot: directory, toolMode: .essential)
        let preview = try call(server, "move_note", ["ref": "id:welcome", "folder": "Work > Archive", "dry_run": true])
        var args = try XCTUnwrap(preview["arguments"] as? Object)
        let destination = try XCTUnwrap(args["expect_destination"] as? Object)
        XCTAssertEqual(args["folder"] as? String, id)
        XCTAssertEqual(destination["id"] as? String, id)
        XCTAssertEqual(destination["accountID"] as? String, "fake-account")
        XCTAssertEqual(destination["path"] as? [String], ["Work", "Archive"])
        args["expect_revision"] = try XCTUnwrap(preview["revision"] as? String)
        for allowed in ["Notes", "Work"] {
            var restricted = args
            restricted["write_folders"] = allowed
            let denied = try call(server, "move_note", restricted)
            XCTAssertEqual((denied["error"] as? Object)?["code"] as? String, "write_not_allowed")
            XCTAssertEqual(try sample.note("welcome").summary.folderPath, ["Notes"])
        }
        let result = try call(server, "move_note", args)
        XCTAssertEqual((result["result"] as? Object)?["outcome"] as? String, "verified")
        XCTAssertEqual(try sample.note("welcome").summary.folderID, id)
        // Direct callers can still move by name without preview arguments.
        _ = try call(server, "move_note", ["ref": "welcome", "folder": "Notes"])
        XCTAssertEqual(try sample.note("welcome").summary.folderPath, ["Notes"])
    }

    func testMoveRejectsRenamedDestinationOrParentAfterPreview() throws {
        for renameParent in [false, true] {
            let sample = InMemoryNotes.sample()
            let parent = try XCTUnwrap(sample.createFolder(name: "Work", parent: nil, account: nil).folderID)
            let id = try XCTUnwrap(sample.createFolder(name: "Archive", parent: parent, account: nil).folderID)
            let server = MCPServer(reader: sample, writer: sample, writeFolders: "", stateRoot: directory)
            let preview = try call(server, "move_note", ["ref": "id:welcome", "folder": id, "dry_run": true])
            var args = try XCTUnwrap(preview["arguments"] as? Object)
            args["expect_revision"] = try XCTUnwrap(preview["revision"] as? String)
            _ = try sample.renameFolder(renameParent ? parent : id, name: "Changed")
            let result = try call(server, "move_note", args)
            XCTAssertEqual((result["error"] as? Object)?["code"] as? String, "stale_folder")
            XCTAssertEqual(try sample.note("welcome").summary.folderPath, ["Notes"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }
    }

    func testReviewedMoveDoesNotResolveMissingIDAsFolderName() throws {
        let sample = InMemoryNotes.sample()
        let id = try XCTUnwrap(sample.createFolder(name: "Archive", parent: nil, account: nil).folderID)
        _ = try sample.renameFolder(id, name: id)
        let server = MCPServer(reader: sample, writer: sample, writeFolders: "", stateRoot: directory)
        let preview = try call(server, "move_note", ["ref": "id:welcome", "folder": id, "dry_run": true])
        var args = try XCTUnwrap(preview["arguments"] as? Object)
        args["expect_revision"] = try XCTUnwrap(preview["revision"] as? String)
        _ = try sample.deleteFolder(id)
        // The replacement has the exact reviewed path and a name equal to the missing ID.
        _ = try sample.createFolder(name: id, parent: nil, account: nil)
        let result = try call(server, "move_note", args)
        XCTAssertEqual((result["error"] as? Object)?["code"] as? String, "stale_folder")
        XCTAssertEqual(try sample.note("welcome").summary.folderPath, ["Notes"])
    }

    func testLimitedWorkspaceCanBrowseWithoutOfferingLossyEdits() throws {
        let sample = InMemoryNotes.sample()
        let server = MCPServer(reader: sample, writer: sample, stateRoot: directory, readFidelity: "limited", unavailableReadFields: ["tags", "attachments"])
        let overview = try call(server, "workspace_overview")
        XCTAssertEqual(overview["total"] as? Int, 2)
        XCTAssertEqual(overview["tags"] as? [String: Int], [:])
        XCTAssertEqual(overview["read_only"] as? Bool, true)
        let tools = try XCTUnwrap(overview["tools"] as? [String])
        XCTAssertTrue(tools.contains("get_note")); XCTAssertFalse(tools.contains("update_note"))
    }

    private struct ConcurrentEditReader: NotesReading {
        let sample: InMemoryNotes
        func accounts() throws -> [Account] { try sample.accounts() }
        func folders(account: String?) throws -> [Folder] { try sample.folders(account: account) }
        func notes(_ query: NoteQuery) throws -> [NoteSummary] { try sample.notes(query) }
        func note(_ ref: String) throws -> Note { try sample.note(ref) }
        func tags() throws -> [String: Int] { try sample.tags() }
        func noteForWriteCheck(id: String) throws -> Note {
            _ = try sample.appendToNote(id, markdown: "Edited while taking the backup")
            return try sample.note("id:" + id)
        }
    }

    func testEditDuringSnapshotStopsTheWriteAndRecordsFailure() throws {
        let sample = InMemoryNotes.sample()
        let server = MCPServer(reader: ConcurrentEditReader(sample: sample), writer: sample, stateRoot: directory)
        let revision = try ConcurrencyGuard.revision(sample.note("welcome"))
        let result = try call(server, "update_note", ["ref": "welcome", "body": "Stale replacement", "expect_revision": revision])
        XCTAssertEqual((result["error"] as? Object)?["code"] as? String, "stale_note")
        let text = try XCTUnwrap(sample.note("welcome").document?.text)
        XCTAssertTrue(text.hasSuffix("Edited while taking the backup"))
        XCTAssertFalse(text.contains("Stale replacement"))
        let entry = try XCTUnwrap(WriteJournal(url: directory.appendingPathComponent("journal.sqlite")).list().first)
        XCTAssertEqual(entry.outcome, .failed)
        let snapshotID = try XCTUnwrap(entry.snapshotID)
        let before = try SnapshotStore(rootURL: directory.appendingPathComponent("snapshots")).load("welcome", snapshot: snapshotID)
        XCTAssertEqual(ConcurrencyGuard.revision(before.note), revision)
    }

    func testScriptingConfirmationDoesNotReinterpretAnIDAsATitle() throws {
        let sample = InMemoryNotes.sample()
        _ = try sample.renameNote("shopping", title: "welcome")
        let other = try sample.note("id:shopping")
        let server = MCPServer(reader: sample, writer: sample, stateRoot: directory)
        let review = try call(server, "update_note", ["ref": "id:welcome", "body": "Approved", "dry_run": true])
        let revision = try XCTUnwrap(review["revision"] as? String)
        let result = try call(server, "update_note", ["ref": "id:welcome", "body": "Approved", "expect_revision": revision])
        XCTAssertEqual((result["result"] as? Object)?["outcome"] as? String, "verified")
        XCTAssertEqual(try sample.note("id:welcome").document?.text, "Approved")
        XCTAssertEqual(try NoteRevision.value(sample.note("id:shopping")), NoteRevision.value(other))
        XCTAssertThrowsError(try sample.note("welcome"))
    }

    func testNativeEditReceivesTheReviewedNoteOutsideRecordedArguments() throws {
        let sample = InMemoryNotes.sample()
        _ = try sample.renameNote("shopping", title: "welcome")
        let server = MCPServer(reader: sample, writer: sample, allowNative: true, nativeHandler: { name, args in
            XCTAssertEqual(name, "update_note")
            XCTAssertTrue(args["_reviewedNote"] is NativeWriteExpectation)
            let ref = try XCTUnwrap(args["ref"] as? String)
            return try MCPNativeResult(result: sample.replaceBody(ref, markdown: "Revised"), value: ["ok": true])
        }, stateRoot: directory)
        let result = try call(server, "update_note", ["ref": "title:Welcome", "body": "Revised"])
        XCTAssertEqual((result["result"] as? Object)?["outcome"] as? String, "verified")
        XCTAssertEqual(try sample.note("id:welcome").document?.text, "Revised")
        let entry = try XCTUnwrap(WriteJournal(url: directory.appendingPathComponent("journal.sqlite")).list().first)
        XCTAssertFalse(String(decoding: entry.arguments, as: UTF8.self).contains("_reviewedNote"))
    }

    func testPreviewLeavesNoteAloneAndRejectsOutdatedConfirmation() throws {
        let sample = InMemoryNotes.sample()
        let server = MCPServer(reader: sample, writer: sample, stateRoot: directory, toolMode: .essential)
        let before = try call(server, "get_note", ["ref": "welcome"])
        let revision = try XCTUnwrap(before["revision"] as? String)
        let preview = try call(server, "update_note", ["ref": "welcome", "body": "Revised", "dry_run": true, "expect_revision": revision])
        XCTAssertEqual(preview["revision"] as? String, revision)
        XCTAssertEqual((preview["preview"] as? Object)?["before"] as? String, before["body"] as? String)
        XCTAssertEqual((preview["preview"] as? Object)?["after"] as? String, "Revised")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        _ = try sample.appendToNote("welcome", markdown: "Changed in another app")
        let result = try call(server, "update_note", ["ref": "welcome", "body": "Revised", "expect_revision": revision])
        XCTAssertEqual((result["error"] as? Object)?["code"] as? String, "stale_note")
        XCTAssertTrue(try sample.note("welcome").document?.text.contains("Changed in another app") == true)
    }

    func testModernSkillAndTaskNegotiation() throws {
        let server = MCPServer(reader: InMemoryNotes.sample(), readOnly: true, stateRoot: directory)
        let discovery = try XCTUnwrap(request(server, "server/discover")["result"] as? Object)
        let extensions = try XCTUnwrap((discovery["capabilities"] as? Object)?["extensions"] as? Object)
        XCTAssertNotNil(extensions[MCPProtocol.tasksExtension]); XCTAssertNotNil(extensions[MCPProtocol.skillsExtension])
        let skills = try XCTUnwrap((request(server, "skills/list")["result"] as? Object)?["skills"] as? [Object])
        let uri = try XCTUnwrap(skills.first?["uri"] as? String)
        let skill = try XCTUnwrap((request(server, "skills/get", ["uri": uri])["result"] as? Object)?["skill"] as? Object)
        let data = try XCTUnwrap((request(server, "resources/read", ["uri": uri])["result"] as? Object)?["contents"] as? [Object])
        let body = try XCTUnwrap(data.first?["text"] as? String)
        for field in ["expect_revision", "expect_destination", "preserve_line_breaks", "before_sha256", "body_sha256", "stale_folder",
                      "expect_file_sha256", "stale_file", "--backend fake"] {
            XCTAssertTrue(body.contains(field), field)
        }
        XCTAssertEqual((skill["resources"] as? [Object])?.first?["size"] as? Int, body.utf8.count)
        let required = try XCTUnwrap(request(server, "tasks/get", ["taskId": "unknown"])["error"] as? Object)
        XCTAssertEqual(required["code"] as? Int, -32021)
        let capabilities = try XCTUnwrap((required["data"] as? Object)?["requiredCapabilities"] as? Object)
        XCTAssertNotNil((capabilities["extensions"] as? Object)?[MCPProtocol.tasksExtension])
        XCTAssertEqual((try request(server, "tasks/get", ["taskId": "unknown"], tasks: true)["error"] as? Object)?["code"] as? Int, -32602)
        let fast = try request(server, "tools/call", ["name": "list_notes"], tasks: true)
        XCTAssertEqual((fast["result"] as? Object)?["resultType"] as? String, "complete")
    }

    func testBackgroundCancellationPreservesRunningWritesAndTheirResults() throws {
        let jobs = MCPTasks(delay: 0.01)
        for writing in [false, true] {
            let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let token = MCPRequestCancellation()
            let first = try jobs.perform(name: "test", token: token) {
                if writing { XCTAssertTrue(token.startWrite()) }
                started.signal()
                _ = release.wait(timeout: .now() + 5)
                if token.isCancelled { throw MCPRequestCancelled() }
                return ["outcome": "verified"]
            }
            XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(first["resultType"] as? String, "task")
            XCTAssertTrue(first["ttlMs"] is NSNull)
            let id = try XCTUnwrap(first["taskId"] as? String)
            XCTAssertThrowsError(try jobs.handle("tasks/update", id: id))
            XCTAssertTrue(try jobs.handle("tasks/update", id: id, inputResponses: ["obsolete": [:]]).isEmpty)
            XCTAssertTrue(try jobs.handle("tasks/cancel", id: id).isEmpty)
            XCTAssertEqual(token.isCancelled, !writing)
            release.signal()
            let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (try? jobs.handle("tasks/get", id: id)["status"] as? String) != "working"
            }, object: nil)
            wait(for: [done], timeout: 3)
            let last = try jobs.handle("tasks/get", id: id)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(last["ttlMs"] as? Int), 3_600_000)
            XCTAssertTrue(try jobs.handle("tasks/cancel", id: id).isEmpty)
            XCTAssertTrue(try jobs.handle("tasks/update", id: id, inputResponses: [:]).isEmpty)
            XCTAssertEqual(last["status"] as? String, writing ? "completed" : "cancelled")
            if writing { XCTAssertEqual((last["result"] as? Object)?["outcome"] as? String, "verified") }
            else { XCTAssertNil(last["result"]) }
        }
    }

    func testQueuedWriteCannotRunAfterCancellationAndTaskExpires() throws {
        let jobs = MCPTasks(delay: 0.01, retention: 0.2)
        let gate = MCPExecutionGate()
        XCTAssertTrue(gate.acquire(.read, cancellation: MCPRequestCancellation()))
        let token = MCPRequestCancellation()
        let stop = expectation(description: "Queued write stopped")
        let initial = try jobs.perform(name: "update_note", token: token) {
            defer { stop.fulfill() }
            guard gate.acquire(.write, cancellation: token) else { throw MCPRequestCancelled() }
            defer { gate.release(.write) }
            XCTFail("A cancelled edit reached the writer.")
            return [:]
        }
        let id = try XCTUnwrap(initial["taskId"] as? String)
        _ = try jobs.handle("tasks/cancel", id: id)
        gate.release(.read)
        wait(for: [stop], timeout: 2)
        jobs.drain()
        XCTAssertEqual(try jobs.handle("tasks/get", id: id)["status"] as? String, "cancelled")
        let expired = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? jobs.handle("tasks/get", id: id)) == nil
        }, object: nil)
        wait(for: [expired], timeout: 3)
    }

    func testTaskBelongsToTheAuthenticatedConnection() throws {
        let jobs = MCPTasks(delay: 0.01)
        let release = DispatchSemaphore(value: 0)
        let initial = try MCPUploads.authenticated(token: "first") {
            try jobs.perform(name: "test", token: MCPRequestCancellation()) {
                XCTAssertNotNil(MCPUploads.principal)
                _ = release.wait(timeout: .now() + 3)
                return ["content": "private"]
            }
        }
        let id = try XCTUnwrap(initial["taskId"] as? String)
        defer { release.signal(); jobs.drain() }
        XCTAssertThrowsError(try MCPUploads.authenticated(token: "second") { try jobs.handle("tasks/get", id: id) })
        XCTAssertThrowsError(try jobs.handle("tasks/cancel", id: id))
        let status = try MCPUploads.authenticated(token: "first") { try jobs.handle("tasks/get", id: id) }
        XCTAssertEqual(status["status"] as? String, "working")
    }

    private let bytes = Data("fictional-file-content".utf8)
    private func uploadArguments(inline: Bool = true) -> Object {
        var file: Object = ["id": "file-1", "name": "Readme.txt", "mimeType": "text/plain", "size": bytes.count]
        if inline { file["data"] = bytes.base64EncodedString() }
        return ["ref": "welcome", "file": file, "idempotency_key": "once"]
    }

    func testInlineUploadVerifiesPermissionsAndDoesNotPersistFileBytes() throws {
        let sample = InMemoryNotes.sample()
        var paths: [URL] = []
        let server = MCPServer(reader: sample, allowNative: true, nativeHandler: { name, input in
            XCTAssertEqual(name, "attach_upload")
            XCTAssertEqual(input["ref"] as? String, "id:welcome")
            XCTAssertNil(input["file"])
            XCTAssertTrue(input["_reviewedNote"] is NativeWriteExpectation)
            let frozen = try XCTUnwrap(input["_frozen"] as? FrozenAttachmentInput)
            XCTAssertEqual(try Data(contentsOf: frozen.url), self.bytes)
            paths.append(frozen.url)
            return try MCPNativeResult(result: WriteResult(outcome: .verified, noteID: NoteID(uuid: "welcome")),
                                       value: ["private": frozen.url.path])
        }, writeFolders: "Notes", stateRoot: directory, exposureProfile: .remote, toolMode: .essential)
        let listed = try request(server, "tools/list", files: true)
        let visible = try XCTUnwrap((listed["result"] as? Object)?["tools"] as? [Object]).compactMap { $0["name"] as? String }
        XCTAssertTrue(visible.contains("attach_upload")); XCTAssertFalse(visible.contains("attach_file"))
        XCTAssertFalse(try names(server).contains("attach_upload"))
        let readOnly = MCPServer(reader: sample, readOnly: true, allowNative: true, nativeHandler: { _, _ in XCTFail(); throw MCPRequestCancelled() })
        let params: Object = ["name": "attach_upload", "arguments": uploadArguments()]
        XCTAssertNotNil(try request(readOnly, "tools/call", params, files: true)["error"])
        XCTAssertNotNil(try request(readOnly, "tools/call", params)["error"])
        let inlinePreview = uploadArguments().merging(["dry_run": true]) { _, value in value }
        let response = try request(server, "tools/call", ["name": "attach_upload", "arguments": inlinePreview])
        XCTAssertEqual((response["result"] as? Object)?["isError"] as? Bool, false)
        XCTAssertNotNil(try request(server, "tools/call", ["name": "attach_upload", "arguments": uploadArguments(inline: false)])["error"])
        func send(_ extra: Object = [:]) throws -> Object {
            let args = uploadArguments().merging(extra) { _, value in value }
            let response = try request(server, "tools/call", ["name": "attach_upload", "arguments": args], files: true)
            let result = try XCTUnwrap(response["result"] as? Object, "\(response)")
            let json = String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
            XCTAssertFalse(json.contains(bytes.base64EncodedString()))
            XCTAssertFalse(json.contains("notescli-attachment-"))
            return try XCTUnwrap(result["structuredContent"] as? Object)
        }
        XCTAssertEqual((try send(["expect_revision": "old"])["error"] as? Object)?["code"] as? String, "stale_note")
        XCTAssertEqual((try send(["write_folders": "Other"])["error"] as? Object)?["code"] as? String, "write_not_allowed")
        let preview = try send(["dry_run": true])
        XCTAssertEqual((preview["arguments"] as? Object)?["filename"] as? String, "Readme.txt")
        XCTAssertTrue(paths.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertEqual((try send()["result"] as? Object)?["outcome"] as? String, "verified")
        XCTAssertEqual(try send()["replayed"] as? Bool, true)
        XCTAssertEqual(paths.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(paths.first).path))
        let entries = try WriteJournal(url: directory.appendingPathComponent("journal.sqlite")).list()
        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertNotNil(entry.postRevision); XCTAssertNotNil(entry.snapshotID)
        let args = try XCTUnwrap(try JSONSerialization.jsonObject(with: entry.arguments) as? Object)
        XCTAssertEqual(args["source_sha256"] as? String, FrozenAttachmentInput.hash(bytes))
        XCTAssertNil(args["file"]); XCTAssertNil(args["_frozen"])
        XCTAssertFalse(String(decoding: entry.arguments, as: UTF8.self).contains(bytes.base64EncodedString()))
    }

    func testUploadWithTasksRequiresTheSamePrincipalAndCanOnlyWriteOnce() throws {
        let uploads = MCPUploads(endpoint: "https://example.test/notescli")
        let sample = InMemoryNotes.sample()
        var calls = 0
        let server = MCPServer(reader: sample, allowNative: true, nativeHandler: { _, _ in
            calls += 1
            return try MCPNativeResult(result: WriteResult(outcome: .verified, noteID: NoteID(uuid: "welcome")), value: ["ok": true])
        }, stateRoot: directory, exposureProfile: .remote, uploads: uploads)
        let discovery = try XCTUnwrap(try request(server, "server/discover")["result"] as? Object)
        let extensions = try XCTUnwrap((discovery["capabilities"] as? Object)?["extensions"] as? Object)
        XCTAssertNotNil((extensions[MCPProtocol.filesExtension] as? Object)?["upload"])
        var params: Object = ["name": "attach_upload", "arguments": uploadArguments(inline: false)]
        func send(_ token: String) throws -> Object {
            try MCPUploads.authenticated(token: token) { try request(server, "tools/call", params, tasks: true, files: true) }
        }
        let result = try XCTUnwrap(send("client")["result"] as? Object)
        XCTAssertEqual(result["resultType"] as? String, "input_required")
        let files = try XCTUnwrap((result["_meta"] as? Object)?[MCPProtocol.filesExtension] as? Object)
        let path = try XCTUnwrap((files["uploads"] as? [Object])?.first?["path"] as? String)
        let id = try XCTUnwrap(uploads.uploadID(for: path))
        XCTAssertEqual(try MCPUploads.authenticated(token: "client") { try uploads.receive(id: id, length: bytes.count) { bytes } }, 201)
        params["requestState"] = try XCTUnwrap(result["requestState"] as? String)
        XCTAssertNotNil(try send("someone else")["error"])
        XCTAssertEqual(calls, 0)
        XCTAssertEqual((try send("client")["result"] as? Object)?["isError"] as? Bool, false)
        XCTAssertNotNil(try send("client")["error"])
        XCTAssertEqual(calls, 1)
    }

    func testPendingUploadRejectsNewNoteWithSameTitleAndChangedContent() throws {
        for changeOwner in [true, false] {
            let sample = InMemoryNotes.sample()
            let uploads = MCPUploads(endpoint: "https://example.test/notescli")
            let server = MCPServer(reader: sample, allowNative: true, nativeHandler: { _, _ in
                XCTFail("A stale upload reached the writer."); throw MCPRequestCancelled()
            }, stateRoot: directory, exposureProfile: .remote, uploads: uploads)
            var args = uploadArguments(inline: false)
            args["ref"] = "title:Welcome"
            var params: Object = ["name": "attach_upload", "arguments": args]
            try MCPUploads.authenticated(token: "client") {
                let pending = try XCTUnwrap(request(server, "tools/call", params, files: true)["result"] as? Object)
                let files = try XCTUnwrap((pending["_meta"] as? Object)?[MCPProtocol.filesExtension] as? Object)
                let path = try XCTUnwrap((files["uploads"] as? [Object])?.first?["path"] as? String)
                let id = try XCTUnwrap(uploads.uploadID(for: path))
                XCTAssertEqual(try uploads.receive(id: id, length: bytes.count) { bytes }, 201)
                if changeOwner {
                    _ = try sample.renameNote("welcome", title: "Original")
                    _ = try sample.renameNote("shopping", title: "Welcome")
                } else { _ = try sample.appendToNote("welcome", markdown: "Edited elsewhere") }
                params["requestState"] = pending["requestState"]
                let result = try XCTUnwrap(request(server, "tools/call", params, files: true)["result"] as? Object)
                let error = try XCTUnwrap((result["structuredContent"] as? Object)?["error"] as? Object)
                XCTAssertEqual(error["code"] as? String, "stale_note")
                XCTAssertNotNil(try request(server, "tools/call", params, files: true)["error"])
                XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
            }
        }
    }
}
