import Foundation
import NotesCore
import XCTest
@testable import notescli

final class HostInstallationTests: XCTestCase {
    func testInstallerRefusesDowngradesBeforeChangingAnyService() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = root.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        XCTAssertThrowsError(try HostInstallation.requireNoDowngrade(at: root))
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "1.10.2", "CFBundleVersion": "1"], format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        for version in ["1.9.99", "1.10.1", "0.99.0"] {
            XCTAssertThrowsError(try HostInstallation.requireNoDowngrade(at: root, version: version)) {
                XCTAssertEqual(($0 as? NotesError)?.code, "host_downgrade")
            }
        }
        for version in ["1.10.2", "1.10.10", "2.0.0"] {
            XCTAssertNoThrow(try HostInstallation.requireNoDowngrade(at: root, version: version))
        }
    }

    func testRemovalIncludesAServiceWaitingForApprovalWithoutASocket() throws {
        for state in [HostAppService.State.approval, .enabled] {
            let action = try XCTUnwrap(SetupRemoval.backgroundService(state, dryRun: true))
            XCTAssertEqual(action.status, "would_remove")
            XCTAssertEqual(action.item, "Notes CLI background service")
            XCTAssertEqual(SetupRemoval.backgroundService(state, dryRun: false)?.status, "removed")
        }
        for state in [HostAppService.State.notFound, .notRegistered] {
            XCTAssertNil(SetupRemoval.backgroundService(state, dryRun: true))
        }
    }

    func testLaunchdProcessIDIgnoresNestedAndInvalidPIDs() {
        XCTAssertEqual(HostAppService.processID(in: "\t\tpid = 91\n\tpid = 42\n"), 42)
        XCTAssertNil(HostAppService.processID(in: "\tpid = 0\n\t\tpid = 91\n"))
    }
    func testBundledAgentUsesAppRelativeExecutableAndDistinctLabel() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let file = package.appendingPathComponent("packaging/macos/\(HostAppService.plistName)")
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
        XCTAssertEqual(plist["Label"] as? String, HostAppService.label)
        XCTAssertNotEqual(HostAppService.label, HostAppService.legacyLabel)
        XCTAssertEqual(plist["BundleProgram"] as? String, NotesCLIApplication.mainPath)
        XCTAssertEqual(plist["ProgramArguments"] as? [String], ["Notes CLI", "__host-daemon"])
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? Bool, true)
    }

    func testLiteralBodySearchFlagsDoNotBypassTheHost() {
        let environment = ["NOTESCLI_CAPABILITY_HOST": "force"]
        for query in ["--help", "-h", "--version", "--backend=fake"] {
            XCTAssertTrue(NotesCLI.shouldUseCapabilityHost(arguments: ["editor-body-search", "--json", "--", query],
                                                           environment: environment))
        }
        XCTAssertFalse(NotesCLI.shouldUseCapabilityHost(arguments: ["editor-body-search", "--help"],
                                                        environment: environment))
    }

    func testCommandsAndReadinessUseTheSameCapabilityHostRoutingPolicy() {
        func skipCheck() -> Bool { XCTFail("This route must not probe the installed helper"); return false }
        XCTAssertFalse(CapabilityHostRouting.usesHost(backend: "default",
            environment: ["NOTESCLI_CAPABILITY_HOST": "direct"], needsUpgrade: skipCheck, isAvailable: skipCheck))
        XCTAssertTrue(CapabilityHostRouting.usesHost(backend: "default",
            environment: ["NOTESCLI_CAPABILITY_HOST": "force"], needsUpgrade: skipCheck, isAvailable: skipCheck))
        XCTAssertFalse(CapabilityHostRouting.usesHost(backend: "fake",
            environment: ["NOTESCLI_CAPABILITY_HOST": "force"], needsUpgrade: skipCheck, isAvailable: skipCheck))
        XCTAssertFalse(CapabilityHostRouting.usesHost(backend: "default",
            environment: ["NOTESCLI_HOST_ACTIVE": "1", "NOTESCLI_CAPABILITY_HOST": "force"],
            needsUpgrade: skipCheck, isAvailable: skipCheck))
        XCTAssertFalse(CapabilityHostRouting.usesHost(backend: "default",
            environment: [:], needsUpgrade: { true }, isAvailable: skipCheck))
        for available in [true, false] {
            XCTAssertEqual(CapabilityHostRouting.usesHost(backend: "default",
                environment: [:], needsUpgrade: { false }, isAvailable: { available }), available)
        }
    }

    func testOnboardingDoesNotKeepAnOlderHelperWithTheSameVersion() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let installed = root.appendingPathComponent("installed.app")
        let packaged = root.appendingPathComponent("packaged.app")
        let plist = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleShortVersionString": notesCLIVersion,
            "CFBundleVersion": notesCLIVersion,
        ], format: .xml, options: 0)
        for bundle in [installed, packaged] {
            let contents = bundle.appendingPathComponent("Contents")
            try fm.createDirectory(at: contents, withIntermediateDirectories: true)
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
        }
        let oldHelper = installed.appendingPathComponent("Contents/Helpers/notescli")
        let newHelper = packaged.appendingPathComponent("Contents/Helpers/notescli")
        let oldCode = Data([1])
        let newCode = Data([2])
        func current(_ source: URL?, identities: [URL: Data]) -> Bool {
            HostInstallation.isCurrentInstall(at: installed, packagedSource: source,
                                              validate: { $0 == installed }, identity: { identities[$0] })
        }
        XCTAssertFalse(current(packaged, identities: [
            installed: oldCode, packaged: oldCode, oldHelper: oldCode, newHelper: newCode,
        ]))
        XCTAssertFalse(current(packaged, identities: [
            installed: oldCode, packaged: newCode, oldHelper: oldCode, newHelper: oldCode,
        ]))
        XCTAssertTrue(current(packaged, identities: [
            installed: newCode, packaged: newCode, oldHelper: newCode, newHelper: newCode,
        ]))
        XCTAssertFalse(current(packaged, identities: [installed: newCode, packaged: newCode]))
        XCTAssertTrue(current(installed, identities: [:]))
        XCTAssertTrue(current(nil, identities: [:]))
    }
}
