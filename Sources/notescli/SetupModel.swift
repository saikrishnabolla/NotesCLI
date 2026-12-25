import AppKit
import NotesCore
import NotesHost
import NotesMCP
import ServiceManagement
import SwiftUI

@MainActor @Observable
final class SetupModel {
    enum AccessIssue { case unverifiedApp, unavailable }

    enum Page: String {
        case install, access, editor, apps, finish, uninstall, removed, search, sample, terminal, help

        static let steps: [Page] = [.install, .access, .apps, .finish]
        var label: String {
            switch self {
            case .install, .access: "Notes access"
            case .editor: "Editor"
            case .apps: "Connected apps"
            case .finish, .search: "Search notes"
            case .sample: "Sample notes"
            case .terminal: "Terminal"
            case .help: "Help"
            case .uninstall, .removed: "Uninstall"
            }
        }
    }

    let operations: SetupOperations
    let flow: SetupFlow
    let folderOnly: Bool
    let readOnly: Bool
    let icon: NSImage?
    let existingApp: Bool
    var sidebarVisible = true
    var settingsExpanded = true
    var samplesExpanded = true
    var dark: Bool?
    var example = PermissionExample()
    var sample = ExampleNote.examples[0]
    var tasks = [0: Set([0]), 1: Set([1, 2]), 2: Set([0])]
    var query = ""
    var results: [ExampleNote] { ExampleNote.examples.filter { $0.matches(query) } }
    var liveQuery = "" {
        didSet { if oldValue != liveQuery { liveResults = nil } }
    }
    private(set) var liveResults: [NoteSummary]?
    var searchFocus = 0
    var command = 0
    var ranExample = false
    var demoFormat: Int?
    private(set) var prepared = false
    private var resumeApps = false
    var page = Page.install {
        didSet {
            notice = nil
            copied = nil
            checkOnReturn = false
            example = PermissionExample()
            if page != .finish && page != .search { liveQuery = ""; liveResults = nil }
            if [.access, .install, .apps, .editor, .terminal].contains(page) { settingsExpanded = true }
            if page == .sample { samplesExpanded = true }
        }
    }
    private(set) var notesVerified = false
    private(set) var accessIssue: AccessIssue?
    private(set) var offerEditor = false
    private(set) var editorStatus: SetupOperations.EditorStatus = .off
    var editorEnabled: Bool { editorStatus == .enabled }
    var canDisableEditor: Bool { editorStatus.hasLoginItem && !readOnly && accessIssue != .unverifiedApp }
    private(set) var needsAccessibility = false
    private var resumeEditor = false
    private(set) var showLoginItems = false
    private(set) var notice: String?
    private var checkOnReturn = false
    var apps: [SetupApp] = []
    var selection = Set<String>() {
        didSet {
            if selection.isEmpty { choices = SetupChoices() }
            else if !selection.isSubset(of: oldValue) { choices.readOnly = true }
        }
    }
    var choices = SetupChoices()
    var removals: [SetupRemoval] = []
    private(set) var removalNeedsReview = false
    var busy: String?
    var alert: Alert?
    private(set) var copied: String?
    private var previousPage = Page.install

    init(preview: Bool, readOnly: Bool = false, previewPage: Page? = nil, flow: SetupFlow = .installer,
         previewFolderOnly: Bool = true) {
        operations = SetupOperations(preview: preview)
        self.flow = flow
        self.readOnly = readOnly
        folderOnly = preview ? previewFolderOnly : PermissionGuide.supportsFolderSelection()
        existingApp = preview || FileManager.default.fileExists(atPath: CapabilityHostPaths.sharedApp.path)
        icon = Self.loadIcon(preview: preview)
        switch flow {
        case .accessibility: page = .editor; needsAccessibility = true
        case .terminal(let needsAccess, let editor):
            notesVerified = !needsAccess
            offerEditor = editor && !readOnly
            page = needsAccess ? .access : (offerEditor ? .editor : .finish)
        case .installer: break
        }
        if preview, flow == .installer, let previewPage {
            page = previewPage
            notesVerified = [.apps, .editor, .finish].contains(page)
            offerEditor = notesVerified && !readOnly
            apps = operations.apps()
            if page == .uninstall || page == .removed {
                removals = (try? operations.reviewRemoval()) ?? []
                if page == .removed { removals = (try? operations.uninstall(reviewed: removals)) ?? [] }
            }
        }
        prepared = page != .install && page != .removed
    }

