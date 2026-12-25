import ArgumentParser
import Foundation
import NotesCore
import NotesHost
import NotesMCP
import os

enum SetupFlow: Equatable, Sendable {
    case installer
    case terminal(needsAccess: Bool, offerEditor: Bool)
    case accessibility

    static func terminalIfNeeded(needsAccess: Bool, offerEditor: Bool) -> Self? {
        needsAccess || offerEditor ? .terminal(needsAccess: needsAccess, offerEditor: offerEditor) : nil
    }
}

struct SetupApp: Identifiable, Equatable, Sendable {
    enum Connection: Equatable, Sendable {
        case available, connected(readOnly: Bool, mode: MCPToolMode), managedElsewhere, unreadable, missing

        var selectable: Bool {
            switch self {
            case .available, .connected: true
            default: false
            }
        }

        var label: String {
            switch self {
            case .available: "Detected"
            case .connected(let readOnly, let mode): "Connected (\(mode.rawValue.capitalized), \(readOnly ? "read only" : "can edit"))"
            case .managedElsewhere: "Custom settings, kept as is"
            case .unreadable: "Can’t verify settings"
            case .missing: "Not found"
            }
        }
    }

    let client: MCPClient
    let connection: Connection
    var id: String { client.rawValue }

    var canDisconnect: Bool {
        guard case .connected = connection else { return false }
        return MCPClient.concrete.contains(client)
    }

    fileprivate var settingsChanged: NotesError {
        NotesError("client_changed", "\(client.label) settings changed. Scan again and review the list.")
    }

    // A manifest record alone is insufficient: someone may have edited the entry.
    static func connection(entry: MCPEntryOwnership?, record: MCPInstallRecord?) -> Connection {
        guard let entry else { return .available }
        guard let record, record.entry == entry else { return .managedElsewhere }
        guard let mode = MCPToolMode(rawValue: record.mode ?? "advanced") else { return .unreadable }
        return .connected(readOnly: record.readOnly, mode: mode)
    }

    static func inspect(_ client: MCPClient) -> SetupApp {
        guard MCPConfiguration.isAvailable(client) else { return SetupApp(client: client, connection: .missing) }
        let state = inspectSettings(client, environment: ProcessInfo.processInfo.environment) {
            try connection(entry: MCPConfiguration.currentOwnership(client), record: InstallManifest.mcpClientRecord(client))
        }
        return SetupApp(client: client, connection: state)
    }

    static func inspectSettings(_ client: MCPClient, environment: [String: String], read: () throws -> Connection) -> Connection {
        // The claude command follows this override. The ownership check only reads ~/.claude.json.
        if client == .claudeCode, environment["CLAUDE_CONFIG_DIR"]?.isEmpty == false {
            return .managedElsewhere
        }
        return (try? read()) ?? .unreadable
    }
}

struct SetupChoices: Sendable {
    var mode: MCPToolMode = .essential
    var readOnly = true

    var accessDescription: String {
        if readOnly { return "search and read your notes and attachments" }
        switch mode {
        case .essential: return "read, create, edit and move notes"
        case .standard: return "read, create, edit, move and delete notes and create folders"
        case .advanced: return "read, edit and delete notes, manage folders and change the default account and other Notes settings"
        }
    }

    func arguments(for client: MCPClient) -> [String] {
        ["mcp", "install", "--client", client.rawValue, "--mode", mode.rawValue] + (readOnly ? ["--read-only"] : [])
    }
}

struct SetupRemoval: Codable, Equatable, Sendable {
    let kind: String
    let target: String
    let status: String

    var item: String {
        if kind == "mcp_client", let client = MCPClient(rawValue: target) { return client.label }
        if kind == "background_service" { return "Notes CLI background service" }
        return target
    }

    var connectionMayRemain: Bool {
        kind == "mcp_client" && !["would_remove", "removed", "already_absent", "not_recorded"].contains(status)
    }

    static func backgroundService(_ state: HostAppService.State, dryRun: Bool) -> Self? {
        guard state.registered else { return nil }
        return Self(kind: "background_service", target: HostAppService.label, status: dryRun ? "would_remove" : "removed")
    }
}

