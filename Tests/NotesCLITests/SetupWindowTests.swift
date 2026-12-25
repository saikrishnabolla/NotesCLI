import AppKit
import NotesCore
import NotesMCP
import SwiftUI
import XCTest
@testable import notescli

final class SetupWindowTests: XCTestCase {
    func testResumingSetupRequiresARegisteredBackgroundService() throws {
        for state in [HostAppService.State.notRegistered, .notFound] {
            XCTAssertNil(try SetupOperations.registeredProbe(status: { state }) { XCTFail("Stale service"); return true })
        }
        XCTAssertThrowsError(try SetupOperations.registeredProbe(status: { .approval }) { XCTFail("No approval"); return true }) {
            XCTAssertEqual(($0 as? NotesError)?.code, "host_approval_required")
        }
        for ready in [true, false, nil] {
            XCTAssertEqual(try SetupOperations.registeredProbe(status: { .enabled }) { ready }, ready)
        }
    }

    @MainActor func testPartialRemovalRequiresFreshReviewAndIdentifiesRemainingConnections() async throws {
        for status in ["would_keep_custom_profile", "kept_custom_profile", "would_keep_modified", "kept_modified",
                       "would_keep_unverified", "kept_unverified", "kept foreign route", "unknown"] {
            XCTAssertTrue(SetupRemoval(kind: "mcp_client", target: "codex", status: status).connectionMayRemain)
        }
        for status in ["would_remove", "removed", "already_absent", "not_recorded"] {
            XCTAssertFalse(SetupRemoval(kind: "mcp_client", target: "codex", status: status).connectionMayRemain)
        }
        XCTAssertFalse(SetupRemoval(kind: "app", target: "Example", status: "kept_shared").connectionMayRemain)
        let model = SetupModel(preview: true, previewPage: .apps)
        model.reviewRemoval()
        try await finishAction(model)
        model.handleFailure(NotesError("client_disconnect_failed", "Check the connection."))
        XCTAssertTrue(model.removalNeedsReview)
        XCTAssertTrue(model.removals.isEmpty)
        XCTAssertFalse(model.notesVerified)
        XCTAssertFalse(model.prepared)
        model.confirmRemoval()
        XCTAssertNil(model.alert)
        model.reviewRemoval()
        try await finishAction(model)
        XCTAssertFalse(model.removalNeedsReview)
        XCTAssertEqual(model.page, .uninstall)
        XCTAssertFalse(model.removals.isEmpty)
        model.back()
        XCTAssertEqual(model.page, .install)
    }

    func testBundledAppConnectionsStayRestrictedWithoutBackgroundService() {
        let app = URL(fileURLWithPath: "/Example/Notes CLI.app/Contents/Helpers/notescli")
        let standalone = URL(fileURLWithPath: "/Example/bin/notescli")
        XCTAssertEqual(MCPRoot.exposure(environment: [:], executable: app), .remote)
        XCTAssertEqual(MCPRoot.exposure(environment: ["NOTESCLI_CAPABILITY_HOST": "direct"], executable: app), .remote)
        XCTAssertEqual(MCPRoot.exposure(environment: [:], executable: standalone), .local)
        for key in ["NOTESCLI_MCP_REMOTE_SAFE", "NOTESCLI_HOST_ACTIVE"] {
            XCTAssertEqual(MCPRoot.exposure(environment: [key: "1"], executable: standalone), .remote)
        }
    }

    func testEditorLoginItemRequiresTheMatchingReadyProcess() {
        typealias Status = SetupOperations.EditorStatus
        XCTAssertEqual(Status.installed(runtime: .running, pid: 41, ready: 41), .enabled)
        XCTAssertEqual(Status.installed(runtime: .running, pid: 41, ready: 42), .stopped)
        XCTAssertEqual(Status.installed(runtime: .running, pid: nil, ready: nil), .stopped)
        XCTAssertEqual(Status.installed(runtime: .stopped(4), pid: nil, ready: nil), .needsAccessibility)
        for runtime in [EditorLoginRuntime.stopped(1), .unknown, .notLoaded, .starting] {
            let status = Status.installed(runtime: runtime, pid: nil, ready: nil)
            XCTAssertEqual(status, .stopped)
            XCTAssertTrue(status.hasLoginItem)
        }
        XCTAssertFalse(Status.unavailable.hasLoginItem)
        XCTAssertFalse(Status.off.hasLoginItem)
    }