    var steps: [Page] {
        switch flow {
        case .installer: return Page.steps
        case .terminal(let needsAccess, _):
            return (needsAccess || !notesVerified ? [.access] : []) + (offerEditor ? [.editor] : []) + [.finish]
        case .accessibility: return [.editor]
        }
    }

    var canSetUpEditor: Bool {
        notesVerified && offerEditor && !readOnly && flow != .accessibility && !editorEnabled
    }

    var canNavigate: Bool { busy == nil && alert == nil && page != .removed && page != .uninstall }
    var canRemove: Bool { flow == .installer && canNavigate && accessIssue != .unverifiedApp }
    var canScanApps: Bool { flow == .installer && prepared && accessIssue != .unverifiedApp }
    var useLiveSearch: Bool { notesVerified && !operations.preview }
    var canRepair: Bool { flow == .installer && page == .access && showLoginItems && accessIssue == .unavailable }
    var canShowCommand: Bool { accessIssue == nil && (operations.preview || prepared) }

    func navigate(_ destination: Page) {
        guard canNavigate, ![.install, .removed, .uninstall, .finish, .sample].contains(destination) else { return }
        if flow != .installer {
            guard steps.contains(destination) || destination == .help || (destination == .search && notesVerified) else { return }
        }
        if page == .apps && destination != .apps { selection = [] }
        let next = destination == .access && !prepared ? Page.install : destination
        if page != next { page = next }
        if next == .apps && canScanApps && apps.isEmpty { scan() }
        if next == .editor && flow == .installer && !operations.preview && !readOnly && accessIssue != .unverifiedApp {
            perform("Checking the editor…", { operations in
                try SetupOperations.verifyLauncher()
                return operations.editorStatus(readOnly: false)
            }, then: updateEditorStatus)
        }
    }

    func openSample(_ note: ExampleNote) {
        guard canNavigate, flow == .installer, ExampleNote.examples.contains(where: { $0.id == note.id }) else { return }
        if page == .apps { selection = [] }
        sample = note
        page = .sample
    }

    func focusSearch() {
        guard canNavigate, flow == .installer else { return }
        navigate(.search)
        searchFocus += 1
    }

    var permissionApp: URL? {
        guard !operations.preview, accessIssue == nil,
              (page == .editor && needsAccessibility) || (page == .access && !folderOnly) else { return nil }
        return flow == .accessibility ? CapabilityHostPaths.app : CapabilityHostPaths.sharedApp
    }

    // An app may have been replaced while the window was open. Check again
    // before helping a user grant it access, including when a drag begins.
    func verifiedPermissionTarget() -> Bool {
        guard accessIssue == nil, !operations.preview else { return false }
        let valid = flow == .accessibility ? (try? PermissionGuide.usesEditorApp(at: CapabilityHostPaths.app)) == true
                                          : SetupOperations.verifyInstallation()
        if !valid { handleFailure(NotesError("invalid_host_release", "Couldn’t verify Notes CLI.app.")) }
        return valid
    }

    private static func loadIcon(preview: Bool) -> NSImage? {
        let source = preview ? Bundle.main.executableURL.flatMap(SetupOperations.embeddedApp)
                             : HostInstallation.sourceApp
        if let source, let icon = NSImage(contentsOf: source.appendingPathComponent("Contents/Resources/AppIcon.icns")) {
            return icon
        }
        #if DEBUG
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return NSImage(contentsOf: root.appendingPathComponent("packaging/macos/AppIcon.png"))
        #else
        return nil
        #endif
    }

    var selected: [SetupApp] { apps.filter { selection.contains($0.id) } }
    var selectedNames: String { selected.map(\.client.label).formatted(.list(type: .and)) }
    var revisingConnection: Bool { selected.contains { if case .connected = $0.connection { true } else { false } } }

