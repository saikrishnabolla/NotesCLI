import Darwin
import Foundation
import NotesCore
import NotesHost
import ServiceManagement

enum HostAppService {
    static let label = "com.saikrishnabolla.notescli.background"
    static let legacyLabel = "com.saikrishnabolla.notescli.capability-host"
    static let plistName = "\(label).plist"

    enum Action: String { case status, register, unregister }
    enum State: String {
        case enabled, approval, notRegistered, notFound

        var registered: Bool { self == .enabled || self == .approval }
    }

    static let approvalError = NotesError("host_approval_required",
        "Allow Notes CLI in System Settings → General → Login Items & Extensions, then run 'notescli onboard' again.")

    static func isPackaged(in app: URL) -> Bool {
        FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/Library/LaunchAgents/\(plistName)").path)
    }

    private static func executable(_ pid: pid_t) -> URL? {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = proc_pidpath(pid, &path, UInt32(path.count))
        guard count > 0 else { return nil }
        let executable = FileManager.default.string(withFileSystemRepresentation: path, length: Int(count))
        return URL(fileURLWithPath: executable).resolvingSymlinksInPath()
    }

    // A responsive socket alone can belong to a different copy of the app. A
    // permission check must never start, stop or register a background job.
    static func notesAccessReady(job: (String) -> String? = describeJob, program: (pid_t) -> URL? = executable,
                                 probe: (pid_t) -> Bool? = { CapabilityHostClient.notesAccessReady(expectedPeer: $0) }) -> Bool? {
        guard let pid = installedProcess(job: job, program: program) else { return nil }
        return probe(pid)
    }

    static func installedProcess(job: (String) -> String? = describeJob, program: (pid_t) -> URL? = executable) -> pid_t? {
        guard let description = job("gui/\(getuid())/\(label)"), let pid = processID(in: description),
              program(pid)?.path == CapabilityHostPaths.sharedApp.appendingPathComponent(NotesCLIApplication.mainPath).path else { return nil }
        return pid
    }

    static func runningProgram() -> URL? {
        let service = "gui/\(getuid())/\(label)"
        for attempt in 0..<20 {
            if let description = describeJob(service), let pid = processID(in: description), let path = executable(pid) { return path }
            if attempt == 4 { HostInstallation.launchctl(["kickstart", service]) }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return nil
    }

    static func processID(in description: String) -> pid_t? {
        description.split(whereSeparator: \.isNewline).lazy.compactMap { line -> pid_t? in
            guard line.hasPrefix("\tpid = "), let pid = pid_t(line.dropFirst(7)), pid > 0 else { return nil }
            return pid
        }.first
    }

    static func describeJob(_ service: String) -> String? {
        let task = Process()
        let output = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = ["print", service]
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            if task.terminationStatus == 0 { return String(decoding: data, as: UTF8.self) }
        } catch {}
        return nil
    }

    static func invoke(_ action: Action, in app: URL = CapabilityHostPaths.app) throws -> State {
        guard isPackaged(in: app) else { return .notFound }
        guard HostInstallation.validSignature(app) else {
            throw NotesError("invalid_host_signature", "Notes CLI is not signed by the expected developer team.")
        }
        let process = Process()
        let output = Pipe()
        process.executableURL = app.appendingPathComponent(NotesCLIApplication.mainPath)
        process.arguments = ["__host-app-service", action.rawValue]
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0, let state = State(rawValue: message) else {
            throw NotesError("host_registration_failed", "macOS could not \(action.rawValue) the Notes CLI background service.", hint: message)
        }
        return state
    }

    // ServiceManagement resolves the agent relative to the calling app, not the Homebrew CLI.
    static func runFromApp(_ action: Action) throws {
        if action != .status { try HostInstallation.requireAccountHome() }
        let service = SMAppService.agent(plistName: plistName)
        switch action {
        case .register:
            if service.status == .notRegistered || service.status == .notFound {
                do { try service.register() }
                catch { if service.status != .requiresApproval { throw error } }
            }
        case .unregister:
            if service.status == .enabled || service.status == .requiresApproval { try service.unregister() }
        case .status: break
        }
        let state: State
        switch service.status {
        case .enabled: state = .enabled
        case .requiresApproval: state = .approval
        case .notRegistered: state = .notRegistered
        case .notFound: state = .notFound
        @unknown default: state = .notFound
        }
        print(state.rawValue)
    }
}
