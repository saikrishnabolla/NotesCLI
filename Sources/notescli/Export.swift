import ArgumentParser
import Foundation
import NotesCore
import NotesSync

enum ExportFormat: String, ExpressibleByArgument { case markdown, html, json, ndjson, sqlite, zip, pdf, docx, rtf, epub, bear, joplin, quiver }
enum ExportOrder: String, ExpressibleByArgument { case display, modified, created, title }

struct Export: ParsableCommand {
    private static let defaultOutput = "notes-export"
    @OptionGroup var options: GlobalOptions
    @Option var out: String = Export.defaultOutput
    @Option var folder: String?
    @Option var format: ExportFormat = .markdown
    @Flag(name: .customLong("attachments"), inversion: .prefixedNo) var attachments = true
    @Flag var embedMedia = false
    @Option(help: "Inline template or path to an existing template file.") var template: String?
    @Flag(help: "Open the Markdown template editor with a sample note. Use --template to load a template. No notes are exported.")
    var editTemplate = false
    @Option var filename: String?
    @Flag var obsidian = false
    @Flag var prune = false
    @Flag var combine = false
    @Flag var scansPDF = false
    @Option var order: ExportOrder = .display

    func validate() throws {
        if editTemplate && (format != .markdown || folder != nil || out != Self.defaultOutput || !attachments ||
                            embedMedia || filename != nil || obsidian || prune || combine || scansPDF || order != .display) {
            throw ValidationError("Use --edit-template on its own or with --template. Run the export separately.")
        }
        if embedMedia && format != .html { throw ValidationError("--embed-media requires --format html.") }
        if combine && format != .pdf { throw ValidationError("--combine requires --format pdf.") }
    }

    func run() throws {
        if editTemplate {
            let source = try template.map(ExportTemplateSource.resolve)
            try MainActor.assumeIsolated { try ExportTemplateEditor.run(source: source) }
            return
        }
        let reader = try options.backends().reader
        let output = URL(fileURLWithPath: NSString(string: out).expandingTildeInPath).standardizedFileURL
        let templateText = try template.map(ExportTemplateSource.resolve)?.text
        let exportOptions = ExportOptions(output: output, folder: folder,
            format: NotesExportFormat(rawValue: format.rawValue)!, includeAttachments: attachments,
            embedMedia: embedMedia, template: templateText, filenameTemplate: filename,
            obsidian: obsidian, prune: prune, combine: combine, scansPDF: scansPDF,
            order: NotesExportOrder(rawValue: order.rawValue)!)
        let report = try NotesExporter(reader: reader).run(exportOptions)
        for issue in report.incomplete { Output.error("Incomplete \(issue.noteID) \(issue.title): \(issue.reason)") }
        if options.json { try Output.json(report.files) }
        else {
            Output.table(["EXPORTED FILE"], report.files.map { [$0] })
            Output.error("Exported \(report.exported), unchanged \(report.unchanged), pruned \(report.pruned), incomplete \(report.incomplete.count).")
        }
    }
}

struct ExportTemplateSource: Sendable {
    let text: String
    var url: URL?

    static func resolve(_ argument: String) throws -> Self {
        let path = NSString(string: argument).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path) else { return Self(text: argument) }
        return try read(URL(fileURLWithPath: path))
    }

    static func read(_ url: URL) throws -> Self {
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        return Self(text: try InputFile.readText(file, kind: "template", maxBytes: InputFile.maxTextBytes), url: file)
    }

    static func save(_ text: String, to url: URL) throws -> Self {
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        guard file.isFileURL, InputFile.isAllowed(file.path) else {
            throw NotesError("input_path_refused", "Save the template in your home folder outside Library and hidden folders, a temporary folder, or an external volume.")
        }
        guard text.utf8.count <= InputFile.maxTextBytes else {
            throw NotesError("input_too_large", "Templates must be \(InputFile.byteText(InputFile.maxTextBytes)) or smaller.")
        }
        try Data(text.utf8).write(to: file, options: .atomic)
        return Self(text: text, url: file)
    }
}