    func select(_ app: SetupApp) {
        guard flow == .installer, page == .apps, notesVerified, canNavigate, apps.contains(app) else { return }
        notice = nil
        switch app.connection {
        case .connected(let wasReadOnly, let mode) where selection.isEmpty:
            selection = [app.id]
            choices = SetupChoices(mode: mode, readOnly: readOnly || wasReadOnly)
        case .available where !revisingConnection:
            if !selection.insert(app.id).inserted { selection.remove(app.id) }
        default: break
        }
    }

    var terminalCommand: String {
        guard canShowCommand else { return "" }
        let bundled = Bundle.main.executableURL.flatMap { $0.lastPathComponent == "notescli" ? $0 : nil }
        let executable = operations.preview ? bundled ?? SetupOperations.helper : SetupOperations.helper
        let quoted = executable.path.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(quoted)' \(TerminalPane.examples[command].1)" + (operations.preview ? " --backend fake" : "")
    }

    func copyCommand() {
        guard page == .terminal, canShowCommand, canNavigate else { return }
        guard operations.preview || verifiedPermissionTarget() else { return }
        copy(terminalCommand)
    }

    func resumeIfNeeded() {
        // Reopening from Applications can resume an existing setup. A first launch
        // always waits for Start Notes CLI before registering anything at login.
        guard !operations.preview, flow == .installer, page == .install,
              Bundle.main.executableURL?.resolvingSymlinksInPath().path == SetupOperations.helper.path,
              let state = try? OnboardingStore.load(), state.steps["host-ready"] == "complete",
              !FileManager.default.fileExists(atPath: CapabilityHostPaths.launchAgent.path),
              HostInstallation.isInstalledInSharedApplications else { return }
        prepared = true
        page = .access
        perform("Checking access…", { try $0.checkAccess() }) { ready in
            if ready { self.accessConfirmed() }
        }
    }

    func prepare() {
        guard flow == .installer, page == .install else { return }
        let readOnly = readOnly
        perform("Setting up Notes CLI…", { try $0.prepare(readOnly: readOnly) }) { ready in
            self.accessIssue = nil
            self.prepared = true
            self.showLoginItems = false
            if ready { self.accessConfirmed() }
            else { self.page = .access }
        }
    }

    func repair() {
        guard canRepair, canNavigate else { return }
        prepared = false
        showLoginItems = false
        accessIssue = nil
        page = .install
        prepare()
    }

    func checkAccess() {
        guard page == .access, prepared, flow != .accessibility else { return }
        checkOnReturn = false
        perform("Checking access…", { try $0.checkAccess() }) { ready in
            self.accessIssue = nil
            self.showLoginItems = false
            self.example = PermissionExample()
            if ready { self.accessConfirmed() }
            else {
                self.notesVerified = false
                self.notice = self.folderOnly ? "Access is still off. Select the group.com.apple.notes folder and try again." : "Access is still off. Turn on the copy of Notes CLI in Applications. If macOS asks, quit and reopen Notes CLI."
            }
        }
    }

    private func accessConfirmed() {
        notesVerified = true
        if resumeEditor, canSetUpEditor { resumeEditor = false; page = .editor }
        else if flow == .installer {
            scan(destination: resumeApps ? .apps : .finish)
            resumeApps = false
        }
        else { page = canSetUpEditor ? .editor : .finish }
    }

    func setUpEditor(enable: Bool) {
        guard page == .editor, canSetUpEditor else { return }
        let readOnly = readOnly, explicit = flow == .installer || enable, retry = needsAccessibility
        let restart = editorStatus.hasLoginItem
        if restart && !enable { needsAccessibility = false; return }
        perform(enable ? "Starting the editor…" : "Saving your choice…", {
            try $0.setUpEditor(enable: enable, readOnly: readOnly, explicit: explicit, retry: retry, restart: restart)
        }) { choice in
            if choice == .pending {
                self.needsAccessibility = true
                self.example = PermissionExample()
                if retry { self.notice = "The editor still needs Accessibility access. Check that you turned on Notes CLI, then try again." }
                return
            }
            self.needsAccessibility = false
            self.editorStatus = choice == .enabled ? .enabled : .off
            self.page = .finish
            self.notice = self.editorEnabled ? (self.operations.preview ? "Editor enabled in preview only." : "The editor is on and will start when you log in.") : "The editor is off."
        }
    }

