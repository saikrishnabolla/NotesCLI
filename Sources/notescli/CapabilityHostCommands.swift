import ArgumentParser
import Darwin
import Foundation
import NotesCore
import NotesHost

struct HostCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "host",
        abstract: "Manage the signed Notes CLI app.",
        subcommands: [HostInstall.self, HostStatus.self, HostRestart.self, HostUninstall.self]
    )
}

struct HostStatus: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status")
    private struct Report: Codable {
        var installed: Bool
        var running: Bool
        var app: String
        var socket: String
    }

    @OptionGroup var options: GlobalOptions
    func run() throws {
        try options.requireDefaultBackend()
        let value = Report(installed: FileManager.default.fileExists(atPath: CapabilityHostPaths.app.path),
                           running: CapabilityHostClient.isAvailable(), app: CapabilityHostPaths.app.path,
                           socket: CapabilityHostPaths.socket.path)
        if options.json { try Output.json(value) }
        else {
            Output.table(["CHECK", "RESULT"], [
                ["app", value.app], ["installed", value.installed ? "yes" : "no"],
                ["running", value.running ? "yes" : "no"], ["socket", value.socket],
            ])
        }
    }
}

enum CapabilityHostRouting {
    static func usesHost(backend: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                         needsUpgrade: () -> Bool = { HostInstallation.requiresInstallOrUpgrade },
                         isAvailable: () -> Bool = { CapabilityHostClient.isAvailable() }) -> Bool {
        guard backend == "default", environment["NOTESCLI_HOST_ACTIVE"] != "1" else { return false }
        switch CapabilityHostRoute(rawValue: environment["NOTESCLI_CAPABILITY_HOST"] ?? "auto") ?? .auto {
        case .direct: return false
        case .force: return true
        case .auto: return !needsUpgrade() && isAvailable()
        }
    }
}

/// Releases before the bundled background service wrote one of two exact LaunchAgents.
struct LegacyHostAgent {
    let plist: URL
    private let contents: Data

    static func installed(at plist: URL = CapabilityHostPaths.launchAgent,
                          personalApp: URL = CapabilityHostPaths.personalApp,
                          legacyApp: URL = CapabilityHostPaths.legacyApp) throws -> Self? {
        guard let contents = try read(plist) else { return nil }
        for executable in [personalApp.appendingPathComponent(NotesCLIApplication.mainPath),
                           legacyApp.appendingPathComponent("Contents/MacOS/NotesCLI Capability Host")] {
            let record: [String: Any] = [
                "Label": HostAppService.legacyLabel, "ProgramArguments": [executable.path],
                "RunAtLoad": true, "KeepAlive": true, "LimitLoadToSessionType": "Aqua", "Umask": 63,
                "StandardOutPath": "/dev/null", "StandardErrorPath": "/dev/null",
            ]
            if contents == (try PropertyListSerialization.data(fromPropertyList: record, format: .xml, options: 0)) {
                return Self(plist: plist, contents: contents)
            }
        }
        throw unowned(plist)
    }

    private static func unowned(_ plist: URL) -> NotesError {
        NotesError("host_agent_not_owned", "Couldn’t verify the older Notes CLI background settings at \(plist.path).",
                   hint: "Review the file. If you manage this service yourself, stop it and move the file aside before trying again.")
    }

    private static func read(_ plist: URL) throws -> Data? {
        let fd = open(plist.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw unowned(plist) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, (1...8192).contains(info.st_size),
              let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 8193),
              data.count == Int(info.st_size) else { throw unowned(plist) }
        return data
    }

    func verify() throws {
        guard try Self.read(plist) == contents else { throw Self.unowned(plist) }
    }

    func bootout(in domain: String, run: ([String]) -> Int32 = HostInstallation.launchctl) throws -> Int32 {
        try verify()
        return run(["bootout", domain, plist.path])
    }

    func move(to destination: URL) throws -> Self {
        try verify()
        try FileManager.default.moveItem(at: plist, to: destination)
        return Self(plist: destination, contents: contents)
    }