    @MainActor func testEditorCanBeDisabledWithoutNotesAccessAndRevisitingSkipIsExplicit() async throws {
        let model = SetupModel(preview: true, flow: .terminal(needsAccess: true, offerEditor: true))
        model.checkAccess()
        try await finishAction(model)
        model.setUpEditor(enable: false)
        try await finishAction(model)
        model.navigate(.editor)
        for _ in 0..<2 {
            model.setUpEditor(enable: true)
            try await finishAction(model)
        }
        XCTAssertTrue(model.editorEnabled)
        model.navigate(.access)
        model.handleFailure(NotesError("host_not_ready", "Access turned off."))
        model.navigate(.editor)
        XCTAssertFalse(model.notesVerified)
        XCTAssertTrue(model.canDisableEditor)
        model.confirmDisableEditor()
        XCTAssertNotNil(model.alert)
        model.alert = nil
        model.disableEditor()
        try await finishAction(model)
        XCTAssertFalse(model.editorEnabled)
        XCTAssertFalse(model.canSetUpEditor)
    }

    @MainActor func testRecheckGrantedAccessAndOfferRepairOnlyForUnavailableHost() async throws {
        let model = SetupModel(preview: true, previewPage: .finish)
        model.navigate(.access)
        model.leftForSettings()
        model.returnedFromSettings()
        XCTAssertNotNil(model.busy)
        try await finishAction(model)
        model.handleFailure(NotesError("host_probe_unavailable", "Background service is off."))
        XCTAssertTrue(model.canRepair)
        model.repair()
        try await finishAction(model)
        XCTAssertEqual(model.page, .access)
        XCTAssertTrue(model.prepared)
        XCTAssertFalse(model.canRepair)
        XCTAssertFalse(model.notesVerified)
        model.navigate(.terminal)
        XCTAssertTrue(model.canShowCommand)
        model.handleFailure(NotesError("invalid_host_release", "The app changed."))
        XCTAssertEqual(model.accessIssue, .unverifiedApp)
        XCTAssertFalse(model.canRepair)
        model.navigate(.terminal)
        XCTAssertFalse(model.canShowCommand)
        XCTAssertTrue(model.terminalCommand.isEmpty)
        model.copyCommand()
        XCTAssertNil(model.copied)
        XCTAssertNil(model.notice)
    }

    func testHTTPReadOnlyCannotBeOverriddenBySavedWriteAccess() throws {
        let server = ["mcp", "serve", "--http"]
        let writable = MCPHTTPConfiguration(token: "sample", tailscaleHostname: "test.invalid", tailscaleIPs: [],
                                           readOnly: false, allowNative: true)
        var readOnly = writable
        readOnly.readOnly = true
        readOnly.allowNative = false
        for arguments in [["--read-only"] + server, server + ["--read-only"], ["mcp", "--read-only", "serve", "--http"]] {
            let command = try XCTUnwrap(NotesCLI.parseAsRoot(arguments) as? MCPServe)
            XCTAssertTrue(command.access(for: writable).readOnly)
            XCTAssertFalse(command.access(for: writable).native)
        }
        let command = try XCTUnwrap(NotesCLI.parseAsRoot(server) as? MCPServe)
        XCTAssertTrue(command.access(for: readOnly).readOnly)
        XCTAssertFalse(command.access(for: readOnly).native)
        XCTAssertFalse(command.access(for: writable).readOnly)
        XCTAssertTrue(command.access(for: writable).native)
    }

    func testSampleModeRejectsLiveServiceAndPermissionCommandsBeforeDispatch() throws {
        for operation in [["host", "install"], ["host", "restart"], ["host", "uninstall"], ["permissions"], ["permissions", "--only", "automation"]] {
            let parsed = try NotesCLI.parseAsRoot(["--backend", "fake"] + operation)
            let options = (parsed as? HostInstall)?.options ?? (parsed as? HostRestart)?.options
                ?? (parsed as? HostUninstall)?.options ?? (parsed as? Permissions)?.options
            let selected = try XCTUnwrap(options)
            XCTAssertThrowsError(try selected.requireDefaultBackend())
        }
        XCTAssertThrowsError(try NotesCLI.parseAsRoot(["--backend", "unknown", "setup"]))
    }

    func testLiveCanaryRequiresWritableDefaultBackend() throws {
        // Parse only, so a regression cannot run the live canary during tests.
        let canary = ["doctor", "--native", "--canary"]
        XCTAssertThrowsError(try NotesCLI.parseAsRoot(["--read-only"] + canary))
        XCTAssertThrowsError(try NotesCLI.parseAsRoot(canary + ["--read-only"]))
        XCTAssertThrowsError(try NotesCLI.parseAsRoot(["--backend", "fake"] + canary))
        XCTAssertThrowsError(try NotesCLI.parseAsRoot(canary + ["--backend", "unknown"]))
        XCTAssertNoThrow(try NotesCLI.parseAsRoot(canary + ["--backend", "default"]))
        XCTAssertNoThrow(try NotesCLI.parseAsRoot(["doctor", "--native", "--read-only"]))
    }

