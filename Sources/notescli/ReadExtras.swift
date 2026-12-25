import AppKit
import ArgumentParser
import Foundation
import NotesCore
import NotesIndex
import NotesStore

struct IndexStatusOutput: Encodable {
    var index: NotesIndexStatus
    var job: NotesIndexJobStatus
}

let supportedAttachmentKinds = Set(["image", "audio", "pdf", "scan", "drawing", "table", "checklist", "link", "file"])
func parseAttachmentKinds(_ values: [String]) throws -> [String] {
    let result = values.flatMap { $0.split(separator: "|").map { String($0).lowercased() } }
    guard result.allSatisfy(supportedAttachmentKinds.contains) else {
        throw NotesError("invalid_attachment_kind", "Use image, audio, pdf, scan, drawing, table, checklist, link, or file.")
    }
    return result
}

struct AnchorCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "anchor", subcommands: [AnchorAdd.self, AnchorList.self, AnchorResolve.self, AnchorPrune.self])
}
struct AnchorAdd: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "add")
    @OptionGroup var options: GlobalOptions
    @Argument var note: String
    @Option var heading: String?
    @Option var offset: Int?
    func validate() throws { guard (heading != nil) != (offset != nil) else { throw ValidationError("Choose one of --heading or --offset.") } }
    func run() throws {
        let reader = try options.writable().reader
        let value = try ParagraphAnchorStore(url: options.stateRoot.appendingPathComponent("anchors.sqlite")).add(note: reader.note(note), heading: heading, offset: offset)
        if options.json { try Output.json(value) } else { Output.table(["ID", "NOTE", "OFFSET"], [[value.id, value.noteShortID ?? value.noteID, String(value.originalOffset)]]) }
    }
}
struct AnchorList: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list")
    @OptionGroup var options: GlobalOptions
    @Argument var note: String?
    func run() throws {
        let values = try ParagraphAnchorStore(url: options.stateRoot.appendingPathComponent("anchors.sqlite"), readOnly: options.readOnly).list(noteRef: note)
        if options.json { try Output.json(values) }
        else { Output.table(["ID", "NOTE", "OFFSET", "HEADING"], values.map { [$0.id, $0.noteShortID ?? $0.noteID, String($0.currentOffset ?? $0.originalOffset), $0.heading ?? ""] }) }
    }
}
struct AnchorResolve: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "resolve")
    @OptionGroup var options: GlobalOptions
    @Argument var id: String
    func run() throws {
        let value = try ParagraphAnchorStore(url: options.stateRoot.appendingPathComponent("anchors.sqlite"), readOnly: options.readOnly).resolve(id, reader: options.backends().reader)
        if options.json { try Output.json(value) }
        else { Output.table(["ID", "NOTE", "OFFSET", "LENGTH", "RELOCATED"], [[value.anchor.id, value.anchor.noteShortID ?? value.anchor.noteID, String(value.offset), String(value.length), String(value.relocated)]]) }
    }
}
struct AnchorPrune: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "prune")
    @OptionGroup var options: GlobalOptions
    func run() throws {
        let count = try ParagraphAnchorStore(url: options.stateRoot.appendingPathComponent("anchors.sqlite")).prune(reader: options.writable().reader)
        if options.json { try Output.json(["pruned": count]) } else { Output.table(["PRUNED"], [[String(count)]]) }
    }
}

struct WaitSyncCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "wait-sync")
    @OptionGroup var options: GlobalOptions
    @Argument var note: String
    @Option var timeout: Double = 30
    func validate() throws { guard timeout >= 0 else { throw ValidationError("--timeout must be nonnegative.") } }
    func run() throws {
        let backend = try options.backends()
        try backend.requireLiveNotes()
        let resolved = try backend.reader.summary(note)
        let value = try NotesSyncWaiter.wait(for: resolved.id.uuid, timeout: timeout)
        if options.json { try Output.json(value) }
        else { Output.table(["NOTE", "STATUS", "SECONDS"], [[resolved.id.shortID ?? resolved.id.uuid, value.status, String(format: "%.2f", value.elapsed)]]) }
        if value.status != "synced" { throw NotesError("sync_timeout", "The note was not acknowledged before the timeout.") }
    }
}

enum TableReadFormat: String, ExpressibleByArgument { case markdown, json, csv }
struct ReadTableCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "table", subcommands: [TableShow.self, TableCreate.self, TableSet.self, TableFormatCell.self, TableAddRow.self, TableAddColumn.self, TableRemoveRow.self, TableRemoveColumn.self, TableConvertToText.self])
}
struct TableShow: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show")
    @OptionGroup var options: GlobalOptions
    @Argument var note: String
    @Option var attachment: String?
    @Option var format: TableReadFormat = .markdown
    @Flag(help: "Return decoded text and attribute runs for every cell as JSON.") var rich = false
    func run() throws {
        let value = try options.backends().reader.note(note)
        guard let tables = value.document?.tables, !tables.isEmpty else { throw NotesError("table_not_found", "The note has no decoded table.") }
        if rich {
            let cells = value.document?.tableCells ?? [:]
            if let attachment {
                guard let selected = cells[attachment] else { throw NotesError("table_not_found", "No rich table matches the attachment id.") }
                try Output.json([attachment: selected])
            } else { try Output.json(cells) }
            return
        }
        let selected: [(String, [[String]])]
        if let attachment {
            guard let rows = tables[attachment] else { throw NotesError("table_not_found", "No table matches the attachment id.") }
            selected = [(attachment, rows)]
        } else if tables.count == 1 { selected = [tables.first!] }
        else { selected = tables.sorted { $0.key < $1.key } }
        if options.json || format == .json { try Output.json(Dictionary(uniqueKeysWithValues: selected)); return }
        let chunks = selected.map { id, rows -> String in
            switch format {
            case .json: return ""
            case .csv: return rows.map { $0.map(csv).joined(separator: ",") }.joined(separator: "\n")
            case .markdown:
                guard let first = rows.first else { return "" }
                func row(_ cells: [String]) -> String { "| " + cells.map { $0.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: "<br>") }.joined(separator: " | ") + " |" }
                return ([row(first), "| " + first.map { _ in "---" }.joined(separator: " | ") + " |"] + rows.dropFirst().map(row)).joined(separator: "\n")
            }
        }
        if !options.quiet { print(chunks.joined(separator: "\n\n")) }
    }
    private func csv(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
}

enum ReadOpen {
    static func account(_ account: Account) throws { try select(kind: "account", id: account.id, name: account.name) }
    static func folder(_ folder: Folder) throws { try select(kind: "folder", id: folder.coreDataID ?? folder.id, name: folder.name) }
    private static func select(kind: String, id: String, name: String) throws {
        let source = #"function run(argv){const n=Application('com.apple.Notes');n.activate();const k=argv[0],id=argv[1],name=argv[2];const xs=k==='account'?n.accounts():n.folders();const x=xs.find(v=>String(v.id())===id)||xs.find(v=>String(v.name())===name);if(!x)throw new Error('not found');n.show(x);}"#
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", "-e", source, kind, id, name]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw NotesError("open_failed", "Notes could not select the item.") }
    }
    static func attachment(_ attachment: Attachment, reveal: Bool) throws {
        guard let path = attachment.filePath ?? attachment.fallbackRasterPath else { throw NotesError("attachment_unavailable", "The attachment file is not downloaded.") }
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = reveal ? ["-R", path] : [path]
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw NotesError("open_failed", "The attachment could not be opened.") }
    }
}