/// Blocking setup work runs off the main thread. The preview never calls the
/// host, scans the user's apps, reads the manifest or starts a process.
struct SetupOperations: Sendable {
    enum EditorStatus: Sendable {
        case unavailable, off, enabled, stopped, needsAccessibility

        var hasLoginItem: Bool { self == .enabled || self == .stopped || self == .needsAccessibility }

        static func installed(runtime: EditorLoginRuntime, pid: pid_t?, ready: pid_t?) -> Self {
            if runtime == .stopped(4) { return .needsAccessibility }
            guard runtime == .running, let pid, pid == ready else { return .stopped }
            return .enabled
        }
    }
    // Copies passed to background tasks share this window’s simulated connections.
    private let previewApps: OSAllocatedUnfairLock<[SetupApp]>?
    var preview: Bool { previewApps != nil }
    static let helper = CapabilityHostPaths.sharedApp.appendingPathComponent(NotesCLIApplication.helperPath)

    init(preview: Bool) {
        previewApps = preview ? OSAllocatedUnfairLock(initialState: MCPClient.concrete.map {
            SetupApp(client: $0, connection: $0 == .claudeCode ? .missing : .available)
        }) : nil
    }

    static func embeddedApp(for executable: URL) -> URL? {
        let path = executable.resolvingSymlinksInPath()
        let app = path.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard app.pathExtension == "app", path.path == app.appendingPathComponent(NotesCLIApplication.helperPath).path else { return nil }
        return app
    }

    static func verifyLauncher(executable: URL? = Bundle.main.executableURL,
                               verify: (URL) -> Bool = { HostInstallation.isCurrentInstall(at: $0, packagedSource: nil) }) throws {
        guard let executable else { throw NotesError("cli_missing", "Reopen Notes CLI from Applications.") }
        // Preserve the Homebrew and standalone command paths. Only an embedded
        // command can start setup directly from a disk image or preview bundle.
        guard executable.path.hasSuffix(".app/" + NotesCLIApplication.helperPath) || embeddedApp(for: executable) != nil else { return }
        let app = CapabilityHostPaths.sharedApp
        guard executable.resolvingSymlinksInPath().path == helper.path, FinderSetup.installed(app) else {
            throw NotesError("host_app_missing", "Drag Notes CLI to Applications, then open it from there.")
        }
        guard verify(app) else { throw NotesError("invalid_host_release", "Couldn’t verify Notes CLI. Reopen a fresh copy from Applications.") }
    }

    func prepare(readOnly: Bool = false) throws -> Bool {
        if preview { return false }
        try Self.verifyLauncher()
        guard let source = HostInstallation.sourceApp, HostAppService.isPackaged(in: source) else {
            throw NotesError("host_app_missing", "Drag Notes CLI to Applications and open it from there, or use the Homebrew release.")
        }
        let options = try GlobalOptions.parse(["--backend", "default", "--quiet"] + (readOnly ? ["--read-only"] : []))
        let report = try Onboarding.run(options: options, checkOnly: false, skipPermissionGuide: true)
        guard report.complete || report.needsNotesAccess else {
            throw NotesError("host_probe_unavailable", "The background app didn’t respond. Allow Notes CLI in System Settings > General > Login Items & Extensions, then try again.")
        }
        return report.complete
    }

    // A recheck never installs, registers or restarts the app. Only the
    // installed host can verify access under its own macOS permission grant.
    static func verifyInstallation() -> Bool {
        HostInstallation.isInstalledInSharedApplications && HostInstallation.isCurrentInstall
    }

    static func installedAccess(verify: () -> Bool = verifyInstallation,
                                probe: () throws -> Bool? = { HostAppService.notesAccessReady() }) throws -> Bool {
        guard verify() else {
            throw NotesError("invalid_host_release", "Couldn’t verify Notes CLI. Replace it with a fresh copy in Applications before granting access.")
        }
        guard let ready = try probe() else {
            throw NotesError("host_probe_unavailable", "Notes CLI didn’t respond. Check Login Items & Extensions in System Settings, then try again.")
        }
        return ready
    }

    // Saved progress can outlive the login item. A recheck never registers it.
    static func registeredProbe(status: () throws -> HostAppService.State = { try HostAppService.invoke(.status) },
                                probe: () -> Bool? = { HostAppService.notesAccessReady() }) throws -> Bool? {
        switch try status() {
        case .enabled: return probe()
        case .approval: throw HostAppService.approvalError
        case .notRegistered, .notFound: return nil
        }
    }

