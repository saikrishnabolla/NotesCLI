import Foundation
import NotesCore

enum EditorOnboarding {
    enum Choice: String { case skipped, pending, enabled }
    enum Startup { case running, needsAccessibility }
    static let step = "editor"

    static func run(choice: Choice?, ask: () -> Bool?, save: (Choice) throws -> Void,
                    isEnabled: () throws -> Bool, openGuide: () -> Bool?, confirmAccess: () -> Bool,
                    start: () throws -> Startup, show: (String) -> Void) throws {
        guard choice != .skipped, choice != .enabled else { return }
        if choice == nil {
            if try isEnabled() { try save(.enabled); return }
            guard let accepted = ask() else { return }
            if !accepted { try save(.skipped); return }
            try save(.pending)
        }

        if try start() == .needsAccessibility {
            guard (openGuide() ?? confirmAccess()), try start() == .running else {
                show("Editor setup is paused. Run 'notescli onboard' to resume.")
                return
            }
        }
        try save(.enabled)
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
