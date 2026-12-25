import ArgumentParser
import Foundation
import NotesCore
import NotesSafety
import NotesSync

private func syncFolder(_ request: SyncOptions, options: GlobalOptions, allowDowngrade: Bool) throws -> SyncReport {
    let backend = try request.dryRun ? options.backends() : options.writable(live: true)
    guard backend.fidelity == .full else {
        throw NotesError("limited_read_unsupported", "Folder sync needs full Notes access to check attachments and sharing.")
    }
    // A preview must use the same attachment policy as the real writer.
    let writer = try bodyRewriteWriter(options: options, allowDowngrade: allowDowngrade, allowShared: false,
                                       assetBaseDirectory: request.directory, backend: backend)
    let allowed = WriteAllowlist(ProcessInfo.processInfo.environment["NOTESCLI_WRITE_FOLDERS"])
    var saved = Set<String>()
    let sync = MarkdownSync(reader: backend.reader, writer: writer, checkRoot: { try allowed.require($0.path) }, checkWrite: { note in
        try allowed.require(note.summary.folderPath)
        guard !request.dryRun, note.summary.isShared != true, saved.insert(note.summary.id.uuid).inserted else { return }
        _ = try SafetyExecutor.saveSnapshot(note, backend: backend, native: writer is NativeBodyWriter)
        let current = try backend.freshNote(note.summary.id)
        guard NoteRevision.value(current) == NoteRevision.value(note) else {
            throw NotesError("stale_note", "The note changed while saving its backup. Check both copies again.")
        }
    })
    return try sync.run(request)
}

struct SyncCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "sync", abstract: "Synchronize Markdown files with a Notes folder.")
    @OptionGroup var options: GlobalOptions
    @Argument(help: "Directory to sync, or 'status' to inspect the current directory.") var directory: String
    @Option var folder: String?
    @Option(name: .customLong("dir"), help: "Directory used by 'sync status'.") var statusDirectory: String?
    @Flag var propagateDeletes = false
    @Flag var allowDowngrade = false
    @Flag var dryRun = false

    func run() throws {
        let isStatus = directory == "status"
        let path = isStatus ? (statusDirectory ?? FileManager.default.currentDirectoryPath) : directory
        let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath, isDirectory: true).standardizedFileURL
        guard let selectedFolder = folder ?? MarkdownSync.syncedFolder(at: url) else {
            throw NotesError("invalid_sync_folder", "Provide --folder for the first sync.")
        }
        let request = SyncOptions(directory: url, folder: selectedFolder, propagateDeletes: propagateDeletes, dryRun: dryRun || isStatus)
        let report = try syncFolder(request, options: options, allowDowngrade: allowDowngrade)
        try printSync(report, json: options.json)
    }
}

struct SyncDaemonCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "sync-daemon", abstract: "Run Markdown sync at a fixed interval.")
    @OptionGroup var options: GlobalOptions
    @Argument var directory: String
    @Option var folder: String?
    @Option var interval: Double = 30
    @Flag var propagateDeletes = false
    @Flag var allowDowngrade = false
    @Flag var dryRun = false

    func validate() throws { if interval <= 0 { throw ValidationError("--interval must be greater than zero.") } }

    func run() throws {
        let url = URL(fileURLWithPath: NSString(string: directory).expandingTildeInPath, isDirectory: true).standardizedFileURL
        guard let selectedFolder = folder ?? MarkdownSync.syncedFolder(at: url) else {
            throw NotesError("invalid_sync_folder", "Provide --folder for the first sync.")
        }
        let request = SyncOptions(directory: url, folder: selectedFolder, propagateDeletes: propagateDeletes, dryRun: dryRun)
        while true {
            do {
                let report = try syncFolder(request, options: options, allowDowngrade: allowDowngrade)
                try printSync(report, json: options.json)
            } catch let error as NotesSyncError {
                if case .writeUnknown = error { throw error }
                Output.error(error.description)
            } catch { Output.error(String(describing: error)) }
            Thread.sleep(forTimeInterval: interval)
        }
    }
}

struct WatchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "watch", abstract: "Stream note create, modify, and delete events.")
    @OptionGroup var options: GlobalOptions
    @Option var folder: String?
    @Option var interval: Double = 2
    @Option(name: .customLong("exec")) var command: String?

    func validate() throws { if interval <= 0 { throw ValidationError("--interval must be greater than zero.") } }

    func run() throws {
        let backendName = options.backendName
        let poller = NoteEventPoller(makeReader: { try Backends.make(backendName).reader }, folder: folder)
        _ = try poller.poll()
        let wal = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.notes/NoteStore.sqlite-wal")
        let wakeup = backendName == "fake" ? nil : NotesDatabaseWakeup(walURL: wal)
        while true {
            if let wakeup { wakeup.wait(timeout: interval) }
            else { Thread.sleep(forTimeInterval: interval) }
            for event in try poller.poll() {
                if options.json { try Output.json(event) }
                else { Output.table(["EVENT", "ID", "TITLE", "FOLDER"], [[event.kind.rawValue, event.noteID, event.title, event.folder.joined(separator: " > ")]]) }
                if let command { try execute(command, event: event) }
            }
        }
    }

    private func execute(_ command: String, event: NoteEvent) throws {
        guard ProcessInfo.processInfo.environment["NOTESCLI_HOST_ACTIVE"] != "1" else {
            throw NotesError("host_command_refused", "watch --exec cannot run through the capability host.")
        }
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/sh"); process.arguments = ["-c", command]
        process.environment = ProcessInfo.processInfo.environment.merging([
            "NOTESCLI_BACKEND": options.backendName,
            "NOTESCLI_EVENT": event.kind.rawValue, "NOTESCLI_NOTE_ID": event.noteID,
            "NOTESCLI_TITLE": event.title, "NOTESCLI_FOLDER": event.folder.joined(separator: " > "),
        ]) { _, value in value }
        process.standardOutput = FileHandle.standardError; process.standardError = FileHandle.standardError
        try process.run(); process.waitUntilExit()
        if process.terminationStatus != 0 { Output.error("watch --exec exited with status \(process.terminationStatus).") }
    }
}

private func printSync(_ report: SyncReport, json: Bool) throws {
    if json { try Output.json(report) }
    else {
        Output.table(["ACTION", "ID", "PATH", "DETAIL"], report.actions.map { [$0.kind.rawValue, $0.noteID ?? "", $0.path ?? "", $0.message] })
        Output.error("Actions \(report.actions.count), conflicts \(report.conflicts), refused attachments \(report.refusedAttachments).")
    }
}
