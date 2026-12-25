import AppKit
import NotesCore
import XCTest
@testable import notescli

final class PermissionGuideTests: XCTestCase {
    private let app = URL(fileURLWithPath: "/tmp/Example User/Applications/Notes CLI.app")

    func testTerminalSetupOnlyOpensForUnfinishedSteps() {
        XCTAssertNil(SetupFlow.terminalIfNeeded(needsAccess: false, offerEditor: false))
        MainActor.assumeIsolated {
            for needsAccess in [true, false] {
                for editor in [false, true] {
                    guard let flow = SetupFlow.terminalIfNeeded(needsAccess: needsAccess, offerEditor: editor) else { continue }
                    let model = SetupModel(preview: true, flow: flow)
                    XCTAssertEqual(model.page, needsAccess ? .access : .editor)
                    XCTAssertEqual(model.steps.contains(.access), needsAccess)
                    XCTAssertEqual(model.steps.contains(.editor), editor)
                    XCTAssertEqual(model.notesVerified, !needsAccess)
                    XCTAssertEqual(model.canSetUpEditor, !needsAccess && editor)
                    XCTAssertFalse(model.steps.contains(.apps))
                    XCTAssertTrue(model.apps.isEmpty)
                    model.prepare()
                    model.scan()
                    model.back()
                    model.reviewRemoval()
                    model.confirmRemoval()
                    model.confirmConnections()
                    XCTAssertNil(model.busy)
                    XCTAssertNil(model.alert)
                    XCTAssertEqual(model.page, needsAccess ? .access : .editor)
                }
            }
        }
    }

    func testUnverifiedOrUnavailableAccessNeverRecordsSuccess() throws {
        let checks = SetupOperations(preview: false)
        var recorded = 0
        XCTAssertThrowsError(try checks.checkAccess(verify: { false }, probe: {
            XCTFail("Never contact a replaced app"); return true
        }, record: { recorded += 1 })) {
            XCTAssertEqual(($0 as? NotesError)?.code, "invalid_host_release")
        }
        XCTAssertFalse(try checks.checkAccess(verify: { true }, probe: { false }, record: { recorded += 1 }))
        XCTAssertThrowsError(try checks.checkAccess(verify: { true }, probe: { nil }, record: { recorded += 1 })) {
            XCTAssertEqual(($0 as? NotesError)?.code, "host_probe_unavailable")
        }
        XCTAssertEqual(recorded, 0)
        XCTAssertTrue(try checks.checkAccess(verify: { true }, probe: { true }, record: { recorded += 1 }))
        XCTAssertEqual(recorded, 1)
        XCTAssertTrue(try SetupOperations(preview: true).checkAccess(verify: {
            XCTFail("A preview may not inspect an installation"); return false
        }, probe: {
            XCTFail("A preview may not contact the host"); return nil
        }, record: { XCTFail("A preview may not write setup state") }))
    }

    func testAccessibilityOnlyAndReadOnlyNeverEnableTheEditor() throws {
        try MainActor.assumeIsolated {
            let guide = SetupModel(preview: true, flow: .accessibility)
            XCTAssertEqual(guide.steps, [.editor])
            XCTAssertFalse(guide.notesVerified)
            let restricted = SetupModel(preview: true, readOnly: true, flow: .terminal(needsAccess: true, offerEditor: true))
            XCTAssertEqual(restricted.steps, [.access, .finish])
            for model in [guide, restricted, SetupModel(preview: true, readOnly: true, previewPage: .editor)] {
                XCTAssertFalse(model.canSetUpEditor)
                model.setUpEditor(enable: true)
                XCTAssertNil(model.busy)
                XCTAssertFalse(model.editorEnabled)
                XCTAssertNil(model.permissionApp)
                model.openSettings()
                model.returnedFromSettings()
                if model.page == .access || model.needsAccessibility { XCTAssertNotNil(model.notice) }
                else { XCTAssertNil(model.notice) }
                XCTAssertNil(model.alert)
                XCTAssertNil(model.busy)
            }
            XCTAssertThrowsError(try restricted.operations.setUpEditor(enable: true, readOnly: true))
        }
    }

    func testPermissionButtonsOpenOnlyTheirOwnSystemSettingsPane() {
        var calls: [[String]] = []
        XCTAssertTrue(PermissionGuide.openSettings(launch: { calls.append($0); return true }))
        XCTAssertFalse(PermissionGuide.openSettings(accessibility: true, launch: { calls.append($0); return false }))
        XCTAssertEqual(calls, [["x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"],
                               ["x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]])
    }

    func testAccessibilityGuidanceVerifiesTheSameAppAsEditorLaunch() throws {
        XCTAssertThrowsError(try PermissionGuide.usesEditorApp(at: app, supports: { _ in true }, verify: { _ in false })) {
            XCTAssertEqual(($0 as? NotesError)?.code, "invalid_host_signature")
        }
        XCTAssertTrue(try PermissionGuide.usesEditorApp(at: app, supports: { _ in true }, verify: { $0 == self.app }))
        XCTAssertFalse(try PermissionGuide.usesEditorApp(at: app, supports: { _ in false }, verify: { _ in
            XCTFail("Source builds have no editor app"); return false
        }))
    }

    func testOnlyLocalInteractiveCommandsShowPermissionGuide() {
        func allowed(json: Bool = false, input: Bool = true, output: Bool = true,
                     environment: [String: String] = [:]) -> Bool {
            OnboardingInteraction.canShowPermissionGuide(json: json, stdinIsTTY: input,
                                                          stdoutIsTTY: output, environment: environment)
        }
        XCTAssertTrue(allowed())
        XCTAssertFalse(allowed(json: true))
        XCTAssertFalse(allowed(input: false))
        XCTAssertFalse(allowed(output: false))
        XCTAssertFalse(allowed(environment: ["SSH_CONNECTION": "remote"]))
        XCTAssertFalse(allowed(environment: ["SSH_TTY": "/dev/ttys001"]))
        XCTAssertFalse(allowed(environment: ["SSH_CLIENT": "remote"]))
        XCTAssertFalse(allowed(environment: ["NOTESCLI_HOST_ACTIVE": "1"]))
    }

    func testOnboardOpensFullDiskAccessAndRevealsInstalledApp() {
        var commands: [[String]] = []
        var messages: [String] = []
        PermissionGuide.openFullDiskAccess(revealing: app, launch: { commands.append($0); return true },
                                           show: { messages.append($0) })
        XCTAssertEqual(commands, [
            ["x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"], ["-R", app.path],
        ])
        XCTAssertTrue(messages.contains { $0.contains("Drag it from the Finder window") })
        XCTAssertEqual(messages.last, "Then run 'notescli onboard' again.")
    }

    func testOnboardGivesManualStepsWhenWindowsCannotOpen() {
        var messages: [String] = []
        PermissionGuide.openFullDiskAccess(revealing: app, launch: { _ in false }, show: { messages.append($0) })
        XCTAssertTrue(messages.contains { $0.contains("System Settings > Privacy & Security > Full Disk Access") })
        XCTAssertTrue(messages.contains { $0.contains("open -R") })
    }

    func testOnboardDoesNotRevealAnAppForSourceBuilds() {
        var commands: [[String]] = []
        var messages: [String] = []
        PermissionGuide.openFullDiskAccess(revealing: nil, launch: { commands.append($0); return true },
                                           show: { messages.append($0) })
        XCTAssertEqual(commands.count, 1)
        XCTAssertTrue(messages.contains { $0.contains("Terminal") })
    }
}