    func checkAccess(verify: () -> Bool = verifyInstallation, probe: () throws -> Bool? = { try registeredProbe() },
                     record: () throws -> Void = { try OnboardingStore.record("access-ready", "complete") }) throws -> Bool {
        if preview { return true }
        let ready = try Self.installedAccess(verify: verify, probe: probe)
        if ready { try record() }
        return ready
    }

    func shouldOfferEditor(explicit: Bool = false) throws -> Bool {
        if preview { return true }
        guard NotesCLIApplication.supportsEmbeddedEditor(at: CapabilityHostPaths.app) else { return false }
        let choice = try OnboardingStore.load().editorChoice
        return try EditorOnboarding.shouldOffer(choice: choice, explicit: explicit, isEnabled: EditorLogin.local.isEnabled)
    }

    func editorStatus(readOnly: Bool) -> EditorStatus {
        guard !readOnly else { return .unavailable }
        if preview { return .off }
        guard NotesCLIApplication.supportsEmbeddedEditor(at: CapabilityHostPaths.app),
              let enabled = try? EditorLogin.local.isEnabled() else { return .unavailable }
        guard enabled else { return .off }
        let runtime = EditorLogin.local.runtime()
        return .installed(runtime: runtime.status, pid: runtime.pid, ready: EditorInstance.readyProcessID())
    }

    func disableEditor(readOnly: Bool, disable: () throws -> Void = { try EditorLogin.local.disable() },
                       save: () throws -> Void = { try OnboardingStore.record(EditorOnboarding.step, EditorOnboarding.Choice.skipped.rawValue) }) throws {
        guard !readOnly else { throw NotesError("read_only", "Editor setup is unavailable with --read-only.") }
        guard !preview else { return }
        try ClipboardCopy.requireLocalSession()
        try Self.verifyLauncher()
        // EditorLogin checks the file and the running job before stopping either.
        try disable()
        do { try save() }
        catch { throw NotesError("editor_stopped_unrecorded", "The editor is off, but setup couldn’t save your choice. It may ask again next time.") }
    }

    func setUpEditor(enable: Bool, readOnly: Bool, explicit: Bool = false, retry: Bool = false,
                     restart: Bool = false) throws -> EditorOnboarding.Choice {
        guard !readOnly else { throw NotesError("read_only", "Editor setup is unavailable with --read-only.") }
        if preview { return enable ? (retry ? .enabled : .pending) : .skipped }
        if enable, try !Self.installedAccess() {
            throw NotesError("host_not_ready", "Check Notes access again before enabling the editor.")
        }
        let choice = try OnboardingStore.load().editorChoice
        let allowed: Bool
        if restart {
            let current = editorStatus(readOnly: readOnly)
            allowed = explicit && enable && (current == .stopped || current == .needsAccessibility)
        } else {
            allowed = try EditorOnboarding.shouldOffer(choice: choice, explicit: explicit, isEnabled: EditorLogin.local.isEnabled)
        }
        guard allowed else {
            throw NotesError("editor_setup_changed", "Editor settings changed. Reopen setup to check the current settings.")
        }
        // An explicit request from Editor can override a previous Skip. A
        // normal Terminal launch never reoffers a decision already made.
        return try EditorOnboarding.apply(enable: enable, choice: explicit && choice != .pending ? nil : choice, save: {
            try OnboardingStore.record(EditorOnboarding.step, $0.rawValue)
        }, start: { try EditorOnboarding.launch(.local) })
    }

    func apps() -> [SetupApp] {
        previewApps?.withLock { $0 } ?? MCPClient.concrete.map(SetupApp.inspect)
    }