    func testWindowIsExplicitAndDoesNotOverrideCheckOnlyOrJSON() throws {
        for name in ["onboard", "setup"] {
            let command = try XCTUnwrap(NotesCLI.parseAsRoot(["--backend", "fake", name, "--window"]) as? Setup)
            XCTAssertTrue(command.window)
            XCTAssertEqual(command.options.backend, "fake")
            let launcher = try XCTUnwrap(NotesCLI.parseAsRoot([name, "--window", "--backend", "fake"]) as? Setup)
            XCTAssertEqual(launcher.options.backend, "fake")
            for flag in ["--check-only", "--skip-permission-guide", "--json"] {
                XCTAssertThrowsError(try NotesCLI.parseAsRoot([name, "--window", flag]))
            }
        }
        XCTAssertThrowsError(try NotesCLI.parseAsRoot(["onboard", "--window", "--backend", "unknown"]))
        XCTAssertFalse(OnboardingInteraction.isLocal(["SSH_CLIENT": "remote"]))
        XCTAssertFalse(OnboardingInteraction.isLocal(["NOTESCLI_HOST_ACTIVE": "1"]))
    }

    func testFolderGuidanceStartsAt27_3() {
        for (major, minor, expected) in [(14, 0, false), (27, 2, false), (27, 3, true), (27, 4, true), (28, 0, true)] {
            XCTAssertEqual(PermissionGuide.supportsFolderSelection(.init(majorVersion: major, minorVersion: minor, patchVersion: 9)), expected)
        }
        var commands: [[String]] = []
        var messages: [String] = []
        PermissionGuide.openNotesAccess(revealing: URL(fileURLWithPath: "/Applications/Notes CLI.app"), folderOnly: true,
                                        launch: { commands.append($0); return false }, show: { messages.append($0) })
        XCTAssertEqual(commands, [["x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"]])
        XCTAssertTrue(messages[0].contains("System Settings > Privacy & Security > Full Disk Access, click +"))
        XCTAssertTrue(messages[1].contains("/Applications/Notes CLI.app, then click Choose Folders"))
        XCTAssertTrue(messages[2].contains("Go to Folder"))
        XCTAssertEqual(messages[3], "~/Library/Group Containers/group.com.apple.notes")
        XCTAssertFalse(messages.contains { $0.contains("Turn on") || $0.contains("Drag") })
        messages.removeAll()
        PermissionGuide.openNotesAccess(revealing: nil, folderOnly: true, launch: { _ in true }, show: { messages.append($0) })
        XCTAssertTrue(messages.contains { $0.contains("/Applications/Notes CLI.app") })
        XCTAssertFalse(messages.contains { $0.contains("Terminal") })
    }

    func testCopyingFolderPathDoesNotVerifyAccessOrTouchClipboardInPreview() {
        MainActor.assumeIsolated {
            let model = SetupModel(preview: true, previewPage: .access)
            XCTAssertTrue(model.folderOnly)
            XCTAssertNil(model.permissionApp)
            let before = NSPasteboard.general.changeCount
            model.copy(PermissionGuide.notesFolder)
            XCTAssertNil(model.copied)
            XCTAssertTrue(model.notice?.contains("clipboard unchanged") == true)
            XCTAssertEqual(NSPasteboard.general.changeCount, before)
            XCTAssertFalse(model.notesVerified)
            XCTAssertFalse(model.canSetUpEditor)
            XCTAssertEqual(model.page, .access)
            model.back()
            XCTAssertEqual(model.page, .install)
            XCTAssertNil(model.copied)
            XCTAssertNil(model.notice)
        }
    }

    @MainActor func testCopyRetryClearsFailureWithoutChangingTheSystemClipboard() {
        let model = SetupModel(preview: false)
        model.page = .terminal
        model.copy("example") { _ in throw NotesError("clipboard_unavailable", "Unavailable") }
        XCTAssertNil(model.copied)
        XCTAssertTrue(model.notice?.contains("Try again") == true)
        model.copy("example") { XCTAssertEqual($0, "example") }
        XCTAssertEqual(model.copied, "example")
        XCTAssertNil(model.notice)
    }

