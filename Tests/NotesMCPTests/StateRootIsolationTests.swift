import Foundation
import NotesCore
import NotesMCP
import NotesSafety
import XCTest

final class StateRootIsolationTests: XCTestCase {
    private typealias Object = [String: Any]
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { directory.appendingPathComponent(".notescli-fake") }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func call(_ server: MCPServer, _ name: String, _ arguments: Object = [:], background: Bool = false) throws -> Object {
        var extensions: Object = [MCPProtocol.appsExtension: ["mimeTypes": [MCPProtocol.appsMIMEType]]]
        if background { extensions[MCPProtocol.tasksExtension] = Object() }
        let meta: Object = [MCPProtocol.protocolVersionKey: MCPProtocol.modernVersion,
                            MCPProtocol.clientCapabilitiesKey: ["extensions": extensions]]
        let params: Object = ["name": name, "arguments": arguments, "_meta": meta]
        let response = try XCTUnwrap(server.handle(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params]))
        let result = try XCTUnwrap(response["result"] as? Object, "\(response)")
        return try XCTUnwrap(result["structuredContent"] as? Object, "\(result)")
    }

    func testBackgroundWriteAndWorkspaceStateStayInTheSampleRoot() throws {
        let sample = InMemoryNotes.sample()
        let server = MCPServer(reader: sample, writer: sample, writeFolders: "Notes", stateRoot: root)
        let change = try call(server, "update_note", ["ref": "welcome", "body": "Sample edit"], background: true)
        let id = try XCTUnwrap(change["journalID"] as? String)
        let journal = try XCTUnwrap(WriteJournal.openReadOnlyIfExists(url: root.appendingPathComponent("journal.sqlite")))
        let snapshot = try XCTUnwrap(journal.entry(id: id)?.snapshotID)
        let store = SnapshotStore(rootURL: root.appendingPathComponent("snapshots"), attachmentRoots: [])
        XCTAssertEqual(try store.history("welcome").map(\.id), [snapshot])
        let diff = try call(server, "diff", ["ref": "welcome", "snapshot": snapshot])
        XCTAssertTrue((diff["diff"] as? String)?.contains("Sample edit") == true)

        let added = try call(server, "anchor_add", ["ref": "welcome", "offset": 0])
        let anchor = try XCTUnwrap((added["anchor"] as? Object)?["id"] as? String)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("anchors.sqlite").path))
        XCTAssertNotNil(try call(server, "anchor_resolve", ["id": anchor])["resolution"])
        XCTAssertEqual(try call(server, "anchor_prune")["pruned"] as? Int, 0)
        _ = try call(server, "save_search", ["name": "Sample", "query": "pinned"])
        let saved = try Data(contentsOf: root.appendingPathComponent("searches.json"))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: saved), ["Sample": "pinned"])

        let reopened = MCPServer(reader: sample, readOnly: true, stateRoot: root)
        XCTAssertEqual((try call(reopened, "anchor_list")["anchors"] as? [Object])?.first?["id"] as? String, anchor)
        XCTAssertEqual(try call(reopened, "workspace_overview")["saved"] as? [String: String], ["Sample": "pinned"])
        let other = MCPServer(reader: sample, readOnly: true, stateRoot: directory.appendingPathComponent("other"))
        XCTAssertEqual((try call(other, "history", ["ref": "welcome"])["snapshots"] as? [Object])?.count, 0)
        XCTAssertEqual((try call(other, "anchor_list")["anchors"] as? [Object])?.count, 0)
        XCTAssertEqual(try call(other, "workspace_overview")["saved"] as? [String: String], [:])
    }

    func testBackgroundQueriesAndJobStatusUseRootOrExplicitOverrides() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sample = InMemoryNotes.sample()
        for custom in [false, true] {
            let index = custom ? directory.appendingPathComponent("custom.sqlite") : root.appendingPathComponent("index.sqlite")
            let progress = custom ? directory.appendingPathComponent("custom.json") : root.appendingPathComponent("index-progress.json")
            let total = custom ? 9 : 3
            try JSONSerialization.data(withJSONObject: ["state": "completed", "total": total, "current": total])
                .write(to: progress)
            let server = MCPServer(reader: sample, writer: sample, stateRoot: root,
                                   searchIndexURL: custom ? index : nil, indexProgressURL: custom ? progress : nil)
            let result = try call(server, "query_notes", ["query": "coffee", "rebuild": true], background: true)
            XCTAssertEqual((result["hits"] as? [Object])?.first?["noteID"] as? String, "shopping")
            let status = try call(server, "index_status")
            XCTAssertEqual((status["index"] as? Object)?["path"] as? String, index.path)
            XCTAssertEqual((status["index"] as? Object)?["noteCount"] as? Int, 2)
            XCTAssertEqual((status["job"] as? Object)?["total"] as? Int, total)
        }
    }

    func testDiagnosticsAndNativeRestoresFailWithoutTouchingNotes() throws {
        let sample = InMemoryNotes.sample()
        let server = MCPServer(reader: sample, writer: sample, allowNative: true, nativeHandler: nil, stateRoot: root)
        let calls: [(String, Object)] = [("doctor", [:]), ("get_capabilities", [:]), ("undo", ["operation_id": "missing"]),
                                         ("revert", ["ref": "welcome"]), ("restore_note", ["ref": "welcome"])]
        for (name, arguments) in calls {
            let result = try call(server, name, arguments, background: true)
            XCTAssertEqual((result["error"] as? Object)?["code"] as? String, "native_unavailable", name)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testUndoAndRevertSnapshotAttachmentsWithoutLivePayloads() throws {
        let sample = InMemoryNotes.sample()
        var note = try sample.note("welcome")
        note.attachments = [Attachment(id: "drawing", typeUTI: "com.apple.paper"),
                            Attachment(id: "scan", typeUTI: "com.apple.notes.gallery"),
                            Attachment(id: "link", typeUTI: "public.url", url: "https://example.invalid")]
        note.summary.attachmentCount = note.attachments.count
        let fake = try InMemoryNotes(accounts: sample.accounts(), folders: sample.folders(account: nil), notes: [note])
        let server = MCPServer(reader: fake, writer: fake, writeFolders: "Notes", stateRoot: root)
        let removed = try call(server, "delete_note", ["ref": "welcome"])
        let id = try XCTUnwrap(removed["journalID"] as? String)
        let journal = try XCTUnwrap(WriteJournal.openReadOnlyIfExists(url: root.appendingPathComponent("journal.sqlite")))
        let snapshot = try XCTUnwrap(journal.entry(id: id)?.snapshotID)
        let restore: MCPNativeHandler = { name, arguments in
            XCTAssertEqual(name, "_journal_restore_snapshot")
            let before = try XCTUnwrap(arguments["_snapshot_note"] as? Note)
            let material = try XCTUnwrap(arguments["_restore_material"] as? SnapshotRestoreMaterial)
            XCTAssertEqual(material.archive.attachments.map(\.id), note.attachments.map(\.id))
            XCTAssertTrue(material.archive.attachments.allSatisfy { $0.unavailableReason == "not_downloaded" })
            let result = try fake.moveNote(before.summary.id.reference, toFolder: XCTUnwrap(before.summary.folderID))
            return try MCPNativeResult(result: result, value: ["restored": true])
        }
        let other = MCPServer(reader: fake, allowNative: true, nativeHandler: restore, stateRoot: directory.appendingPathComponent("other"))
        let missing = try call(other, "undo", ["operation_id": id])
        XCTAssertEqual((missing["error"] as? Object)?["code"] as? String, "journal_not_found")
        let restoring = MCPServer(reader: fake, writer: fake, allowNative: true, nativeHandler: restore,
                                  writeFolders: "Notes,Recently Deleted", stateRoot: root)
        XCTAssertNotNil(try call(restoring, "undo", ["operation_id": id])["journalID"])
        XCTAssertFalse(try fake.note("welcome").summary.isDeleted)
        XCTAssertNotNil(try call(restoring, "revert", ["ref": "welcome", "snapshot": snapshot])["journalID"])
        let history = try call(restoring, "history", ["ref": "welcome"])
        XCTAssertEqual((history["snapshots"] as? [Object])?.count, 3)
        XCTAssertEqual(Set(try journal.list().map(\.operation)), ["delete_note", "undo", "revert"])
    }
}