    func connect(_ selected: [SetupApp], choices: SetupChoices) throws {
        guard !selected.isEmpty, selected.allSatisfy({ MCPClient.concrete.contains($0.client) && $0.connection.selectable }) else {
            throw NotesError("invalid_selection", "Select a detected app with settings that Notes CLI can manage.")
        }
        if let previewApps {
            try previewApps.withLock { apps in
                for app in selected {
                    guard let index = apps.firstIndex(of: app) else { throw app.settingsChanged }
                    apps[index] = SetupApp(client: app.client, connection: .connected(readOnly: choices.readOnly, mode: choices.mode))
                }
            }
            return
        }
        guard try Self.installedAccess() else {
            throw NotesError("host_not_ready", "Check Notes access again before connecting apps.")
        }
        for app in selected {
            guard SetupApp.inspect(app.client) == app else { throw app.settingsChanged }
            let output = try run(Self.helper, choices.arguments(for: app.client))
            // The CLI deliberately exits successfully for skipped, user-owned entries.
            guard !String(decoding: output, as: UTF8.self).hasPrefix("\(app.client.label): skipped"),
                  SetupApp.inspect(app.client).connection == .connected(readOnly: choices.readOnly, mode: choices.mode) else {
                throw NotesError("client_skipped", "Couldn’t confirm the connection to \(app.client.label). Scan again to check its settings.")
            }
        }
    }

    func disconnect(_ app: SetupApp) throws -> [SetupApp] {
        try disconnect(app, verify: { try Self.verifyLauncher() }, inspect: SetupApp.inspect) { client in
            // The command checks the exact saved entry again before removing it.
            _ = try MCPUninstall.removal(client: client, dryRun: false, keepConfig: true, scope: .mcpClients)
        }
    }

    func disconnect(_ app: SetupApp, verify: () throws -> Void, inspect: (MCPClient) -> SetupApp,
                    remove: (MCPClient) throws -> Void) throws -> [SetupApp] {
        guard app.canDisconnect else {
            throw NotesError("invalid_selection", "Choose an app that Notes CLI connected.")
        }
        let disconnected = SetupApp(client: app.client, connection: .available)
        if let previewApps {
            return try previewApps.withLock { apps in
                guard let index = apps.firstIndex(of: app) else { throw app.settingsChanged }
                apps[index] = disconnected
                return apps
            }
        }
        // Revoking a connection must still work after Notes access is turned off.
        try verify()
        guard inspect(app.client) == app else { throw app.settingsChanged }
        try remove(app.client)
        let updated = MCPClient.concrete.map(inspect)
        guard updated.contains(disconnected) else {
            throw NotesError("client_disconnect_failed", "Couldn’t confirm that \(app.client.label) disconnected. Scan again to check its settings.")
        }
        return updated
    }

    func reviewRemoval() throws -> [SetupRemoval] {
        if preview {
            let clients = apps().filter(\.canDisconnect).map { SetupRemoval(kind: "mcp_client", target: $0.id, status: "would_remove") }
            return clients + [SetupRemoval(kind: "background_service", target: HostAppService.label, status: "would_remove"),
                              SetupRemoval(kind: "app", target: CapabilityHostPaths.sharedApp.path, status: "kept_shared"),
                              SetupRemoval(kind: "file", target: "~/Library/Application Support/NotesCLI/onboarding.json", status: "would_remove")]
        }
        return try removal(dryRun: true)
    }

    func uninstall(reviewed: [SetupRemoval]) throws -> [SetupRemoval] {
        guard try reviewRemoval() == reviewed else {
            throw NotesError("removal_changed", "The list changed. Review what will be removed and try again.")
        }
        if let previewApps {
            previewApps.withLock { apps in
                apps = apps.map { $0.canDisconnect ? SetupApp(client: $0.client, connection: .available) : $0 }
            }
            return reviewed.map { item in
                item.status == "would_remove" ? SetupRemoval(kind: item.kind, target: item.target, status: "removed") : item
            }
        }
        return try removal(dryRun: false)
    }

    private func removal(dryRun: Bool) throws -> [SetupRemoval] {
        // Share the command’s ownership checks without relaunching a helper
        // that Finder might have replaced while the window was open.
        try Self.verifyLauncher()
        return try MCPUninstall.removal(client: .all, dryRun: dryRun, keepConfig: false, scope: .fullProduct)
            .filter { $0.status != "not_recorded" }
    }

    private func run(_ executable: URL, _ arguments: [String]) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let result = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            if let error = try? JSONDecoder().decode(NotesError.self, from: result) { throw error }
            throw NotesError("setup_failed", String(decoding: result.prefix(500), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result
    }
}
