import Foundation
import NotesCore
import XCTest
@testable import notescli

final class EditorLaunchSafetyTests: XCTestCase {
    private let store = EditorSettingsStore(url: FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString).appendingPathComponent("editor-settings.json"))

    // Replace both app forwarding and login management, even if a guard regresses.
    private func dispatch(_ arguments: [String], environment: [String: String] = [:], expectSession: Bool = false) throws {
        let command = try XCTUnwrap(NotesCLI.parseAsRoot(arguments) as? EditorCommand)
        var called = false
        defer { XCTAssertEqual(called, expectSession, arguments.joined(separator: " ")) }
        try command.run(settingsStore: store, environment: environment, runSession: { _, _ in called = true })
    }

    func testLaunchAndLoginEnableRejectRestrictedModes() {
        for args in [["editor"], ["editor", "--login", "enable"],
                     ["editor", "--no-toolbar", "--no-typing-shortcuts", "--no-note-actions-bar", "--note-actions-hotkey", "none"]] {
            for flags in [["--backend", "fake"], ["--backend=unknown"], ["--read-only"]] {
                for invocation in [flags + args, args + flags] {
                    XCTAssertThrowsError(try dispatch(invocation), invocation.joined(separator: " ")) {
                        XCTAssertEqual(($0 as? NotesError)?.code, flags == ["--read-only"] ? "read_only" : "invalid_backend")
                    }
                }
            }
            for backend in ["fake", "unknown", ""] {
                XCTAssertThrowsError(try dispatch(args, environment: ["NOTESCLI_BACKEND": backend])) {
                    XCTAssertEqual(($0 as? NotesError)?.code, "invalid_backend")
                }
            }
        }
    }

    func testWritableDefaultBackendCanStartEditor() throws {
        try dispatch(["editor"], expectSession: true)
        try dispatch(["editor", "--login", "enable"], environment: ["NOTESCLI_BACKEND": "default"], expectSession: true)
        try dispatch(["--backend", "default", "editor"], environment: ["NOTESCLI_BACKEND": "fake"], expectSession: true)
    }

    func testSampleSettingsAreOfflineAndLoginManagementRequiresTheDefaultBackend() throws {
        defer { try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent()) }
        let args = ["--backend", "fake", "--read-only", "editor"]
        try dispatch(args + ["--save-settings", "--no-typing-shortcuts"])
        XCTAssertFalse(try store.load().typing.isEnabled)
        for action in ["status", "disable"] {
            XCTAssertThrowsError(try dispatch(args + ["--login", action]))
            try dispatch(["--read-only", "editor", "--login", action], expectSession: true)
        }
    }
}
