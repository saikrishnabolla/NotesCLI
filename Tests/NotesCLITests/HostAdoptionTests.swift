import Foundation
import NotesCore
import XCTest
@testable import notescli

final class HostAdoptionTests: XCTestCase {
    func testReadinessRequiresACompatibleReplyEvenForAnInstalledApp() throws {
        let options = try GlobalOptions.parse(["--backend", "default", "--json"])
        let cases: [(Bool?, String, String)] = [
            (nil, "pending", "unavailable"), (false, "complete", "pending"), (true, "complete", "complete"),
        ]
        for checkOnly in [true, false] {
            for (access, hostStatus, accessStatus) in cases {
                let report = Onboarding.statusReport(options: options, checkOnly: checkOnly, hostAvailable: true,
                                                     hostInstalled: true, hostAccess: access)
                XCTAssertEqual(report.checkOnly, checkOnly)
                XCTAssertEqual(report.complete, access == true)
                XCTAssertEqual(report.needsNotesAccess, access == false)
                XCTAssertEqual(report.steps.map(\.status), ["complete", hostStatus, accessStatus])
            }
        }
    }

    func testExistingServiceIsNeverRegisteredOrStartedAgain() throws {
        func adopt(_ reply: Bool?) throws {
            try HostInstallation.adopt(service: .enabled, editor: nil, register: {
                XCTFail("Leave the running service alone"); return .enabled
            }, access: { startIfNeeded in
                XCTAssertFalse(startIfNeeded)
                return reply
            })
        }
        try adopt(true)
        try adopt(false)
        XCTAssertThrowsError(try adopt(nil)) { error in
            let problem = error as? NotesError
            XCTAssertEqual(problem?.code, "host_start_failed")
            XCTAssertTrue(problem?.hint?.contains("Finish any work") == true)
            XCTAssertTrue(problem?.hint?.contains("log out") == true)
            XCTAssertTrue(problem?.hint?.contains("reopen Notes CLI") == true)
        }
    }

    func testNewServiceCanStartButApprovalStillBlocksAdoption() throws {
        for state in [HostAppService.State.notFound, .notRegistered] {
            var registered = false
            try HostInstallation.adopt(service: state, editor: nil, register: {
                registered = true; return .enabled
            }, access: { startIfNeeded in
                XCTAssertTrue(registered && startIfNeeded)
                return false
            })
            XCTAssertTrue(registered)
        }
        for state in [HostAppService.State.approval, .notRegistered] {
            XCTAssertThrowsError(try HostInstallation.adopt(service: state, editor: nil, register: {
                XCTAssertEqual(state, .notRegistered); return .approval
            }, access: { _ in XCTFail("Wait for approval before checking access"); return true })) {
                XCTAssertEqual(($0 as? NotesError)?.code, "host_approval_required")
            }
        }
    }

    func testAdoptionOnlyMigratesAnInactiveOwnedEditorAfterVerification() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let app = root.appendingPathComponent("Notes CLI.app")
        let contents = app.appendingPathComponent("Contents")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(fromPropertyList: ["NotesCLIEmbeddedEditor": true], format: .xml, options: 0)
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        let plist = root.appendingPathComponent("editor.plist")
        let helper = app.appendingPathComponent("Contents/Helpers/notescli").path
        var loaded: String?
        let job = EditorLogin(plist: plist, app: app, uid: getuid(),
            launchctl: { _ in XCTFail("Adoption must never start or stop the editor"); return 1 },
            jobDescription: { _ in loaded })
        func adopt(_ access: Bool?) throws {
            try HostInstallation.verifyAdoption(access: access, editor: job)
        }
        try adopt(true)
        XCTAssertFalse(fm.fileExists(atPath: job.plist.path))

        let current = try job.launchAgentData()
        var record = try XCTUnwrap(PropertyListSerialization.propertyList(from: current, format: nil) as? [String: Any])
        record["ProgramArguments"] = [helper, "editor"]
        let legacy = try PropertyListSerialization.data(fromPropertyList: record, format: .xml, options: 0)
        let edited = legacy + Data([0x0A])
        try edited.write(to: job.plist)
        try adopt(true)
        XCTAssertEqual(try Data(contentsOf: job.plist), edited)
        try legacy.write(to: job.plist)
        XCTAssertThrowsError(try adopt(nil))
        XCTAssertEqual(try Data(contentsOf: job.plist), legacy)
        loaded = "\tstate = running\n\tpath = \(plist.path)\n\ttype = LaunchAgent\n\tprogram = \(helper)\n" +
            "\targuments = {\n\t\t\(helper)\n\t\teditor\n\t}\n"
        try adopt(true)
        XCTAssertEqual(try Data(contentsOf: job.plist), legacy)
        loaded = nil
        try adopt(false)
        XCTAssertEqual(try Data(contentsOf: job.plist), current)
    }
}
