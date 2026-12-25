import Foundation
import NotesHost
import NotesMCP
import XCTest
@testable import notescli

final class FinderSetupTests: XCTestCase {
    private let finder = ["NOTESCLI_FINDER_LAUNCH": "1", "XPC_SERVICE_NAME": "application.com.example"]

    func testFinderUsesTheCommandForSetupButNeverForALaunchAgent() throws {
        let noJob: (String) -> String? = { _ in nil }
        for args in [[], ["-psn_0_1234"]] {
            XCTAssertEqual(NotesCLIApplication.launch(arguments: args, environment: finder, job: noJob), .setup)
        }
        XCTAssertEqual(FinderSetup.arguments, ["onboard", "--window"])
        let setup = try XCTUnwrap(NotesCLI.parseAsRoot(FinderSetup.arguments) as? Setup)
        XCTAssertTrue(setup.window)
        XCTAssertFalse(NotesCLI.shouldUseCapabilityHost(arguments: FinderSetup.arguments, environment: [:]))
        XCTAssertEqual(NotesCLIApplication.launch(arguments: [], environment: [:], job: noJob), .background)
        for label in [HostAppService.legacyLabel, HostAppService.label] {
            for pid: pid_t in [703, 704] {
                let outcome = NotesCLIApplication.launch(arguments: [], environment: finder, pid: pid) { name in
                    name.hasSuffix("/" + label) ? "\tpid = 703\n" : nil
                }
                XCTAssertEqual(outcome, pid == 703 ? .background : .setup)
            }
        }
    }

    func testExplicitArgumentsAndRemoteSessionsNeverOpenSetup() {
        let noJob: (String) -> String? = { _ in XCTFail("Unexpected service lookup"); return nil }
        XCTAssertEqual(NotesCLIApplication.launch(arguments: ["__host-daemon"], environment: finder, job: noJob), .background)
        for args in [["__host-app-service", "status"], ["editor"], ["--version"], ["list", "--json"], ["-psn_0_1234", "--version"]] {
            XCTAssertEqual(NotesCLIApplication.launch(arguments: args, environment: finder, job: noJob), .command)
        }
        for key in ["SSH_CLIENT", "SSH_CONNECTION", "SSH_TTY", "NOTESCLI_HOST_ACTIVE"] {
            var env = finder
            env[key] = "1"
            XCTAssertNotEqual(NotesCLIApplication.launch(arguments: [], environment: env, job: noJob), .setup)
        }
    }

    func testOnlyTheSharedAppCanStartLiveFinderSetup() throws {
        let app = CapabilityHostPaths.sharedApp
        let disk = URL(fileURLWithPath: "/Volumes/Notes CLI 1.2.0/Notes CLI.app", isDirectory: true)
        XCTAssertTrue(FinderSetup.installed(app))
        for candidate in [disk, CapabilityHostPaths.personalApp, URL(fileURLWithPath: "/Applications/Notes CLI 2.app")] {
            XCTAssertFalse(FinderSetup.installed(candidate))
            let helper = candidate.appendingPathComponent(NotesCLIApplication.helperPath)
            XCTAssertEqual(SetupOperations.embeddedApp(for: helper)?.path, candidate.path)
            XCTAssertThrowsError(try SetupOperations.verifyLauncher(executable: helper, verify: { _ in XCTFail(); return true }))
        }
        XCTAssertThrowsError(try SetupOperations.verifyLauncher(executable: SetupOperations.helper, verify: { _ in false }))
        XCTAssertNoThrow(try SetupOperations.verifyLauncher(executable: SetupOperations.helper, verify: { $0 == app }))
        XCTAssertNoThrow(try SetupOperations.verifyLauncher(executable: URL(fileURLWithPath: "/opt/homebrew/bin/notescli"), verify: { _ in XCTFail(); return false }))
        XCTAssertEqual(SetupOperations.embeddedApp(for: SetupOperations.helper)?.path, app.path)
        XCTAssertNil(SetupOperations.embeddedApp(for: URL(fileURLWithPath: "/opt/homebrew/Cellar/notescli/1.2.0/bin/notescli")))
        XCTAssertNil(SetupOperations.embeddedApp(for: app.appendingPathComponent(NotesCLIApplication.mainPath)))
    }

    func testOnlyOneSetupCanOwnTheWindowAndClosingAllowsReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = try XCTUnwrap(FinderSetup.acquire(readOnly: false, in: directory))
        XCTAssertNil(try FinderSetup.lock(in: directory))
        XCTAssertThrowsError(try FinderSetup.acquire(readOnly: true, in: directory))
        close(lock)
        close(try XCTUnwrap(FinderSetup.acquire(readOnly: true, in: directory)))
    }

    func testConnectionReviewNamesDeletionOnlyWhenAvailable() {
        for mode in MCPToolMode.allCases {
            XCTAssertFalse(SetupChoices(mode: mode).accessDescription.contains("delete"))
            let writable = SetupChoices(mode: mode, readOnly: false)
            XCTAssertEqual(writable.accessDescription.contains("delete"), mode != .essential)
            XCTAssertEqual(writable.accessDescription.contains("default account"), mode == .advanced)
            XCTAssertEqual(writable.accessDescription.contains("Notes settings"), mode == .advanced)
        }
    }

    func testPermissionCheckRequiresTheInstalledBackgroundJobAndPeer() {
        let app = CapabilityHostPaths.sharedApp.appendingPathComponent(NotesCLIApplication.mainPath)
        let job: (String) -> String? = { label in
            XCTAssertEqual(label, "gui/\(getuid())/\(HostAppService.label)")
            return "\tpid = 42\n"
        }
        XCTAssertNil(HostAppService.notesAccessReady(job: { _ in nil }, program: { _ in XCTFail(); return nil }, probe: { _ in XCTFail(); return true }))
        XCTAssertNil(HostAppService.notesAccessReady(job: job, program: { _ in CapabilityHostPaths.personalApp.appendingPathComponent(NotesCLIApplication.mainPath) },
                                                   probe: { _ in XCTFail(); return true }))
        for reply: Bool? in [true, false, nil] {
            XCTAssertEqual(HostAppService.notesAccessReady(job: job, program: { pid in XCTAssertEqual(pid, 42); return app },
                                                          probe: { peer in XCTAssertEqual(peer, 42); return reply }), reply)
        }
    }
}