    func remove() throws {
        try verify()
        guard unlink(plist.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

struct HostRelocation {
    let personal: EditorLogin
    let shared: EditorLogin

    static var local: Self {
        Self(personal: .installed(for: CapabilityHostPaths.personalApp), shared: .installed(for: CapabilityHostPaths.sharedApp))
    }

    // A retry may find a verified editor job already pointing at the shared app.
    // Otherwise relocate/disable must still verify the personal job before changing it.
    var editor: EditorLogin { (try? shared.isEnabled()) == true ? shared : personal }

    func relocateEditor() throws {
        if editor.app == personal.app { try personal.relocate(to: shared) }
    }

    func removeInactiveApp(remove: (URL) throws -> Void = FileManager.default.removeItem(at:)) throws {
        do { try remove(personal.app) }
        catch {
            throw NotesError("host_cleanup_failed", "Notes CLI is running from /Applications, but setup couldn’t remove \(personal.app.path).",
                             hint: "Move that inactive copy to the Trash, then run setup again.")
        }
    }
}

enum HostInstallation {
    private static let teamID = "GXKRUPGJVF"

    // A temporary HOME redirects files, but macOS still manages login items
    // for the signed-in account. Never mix those two installations.
    static func requireAccountHome(environment: [String: String] = ProcessInfo.processInfo.environment,
                                   home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        let refused = NotesError("host_home_mismatch", "Can’t manage background services from a different home folder.",
                                 hint: "Open Notes CLI from Applications or use a Terminal window with your usual home folder.")
        var record = passwd()
        var result: UnsafeMutablePointer<passwd>?
        let path = try withUnsafeTemporaryAllocation(of: CChar.self, capacity: 32_768) { buffer in
            guard getpwuid_r(getuid(), &record, buffer.baseAddress, buffer.count, &result) == 0,
                  result != nil, let directory = record.pw_dir, let path = String(validatingCString: directory),
                  path.hasPrefix("/") else { throw refused }
            return path
        }
        let account = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().path
        for candidate in [home.path, environment["HOME"], environment["CFFIXED_USER_HOME"]].compactMap({ $0 }) {
            guard candidate.hasPrefix("/"), URL(fileURLWithPath: candidate, isDirectory: true).resolvingSymlinksInPath().path == account else {
                throw refused
            }
        }
    }

    static var sourceApp: URL? {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let root = executable.deletingLastPathComponent()
        let candidates = [
            root.appendingPathComponent("Notes CLI.app", isDirectory: true),
            root.appendingPathComponent("NotesCLI Capability Host.app", isDirectory: true),
            root.deletingLastPathComponent().appendingPathComponent("libexec/Notes CLI.app", isDirectory: true),
            root.deletingLastPathComponent().appendingPathComponent("libexec/NotesCLI Capability Host.app", isDirectory: true),
            CapabilityHostPaths.sharedApp,
            CapabilityHostPaths.personalApp,
            CapabilityHostPaths.legacyApp,
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static var requiresInstallOrUpgrade: Bool {
        sourceApp != nil && (!isCurrentInstall || !isInstalledInSharedApplications)
    }

    static var isCurrentInstall: Bool {
        isCurrentInstall(at: CapabilityHostPaths.app, packagedSource: sourceApp)
    }

    static func isCurrentInstall(at app: URL, packagedSource: URL?,
                                 validate: (URL) -> Bool = validSignature,
                                 identity: (URL) -> Data? = signingIdentity) -> Bool {
        guard bundleVersion(app) == [notesCLIVersion, notesCLIVersion], validate(app) else { return false }
        guard let packagedSource,
              packagedSource.resolvingSymlinksInPath() != app.resolvingSymlinksInPath() else { return true }
        let helper = "Contents/Helpers/notescli"
        return [(app, packagedSource), (app.appendingPathComponent(helper), packagedSource.appendingPathComponent(helper))]
            .allSatisfy { installed, packaged in
                guard let installedCode = identity(installed) else { return false }
                return installedCode == identity(packaged)
            }
    }

    private static func signingIdentity(_ url: URL) -> Data? {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let info = info as? [String: Any] else { return nil }
        return info[kSecCodeInfoUnique as String] as? Data
    }

    private static func bundleVersion(_ app: URL) -> [String] {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return [] }
        return ["CFBundleShortVersionString", "CFBundleVersion"].map { values[$0] as? String ?? "" }
    }

    static func requireNoDowngrade(at app: URL, version: String = notesCLIVersion) throws {
        guard let installed = bundleVersion(app).first, !installed.isEmpty else {
            throw NotesError("invalid_host_release", "Couldn’t verify the installed Notes CLI version at \(app.path).")
        }
        guard installed.compare(version, options: .numeric) != .orderedDescending else {
            throw NotesError("host_downgrade", "Notes CLI \(installed) is newer than this installer (\(version)).",
                             hint: "Use the latest installer or run the installed command with 'onboard --window'.")
        }
    }

    static var usesAppService: Bool { HostAppService.isPackaged(in: CapabilityHostPaths.app) }

    static var isInstalledInSharedApplications: Bool {
        FileManager.default.fileExists(atPath: CapabilityHostPaths.sharedApp.path)
            && !FileManager.default.fileExists(atPath: CapabilityHostPaths.personalApp.path)
            && !FileManager.default.fileExists(atPath: CapabilityHostPaths.legacyApp.path)
    }

    static var installedApps: [URL] {
        [CapabilityHostPaths.sharedApp, CapabilityHostPaths.personalApp, CapabilityHostPaths.legacyApp]
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func validSignature(_ app: URL) -> Bool {
        func check(_ url: URL, identifier: String) -> Bool {
            let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\" and identifier \"\(identifier)\""
            var requirement: SecRequirement?
            var code: SecStaticCode?
            guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
                  let requirement,
                  SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
                  let code else { return false }
            let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
            return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
        }
        let cli = app.appendingPathComponent("Contents/Helpers/notescli")
        return check(app, identifier: "com.saikrishnabolla.notescli.capability-host") &&
            check(cli, identifier: "com.saikrishnabolla.notescli")
    }

    @discardableResult static func launchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run(); process.waitUntilExit(); return process.terminationStatus }
        catch { return 1 }
    }

    // Finder can replace the app while the previous service still owns the socket.
    // Both access answers confirm compatibility. A missing reply proves neither.
    static func verifyAdoption(access: Bool?, editor: EditorLogin?) throws {
        guard access != nil else {
            throw NotesError("host_start_failed", "Couldn’t verify the Notes CLI background service. An older version may still be running.",
                             hint: "Finish any work in progress, log out of your Mac and back in, then reopen Notes CLI.")
        }
        guard let editor, FileManager.default.fileExists(atPath: editor.plist.path),
              NotesCLIApplication.supportsEmbeddedEditor(at: editor.app), editor.runtimeStatus() == .notLoaded else { return }
        // Even if the editor loads between checks, adoption may only update its login file.
        let inactive = EditorLogin(plist: editor.plist, app: editor.app, uid: editor.uid,
                                   launchctl: { _ in 1 }, jobDescription: editor.jobDescription)
        try inactive.migrateIfNeeded()
    }

    static func adopt(service: HostAppService.State, editor: EditorLogin?, register: () throws -> HostAppService.State,
                      access: (_ startIfNeeded: Bool) -> Bool?) throws {
        let state = service.registered ? service : try register()
        if state == .approval { throw HostAppService.approvalError }
        guard state == .enabled else {
            throw NotesError("host_start_failed", "The Notes CLI background service did not become ready.")
        }
        try verifyAdoption(access: access(!service.registered), editor: editor)
    }

    static func install(silent: Bool = false, adoptionEditor: EditorLogin?) throws {
        try requireAccountHome()
        guard let source = sourceApp, HostAppService.isPackaged(in: source) else {
            throw NotesError("host_app_missing", "Install the latest packaged Notes CLI release to set up the background app.")
        }
        let fileManager = FileManager.default
        let targetApp = CapabilityHostPaths.sharedApp
        let relocating = fileManager.fileExists(atPath: CapabilityHostPaths.personalApp.path)
        let previousApp = relocating ? CapabilityHostPaths.personalApp : targetApp
        let appDirectory = targetApp.deletingLastPathComponent()
        for app in Set([targetApp, previousApp, CapabilityHostPaths.legacyApp]) {
            guard (try? fileManager.destinationOfSymbolicLink(atPath: app.path)) == nil,
                  !fileManager.fileExists(atPath: app.path) || validSignature(app) else {
                throw NotesError("invalid_host_signature", "Refusing to replace an untrusted app at \(app.path).")
            }
            if fileManager.fileExists(atPath: app.path) { try requireNoDowngrade(at: app) }
        }
        let adoptTarget = isCurrentInstall(at: targetApp, packagedSource: source) && HostAppService.isPackaged(in: targetApp)
        if relocating, fileManager.fileExists(atPath: targetApp.path), !adoptTarget {
            throw NotesError("host_app_conflict", "The app in /Applications does not match this release. Ask an administrator to update it before running setup again.")
        }
        let staged = appDirectory
            .appendingPathComponent(".Notes CLI-\(UUID().uuidString).app")
        let appBackup = appDirectory
            .appendingPathComponent(".Notes CLI.backup-\(UUID().uuidString).app")
        let legacyAppBackup = CapabilityHostPaths.legacyApp.deletingLastPathComponent()
            .appendingPathComponent(".Notes CLI.legacy-backup-\(UUID().uuidString).app")
        let launchAgentDirectory = CapabilityHostPaths.launchAgent.deletingLastPathComponent()
        let launchAgentBackup = launchAgentDirectory
            .appendingPathComponent(".com.saikrishnabolla.notescli.capability-host.backup-\(UUID().uuidString).plist")
        let hadApp = fileManager.fileExists(atPath: previousApp.path)
        let hadLegacyApp = fileManager.fileExists(atPath: CapabilityHostPaths.legacyApp.path)
        let legacyAgent = try LegacyHostAgent.installed()
        let targetService = adoptTarget ? try HostAppService.invoke(.status, in: targetApp) : .notFound
        var resumingTarget = relocating && targetService == .approval
        if relocating, targetService == .enabled {
            // SMAppService status is shared by the app identity and agent label,
            // so both copies can report enabled even if only one owns the job.
            let targetProgram = targetApp.appendingPathComponent(NotesCLIApplication.mainPath).resolvingSymlinksInPath()
            let previousProgram = previousApp.appendingPathComponent(NotesCLIApplication.mainPath).resolvingSymlinksInPath()
            guard let program = HostAppService.runningProgram(), program == targetProgram || program == previousProgram else {
                throw NotesError("host_start_failed", "Could not tell which Notes CLI copy macOS started. Run 'notescli onboard' again after allowing Notes CLI in Login Items & Extensions.")
            }
            resumingTarget = program == targetProgram
        }
        let previousService: HostAppService.State = resumingTarget || (adoptTarget && !relocating)
            ? .notFound : try HostAppService.invoke(.status, in: previousApp)
        if previousService == .approval { throw HostAppService.approvalError }
        if !relocating, !hadLegacyApp, legacyAgent == nil, adoptTarget {
            try adopt(service: targetService, editor: adoptionEditor, register: {
                try HostAppService.invoke(.register, in: targetApp)
            }, access: { startIfNeeded in
                waitForHost(startIfNeeded: startIfNeeded) ? HostAppService.notesAccessReady() : nil
            })
            return
        }
        guard adoptTarget || fileManager.isWritableFile(atPath: appDirectory.path) else {
            throw NotesError("host_app_install_permission", "Notes CLI needs to install its app in /Applications.",
                hint: "Ask an administrator to install the signed Notes CLI.app from the release, then run 'notescli onboard' as your own user.")
        }
        let domain = "gui/\(getuid())"
        let legacyWasLoaded = launchctl(["print", "\(domain)/\(HostAppService.legacyLabel)"]) == 0
        var mutationBegan = false
        var newAppInstalled = false
        var previousAppRemoved = false
        var savedAgent: LegacyHostAgent?
        var registrationAttempted = false
        var approvalPending = false
        var migratingEditor = false

        func removeIfPresent(_ url: URL) {
            if fileManager.fileExists(atPath: url.path) { try? fileManager.removeItem(at: url) }
        }
        do {
            if !adoptTarget {
                try fileManager.copyItem(at: source, to: staged)
                guard isCurrentInstall(at: staged, packagedSource: source) else {
                    throw NotesError("invalid_host_release", "The signed Notes CLI app does not match this release.")
                }
            }
            try fileManager.createDirectory(at: launchAgentDirectory, withIntermediateDirectories: true)
            if hadApp && !relocating && !adoptTarget { try fileManager.copyItem(at: previousApp, to: appBackup) }
            if hadLegacyApp { try fileManager.copyItem(at: CapabilityHostPaths.legacyApp, to: legacyAppBackup) }

            if legacyWasLoaded {
                guard let legacyAgent else {
                    throw NotesError("host_stop_failed", "Could not verify the running Notes CLI background service.")
                }
                guard try legacyAgent.bootout(in: domain) == 0 else {
                    throw NotesError("host_stop_failed", "The current Notes CLI app could not be stopped safely.")
                }
                mutationBegan = true
                guard waitUntilUnloaded(HostAppService.legacyLabel) else {
                    throw NotesError("host_stop_failed", "Notes CLI did not stop before replacement.")
                }
            }
            if previousService.registered {
                mutationBegan = true
                _ = try HostAppService.invoke(.unregister, in: previousApp)
                guard waitUntilUnloaded(HostAppService.label) else {
                    throw NotesError("host_stop_failed", "The background service did not stop before replacement.")
                }
            }

            savedAgent = try legacyAgent?.move(to: launchAgentBackup)
            mutationBegan = true
            if !resumingTarget && !targetService.registered { removeIfPresent(CapabilityHostPaths.socket) }
            if !adoptTarget {
                if !relocating && hadApp {
                    try fileManager.removeItem(at: previousApp)
                    previousAppRemoved = true
                }
                try fileManager.moveItem(at: staged, to: targetApp)
                newAppInstalled = true
            }
            registrationAttempted = !targetService.registered || previousService.registered
            let registration = try HostAppService.invoke(.register, in: targetApp)
            approvalPending = registration == .approval
            if approvalPending, !relocating, !adoptTarget, hadApp {
                throw NotesError("host_approval_required",
                    "macOS did not approve the replacement background service. The previous Notes CLI installation was kept.")
            }
            guard approvalPending || (registration == .enabled && waitForHost(compatible: true)) else {
                throw NotesError("host_start_failed", "Notes CLI was installed, but it did not become ready.")
            }

            if !approvalPending, hadLegacyApp { try fileManager.removeItem(at: CapabilityHostPaths.legacyApp) }
            if !approvalPending, relocating {
                try HostRelocation.local.relocateEditor()
            } else if !approvalPending, NotesCLIApplication.supportsEmbeddedEditor(at: targetApp) {
                migratingEditor = true
                try EditorLogin.local.migrateIfNeeded()
            }
            removeIfPresent(appBackup)
            removeIfPresent(legacyAppBackup)
        } catch {
            let installError = error
            removeIfPresent(staged)
            guard mutationBegan else {
                removeIfPresent(appBackup)
                removeIfPresent(legacyAppBackup)
                throw installError
            }

            do {
                if registrationAttempted {
                    _ = try? HostAppService.invoke(.unregister, in: targetApp)
                }
                if !resumingTarget && !targetService.registered { removeIfPresent(CapabilityHostPaths.socket) }
                if newAppInstalled { try fileManager.removeItem(at: targetApp) }
                if previousAppRemoved { try fileManager.moveItem(at: appBackup, to: previousApp) }
                if hadLegacyApp, !fileManager.fileExists(atPath: CapabilityHostPaths.legacyApp.path) {
                    try fileManager.moveItem(at: legacyAppBackup, to: CapabilityHostPaths.legacyApp)
                }
                // Never delete a replacement file that appeared during installation.
                if let savedAgent { _ = try savedAgent.move(to: CapabilityHostPaths.launchAgent) }
                if registrationAttempted, !waitUntilUnloaded(HostAppService.label) {
                    throw NotesError("host_stop_failed", "The previous files were restored, but the replacement background service is still registered.")
                }
                if previousService.registered {
                    guard try HostAppService.invoke(.register, in: previousApp) == .enabled, waitForHost() else {
                        throw NotesError("host_rollback_failed", "The previous background service could not be restored.")
                    }
                }
                if legacyWasLoaded {
                    try legacyAgent?.verify()
                    guard launchctl(["bootstrap", domain, CapabilityHostPaths.launchAgent.path]) == 0 else {
                        throw NotesError("host_rollback_failed", "The previous Notes CLI app could not be restored in macOS.")
                    }
                    guard waitForHost(label: HostAppService.legacyLabel) else {
                        throw NotesError("host_rollback_failed", "The previous Notes CLI app was restored, but it did not become ready.")
                    }
                }
                if migratingEditor { try EditorLogin.local.restartLegacyAfterAppRollback() }
                removeIfPresent(appBackup)
                removeIfPresent(legacyAppBackup)
            } catch {
                throw NotesError("host_rollback_failed",
                                 "Replacing Notes CLI failed (\(installError)). Restoring the previous app also failed (\(error)).")
            }
            throw installError
        }
        try savedAgent?.remove()
        if approvalPending { throw HostAppService.approvalError }
        // Keep the shared service and editor in place if cleanup needs a retry.
        if relocating { try HostRelocation.local.removeInactiveApp() }
        if !silent { print("Installed Notes CLI at \(targetApp.path)") }
    }

    private static func waitUntilUnloaded(_ label: String) -> Bool {
        for _ in 0..<40 {
            if launchctl(["print", "gui/\(getuid())/\(label)"]) != 0 { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }

    private static func waitForHost(label: String = HostAppService.label, compatible: Bool = false,
                                    startIfNeeded: Bool = true) -> Bool {
        func ready() -> Bool {
            compatible ? HostAppService.notesAccessReady() != nil : CapabilityHostClient.isAvailable()
        }
        for attempt in 0..<45 {
            if ready() { return true }
            if startIfNeeded, attempt == 5 { _ = launchctl(["kickstart", "gui/\(getuid())/\(label)"]) }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return ready()
    }

    static func editorForUninstall(_ apps: [URL]) -> EditorLogin {
        apps.contains(CapabilityHostPaths.personalApp) ? HostRelocation.local.editor : EditorLogin.local
    }

    static func uninstall(reportSharedApp: Bool = true) throws {
        try requireAccountHome()
        let apps = installedApps
        guard apps.allSatisfy(validSignature) else {
            throw NotesError("uninstall_not_owned", "Refusing to remove a Notes CLI app that is not signed by the expected developer team.")
        }
        let legacyAgent = try LegacyHostAgent.installed()
        try editorForUninstall(apps).disable()
        if usesAppService {
            guard validSignature(CapabilityHostPaths.app) else {
                throw NotesError("invalid_host_signature", "Refusing to run the untrusted Notes CLI app.")
            }
            let state = try HostAppService.invoke(.unregister)
            guard !state.registered, waitUntilUnloaded(HostAppService.label) else {
                throw NotesError("host_stop_failed", "The Notes CLI background service did not stop.")
            }
        }
        if let legacyAgent {
            _ = try legacyAgent.bootout(in: "gui/\(getuid())")
            try legacyAgent.remove()
        }
        for target in apps.filter({ $0 != CapabilityHostPaths.sharedApp })
            where FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        if FileManager.default.fileExists(atPath: CapabilityHostPaths.socket.path) {
            try? FileManager.default.removeItem(at: CapabilityHostPaths.socket)
        }
        if reportSharedApp, apps.contains(CapabilityHostPaths.sharedApp) {
            print("Removed Notes CLI for this user. The shared app remains in /Applications.")
        }
    }
}

struct HostInstall: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "install")
    @OptionGroup var options: GlobalOptions
    func run() throws {
        try options.requireDefaultBackend()
        let local = !options.json && !options.readOnly && OnboardingInteraction.isLocal(ProcessInfo.processInfo.environment)
        try HostInstallation.install(adoptionEditor: local ? .local : nil)
    }
}

struct HostRestart: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "restart")
    @OptionGroup var options: GlobalOptions
    func run() throws {
        try options.requireDefaultBackend()
        try HostInstallation.requireAccountHome()
        let label = HostInstallation.usesAppService ? HostAppService.label : HostAppService.legacyLabel
        guard HostInstallation.launchctl(["kickstart", "-k", "gui/\(getuid())/\(label)"]) == 0 else {
            throw NotesError("host_restart_failed", "Notes CLI is not installed or could not restart.")
        }
    }
}

struct HostUninstall: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "uninstall")
    @OptionGroup var options: GlobalOptions
    @Flag var dryRun = false
    func run() throws {
        try options.requireDefaultBackend()
        if dryRun {
            try HostInstallation.requireAccountHome()
            let apps = HostInstallation.installedApps
            let legacyAgent = try LegacyHostAgent.installed()
            let editor = HostInstallation.editorForUninstall(apps)
            if try editor.isEnabled() { print(editor.plist.path) }
            if let legacyAgent { print(legacyAgent.plist.path) }
            apps.forEach { print($0.path) }; return
        }
        try HostInstallation.uninstall()
    }
}