    @MainActor private func finishAction(_ model: SetupModel) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while model.busy != nil && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertNil(model.busy)
        XCTAssertNil(model.alert)
    }

    @MainActor func testSetupAcceptsRegularApplicationLaunchedByFinder() throws {
        let app = NSApplication.shared
        let original = app.activationPolicy()
        defer { if original != .regular { app.setActivationPolicy(original) } }
        if original != .regular { XCTAssertTrue(app.setActivationPolicy(.regular)) }
        XCTAssertEqual(app.activationPolicy(), .regular)
        try SetupWindow.prepareApplication(app)
        XCTAssertEqual(app.activationPolicy(), .regular)
    }

    @MainActor func testTerminalAccessAndOptionalEditorStayInOneWindow() async throws {
        let app = NSApplication.shared
        let flow = SetupFlow.terminal(needsAccess: true, offerEditor: true)
        for enable in [false, true] {
            let model = SetupModel(preview: true, flow: flow)
            let existing = Set(app.windows.map(ObjectIdentifier.init))
            let setup = SetupWindow(model: model)
            defer { withExtendedLifetime(setup) {} }
            let windows = app.windows.filter { !existing.contains(ObjectIdentifier($0)) && $0.title == "Notes CLI Setup (Preview)" }
            XCTAssertEqual(windows.count, 1)
            let window = try XCTUnwrap(windows.first)
            XCTAssertFalse(window is NSPanel)
            let view = try XCTUnwrap(window.contentView)
            XCTAssertFalse(model.notesVerified)
            model.setUpEditor(enable: true)
            XCTAssertNil(model.busy)
            model.checkAccess()
            XCTAssertFalse(setup.windowShouldClose(window))
            XCTAssertEqual(setup.applicationShouldTerminate(app), .terminateCancel)
            try await finishAction(model)
            XCTAssertTrue(setup.windowShouldClose(window))
            XCTAssertEqual(setup.applicationShouldTerminate(app), .terminateNow)
            XCTAssertTrue(model.notesVerified)
            XCTAssertEqual(model.page, .editor)
            XCTAssertFalse(model.editorEnabled)
            model.openSettings()
            XCTAssertNil(model.notice)
            XCTAssertFalse(model.needsAccessibility)
            XCTAssertFalse(model.editorEnabled)
            model.setUpEditor(enable: enable)
            try await finishAction(model)
            if enable {
                XCTAssertEqual(model.page, .editor)
                XCTAssertTrue(model.needsAccessibility)
                model.openSettings()
                XCTAssertNotNil(model.notice)
                model.leftForSettings()
                model.returnedFromSettings()
                XCTAssertNil(model.busy)
                XCTAssertFalse(model.editorEnabled)
                model.setUpEditor(enable: true)
                try await finishAction(model)
            }
            XCTAssertEqual(model.page, .finish)
            XCTAssertEqual(model.editorEnabled, enable)
            XCTAssertTrue(model.apps.isEmpty)
            XCTAssertTrue(window.contentView === view)
            XCTAssertEqual(app.windows.filter { !existing.contains(ObjectIdentifier($0)) && $0.isVisible && $0 !== window }.count, 0)
        }
    }

    @MainActor func testDoneTargetsSetupWhenAnotherAppHasFocus() throws {
        final class CloseObserver: NSObject, NSWindowDelegate {
            var requested = false
            func windowShouldClose(_ sender: NSWindow) -> Bool {
                requested = true
                return false
            }
        }
        let app = NSApplication.shared
        let before = Set(app.windows.map(ObjectIdentifier.init))
        let setup = SetupWindow(model: SetupModel(preview: true, previewPage: .finish))
        defer { withExtendedLifetime(setup) {} }
        let window = try XCTUnwrap(app.windows.first { !before.contains(ObjectIdentifier($0)) && $0.title == "Notes CLI Setup (Preview)" })
        let view = try XCTUnwrap(window.contentView as? NSHostingView<SetupView>)
        let observer = CloseObserver()
        window.delegate = observer
        XCTAssertFalse(window.isKeyWindow)
        view.rootView.close()
        XCTAssertTrue(observer.requested)
    }

    @MainActor func testAccessLostDuringEditorOrConnectionRequiresAnotherCheck() async throws {
        let error = NotesError("host_not_ready", "Check Notes access again.")
        for flow in [SetupFlow.terminal(needsAccess: false, offerEditor: true), .installer] {
            let model = SetupModel(preview: true, previewPage: .editor, flow: flow)
            XCTAssertTrue(model.canSetUpEditor)
            model.handleFailure(error)
            XCTAssertEqual(model.page, .access)
            XCTAssertTrue(model.steps.contains(.access))
            XCTAssertFalse(model.notesVerified)
            XCTAssertFalse(model.canSetUpEditor)
            XCTAssertEqual(model.notice, error.message)
            model.returnedFromSettings()
            XCTAssertNil(model.busy)
            model.leftForSettings()
            model.returnedFromSettings()
            XCTAssertNotNil(model.busy)
            try await finishAction(model)
            XCTAssertTrue(model.notesVerified)
            XCTAssertEqual(model.page, .editor)
            model.returnedFromSettings()
            XCTAssertNil(model.busy)
            XCTAssertFalse(model.editorEnabled)
            model.handleFailure(NotesError("editor_running_unrecorded", "Couldn’t save your choice."))
            XCTAssertEqual(model.page, .finish)
            XCTAssertNotNil(model.notice)
            XCTAssertTrue(model.editorEnabled)
            XCTAssertFalse(model.canSetUpEditor)
            model.confirmDisableEditor()
            XCTAssertNotNil(model.alert)
            XCTAssertTrue(model.editorEnabled)
            model.alert = nil
            model.disableEditor()
            try await finishAction(model)
            XCTAssertFalse(model.editorEnabled)
        }
        let apps = SetupModel(preview: true, previewPage: .apps)
        apps.handleFailure(error)
        XCTAssertFalse(apps.notesVerified)
        XCTAssertEqual(apps.page, .access)
        apps.confirmConnections()
        XCTAssertNil(apps.busy)
        apps.checkAccess()
        try await finishAction(apps)
        XCTAssertTrue(apps.notesVerified)
        XCTAssertEqual(apps.page, .apps)
    }

    @MainActor func testUnverifiedOrUnavailableAppCannotReceivePermissionGuidance() async throws {
        for code in ["invalid_host_release", "invalid_host_signature", "editor_login_app_missing", "host_probe_unavailable"] {
            let invalid = code != "host_probe_unavailable"
            for page in [SetupModel.Page.editor, .apps, .access] {
                let model = SetupModel(preview: true, previewPage: page, previewFolderOnly: false)
                model.handleFailure(NotesError(code, "Failed check"))
                XCTAssertEqual(model.page, .access)
                XCTAssertEqual(model.accessIssue, invalid ? .unverifiedApp : .unavailable)
                XCTAssertEqual(model.showLoginItems, !invalid)
                XCTAssertFalse(model.notesVerified)
                XCTAssertFalse(model.canSetUpEditor)
                XCTAssertNil(model.permissionApp)
                XCTAssertFalse(model.verifiedPermissionTarget())
                model.openSettings()
                model.showSharedApp()
                XCTAssertNil(model.notice, "Neither permission shortcut should be available")
                model.checkAccess()
                try await finishAction(model)
                XCTAssertTrue(model.notesVerified)
                XCTAssertNil(model.accessIssue)
                XCTAssertEqual(model.page, page == .access ? .finish : page)
                XCTAssertFalse(model.editorEnabled)
            }
        }
        let guide = SetupModel(preview: true, flow: .accessibility)
        guide.handleFailure(NotesError("invalid_host_release", "App changed"))
        XCTAssertEqual(guide.page, .editor)
        XCTAssertEqual(guide.accessIssue, .unverifiedApp)
        guide.checkAccess()
        guide.openSettings()
        XCTAssertNil(guide.busy)
        XCTAssertNil(guide.notice)
    }

    @MainActor func testRemovalCancelAndFinderPreviewKeepSetupIntact() async throws {
        let model = SetupModel(preview: true, previewPage: .apps)
        model.selection = ["codex"]
        model.reviewRemoval()
        try await finishAction(model)
        XCTAssertEqual(model.page, .uninstall)
        model.back()
        XCTAssertTrue(model.notesVerified)
        XCTAssertEqual(model.page, .apps)
        XCTAssertEqual(model.selection, ["codex"])
        let removed = SetupModel(preview: true, previewPage: .removed)
        removed.showSharedApp()
        XCTAssertTrue(removed.notice?.contains("Finder closed") == true)
    }

    @MainActor func testInstallerOpensSearchAndKeepsAppsAndEditorOptional() async throws {
        let model = SetupModel(preview: true)
        model.prepare()
        try await finishAction(model)
        XCTAssertEqual(model.page, .access)
        XCTAssertFalse(model.notesVerified)
        model.checkAccess()
        try await finishAction(model)
        XCTAssertEqual(model.page, .finish)
        XCTAssertTrue(model.notesVerified)
        XCTAssertTrue(model.selection.isEmpty)
        model.navigate(.apps)
        XCTAssertEqual(model.page, .apps)
        model.confirmConnections()
        XCTAssertEqual(model.page, .finish)
        XCTAssertTrue(model.canSetUpEditor)
        model.page = .editor
        model.back()
        XCTAssertEqual(model.page, .finish)
        XCTAssertFalse(model.editorEnabled)
        model.back()
        try await finishAction(model)
        model.back()
        XCTAssertEqual(model.page, .access)
        XCTAssertFalse(model.notesVerified)
        XCTAssertFalse(model.canSetUpEditor)
    }

    @MainActor func testChangingSelectedAppsDoesNotTransferEditPermission() {
        let model = SetupModel(preview: true, previewPage: .apps)
        model.selection.insert("codex")
        model.choices = SetupChoices(mode: .advanced, readOnly: false)
        model.selection.insert("cursor")
        XCTAssertTrue(model.choices.readOnly)
        model.choices.readOnly = false
        model.selection.removeAll()
        model.selection.insert("cursor")
        XCTAssertTrue(model.choices.readOnly)
        XCTAssertEqual(model.choices.mode, .essential)
    }

    @MainActor func testReviewPreservesExistingAccessAndDisconnectWorksAfterRevocation() async throws {
        for readOnly in [false, true] {
            let model = SetupModel(preview: true, readOnly: readOnly, previewPage: .apps)
            let client = try XCTUnwrap(model.apps.first { $0.client == .codex })
            try model.operations.connect([client], choices: .init(mode: .standard, readOnly: false))
            model.scan()
            try await finishAction(model)
            let connected = try XCTUnwrap(model.apps.first(where: \.canDisconnect))
            model.select(connected)
            XCTAssertEqual(model.choices.mode, .standard)
            XCTAssertEqual(model.choices.readOnly, readOnly)
            XCTAssertTrue(model.revisingConnection)
            model.select(try XCTUnwrap(model.apps.first { $0.client == .cursor }))
            XCTAssertEqual(model.selection, [connected.id])
            model.navigate(.editor)
            XCTAssertTrue(model.selection.isEmpty)
            XCTAssertTrue(model.choices.readOnly)
            XCTAssertEqual(model.choices.mode, .essential)
            model.handleFailure(NotesError("host_not_ready", "Check again."))
            model.navigate(.apps)
            model.select(connected)
            XCTAssertTrue(model.selection.isEmpty)
            model.confirmDisconnect(connected)
            XCTAssertNotNil(model.alert)
            XCTAssertFalse(model.notesVerified)
            XCTAssertTrue(model.operations.apps().contains(connected), "Review alone must not disconnect the app")
        }
    }

    @MainActor func testExamplesNavigationAndMenusDoNotGrantAccess() async throws {
        let model = SetupModel(preview: true)
        XCTAssertTrue(model.sidebarVisible)
        model.sidebarVisible = false
        model.focusSearch()
        XCTAssertEqual(model.page, .search)
        model.query = "trips LAKE"
        XCTAssertEqual(model.results.map(\.title), ["Weekend hike"])
        model.samplesExpanded = false
        model.openSample(try XCTUnwrap(model.results.first))
        XCTAssertTrue(model.samplesExpanded)
        XCTAssertFalse(model.sidebarVisible)
        model.settingsExpanded = false
        model.navigate(.access)
        XCTAssertEqual(model.page, .install)
        XCTAssertTrue(model.settingsExpanded)
        XCTAssertFalse(model.prepared)
        model.prepare()
        try await finishAction(model)
        XCTAssertEqual(model.page, .access)
        model.example.toggleMissing()
        model.example.addExampleApp()
        model.example.pickExampleApp()
        model.example.toggleExample()
        XCTAssertTrue(model.example.enabledInExample)
        XCTAssertFalse(model.notesVerified)
        model.navigate(.editor)
        XCTAssertFalse(model.example.enabledInExample)
        model.setUpEditor(enable: true)
        XCTAssertFalse(model.editorEnabled)
        XCTAssertNil(model.busy)
        model.navigate(.help)
        model.reviewRemoval()
        try await finishAction(model)
        model.focusSearch()
        XCTAssertEqual(model.page, .uninstall)
        model.back()
        XCTAssertEqual(model.page, .help)
        XCTAssertFalse(model.notesVerified)
    }

    @MainActor func testOptionalEditorKeepsFourStepsAndCanBeTurnedOffInPreview() async throws {
        let model = SetupModel(preview: true, previewPage: .finish)
        let steps = model.steps
        model.page = .editor
        XCTAssertEqual(model.steps, steps)
        for _ in 0..<2 {
            model.setUpEditor(enable: true)
            try await finishAction(model)
        }
        XCTAssertEqual(model.page, .finish)
        XCTAssertEqual(model.steps, steps)
        XCTAssertTrue(model.editorEnabled)
        model.disableEditor()
        try await finishAction(model)
        XCTAssertTrue(model.canSetUpEditor)
        let operations = SetupOperations(preview: true)
        XCTAssertEqual(operations.editorStatus(readOnly: true), .unavailable)
        XCTAssertThrowsError(try operations.disableEditor(readOnly: true))
        try operations.disableEditor(readOnly: false, disable: { XCTFail() }, save: { XCTFail() })
    }

    func testClientsRequireConsentAndDefaultToReadOnly() throws {
        let operations = SetupOperations(preview: true)
        let choices = SetupChoices()
        XCTAssertTrue(choices.readOnly)
        XCTAssertEqual(choices.arguments(for: .codex), ["mcp", "install", "--client", "codex", "--mode", "essential", "--read-only"])
        XCTAssertEqual(SetupChoices(mode: .standard, readOnly: false).arguments(for: .cursor),
                       ["mcp", "install", "--client", "cursor", "--mode", "standard"])
        XCTAssertEqual(SetupChoices(mode: .advanced).arguments(for: .vscode).suffix(3), ["--mode", "advanced", "--read-only"])
        XCTAssertEqual(SetupOperations.helper.path, "/Applications/Notes CLI.app/Contents/Helpers/notescli")
        XCTAssertThrowsError(try operations.connect([], choices: choices))
        for client in [MCPClient.all, .tailscale] {
            XCTAssertThrowsError(try operations.connect([SetupApp(client: client, connection: .available)], choices: choices))
        }
        for state in [SetupApp.Connection.managedElsewhere, .unreadable, .missing] {
            XCTAssertThrowsError(try operations.connect([SetupApp(client: .codex, connection: state)], choices: choices))
        }
        MainActor.assumeIsolated {
            let model = SetupModel(preview: true, previewPage: .apps)
            XCTAssertTrue(model.terminalCommand.hasSuffix(" list --limit 5 --backend fake"))
            XCTAssertTrue(model.selection.isEmpty)
            model.selection.insert("codex")
            model.confirmConnections()
            XCTAssertNotNil(model.alert)
            XCTAssertNil(model.busy)
            XCTAssertEqual(model.page, .apps)
        }
    }

    func testInstalledHelperArgumentsReachTheClientInstaller() throws {
        for client in MCPClient.concrete {
            for mode in MCPToolMode.allCases {
                for readOnly in [false, true] {
                    let args = SetupChoices(mode: mode, readOnly: readOnly).arguments(for: client)
                    let install = try XCTUnwrap(NotesCLI.parseAsRoot(args) as? MCPInstall)
                    XCTAssertEqual(install.client, client)
                    XCTAssertEqual(install.toolOptions.mode, mode)
                    XCTAssertEqual(install.options.readOnly, readOnly)
                    XCTAssertFalse(NotesCLI.shouldUseCapabilityHost(arguments: args, environment: ["NOTESCLI_CAPABILITY_HOST": "force"]))
                }
            }
        }
    }

    func testUnownedOrModifiedEntriesAreNeverSelectable() {
        let entry = MCPEntryOwnership(format: "json", canonicalValue: "original")
        let edited = MCPEntryOwnership(format: "json", canonicalValue: "edited")
        var record = MCPInstallRecord(client: "cursor", readOnly: true, allowNative: false, entry: entry)
        XCTAssertEqual(SetupApp.connection(entry: nil, record: nil), .available)
        XCTAssertEqual(SetupApp.connection(entry: entry, record: record), .connected(readOnly: true, mode: .advanced))
        record.mode = "standard"
        XCTAssertEqual(SetupApp.connection(entry: entry, record: record), .connected(readOnly: true, mode: .standard))
        XCTAssertFalse(SetupApp.connection(entry: edited, record: record).selectable)
        XCTAssertFalse(SetupApp.connection(entry: entry, record: nil).selectable)
        record.entry = nil
        XCTAssertFalse(SetupApp.connection(entry: entry, record: record).selectable)
    }

    func testPreviewSimulatesSetupAndRequiresCurrentRemovalPlan() throws {
        let operations = SetupOperations(preview: true)
        XCTAssertFalse(try operations.prepare())
        XCTAssertTrue(try operations.checkAccess())
        XCTAssertEqual(operations.apps().map(\.client), MCPClient.concrete)
        let before = try operations.reviewRemoval()
        XCTAssertFalse(before.contains { $0.kind == "mcp_client" })
        let clients = operations.apps().filter { $0.connection.selectable }
        try operations.connect(clients, choices: SetupChoices())
        let reviewed = try operations.reviewRemoval()
        XCTAssertEqual(reviewed.filter { $0.kind == "mcp_client" }.map(\.target), clients.map(\.id))
        XCTAssertThrowsError(try operations.uninstall(reviewed: before))
        let result = try operations.uninstall(reviewed: reviewed)
        XCTAssertEqual(result.map(\.status), Array(repeating: "removed", count: clients.count) + ["removed", "kept_shared", "removed"])
        XCTAssertEqual(try operations.reviewRemoval(), before)
    }

    func testRendersSetupPages() throws {
        let output = ProcessInfo.processInfo.environment["NOTESCLI_SETUP_SCREENSHOT_DIR"]
        let appearance = ProcessInfo.processInfo.environment["NOTESCLI_SETUP_APPEARANCE"]
        try MainActor.assumeIsolated {
            let size = ProcessInfo.processInfo.environment["NOTESCLI_SETUP_SMALL"] == "1" ? SetupView.minimum : SetupView.size
            _ = NSApplication.shared
            let pages = SetupModel.Page.steps + [.uninstall, .removed, .editor, .search, .help]
            let approval = SetupModel(preview: true)
            approval.handleFailure(NotesError("host_approval_required", "Allow the background app."))
            let denied = SetupModel(preview: true, previewPage: .access)
            denied.handleFailure(NotesError("host_probe_unavailable", "Notes CLI didn’t respond. Check Login Items & Extensions in System Settings, then try again."))
            let unverified = SetupModel(preview: true, previewPage: .editor)
            unverified.handleFailure(NotesError("invalid_host_release", "App changed"))
            let selected = SetupModel(preview: true, previewPage: .apps)
            selected.selection = ["codex"]
            let editable = SetupModel(preview: true, previewPage: .apps)
            editable.selection = ["codex", "cursor"]
            editable.choices = SetupChoices(mode: .standard, readOnly: false)
            let advanced = SetupModel(preview: true, previewPage: .apps)
            advanced.selection = ["codex"]
            advanced.choices = SetupChoices(mode: .advanced, readOnly: false)
            let connected = SetupModel(preview: true, previewPage: .apps)
            try connected.operations.connect(connected.apps.filter { $0.client == .codex }, choices: SetupChoices())
            try connected.operations.connect(connected.apps.filter { $0.client == .cursor }, choices: .init(mode: .advanced, readOnly: false))
            connected.apps = connected.operations.apps()
            let missing = SetupModel(preview: true, previewPage: .access, previewFolderOnly: false)
            missing.example.toggleMissing()
            let picker = SetupModel(preview: true, previewPage: .access, previewFolderOnly: false)
            picker.example.addExampleApp()
            let exampleOn = SetupModel(preview: true, previewPage: .access, previewFolderOnly: false)
            exampleOn.example.toggleExample()
            let filtered = SetupModel(preview: true, previewPage: .search)
            filtered.query = "lake"
            let noResults = SetupModel(preview: true, previewPage: .search)
            noResults.query = "coffee"
            let terminal = SetupModel(preview: true, previewPage: .terminal)
            terminal.ranExample = true
            let collapsed = SetupModel(preview: true, previewPage: .search)
            collapsed.settingsExpanded = false
            collapsed.samplesExpanded = false
            let hidden = SetupModel(preview: true, previewPage: .access, previewFolderOnly: false)
            hidden.sidebarVisible = false
            let summary = SetupModel(preview: true, previewPage: .finish)
            summary.navigate(.access)
            let partial = SetupModel(preview: true, previewPage: .removed)
            partial.removals.append(SetupRemoval(kind: "mcp_client", target: "claude-code", status: "kept_custom_profile"))
            let retry = SetupModel(preview: true, previewPage: .uninstall)
            retry.handleFailure(NotesError("client_disconnect_failed", "Check the connection and try again."))
            let notes = ExampleNote.examples.map { note in
                let model = SetupModel(preview: true)
                model.openSample(note)
                return ("note-\(note.id)", model)
            }
            XCTAssertTrue(approval.showLoginItems)
            XCTAssertTrue(denied.showLoginItems)
            XCTAssertFalse(denied.notesVerified)
            let examples = pages.map { ($0.rawValue, SetupModel(preview: true, previewPage: $0)) } + notes + [
                ("full-disk", SetupModel(preview: true, previewPage: .access, previewFolderOnly: false)),
                ("selected", selected), ("editable", editable), ("advanced", advanced),
                ("terminal", SetupModel(preview: true, flow: .terminal(needsAccess: true, offerEditor: true))),
                ("terminal-editor", SetupModel(preview: true, flow: .terminal(needsAccess: false, offerEditor: true))),
                ("accessibility", SetupModel(preview: true, flow: .accessibility)),
                ("approval", approval), ("unavailable", denied), ("unverified", unverified),
                ("missing", missing), ("picker", picker), ("on", exampleOn), ("filtered", filtered),
                ("empty", noResults), ("commands", terminal), ("connected", connected), ("summary", summary),
                ("collapsed", collapsed), ("hidden", hidden), ("remaining", partial), ("retry", retry),
            ]
            XCTAssertEqual(Set(examples.map(\.0)).count, examples.count)
            XCTAssertNotNil(Artwork.day)
            XCTAssertNotNil(Artwork.dusk)
            for (name, model) in examples {
                XCTAssertEqual(model.folderOnly, !["full-disk", "missing", "picker", "on", "hidden"].contains(name))
                let view = NSHostingView(rootView: SetupView(model: model, close: {}))
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                      backing: .buffered, defer: false)
                if let appearance {
                    model.dark = appearance == "dark"
                    window.appearance = NSAppearance(named: appearance == "light" ? .aqua : .darkAqua)
                }
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                XCTAssertEqual(view.bounds.size, size)
                if let output {
                    let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try data.write(to: URL(fileURLWithPath: output).appendingPathComponent("Setup-\(name).png"))
                }
            }
        }
    }
}
