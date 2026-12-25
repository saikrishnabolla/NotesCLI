import Foundation
import NotesCore
import XCTest
@testable import notescli

final class SetupRemovalTests: XCTestCase {
    private let owned = Data(#"{"mcpServers":{"notescli":{"command":"fictional-notes"},"other":{"command":"keep"}}}"#.utf8)
    private let changed = Data(#"{"mcpServers":{"notescli":{"command":"custom-notes"}}}"#.utf8)
    private let absent = Data(#"{"mcpServers":{"other":{"command":"keep"}}}"#.utf8)
    private let desktop = "Library/Application Support/Claude/claude_desktop_config.json"

    private func record(_ client: MCPClient) -> MCPInstallRecord {
        let entry = MCPEntryOwnership(format: "json", canonicalValue: #"{"command":"fictional-notes"}"#)
        return MCPInstallRecord(client: client.rawValue, readOnly: true, allowNative: false, entry: entry, mode: "essential")
    }

    private func fixture(_ records: [MCPInstallRecord], files: [String: Data]) throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let manifest = InstallManifest.url(in: home)
        let settings = manifest.deletingLastPathComponent().appendingPathComponent("fictional.json")
        let document = InstallManifestDocument(mcpClients: records, files: [.init(path: settings.path, category: .config)])
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: settings)
        try JSONEncoder().encode(document).write(to: manifest)
        for (name, data) in files {
            let path = home.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: path)
        }
        return home
    }

    private func remove(_ home: URL, client: MCPClient = .all, dryRun: Bool = false, profile: String? = nil,
                        command: @escaping ([String]) throws -> Int32 = { _ in XCTFail("Unexpected Claude command"); return 1 }) throws -> [SetupRemoval] {
        var environment = ["HOME": home.path, "PATH": ""]
        environment["CLAUDE_CONFIG_DIR"] = profile
        return try MCPUninstall.clientRemovals(client: client, dryRun: dryRun, environment: environment, runClaude: command) {
            XCTFail("Unexpected Tailscale removal")
            return []
        }
    }

    func testAccountHomeRejectsEachOverrideAndMismatchedFoundationHome() throws {
        let home = try fixture([], files: [:])
        for key in ["HOME", "CFFIXED_USER_HOME"] {
            for value in [home.path, "", "."] {
                XCTAssertThrowsError(try HostInstallation.requireAccountHome(environment: [key: value])) {
                    XCTAssertEqual(($0 as? NotesError)?.code, "host_home_mismatch")
                }
            }
        }
        XCTAssertThrowsError(try HostInstallation.requireAccountHome(environment: [:], home: home))
        if let account = FileManager.default.homeDirectory(forUser: NSUserName()) {
            XCTAssertNoThrow(try HostInstallation.requireAccountHome(environment: ["HOME": account.path], home: account))
        }
    }

    func testManifestUninstallKeepsConfigAndRefusesTamperedPaths() throws {
        let home = try fixture([], files: [:])
        let manifest = InstallManifest.url(in: home)
        func recordFile(_ path: URL) throws -> InstalledFileRecord {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: path)
            let record = InstalledFileRecord(path: path.standardizedFileURL.path, category: .config)
            try JSONEncoder().encode(InstallManifestDocument(files: [record])).write(to: manifest)
            return record
        }
        let outside = home.appendingPathComponent("outside.txt")
        let tampered = try recordFile(outside)
        XCTAssertThrowsError(try InstallManifest.filesToRemove(keepConfig: false, home: home)) {
            XCTAssertEqual(($0 as? NotesError)?.code, "uninstall_path_refused")
        }
        XCTAssertThrowsError(try InstallManifest.removeRecordedFile(tampered, home: home))
        XCTAssertEqual(try Data(contentsOf: outside), Data("keep".utf8))
        for path in [manifest.deletingLastPathComponent().appendingPathComponent("onboarding.json"),
                     home.appendingPathComponent("Library/Logs/notescli-mcp-http.log")] {
            let owned = try recordFile(path)
            XCTAssertEqual(try InstallManifest.filesToRemove(keepConfig: true, home: home), [])
            try InstallManifest.removeManifestIfEmpty(keepConfig: false, home: home)
            XCTAssertEqual(try InstallManifest.filesToRemove(keepConfig: false, home: home), [owned])
            XCTAssertEqual(try Data(contentsOf: path), Data("keep".utf8))
            try InstallManifest.removeRecordedFile(owned, home: home)
            XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
            try InstallManifest.removeManifestIfEmpty(keepConfig: false, home: home)
            XCTAssertFalse(FileManager.default.fileExists(atPath: manifest.path))
        }
    }