    func scan(destination: Page = .apps) {
        guard canScanApps, notesVerified || (page == .apps && destination == .apps) else { return }
        let readOnly = readOnly
        perform("Looking for apps…", { ($0.apps(), $0.editorStatus(readOnly: readOnly)) }) { apps, editor in
            self.apps = apps
            self.updateEditorStatus(editor)
            self.selection = []
            self.page = destination
        }
    }

    private func updateEditorStatus(_ status: SetupOperations.EditorStatus) {
        offerEditor = status != .unavailable
        if !operations.preview { editorStatus = status }
        if editorEnabled { needsAccessibility = false }
    }

    func confirmDisableEditor() {
        guard [.finish, .editor].contains(page), canDisableEditor else { return }
        alert = Alert(title: Text("Turn off the editor?"),
                      message: Text("This stops the editor and removes it from login items. Your notes, editor settings and macOS permissions stay as they are."),
                      primaryButton: .cancel(), secondaryButton: .default(Text("Turn Off Editor")) { self.disableEditor() })
    }

    func disableEditor() {
        guard [.finish, .editor].contains(page), canDisableEditor else { return }
        let readOnly = readOnly
        perform("Stopping the editor…", { try $0.disableEditor(readOnly: readOnly) }) {
            self.editorStatus = .off
            self.needsAccessibility = false
            self.notice = self.operations.preview ? "Editor preview stopped. Your login items are unchanged." : "The editor is off."
        }
    }

    func confirmConnections() {
        guard flow == .installer, page == .apps, notesVerified, canNavigate else { return }
        guard !selection.isEmpty else { page = .finish; return }
        let clients = selected
        guard clients.count == selection.count, clients.allSatisfy({ $0.connection.selectable }),
              !revisingConnection || clients.count == 1 else { return }
        let names = selectedNames
        let revising = revisingConnection
        let settings = SetupChoices(mode: choices.mode, readOnly: readOnly || choices.readOnly)
        let details = "With \(settings.mode.rawValue.capitalized) tools, \(names) can \(settings.accessDescription). Apps may send note content to their providers."
        alert = Alert(title: Text(revising ? "Change access for \(names)?" : "Connect \(names)?"),
                      message: Text(details + (operations.preview ? " This preview won’t change your Mac." : "")), primaryButton: .cancel(),
                      secondaryButton: .default(Text(revising ? "Save Changes" : "Connect")) {
            guard self.page == .apps, self.notesVerified, self.selected == clients else { return }
            self.perform("Saving access…", { operations in
                try operations.connect(clients, choices: settings)
                return operations.apps()
            }) { updated in
                self.apps = updated
                self.selection = []
                self.notice = self.operations.preview ? "Changed access for \(names) in the preview only." : "Reopen \(names) to use the new settings."
            }
        })
    }

    func confirmDisconnect(_ app: SetupApp) {
        guard canScanApps, page == .apps, canNavigate, selection.isEmpty, apps.contains(app), app.canDisconnect else { return }
        let name = app.client.label
        alert = Alert(title: Text("Disconnect \(name)?"),
                      message: Text(operations.preview ? "This only changes the preview." : "Reopen \(name) to end its access through Notes CLI. Your Apple Notes stay in place."),
                      primaryButton: .cancel(), secondaryButton: .destructive(Text("Disconnect")) {
            guard self.page == .apps, self.canScanApps, self.apps.contains(app) else { return }
            self.perform("Disconnecting \(name)…", { try $0.disconnect(app) }) { updated in
                self.apps = updated
                self.notice = self.operations.preview ? "Disconnected \(name) in the preview only." : "Reopen \(name) to finish disconnecting it."
            }
        })
    }

