import Foundation
import NotesCore
import XCTest
@testable import notescli

final class HostMigrationTests: XCTestCase {
    func testCleanupFailureCanRetryAfterTheEditorMoved() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let migration = fixture.relocation
        try migration.personal.launchAgentData().write(to: migration.personal.plist)
        try migration.relocateEditor()
        XCTAssertTrue(try migration.shared.isEnabled())

        XCTAssertThrowsError(try migration.removeInactiveApp { url in
            XCTAssertEqual(url, migration.personal.app)
            throw CocoaError(.fileWriteNoPermission)
        }) { error in
            XCTAssertEqual((error as? NotesError)?.code, "host_cleanup_failed")
            XCTAssertTrue((error as? NotesError)?.message.contains(migration.personal.app.path) == true)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: migration.personal.app.path))

        let retry = fixture.relocation
        XCTAssertEqual(retry.editor.app, migration.shared.app)
        try retry.relocateEditor()
        try retry.removeInactiveApp()
        XCTAssertFalse(FileManager.default.fileExists(atPath: migration.personal.app.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: migration.shared.app.path))
        XCTAssertEqual(try Data(contentsOf: retry.shared.plist), try retry.shared.launchAgentData())
    }

    func testRetryDoesNotEnableAnAbsentEditorOrAdoptAnEditedJob() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let migration = fixture.relocation
        try migration.relocateEditor()
        XCTAssertFalse(FileManager.default.fileExists(atPath: migration.shared.plist.path))
        let edited = try migration.shared.launchAgentData() + Data([0x0A])
        try edited.write(to: migration.shared.plist)
        XCTAssertThrowsError(try migration.relocateEditor()) {
            XCTAssertEqual(($0 as? NotesError)?.code, "editor_login_not_owned")
        }
        XCTAssertEqual(try Data(contentsOf: migration.shared.plist), edited)
    }

    func testUninstallFindsTheMovedEditorWhileBothAppsExist() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let migration = fixture.relocation
        try migration.personal.launchAgentData().write(to: migration.personal.plist)
        XCTAssertEqual(migration.editor.app, migration.personal.app)
        try migration.relocateEditor()
        XCTAssertTrue(try fixture.relocation.editor.disable())
        XCTAssertFalse(FileManager.default.fileExists(atPath: migration.shared.plist.path))
    }

    func testBothShippedAgentsCanBeMovedRestoredAndRemoved() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        XCTAssertNil(try fixture.agent())
        for program in fixture.programs {
            let bytes = try fixture.record(program: program)
            try bytes.write(to: fixture.plist)
            let agent = try XCTUnwrap(fixture.agent())
            var commands: [[String]] = []
            XCTAssertEqual(try agent.bootout(in: "test-domain") { commands.append($0); return 0 }, 0)
            XCTAssertEqual(commands, [["bootout", "test-domain", fixture.plist.path]])
            let backup = try agent.move(to: fixture.backup)
            XCTAssertNil(try fixture.agent())
            let restored = try backup.move(to: fixture.plist)
            XCTAssertEqual(try Data(contentsOf: fixture.plist), bytes)
            try restored.remove()
            XCTAssertNil(try fixture.agent())
        }
    }

    func testModifiedAndUnrelatedAgentsAreRefusedWithoutChangingTheirContents() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let program = fixture.programs[0]
        let variants = try [
            fixture.record(program: program, edits: ["KeepAlive": false]),
            fixture.record(program: program, edits: ["EnvironmentVariables": ["CUSTOM": "1"]]),
            fixture.record(program: program, edits: ["ProgramArguments": [program, "custom"]]),
            fixture.record(program: program, edits: ["Label": "other.job"]),
            fixture.record(program: fixture.root.appendingPathComponent("other").path),
            fixture.record(program: program) + Data([0x0A]), Data("invalid plist".utf8),
        ]
        for bytes in variants {
            try bytes.write(to: fixture.plist)
            XCTAssertThrowsError(try fixture.agent()) {
                XCTAssertEqual(($0 as? NotesError)?.code, "host_agent_not_owned")
            }
            XCTAssertEqual(try Data(contentsOf: fixture.plist), bytes)
        }
    }

    func testLinksToAnExactAgentAreRefused() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let fm = FileManager.default
        let bytes = try fixture.record(program: fixture.programs[0])
        try bytes.write(to: fixture.backup)
        try fm.createSymbolicLink(at: fixture.plist, withDestinationURL: fixture.backup)
        XCTAssertThrowsError(try fixture.agent())
        try fm.removeItem(at: fixture.plist)
        try fm.linkItem(at: fixture.backup, to: fixture.plist)
        XCTAssertThrowsError(try fixture.agent())
        XCTAssertEqual(try Data(contentsOf: fixture.backup), bytes)
    }

    func testChangesAfterInspectionSurviveMigrationRemovalAndRollback() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let original = try fixture.record(program: fixture.programs[0])
        try original.write(to: fixture.plist)
        let agent = try XCTUnwrap(fixture.agent())
        let edited = try fixture.record(program: fixture.programs[0], edits: ["Umask": 7])
        try edited.write(to: fixture.plist, options: .atomic)
        XCTAssertThrowsError(try agent.bootout(in: "test-domain") { _ in
            XCTFail("A changed agent must not be stopped")
            return 0
        })
        XCTAssertThrowsError(try agent.move(to: fixture.backup))
        XCTAssertThrowsError(try agent.remove())
        XCTAssertEqual(try Data(contentsOf: fixture.plist), edited)

        try original.write(to: fixture.plist)
        let backup = try agent.move(to: fixture.backup)
        try edited.write(to: fixture.plist)
        XCTAssertThrowsError(try backup.move(to: fixture.plist))
        XCTAssertEqual(try Data(contentsOf: fixture.plist), edited)
        XCTAssertEqual(try Data(contentsOf: fixture.backup), original)
        try edited.write(to: fixture.backup)
        XCTAssertThrowsError(try backup.remove())
        XCTAssertEqual(try Data(contentsOf: fixture.backup), edited)
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var personal: URL { root.appendingPathComponent("Applications/Notes CLI.app", isDirectory: true) }
        var shared: URL { root.appendingPathComponent("Shared/Notes CLI.app", isDirectory: true) }
        var legacy: URL { root.appendingPathComponent("Applications/NotesCLI Capability Host.app", isDirectory: true) }
        var plist: URL { root.appendingPathComponent("com.saikrishnabolla.notescli.capability-host.plist") }
        var backup: URL { root.appendingPathComponent("backup.plist") }
        var programs: [String] {
            [personal.appendingPathComponent("Contents/MacOS/Notes CLI").path,
             legacy.appendingPathComponent("Contents/MacOS/NotesCLI Capability Host").path]
        }

        init() throws {
            try FileManager.default.createDirectory(at: personal, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: root) }

        var relocation: HostRelocation {
            func job(_ app: URL) -> EditorLogin {
                EditorLogin(plist: root.appendingPathComponent("editor.plist"), app: app, uid: getuid(),
                            launchctl: { _ in XCTFail("An unloaded editor must stay unloaded"); return 1 },
                            jobDescription: { _ in nil })
            }
            return HostRelocation(personal: job(personal), shared: job(shared))
        }

        func agent() throws -> LegacyHostAgent? {
            try LegacyHostAgent.installed(at: plist, personalApp: personal, legacyApp: legacy)
        }

        func record(program: String, edits: [String: Any] = [:]) throws -> Data {
            var values: [String: Any] = [
                "Label": "com.saikrishnabolla.notescli.capability-host", "ProgramArguments": [program],
                "RunAtLoad": true, "KeepAlive": true, "LimitLoadToSessionType": "Aqua", "Umask": 63,
                "StandardOutPath": "/dev/null", "StandardErrorPath": "/dev/null",
            ]
            values.merge(edits) { _, replacement in replacement }
            return try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        }
    }
}
