import ArgumentParser
import Foundation
import NotesCore
import NotesSync

struct FileCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "file", abstract: "Sync one Markdown file with one note.",
                                                    subcommands: [FilePull.self, FilePush.self, FileDiff.self])
}

private struct FilePull: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "pull")
    @OptionGroup var options: GlobalOptions
    @Argument var note: String
    @Argument var path: String
    @Flag var dryRun = false

    func run() throws {
        let backend = try options.backends()
        let report = try SingleFileSync(reader: backend.reader, writer: nil).pull(note: note, to: fileURL(path), dryRun: dryRun)
        try printFileSync(report, json: options.json)
    }
}

private struct FilePush: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "push")
    @OptionGroup var options: GlobalOptions
    @OptionGroup var write: WriteOptions
    @Option(name: .customLong("expect-file-sha256"), help: "Push only the exact Markdown file from a previous --dry-run --json preview.")
    var expectFileSHA256: String?
    @Argument var path: String

    func run() throws {
        let backend = try write.dryRun ? options.backends() : options.writable(live: true)
        guard backend.fidelity == .full else { throw NotesError("limited_read_unsupported", "File push needs full Notes access to check attachments and sharing.") }
        let url = fileURL(path)
        let source = try SingleFileSync.readSource(at: url, expectSHA256: expectFileSHA256)
        let markdown = MarkdownFile.parse(source, fallbackTitle: url.deletingPathExtension().lastPathComponent)
        warnAboutMarkdownHTML(markdown.body)
        guard let noteID = markdown.noteID else { throw NotesError("invalid_file", "The Markdown file must contain notes-id front matter.") }
        let note = try backend.reader.note("id:" + noteID)
        let writer = try bodyRewriteWriter(options: options, allowDowngrade: write.allowDowngrade,
                                           allowShared: write.allowShared, assetBaseDirectory: url.deletingLastPathComponent(),
                                           backend: backend, reviewedNote: note)
        let engine = writer is NativeBodyWriter ? "native" : "scripting"
        var arguments = ["path": url.path, "engine": engine]
        if let expectFileSHA256 { arguments["expect_file_sha256"] = expectFileSHA256 }
        let plan = DryRunPlan(operation: "filePush", target: note.summary.id.uuid, arguments: arguments,
                              resultingHTML: SafetyExecutor.html(note), engine: engine)
        let sync = SingleFileSync(reader: backend.reader, writer: writer)
        var report: FileSyncReport? = write.dryRun ? try sync.push(from: url, dryRun: true, reviewed: (source, note)) : nil
        if write.dryRun {
            report?.fileSHA256 = SingleFileSync.sourceSHA256(source)
            report?.revision = NoteRevision.value(note)
        }
        let result = try SafetyExecutor.run(backend, options: write, operation: "filePush", arguments: arguments, note: note,
            allowedPaths: [note.summary.folderPath], destructive: true, plan: plan, emitDryRun: false, action: {
                do {
                    let value = try sync.push(from: url, reviewed: (source, note))
                    report = value
                    return WriteResult(outcome: .verified, noteID: note.summary.id, message: value.message)
                } catch NotesSyncError.writeUnknown(let message) {
                    return WriteResult(outcome: .unknown, noteID: note.summary.id, message: message)
                }
            })
        if let report { try printFileSync(report, json: options.json) }
        else if let result { try outputEngineWrite(EngineWriteResponse(engine: engine, result: result), options: options) }
    }
}

private struct FileDiff: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "diff")
    @OptionGroup var options: GlobalOptions
    @Argument var path: String

    func run() throws {
        let backend = try options.backends()
        let report = try SingleFileSync(reader: backend.reader, writer: nil).diff(fileURL(path))
        try printFileSync(report, json: options.json)
    }
}

private func fileURL(_ value: String) -> URL {
    URL(fileURLWithPath: NSString(string: value).expandingTildeInPath).standardizedFileURL
}

private func printFileSync(_ report: FileSyncReport, json: Bool) throws {
    if json { try Output.json(report) }
    else {
        Output.table(["ACTION", "ID", "PATH", "DETAIL"],
                     [[report.action.rawValue, report.noteID, report.path, report.message]])
    }
}