    func reviewRemoval() {
        guard canRemove || (page == .uninstall && removalNeedsReview && busy == nil && alert == nil) else { return }
        perform("Checking what to remove…", { try $0.reviewRemoval() }) { items in
            self.removals = items
            self.removalNeedsReview = false
            if self.page != .uninstall { self.previousPage = self.page }
            self.page = .uninstall
        }
    }

    func confirmRemoval() {
        guard flow == .installer, page == .uninstall, !removalNeedsReview,
              removals.contains(where: { $0.status == "would_remove" }) else { return }
        let reviewed = removals
        let remaining = reviewed.contains(where: \.connectionMayRemain)
        alert = Alert(title: Text("Uninstall Notes CLI for this user?"),
                      message: Text("This removes only the items marked Remove. Your Apple Notes stay in place." + (remaining ? " Some app connections may still work. Check those apps after uninstalling." : "")),
                      primaryButton: .cancel(), secondaryButton: .destructive(Text("Uninstall")) {
            self.perform("Uninstalling…", { try $0.uninstall(reviewed: reviewed) }) { items in
                self.removals = items
                self.notesVerified = false
                self.editorStatus = .off
                self.prepared = false
                self.selection = []
                self.apps = []
                self.page = .removed
            }
        })
    }

    func back() {
        guard flow == .installer else { return }
        if page == .uninstall { page = previousPage }
        else if page == .editor { needsAccessibility = false; page = .finish }
        else if page == .finish { scan() }
        else if page == .apps { notesVerified = false; page = .access }
        else { resumeEditor = false; needsAccessibility = false; accessIssue = nil; page = .install }
    }

    func copy(_ value: String, write: (String) throws -> Void = {
        try ClipboardCopy.requireLocalSession()
        try ClipboardCopy.write($0)
    }) {
        guard !operations.preview else { notice = "This preview leaves your clipboard unchanged."; return }
        do {
            try write(value)
            notice = nil
            copied = value
        } catch {
            copied = nil
            notice = page == .terminal ? "Couldn’t copy the command. Try again in a local Mac session." : "Couldn’t copy the text. Select it and press Command-C."
        }
    }

    func openSettings() {
        guard accessIssue == nil, !showLoginItems, page == .access || (page == .editor && needsAccessibility) else { return }
        if operations.preview {
            notice = "This preview leaves System Settings closed."
        } else if !verifiedPermissionTarget() {
            return
        } else if PermissionGuide.openSettings(accessibility: page == .editor) {
            notice = nil
            leftForSettings()
        } else {
            notice = "Open System Settings manually and choose Privacy & Security > \(page == .editor ? "Accessibility" : "Full Disk Access")."
        }
    }

    func openLoginItems() {
        guard showLoginItems, [.install, .access].contains(page), accessIssue != .unverifiedApp else { return }
        guard !operations.preview else { notice = "This preview leaves System Settings closed."; return }
        SMAppService.openSystemSettingsLoginItems()
    }

    func leftForSettings() {
        checkOnReturn = page == .access && accessIssue == nil && !showLoginItems
    }

    func returnedFromSettings() {
        guard checkOnReturn, page == .access, busy == nil else { return }
        checkAccess()
    }

    func showSharedApp() {
        guard page == .removed || accessIssue == nil else { return }
        guard !operations.preview else { notice = "This preview leaves Finder closed."; return }
        guard page == .removed || verifiedPermissionTarget() else { return }
        NSWorkspace.shared.activateFileViewerSelecting([permissionApp ?? CapabilityHostPaths.sharedApp])
    }

    private var search: Process?

    func searchNotes() {
        guard [.finish, .search].contains(page), useLiveSearch, canNavigate else { return }
        let query = liveQuery
        liveResults = nil
        perform("Searching Apple Notes…", { operations in
            let data = try SetupSearch.run(SetupSearch.arguments(for: query), preview: operations.preview)
            return try PaletteClient.catalog(data).filter { !$0.isDeleted }
        }) { notes in
            if self.liveQuery == query { self.liveResults = notes }
        }
    }

