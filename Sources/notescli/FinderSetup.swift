import AppKit
import Darwin
import NotesCore
import NotesHost

enum FinderSetup {
    static let arguments = ["onboard", "--window"]
    static let reopen = Notification.Name("com.saikrishnabolla.notescli.reopen-setup")

    // Launch Services can send a second open to the running editor instead of
    // setup. Serialize those launches without putting a PID or note data on disk.
    static func lock(in directory: URL = FileManager.default.temporaryDirectory) throws -> Int32? {
        let url = directory.appendingPathComponent("com.saikrishnabolla.notescli.setup.lock")
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK, 0o600)
        if fd < 0 && errno == EWOULDBLOCK { return nil }
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_uid == getuid(),
              info.st_nlink == 1, info.st_mode & S_IFMT == S_IFREG else {
            if fd >= 0 { close(fd) }
            throw NotesError("setup_lock_unavailable", "Couldn’t check whether Notes CLI Setup is already open.")
        }
        return fd
    }

    static func acquire(readOnly: Bool, in directory: URL = FileManager.default.temporaryDirectory) throws -> Int32? {
        if let fd = try lock(in: directory) { return fd }
        // A read-only request must never send the user into a writable window.
        if readOnly {
            throw NotesError("setup_already_open", "Close the existing Notes CLI Setup window before starting read-only setup.")
        }
        DistributedNotificationCenter.default().postNotificationName(reopen, object: nil, userInfo: nil, deliverImmediately: true)
        return nil
    }

    static func installed(_ app: URL) -> Bool {
        app.standardizedFileURL.path == CapabilityHostPaths.sharedApp.path &&
            app.resolvingSymlinksInPath().path == CapabilityHostPaths.sharedApp.path
    }

    // The host accepts probes from the signed command. Keep the app identity for
    // the background service and editor, and run setup under the command identity.
    @MainActor static func open(replacingProcess: Bool) {
        let app = Bundle.main.bundleURL
        guard installed(app) else {
            let alert = NSAlert()
            alert.messageText = "Drag Notes CLI to Applications"
            alert.informativeText = "In Finder, drag Notes CLI onto the Applications folder. Then double-click Notes CLI in Applications to set it up."
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Show Applications")
            NSApplication.shared.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertSecondButtonReturn {
                NSWorkspace.shared.open(CapabilityHostPaths.sharedApp.deletingLastPathComponent())
            }
            return
        }
        if HostInstallation.validSignature(app) {
            let helper = app.appendingPathComponent(NotesCLIApplication.helperPath)
            let path = [ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin",
                        "/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin"].joined(separator: ":")
            if replacingProcess {
                unsetenv("NOTESCLI_FINDER_LAUNCH")
                setenv("PATH", path, 1)
                var argv = ([helper.path] + arguments).map { strdup($0) } + [nil]
                defer { argv.forEach { free($0) } }
                _ = helper.path.withCString { execv($0, &argv) }
            } else {
                // Reopening the app while the editor is running must leave it running.
                let task = Process()
                task.executableURL = helper
                task.arguments = arguments
                var environment = ProcessInfo.processInfo.environment
                environment["NOTESCLI_FINDER_LAUNCH"] = nil
                environment["PATH"] = path
                task.environment = environment
                task.standardInput = FileHandle.nullDevice
                if (try? task.run()) != nil { return }
            }
        }
        let alert = NSAlert()
        alert.messageText = "Couldn’t open Notes CLI Setup"
        alert.informativeText = "Get a fresh copy of Notes CLI and drag it to Applications. Leave permissions unchanged until setup opens."
        NSApplication.shared.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
