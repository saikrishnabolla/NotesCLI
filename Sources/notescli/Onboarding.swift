import Darwin
import Foundation
import NotesCore
import NotesHost

struct OnboardingState: Codable {
    var schemaVersion = 1
    /// String keys let host-install and host-ready be added without changing the saved-state shape.
    var steps: [String: String] = [:]

    var editorChoice: EditorOnboarding.Choice? {
        steps[EditorOnboarding.step].flatMap(EditorOnboarding.Choice.init)
    }
}

struct OnboardingStepReport: Codable, Equatable {
    var id: String
    var status: String
    var required: Bool
}

struct OnboardingReport: Codable {
    var schemaVersion: Int
    var checkOnly: Bool
    var complete: Bool
    var resumable: Bool
    var steps: [OnboardingStepReport]

    var needsNotesAccess: Bool { steps.contains { $0.id == "access-ready" && $0.status == "pending" } }
}

enum OnboardingInteraction {
    static func isLocal(_ environment: [String: String]) -> Bool {
        environment["SSH_CONNECTION"] == nil && environment["SSH_TTY"] == nil &&
            environment["SSH_CLIENT"] == nil && environment["NOTESCLI_HOST_ACTIVE"] != "1"
    }

    static func canShowPermissionGuide(json: Bool, stdinIsTTY: Bool, stdoutIsTTY: Bool,
                                       environment: [String: String]) -> Bool {
        !json && stdinIsTTY && stdoutIsTTY && isLocal(environment)
    }
}

enum OnboardingStore {
    static var url: URL { InstallManifest.applicationSupport.appendingPathComponent("onboarding.json") }

    static func load() throws -> OnboardingState {
        guard FileManager.default.fileExists(atPath: url.path) else { return OnboardingState() }
        let state = try JSONDecoder().decode(OnboardingState.self, from: Data(contentsOf: url))
        guard state.schemaVersion == 1 else {
            throw NotesError("invalid_onboarding_state", "The NotesCLI onboarding state has an unknown version.")
        }
        return state
    }

    static func save(_ state: OnboardingState) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try (try encoder.encode(state) + Data("\n".utf8)).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try InstallManifest.recordFile(url, category: .config)
    }

    static func record(_ step: String, _ status: String) throws {
        var state = try load()
        guard state.steps[step] != status else { return }
        state.steps[step] = status
        try save(state)
    }
}

enum Onboarding {
    private static func hostSource(options: GlobalOptions) -> URL? {
        guard options.backendName == "default" else { return nil }
        return HostInstallation.sourceApp
    }

    static func run(options: GlobalOptions, checkOnly: Bool, skipPermissionGuide: Bool = false) throws -> OnboardingReport {
        if checkOnly || options.backendName == "fake" { return try report(options: options, checkOnly: checkOnly) }
        try options.requireDefaultBackend()

        // Take the same lock as Finder before reading or saving interactive choices.
        // The installed window calls this routine with skipPermissionGuide set.
        let interactive = !skipPermissionGuide && OnboardingInteraction.canShowPermissionGuide(
            json: options.json, stdinIsTTY: isatty(STDIN_FILENO) == 1, stdoutIsTTY: isatty(STDOUT_FILENO) == 1,
            environment: ProcessInfo.processInfo.environment)
        let terminalLock = interactive ? try FinderSetup.acquire(readOnly: options.readOnly) : nil
        if interactive && terminalLock == nil {
            print("Notes CLI Setup is open. Continue in that window.")
            return try report(options: options, checkOnly: false)
        }
        defer { if let terminalLock { close(terminalLock) } }
        var state = try OnboardingStore.load()
        let hostAvailable = hostSource(options: options) != nil
        let localSetup = !options.json && OnboardingInteraction.isLocal(ProcessInfo.processInfo.environment)
        let editorJob: EditorLogin? = localSetup && !options.readOnly ? .local : nil
        var hostInstalled = hostAvailable && currentHostInstall
        let running = try hostInstalled && CapabilityHostClient.isAvailable() && HostAppService.invoke(.status) == .enabled
        if hostAvailable, !running {
            try HostInstallation.install(silent: true, adoptionEditor: editorJob)
            hostInstalled = true
        }
        let access = hostInstalled ? HostAppService.notesAccessReady() : nil
        let hostReady = access != nil
        if hostInstalled, localSetup {
            try HostInstallation.verifyAdoption(access: access, editor: running ? editorJob : nil)
        }
        let status = statusReport(options: options, checkOnly: false, hostAvailable: hostAvailable,
                                  hostInstalled: hostInstalled, hostAccess: access)
        if hostInstalled {
            for step in status.steps { state.steps[step.id] = step.status }
            try OnboardingStore.save(state)
        } else if status.complete {
            try OnboardingStore.record("access-ready", "complete")
        }
        if !options.json, !options.quiet, status.steps.contains(where: { $0.id == "access-ready" && $0.status == "unavailable" }) {
            print("Could not check Notes access. Run 'notescli host status', then retry 'notescli onboard'.")
        }
        guard !skipPermissionGuide, status.complete || status.needsNotesAccess else { return status }
        guard interactive else {
            if status.needsNotesAccess, !options.json {
                print("Notes access is still pending. Run 'notescli onboard' in Terminal to finish setup.")
            }
            return status
        }

        var editor = false
        if hostInstalled, hostReady, !options.quiet, !options.readOnly {
            do { editor = try SetupOperations(preview: false).shouldOfferEditor() }
            catch { Output.error("Could not check the optional editor: \(error)") }
        }
        guard let flow = SetupFlow.terminalIfNeeded(needsAccess: status.needsNotesAccess, offerEditor: editor) else { return status }
        if hostInstalled, hostReady, Thread.isMainThread,
           let verified = MainActor.assumeIsolated({ try? SetupWindow.run(preview: false, readOnly: options.readOnly, flow: flow, terminalLock: terminalLock) }) {
            if !verified {
                print("Notes access is still pending. Run 'notescli onboard' to resume.")
            }
            // The window saved each choice as it happened. Never write the old
            // pre-window state over the user's editor or permission choices.
            return statusReport(options: options, checkOnly: false, hostAvailable: true,
                                hostInstalled: true, hostAccess: verified)
        }
        if status.needsNotesAccess {
            PermissionGuide.openNotesAccess(revealing: hostInstalled ? CapabilityHostPaths.app : nil)
        } else if editor {
            offerEditor(try OnboardingStore.load().editorChoice)
        }
        return status
    }

