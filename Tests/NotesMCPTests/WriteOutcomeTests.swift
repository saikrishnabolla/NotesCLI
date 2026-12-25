import XCTest
import NotesCore
import NotesMCP

private struct UnknownWriter: NotesWriting {
    private var result: WriteResult { WriteResult(outcome: .unknown, message: "Synthetic timeout; do not retry.") }
    func createNote(title: String, markdown: String, folder: String?) throws -> WriteResult { result }
    func appendToNote(_ ref: String, markdown: String) throws -> WriteResult { result }
    func replaceBody(_ ref: String, markdown: String) throws -> WriteResult { result }
    func renameNote(_ ref: String, title: String) throws -> WriteResult { result }
    func moveNote(_ ref: String, toFolder: String) throws -> WriteResult { result }
    func deleteNote(_ ref: String) throws -> WriteResult { result }
    func createFolder(name: String, parent: String?, account: String?) throws -> WriteResult { result }
    func renameFolder(_ ref: String, name: String) throws -> WriteResult { result }
    func deleteFolder(_ ref: String) throws -> WriteResult { result }
}
final class WriteOutcomeTests: XCTestCase {
    func testUnknownOutcomeIsAnExplicitToolFailure() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = MCPServer(reader: InMemoryNotes.sample(), writer: UnknownWriter(), stateRoot: directory)
        let args = ["title": "Synthetic", "body": "Body", "idempotency_key": "timeout"]
        for attempt in 1...2 {
            let response = server.handle(["jsonrpc": "2.0", "id": attempt, "method": "tools/call", "params": ["name": "create_note", "arguments": args]])!
            let result = response["result"] as! [String: Any]
            XCTAssertEqual(result["isError"] as? Bool, true)
            let structured = result["structuredContent"] as! [String: Any]
            XCTAssertEqual((structured["result"] as? [String: Any])?["outcome"] as? String, "unknown")
            XCTAssertEqual(structured["replayed"] as? Bool ?? false, attempt == 2)
        }
    }
}
