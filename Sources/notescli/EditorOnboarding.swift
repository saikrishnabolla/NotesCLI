import Foundation
import NotesCore

enum EditorOnboarding {
    enum Choice: String, Sendable { case skipped, pending, enabled }
    enum Startup: Sendable { case running, needsAccessibility }
    static let step = "editor"

    static func shouldOffer(choice: Choice?, explicit: Bool = false, isEnabled: () throws -> Bool) rethrows -> Bool {
        if !explicit, choice == .skipped || choice == .enabled { return false }
        return try !isEnabled()
    }

    // Both the window and the terminal fallback save consent before starting
    // the signed editor. Only a successful startup establishes readiness.
    static func apply(enable: Bool, choice: Choice?, save: (Choice) throws -> Void,
                      start: () throws -> Startup) throws -> Choice {
        if let choice, choice != .pending { return choice }
        guard enable else { try save(.skipped); return .skipped }
        if choice == nil { try save(.pending) }
        guard try start() == .running else { return .pending }
        do { try save(.enabled) }
        catch {
            throw NotesError("editor_running_unrecorded", "The editor started and will run at login, but setup couldn’t save your choice.",
                             hint: "Run 'notescli editor --login disable' to turn it off.")
        }
        return .enabled
    }

    static func run(choice: Choice?, ask: () -> Bool?, save: (Choice) throws -> Void,
                    isEnabled: () throws -> Bool, openGuide: () throws -> Bool?, confirmAccess: () -> Bool,
                    start: () throws -> Startup, show: (String) -> Void) throws {
        guard try shouldOffer(choice: choice, isEnabled: isEnabled) else {
            if choice == nil { try save(.enabled) }
            return
        }
        guard let accepted = choice == .pending ? true : ask() else { return }
        let result = try apply(enable: accepted, choice: choice, save: save, start: start)
        if result == .skipped { return }
        if result == .pending {
            guard (try openGuide() ?? confirmAccess()),
                  try apply(enable: true, choice: .pending, save: save, start: start) == .enabled else {
                show("Editor setup is paused. Run 'notescli onboard' to resume.")
                return
            }
        }
        show("Editor enabled now and at login. Turn it off with 'notescli editor --login disable'.")
    }

    static func ask(read: () -> String? = { readLine() }) -> Bool? {
        while true {
            FileHandle.standardOutput.write(Data("Start the editor now and at login for slash commands and the formatting toolbar? It needs Accessibility. [y/N] ".utf8))
            guard let answer = read()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
            switch answer {
            case "y", "yes": return true
            case "", "n", "no": return false
            default: continue
            }
        }
    }

    static func wait(seconds: Double, probe: () throws -> Bool) rethrows -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if try probe() { return true }
            Thread.sleep(forTimeInterval: 0.5)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return false
    }

    static func confirmAccess() -> Bool {
        FileHandle.standardOutput.write(Data("Press Return after allowing Notes CLI, or type 'later' to finish for now: ".utf8))
        return readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
    }

    static func launch(_ job: EditorLogin) throws -> Startup {
        _ = try EditorSettingsStore.local.load().validate()
        let wasEnabled = try job.isEnabled()
        if !wasEnabled, EditorInstance.readyProcessID() != nil {
            throw NotesError("editor_already_running", "Quit the editor already running, then run 'notescli onboard' again.")
        }
        try job.enable()
        var runtime = EditorLoginRuntime.starting
        let ready = wait(seconds: 5) {
            let process = job.runtime()
            runtime = process.status
            if runtime == .stopped(4) { return true }
            guard runtime == .running, let pid = process.pid else { return false }
            return EditorInstance.readyProcessID() == pid
        }
        if ready && runtime == .running { return .running }
        if !wasEnabled { try job.disable() }
        if runtime == .stopped(4) { return .needsAccessibility }
        throw NotesError("editor_login_unavailable", runtime.message)
    }
}