    private static func offerEditor(_ choice: EditorOnboarding.Choice?) {
        let job = EditorLogin.local
        do {
            try EditorOnboarding.run(choice: choice, ask: { EditorOnboarding.ask() }, save: { choice in
                    try OnboardingStore.record(EditorOnboarding.step, choice.rawValue)
                }, isEnabled: job.isEnabled,
                openGuide: { try PermissionGuide.showEditorAccessibility(interactive: false); return nil },
                confirmAccess: EditorOnboarding.confirmAccess, start: { try EditorOnboarding.launch(job) }, show: { print($0) })
        } catch {
            Output.error("Optional editor setup didn’t finish: \(error)")
        }
    }

    static func report(options: GlobalOptions, checkOnly: Bool) throws -> OnboardingReport {
        let hostAvailable = hostSource(options: options) != nil
        let hostInstalled = hostAvailable && currentHostInstall
        let running = hostInstalled && CapabilityHostClient.isAvailable()
        return statusReport(options: options, checkOnly: checkOnly, hostAvailable: hostAvailable,
                            hostInstalled: hostInstalled, hostAccess: running ? HostAppService.notesAccessReady() : nil)
    }

    private static var currentHostInstall: Bool {
        HostInstallation.isCurrentInstall && HostInstallation.usesAppService
            && HostInstallation.isInstalledInSharedApplications
            && !FileManager.default.fileExists(atPath: CapabilityHostPaths.launchAgent.path)
    }

    static func statusReport(options: GlobalOptions, checkOnly: Bool, hostAvailable: Bool, hostInstalled: Bool,
                             hostAccess: Bool?) -> OnboardingReport {
        let hostReady = hostInstalled && hostAccess != nil
        let access = hostAvailable ? hostAccess : directAccessReady(options: options)
        let steps = [
            OnboardingStepReport(id: "host-install", status: hostAvailable ? (hostInstalled ? "complete" : "pending") : "not_available", required: hostAvailable),
            OnboardingStepReport(id: "host-ready", status: hostAvailable ? (hostReady ? "complete" : "pending") : "not_available", required: hostAvailable),
            OnboardingStepReport(id: "access-ready", status: access.map { $0 ? "complete" : "pending" } ?? "unavailable", required: true),
        ]
        return OnboardingReport(schemaVersion: 1, checkOnly: checkOnly,
                                complete: access == true && (!hostAvailable || (hostInstalled && hostReady)),
                                resumable: true, steps: steps)
    }

    private static func directAccessReady(options: GlobalOptions) -> Bool {
        if options.backendName == "fake" {
            return (try? options.backends().reader.accounts()) != nil
        }
        return HostNotesAccess.canReadStoreHeader()
    }
}