    func testCustomProfileRefusesSingleRemovalAndSkipsOnlyClaudeCodeInFullRemoval() throws {
        let claude = record(.claudeCode)
        let home = try fixture([claude, record(.claudeDesktop)], files: [
            ".claude.json": owned, "custom/.claude.json": changed, desktop: owned,
        ])
        let profile = home.appendingPathComponent("custom").path
        let manifest = InstallManifest.url(in: home)
        let before = try Data(contentsOf: manifest)
        for dryRun in [true, false] {
            XCTAssertThrowsError(try remove(home, client: .claudeCode, dryRun: dryRun, profile: profile)) {
                XCTAssertEqual(($0 as? NotesError)?.code, "uninstall_custom_profile")
            }
            XCTAssertEqual(try Data(contentsOf: manifest), before)
            let items = try remove(home, dryRun: dryRun, profile: profile)
            XCTAssertEqual(items.first { $0.target == "claude-code" }?.status, dryRun ? "would_keep_custom_profile" : "kept_custom_profile")
            XCTAssertEqual(items.first { $0.target == "claude-desktop" }?.status, dryRun ? "would_remove" : "removed")
            XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent(".claude.json")), owned)
            XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("custom/.claude.json")), changed)
            if dryRun {
                XCTAssertEqual(try Data(contentsOf: manifest), before)
                XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent(desktop)), owned)
            }
        }
        XCTAssertEqual(try InstallManifest.load(from: manifest).mcpClients, [claude])
        XCTAssertNil(try MCPConfiguration.currentOwnership(.claudeDesktop, home: home))
    }

    func testCustomProfileIsCheckedBeforeReadingTheDefaultFile() throws {
        let home = try fixture([record(.claudeCode)], files: [".claude.json": Data("invalid".utf8)])
        let items = try remove(home, profile: home.appendingPathComponent("elsewhere").path)
        XCTAssertEqual(items.first { $0.target == "claude-code" }?.status, "kept_custom_profile")
        XCTAssertEqual(try InstallManifest.load(from: InstallManifest.url(in: home)).mcpClients, [record(.claudeCode)])
    }

    func testChangedLegacyAndAbsentEntriesHaveDistinctResults() throws {
        var legacy = record(.codex)
        legacy.entry = nil
        let home = try fixture([record(.claudeDesktop), legacy, record(.cursor)], files: [desktop: changed, ".cursor/mcp.json": absent])
        let manifest = InstallManifest.url(in: home)
        let before = try Data(contentsOf: manifest)
        for dryRun in [true, false] {
            XCTAssertThrowsError(try remove(home, client: .claudeDesktop, dryRun: dryRun)) {
                XCTAssertEqual(($0 as? NotesError)?.code, "uninstall_entry_modified")
            }
            XCTAssertThrowsError(try remove(home, client: .codex, dryRun: dryRun)) {
                XCTAssertEqual(($0 as? NotesError)?.code, "uninstall_ownership_unknown")
            }
            let items = try remove(home, dryRun: dryRun)
            XCTAssertEqual(items.first { $0.target == "claude-desktop" }?.status, dryRun ? "would_keep_modified" : "kept_modified")
            XCTAssertEqual(items.first { $0.target == "codex" }?.status, dryRun ? "would_keep_unverified" : "kept_unverified")
            XCTAssertEqual(items.first { $0.target == "cursor" }?.status, "already_absent")
            XCTAssertEqual(items.first { $0.target == "vscode" }?.status, "not_recorded")
            if dryRun { XCTAssertEqual(try Data(contentsOf: manifest), before) }
        }
        XCTAssertEqual(try InstallManifest.load(from: manifest).mcpClients, [record(.claudeDesktop), legacy])
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent(desktop)), changed)
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent(".cursor/mcp.json")), absent)
    }

    func testInvalidSettingsStopReviewAndLeaveFailedAndRemainingRecordsForRetry() throws {
        let invalid = Data(#"{"mcpServers":[]}"#.utf8)
        let remaining = [record(.cursor), record(.vscode), record(.tailscale)]
        let home = try fixture([record(.claudeDesktop)] + remaining, files: [desktop: owned, ".cursor/mcp.json": invalid])
        let manifest = InstallManifest.url(in: home)
        let before = try InstallManifest.load(from: manifest)
        for dryRun in [true, false] {
            XCTAssertThrowsError(try remove(home, dryRun: dryRun)) {
                XCTAssertEqual(($0 as? NotesError)?.code, "invalid_client_config")
            }
            let after = try InstallManifest.load(from: manifest)
            XCTAssertEqual(after.mcpClients, dryRun ? before.mcpClients : remaining)
            XCTAssertEqual(after.files, before.files)
            XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent(".cursor/mcp.json")), invalid)
        }
        let settings = try Data(contentsOf: home.appendingPathComponent(desktop))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: settings) as? NSDictionary)
        XCTAssertEqual(root, try JSONSerialization.jsonObject(with: absent) as? NSDictionary)
        try owned.write(to: home.appendingPathComponent(".cursor/mcp.json"))
        XCTAssertEqual(try remove(home, client: .cursor).map(\.status), ["removed"])
        XCTAssertEqual(try InstallManifest.load(from: manifest).mcpClients, Array(remaining.dropFirst()))
    }

    func testMissingClaudeCommandStopsReviewAndRemoval() throws {
        let home = try fixture([record(.claudeCode)], files: [".claude.json": owned])
        let environment = ["HOME": home.path, "PATH": ""]
        for dryRun in [true, false] {
            XCTAssertThrowsError(try MCPUninstall.clientRemovals(client: .all, dryRun: dryRun, environment: environment,
                                                                tailscale: { XCTFail(); return [] })) {
                XCTAssertEqual(($0 as? NotesError)?.code, "client_command_failed")
            }
        }
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent(".claude.json")), owned)
        XCTAssertEqual(try InstallManifest.load(from: InstallManifest.url(in: home)).mcpClients, [record(.claudeCode)])
    }

    func testFailedLookupsRemovalsAndUnconfirmedSuccessNeverForgetOwnership() throws {
        let records = [record(.claudeCode), record(.cursor)]
        let home = try fixture(records, files: [".claude.json": owned, ".cursor/mcp.json": owned])
        let manifest = InstallManifest.url(in: home)
        let before = try Data(contentsOf: manifest)
        for client in [MCPClient.claudeCode, .all] {
            for failure in ["get", "remove", "unchanged"] {
                var calls: [String] = []
                XCTAssertThrowsError(try remove(home, client: client) { arguments in
                    calls.append(arguments[1])
                    return arguments[1] == failure ? 1 : 0
                }) {
                    XCTAssertEqual(($0 as? NotesError)?.code, failure == "unchanged" ? "client_disconnect_failed" : "client_command_failed")
                }
                XCTAssertEqual(calls, failure == "get" ? ["get"] : ["get", "remove"])
                XCTAssertEqual(try Data(contentsOf: manifest), before)
                XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent(".claude.json")), owned)
                XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent(".cursor/mcp.json")), owned)
            }
        }
    }

    func testUnreadableResultOfSuccessfulCommandIsNotProofOfRemoval() throws {
        let records = [record(.claudeCode), record(.cursor)]
        let home = try fixture(records, files: [".claude.json": owned])
        let path = home.appendingPathComponent(".claude.json")
        XCTAssertThrowsError(try remove(home) { arguments in
            if arguments[1] == "remove" { try Data("{".utf8).write(to: path) }
            return 0
        }) { XCTAssertEqual(($0 as? NotesError)?.code, "uninstall_client_failed") }
        XCTAssertThrowsError(try remove(home, dryRun: true)) {
            XCTAssertEqual(($0 as? NotesError)?.code, "uninstall_client_failed")
        }
        XCTAssertEqual(try InstallManifest.load(from: InstallManifest.url(in: home)).mcpClients, records)
    }

    func testClaudeRemovalRechecksTheEntryAfterLookupAndVerifiesRemoval() throws {
        let home = try fixture([record(.claudeCode)], files: [".claude.json": owned])
        let path = home.appendingPathComponent(".claude.json")
        let manifest = InstallManifest.url(in: home)
        XCTAssertEqual(try remove(home, client: .claudeCode, dryRun: true, profile: "").map(\.status), ["would_remove"])
        let kept = try remove(home) { arguments in
            XCTAssertEqual(arguments, ["mcp", "get", "notescli"])
            try self.changed.write(to: path)
            return 0
        }
        XCTAssertEqual(kept.first { $0.target == "claude-code" }?.status, "kept_modified")
        XCTAssertEqual(try Data(contentsOf: path), changed)
        XCTAssertEqual(try InstallManifest.load(from: manifest).mcpClients, [record(.claudeCode)])

        try owned.write(to: path)
        XCTAssertThrowsError(try remove(home) { arguments in
            XCTAssertEqual(arguments, ["mcp", "get", "notescli"])
            try self.absent.write(to: path)
            return 0
        }) { XCTAssertEqual(($0 as? NotesError)?.code, "removal_changed") }
        XCTAssertEqual(try InstallManifest.load(from: manifest).mcpClients, [record(.claudeCode)])

        try owned.write(to: path)
        var calls: [[String]] = []
        let removed = try remove(home, client: .claudeCode, profile: "") { arguments in
            calls.append(arguments)
            if arguments[1] == "remove" { try self.absent.write(to: path) }
            return 0
        }
        XCTAssertEqual(calls, [["mcp", "get", "notescli"], ["mcp", "remove", "--scope", "user", "notescli"]])
        XCTAssertEqual(removed.map(\.status), ["removed"])
        XCTAssertTrue(try InstallManifest.load(from: manifest).mcpClients.isEmpty)
    }

    func testReplacementRecordIsNotDiscardedWhileTheCommandRuns() throws {
        let home = try fixture([record(.claudeCode)], files: [".claude.json": owned])
        let manifest = InstallManifest.url(in: home)
        var replacement = try InstallManifest.load(from: manifest)
        replacement.mcpClients[0].mode = "standard"
        XCTAssertThrowsError(try remove(home) { arguments in
            if arguments[1] == "remove" {
                try self.absent.write(to: home.appendingPathComponent(".claude.json"))
                try JSONEncoder().encode(replacement).write(to: manifest)
            }
            return 0
        }) { XCTAssertEqual(($0 as? NotesError)?.code, "removal_changed") }
        XCTAssertEqual(try InstallManifest.load(from: manifest).mcpClients, replacement.mcpClients)
    }
}
