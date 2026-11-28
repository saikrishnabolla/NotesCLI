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
