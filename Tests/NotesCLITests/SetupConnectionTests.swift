import Foundation
import NotesCore
import XCTest
@testable import notescli

final class SetupConnectionTests: XCTestCase {
    private let codex = SetupApp(client: .codex, connection: .connected(readOnly: true, mode: .essential))
    private let cursor = SetupApp(client: .cursor, connection: .connected(readOnly: true, mode: .essential))

    func testPreviewKeepsModeChangesAndDisconnectsInOneWindow() throws {
        let preview = SetupOperations(preview: true)
        let worker = preview
        let initial = preview.apps()
        try worker.connect(initial.filter { [.codex, .cursor].contains($0.client) }, choices: SetupChoices())
        XCTAssertTrue(preview.apps().contains(codex))
        XCTAssertTrue(preview.apps().contains(cursor))

        try worker.connect([codex], choices: SetupChoices(mode: .standard, readOnly: false))
        let changed = SetupApp(client: .codex, connection: .connected(readOnly: false, mode: .standard))
        XCTAssertTrue(preview.apps().contains(changed))
        XCTAssertThrowsError(try preview.disconnect(codex)) {
            XCTAssertEqual(($0 as? NotesError)?.code, "client_changed")
        }
        let updated = try worker.disconnect(changed, verify: { XCTFail() }, inspect: { _ in
            XCTFail(); return changed
        }, remove: { _ in XCTFail() })
        XCTAssertEqual(updated, initial.map { $0.client == .cursor ? cursor : $0 })
        XCTAssertEqual(preview.apps(), updated)
        XCTAssertEqual(SetupOperations(preview: true).apps(), initial)
        XCTAssertEqual(try preview.disconnect(cursor), initial)
    }

    func testOnlyConnectedLocalAppsCanBeDisconnected() {
        let invalid = [SetupApp.Connection.available, .missing, .managedElsewhere, .unreadable].map {
            SetupApp(client: .codex, connection: $0)
        } + [MCPClient.all, .tailscale].map { SetupApp(client: $0, connection: codex.connection) }
        for preview in [false, true] {
            let operations = SetupOperations(preview: preview)
            for app in invalid {
                XCTAssertFalse(app.canDisconnect)
                XCTAssertThrowsError(try operations.disconnect(app, verify: { XCTFail() }, inspect: { _ in
                    XCTFail(); return app
                }, remove: { _ in XCTFail() })) {
                    XCTAssertEqual(($0 as? NotesError)?.code, "invalid_selection")
                }
            }
        }
    }

    func testCustomClaudeCodeFolderCannotBeVerifiedUsingTheDefaultFile() {
        let custom = ["CLAUDE_CONFIG_DIR": "/example/custom-settings"]
        XCTAssertEqual(SetupApp.inspectSettings(.claudeCode, environment: custom) {
            XCTFail("The default file cannot establish ownership in a custom folder.")
            return .available
        }, .managedElsewhere)
        XCTAssertEqual(SetupApp.inspectSettings(.claudeCode, environment: [:]) { .available }, .available)
        XCTAssertEqual(SetupApp.inspectSettings(.claudeDesktop, environment: custom) { .available }, .available)
    }

    func testLauncherAndCurrentSettingsAreCheckedBeforeRemoval() {
        let operations = SetupOperations(preview: false)
        XCTAssertThrowsError(try operations.disconnect(codex, verify: {
            throw NotesError("invalid_host_release", "Changed app")
        }, inspect: { _ in XCTFail(); return self.codex }, remove: { _ in XCTFail() })) {
            XCTAssertEqual(($0 as? NotesError)?.code, "invalid_host_release")
        }
        for state in [SetupApp.Connection.managedElsewhere, .unreadable, .missing, .available,
                      .connected(readOnly: false, mode: .essential), .connected(readOnly: true, mode: .advanced)] {
            XCTAssertThrowsError(try operations.disconnect(codex, verify: {}, inspect: {
                SetupApp(client: $0, connection: state)
            }, remove: { _ in XCTFail() })) {
                XCTAssertEqual(($0 as? NotesError)?.code, "client_changed")
            }
        }
    }

    func testUnconfirmedRemovalIsNotReportedAsSuccess() {
        let operations = SetupOperations(preview: false)
        XCTAssertThrowsError(try operations.disconnect(codex, verify: {}, inspect: {
            SetupApp(client: $0, connection: self.codex.connection)
        }, remove: { XCTAssertEqual($0, .codex) })) {
            XCTAssertEqual(($0 as? NotesError)?.code, "client_disconnect_failed")
        }
    }

    func testDisconnectPreservesOtherAppsAndCustomCodexSettings() throws {
        typealias Config = MCPConfiguration.CodexConfig
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("config.toml")
        let other = "# My settings\n[mcp_servers.other]\ncommand = 'keep'\n"
        let entry = "[mcp_servers.notescli]\ncommand = '/example/notescli'\nargs = ['mcp', '--read-only', '--mode', 'essential']\n"
        let installed = Data((other + entry).utf8)
        try installed.write(to: path)
        let expected = try XCTUnwrap(Config(at: path).ownership)
        let record = MCPInstallRecord(client: "codex", readOnly: true, allowNative: false, entry: expected, mode: "essential")
        func inspect(_ client: MCPClient) -> SetupApp {
            if client == .cursor { return cursor }
            guard client == .codex else { return SetupApp(client: client, connection: .missing) }
            do {
                let state = try SetupApp.connection(entry: Config(at: path).ownership, record: record)
                return SetupApp(client: client, connection: state)
            } catch { return SetupApp(client: client, connection: .unreadable) }
        }
        let operations = SetupOperations(preview: false)
        let edited = installed + Data("timeout = 30\n".utf8)
        // The user edits the entry between the window’s check and the command’s check.
        XCTAssertThrowsError(try operations.disconnect(codex, verify: {}, inspect: inspect) { client in
            XCTAssertEqual(client, .codex)
            try edited.write(to: path)
            _ = try Config(at: path).uninstall(expected: expected)
        }) { XCTAssertEqual(($0 as? NotesError)?.code, "uninstall_entry_modified") }
        XCTAssertEqual(try Data(contentsOf: path), edited)
        XCTAssertEqual(inspect(.codex).connection, .managedElsewhere)

        try installed.write(to: path)
        let updated = try operations.disconnect(codex, verify: {}, inspect: inspect) { client in
            XCTAssertEqual(client, .codex)
            _ = try Config(at: path).uninstall(expected: expected)
        }
        XCTAssertEqual(updated.map(\.client), MCPClient.concrete)
        XCTAssertTrue(updated.contains(SetupApp(client: .codex, connection: .available)))
        XCTAssertTrue(updated.contains(cursor))
        XCTAssertEqual(try Data(contentsOf: path), Data(other.utf8))
    }
}