    func openNote(_ note: NoteSummary) {
        guard [.finish, .search].contains(page), useLiveSearch, canNavigate, liveResults?.contains(note) == true else { return }
        let arguments = ["open", "--read-only", "--json", "--backend", "default", "--", PaletteClient.reference(to: note)]
        perform("Opening Apple Notes…", { operations in
            _ = try SetupSearch.run(arguments, preview: operations.preview)
        }) {}
    }

    func openSearch() {
        guard [.finish, .search].contains(page), useLiveSearch else { return }
        if let search, search.isRunning {
            NSRunningApplication(processIdentifier: search.processIdentifier)?.activate()
            return
        }
        perform("Checking access…", { _ in try SetupOperations.installedAccess() }) { ready in
            guard ready else {
                self.handleFailure(NotesError("host_not_ready", "Check Notes access again to start a search."))
                return
            }
            let process = Process()
            process.executableURL = SetupOperations.helper
            process.arguments = ["palette", "--read-only"]
            process.standardInput = FileHandle.nullDevice
            do { try process.run(); self.search = process }
            catch { self.notice = "Couldn’t open search. Reopen Notes CLI from Applications." }
        }
    }

    private func message(_ title: String, _ text: String) {
        alert = Alert(title: Text(title), message: Text(text), dismissButton: .default(Text("OK")))
    }

    private func perform<Result: Sendable>(_ label: String, _ work: @escaping @Sendable (SetupOperations) throws -> Result,
                                            then: @escaping (Result) -> Void) {
        guard busy == nil else { return }
        busy = label
        copied = nil
        notice = nil
        let operations = self.operations
        Task {
            let result = await Task.detached { try work(operations) }.result
            busy = nil
            switch result {
            case .success(let value): then(value)
            case .failure(let error): handleFailure(error)
            }
        }
    }

    func handleFailure(_ error: Error) {
        let problem = error as? NotesError
        if page == .uninstall {
            removalNeedsReview = true
            removals = []
            // Some items may already be gone. Don't reuse the old review or app states.
            apps = []
            selection = []
            notesVerified = false
            prepared = false
            editorStatus = .off
            previousPage = .install
            notice = problem?.message ?? "Check that you can open the app settings and try again."
            return
        }
        if let code = problem?.code, [.install, .access, .apps, .editor, .finish, .search, .terminal].contains(page),
           ["host_not_ready", "host_probe_unavailable", "invalid_host_signature", "invalid_host_release", "editor_login_app_missing"].contains(code) {
            if page == .install && code == "host_probe_unavailable" { showLoginItems = true; return }
            if page != .access { resumeEditor = page == .editor; resumeApps = page == .apps }
            notesVerified = false
            selection = []
            showLoginItems = false
            if flow != .accessibility { page = .access }
            switch code {
            case "host_not_ready": accessIssue = nil; notice = problem?.message
            case "host_probe_unavailable": accessIssue = .unavailable; showLoginItems = true
            default: accessIssue = .unverifiedApp
            }
            return
        }
        if problem?.code == "editor_running_unrecorded", page == .editor {
            editorStatus = .enabled
            needsAccessibility = false
            page = .finish
            notice = problem?.message
            return
        }
        if problem?.code == "editor_stopped_unrecorded", [.editor, .finish].contains(page) {
            editorStatus = .off
            notice = problem?.message
            return
        }
        if problem?.code == "automation_denied" {
            message("Allow Notes Automation", problem?.message ?? "")
            return
        }
        // Earlier choices may already have succeeded in a multi-app install.
        if page == .apps { scan() }
        let detail = problem.map { [$0.message, $0.hint].compactMap { $0 }.joined(separator: "\n") } ?? error.localizedDescription
        if problem?.code == "host_approval_required" || problem?.code == "host_probe_unavailable" {
            showLoginItems = true
            if page == .access { notesVerified = false }
            notice = nil
        } else if page == .access || page == .editor {
            notice = detail
        } else { message("Setup couldn’t finish", detail) }
    }
}
