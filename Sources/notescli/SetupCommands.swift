import AppKit
import ArgumentParser
import Darwin
import Foundation
import NotesAutomation
import NotesCore
import NotesDiagrams
import NotesHost
import NotesIndex
import NotesMCP
import NotesNative
import NotesSafety
import NotesStore
import PencilKit

extension MCPToolMode: ExpressibleByArgument {}

enum MCPClient: String, CaseIterable, ExpressibleByArgument {
    case claudeCode = "claude-code"
    case claudeDesktop = "claude-desktop"
    case codex
    case cursor
    case vscode
    case tailscale
    case all

    static var concrete: [MCPClient] { [.claudeCode, .claudeDesktop, .codex, .cursor, .vscode] }
    static var installable: [MCPClient] { concrete + [.tailscale] }
    var label: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .claudeDesktop: return "Claude Desktop"
        case .codex: return "Codex"
        case .cursor: return "Cursor"
        case .vscode: return "VS Code"
        case .tailscale: return "Tailscale"
        case .all: return "All clients"
        }
    }
}

// Swift ArgumentParser shares an option group between the parent command and
// its subcommand. Separate options with the same name lose the selected mode.
struct MCPToolOptions: ParsableArguments {
    @Option(help: "Choose essential, standard or advanced tools.") var mode: MCPToolMode = .advanced
    @Flag(help: "Compatibility flag; write-enabled connections include native tools by default.") var allowNative = false
}

struct MCPRoot: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Run MCP on stdio or manage client connections.",
        subcommands: [MCPInstall.self, MCPUninstall.self, MCPStatus.self, MCPServe.self, MCPToken.self]
    )
    @OptionGroup var options: GlobalOptions
    @OptionGroup var toolOptions: MCPToolOptions

    func run() throws {
        let backend = try options.backends(live: true)
        let selectedWriter: (any NotesWriting)? = options.readOnly ? nil : try backend.writer()
        let nativeEnabled = toolOptions.allowNative || !options.readOnly
        let handler: MCPNativeHandler? = nativeEnabled && !backend.isFake ? { try mcpNativeCall($0, $1, reader: backend.reader) } : nil
        let environment = ProcessInfo.processInfo.environment
        let exposure = Self.exposure(environment: environment, executable: Bundle.main.executableURL)
        let server = try MCPServer(reader: backend.reader, writer: selectedWriter, readOnly: options.readOnly,
                               allowNative: nativeEnabled, nativeHandler: handler,
                               nativeAvailable: { !backend.isFake && UnifiedNative.nativeAvailable() },
                               syncWaiter: { try !backend.isFake && NoteSyncWaiter.wait(noteID: $0, modifiedAfter: $1, timeout: $2) },
                               preferNativeWrites: options.resolvedEngine == .native,
                               stateRoot: options.stateRoot, exposureProfile: exposure,
                               toolMode: toolOptions.mode, searchIndexURL: options.searchIndexURL, indexProgressURL: options.indexProgressURL,
                               readFidelity: backend.fidelity.rawValue, unavailableReadFields: backend.unavailableFields)
        server.run()
    }

    // Setup connects apps to the bundled helper. Keep the same restrictions
    // if that helper runs directly while the background service is offline.
    static func exposure(environment: [String: String], executable: URL?) -> MCPToolExposureProfile {
        if environment["NOTESCLI_MCP_REMOTE_SAFE"] == "1" || environment["NOTESCLI_HOST_ACTIVE"] == "1" ||
            executable.flatMap(SetupOperations.embeddedApp) != nil { return .remote }
        return .local
    }
}

struct MCPServe: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "serve", abstract: "Run an MCP transport.", shouldDisplay: false)
    @OptionGroup var options: GlobalOptions
    @Flag(help: "Serve authenticated Streamable HTTP on the configured loopback port.") var http = false

    func validate() throws {
        guard http else { throw ValidationError("Use --http.") }
    }

    func access(for config: MCPHTTPConfiguration) -> (readOnly: Bool, native: Bool) {
        (options.readOnly || config.readOnly, !options.readOnly && (config.allowNative || !config.readOnly))
    }

    func run() throws {
        if options.backendName == "fake" {
            throw NotesError("invalid_backend", "The HTTP service requires the default Notes backend.")
        }
        let config = try TailscaleMCP.loadConfiguration()
        try options.requireDefaultBackend()
        let backend = try options.backends(live: true)
        let (readOnly, nativeEnabled) = access(for: config)
        let writer: (any NotesWriting)? = readOnly ? nil : try backend.writer()
        let native: MCPNativeHandler? = nativeEnabled ? { try mcpNativeCall($0, $1, reader: backend.reader) } : nil
        let uploads = MCPUploads(endpoint: readOnly ? nil : config.endpoint)
        let mcp = MCPServer(reader: backend.reader, writer: writer, readOnly: readOnly,
                            allowNative: nativeEnabled, nativeHandler: native,
                            nativeAvailable: { UnifiedNative.nativeAvailable() },
                            syncWaiter: { try NoteSyncWaiter.wait(noteID: $0, modifiedAfter: $1, timeout: $2) },
                            writeFolders: config.writeFolders,
                            stateRoot: NotesSafetyPaths.applicationSupport, exposureProfile: .remote,
                            toolMode: config.mode, searchIndexURL: LocalNotesIndex.defaultURL, indexProgressURL: NotesIndexJobs.progressURL,
                            uploads: uploads,
                            readFidelity: backend.fidelity.rawValue, unavailableReadFields: backend.unavailableFields)
        let endpoint = try HTTPMCPServer.Configuration(
            port: UInt16(config.port),
            tokenProvider: { (try? TailscaleMCP.loadConfiguration())?.token },
            allowedHosts: config.allowedHosts,
            allowedOrigins: config.allowedOrigins
        )
        let server = HTTPMCPServer(configuration: endpoint, uploads: readOnly ? nil : uploads, handlerFactory: {
            let connection = mcp.makeConnection()
            return { mcp.handle($0, connection: connection) }
        })
        _ = try server.start()

        Darwin.signal(SIGTERM, SIG_IGN)
        Darwin.signal(SIGINT, SIG_IGN)
        let stopped = DispatchSemaphore(value: 0)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        term.setEventHandler { stopped.signal() }
        interrupt.setEventHandler { stopped.signal() }
        term.resume()
        interrupt.resume()
        MCPRunLoopWaiter.wait(for: stopped)
        server.stop()
        mcp.finishBackgroundTools()
    }
}

struct MCPToken: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "token", abstract: "Show or rotate the Tailscale MCP token.",
                                                    subcommands: [MCPTokenShow.self, MCPTokenRotate.self])
}

private struct MCPRemoteCredentials: Codable {
    var endpoint: String
    var token: String
}

struct MCPTokenShow: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show")
    @OptionGroup var options: GlobalOptions
    func run() throws {
        try options.requireDefaultBackend()
        let config = try TailscaleMCP.loadConfiguration()
        let value = MCPRemoteCredentials(endpoint: config.endpoint, token: config.token)
        if options.json { try Output.json(value) }
        else { Output.table(["ENDPOINT", "TOKEN"], [[value.endpoint, value.token]]) }
    }
}

struct MCPTokenRotate: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "rotate")
    @OptionGroup var options: GlobalOptions
    func run() throws {
        try options.requireDefaultBackend()
        try TailscaleMCP.rotateToken()
        let config = try TailscaleMCP.loadConfiguration()
        let value = MCPRemoteCredentials(endpoint: config.endpoint, token: config.token)
        if options.json { try Output.json(value) }
        else { print("Rotated the Tailscale MCP token. Run 'notescli mcp token show' to display it.") }
    }
}

private struct MCPDrawingExportAttachment: Codable {
    var attachmentID: String
    var typeUTI: String
    var drawingCount: Int
    var strokeCount: Int
}

private struct MCPDrawingExportValue: Codable {
    var format: String
    var mediaType: String
    var encoding: String
    var data: String
    var strokeCount: Int
    var attachments: [MCPDrawingExportAttachment]
}

private struct MCPFolderDateGroupingValue: Codable {
    var enabled: Bool
    var type: Int
}

private struct MCPAttachmentMarkupExportValue: Codable {
    var metadata: NativeAttachmentMarkupMetadata
    var path: String
}

private struct MCPAttachmentMarkupRenderValue: Codable {
    var path: String
    var byteCount: Int
}

private struct MCPCameraPhotoValue: Codable {
    var attachmentIDs: [String]
    var capturedCount: Int
}

private func mcpNativeCall(_ tool: String, _ arguments: [String: Any], reader: any NotesReading) throws -> MCPNativeResult {
    func string(_ key: String) -> String? { arguments[key] as? String }
    func integer(_ key: String) -> Int? { (arguments[key] as? NSNumber)?.intValue }
    func boolean(_ key: String) -> Bool? { arguments[key] as? Bool }
    func number(_ key: String) -> Double? { (arguments[key] as? NSNumber)?.doubleValue }
    func crop(_ key: String) -> ScanCrop? {
        guard let value = string(key) else { return nil }
        let points = value.split(separator: ";", omittingEmptySubsequences: false).compactMap { pair -> ScanPoint? in
            let values = pair.split(separator: ",", omittingEmptySubsequences: false)
            guard values.count == 2, let x = Double(values[0]), let y = Double(values[1]) else { return nil }
            return ScanPoint(x: x, y: y)
        }
        guard points.count == 4 else { return nil }
        return ScanCrop(bottomLeft: points[0], bottomRight: points[1], topLeft: points[2], topRight: points[3])
    }
    func ref() throws -> String {
        guard let value = string("ref") else { throw NotesError("invalid_arguments", "ref is required.") }
        return value
    }
    func reviewedNote() throws -> NativeWriteExpectation {
        guard let expected = arguments["_reviewedNote"] as? NativeWriteExpectation else {
            throw NotesError("stale_note", "Read the note again before applying this change.")
        }
        return expected
    }
    func result(_ value: NativeWriteResult) throws -> MCPNativeResult {
        try MCPNativeResult(result: value.writeResult, operationID: value.operationID, value: value)
    }
    func result(_ value: NativeRecordingResult) throws -> MCPNativeResult {
        try MCPNativeResult(result: value.write.writeResult, operationID: value.write.operationID, value: value)
    }
    func result(_ value: NativeScanResult) throws -> MCPNativeResult {
        try MCPNativeResult(result: value.write.writeResult, operationID: value.write.operationID, value: value)
    }
    func result(_ value: NativeScanPageReplacementResult) throws -> MCPNativeResult {
        try MCPNativeResult(result: value.write.writeResult, operationID: value.write.operationID, value: value)
    }
    func enumValue<T: RawRepresentable>(_ key: String, as type: T.Type, choices: String) throws -> T? where T.RawValue == String {
        guard let raw = string(key) else { return nil }
        guard let value = T(rawValue: raw) else { throw NotesError("invalid_arguments", "Invalid \(key); use \(choices).") }
        return value
    }
    func scriptValue() throws -> Int? {
        let selected = [("superscript", 1), ("subscript", -1), ("clear_script", 0)].filter { boolean($0.0) == true }
        guard selected.count <= 1 else { throw NotesError("invalid_arguments", "Choose one of superscript, subscript, or clear_script.") }
        return selected.first?.1
    }
    func drawing() throws -> PKDrawing {
        guard let path = string("svg") else { throw NotesError("invalid_arguments", "svg is required.") }
        let width = number("width")
        if let width, width <= 0 { throw NotesError("invalid_arguments", "width must be greater than zero.") }
        let ink: DrawingInk
        if let raw = string("ink") {
            guard let value = DrawingInk(rawValue: raw) else { throw NotesError("invalid_arguments", "Invalid ink; use pen, marker, pencil, or monoline.") }
            ink = value
        } else { ink = .pen }
        let fit: SVGFit
        if let raw = string("fit") {
            guard let value = SVGFit(rawValue: raw) else { throw NotesError("invalid_arguments", "Invalid fit; use contain or stretch.") }
            fit = value
        } else { fit = .contain }
        let fill: SVGFillMode
        if let raw = string("fill") {
            guard let value = SVGFillMode(rawValue: raw) else { throw NotesError("invalid_arguments", "Invalid fill; use outline or hatch.") }
            fill = value
        } else { fill = .outline }
        let color: DrawingColor?
        if let raw = string("color") {
            let hex = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
            guard hex.count == 6, let rgb = UInt32(hex, radix: 16) else {
                throw NotesError("invalid_arguments", "color must be a six-digit hex color.")
            }
            color = DrawingColor(red: Double((rgb >> 16) & 255) / 255,
                                 green: Double((rgb >> 8) & 255) / 255,
                                 blue: Double(rgb & 255) / 255)
        } else { color = nil }
        let size: DrawingSize?
        if let raw = string("size") {
            let values = raw.lowercased().split(separator: "x", maxSplits: 1).compactMap { Double($0) }
            guard values.count == 2, values[0] > 0, values[1] > 0 else {
                throw NotesError("invalid_arguments", "size must be WIDTHxHEIGHT with positive numbers.")
            }
            size = DrawingSize(width: values[0], height: values[1])
        } else { size = nil }
        let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
        return try SVGDrawingConverter.drawing(contentsOf: url, options: SVGDrawingOptions(
            ink: ink, width: width, color: color, blackAndWhite: boolean("bw") ?? false,
            size: size, fit: fit, fill: fill
        ))
    }
    let writer = NativeNotesWriter()
    let allowShared = boolean("allow_shared") ?? false
    if tool.hasPrefix("attachment_markup_"), reader is InMemoryNotes {
        throw NotesError("native_unavailable", "Editable markup is unavailable with the fake backend.")
    }
    switch tool {
    case "camera_devices":
        return try MCPNativeResult(value: AVCaptureCameraImageSource().devices())
    case "camera_photo":
        let request = try CameraCaptureRequest(device: string("device"), delay: number("delay") ?? 0,
                                               count: integer("count") ?? 1)
        let images = try AVCaptureCameraImageSource().capture(request)
        var attachments: [NativeAttachmentResult] = []
        for (index, image) in images.enumerated() {
            attachments.append(try writer.insertFrozenFile(
                ref(), frozen: image, position: integer("position").map { $0 + index },
                imageView: nil, allowShared: allowShared
            ))
        }
        let last = attachments.last!
        return try MCPNativeResult(result: last.write.writeResult, operationID: last.write.operationID,
                                   value: MCPCameraPhotoValue(attachmentIDs: attachments.map(\.attachmentID),
                                                              capturedCount: images.count))
    case "camera_scan":
        let request = try CameraCaptureRequest(device: string("device"), delay: number("delay") ?? 0,
                                               count: integer("count") ?? 1)
        let captured = try AVCaptureCameraImageSource().capture(request)
        let pages = try captured.map(ScanCorrection.correctedPage)
        return try result(writer.insertScan(ref(), pages: pages, position: integer("position"),
                                            allowShared: allowShared))
    case "journal_get_checklist_auto_sort": return try MCPNativeResult(value: writer.checklistAutoSortEnabled())
    case "journal_get_default_account": return try MCPNativeResult(value: writer.defaultAccountIdentifier())
    case "journal_get_smart_folder_query": return try MCPNativeResult(value: writer.smartFolderQuery(ref()))
    case "get_folder_date_grouping":
        let folderID = try ref()
        return try MCPNativeResult(value: MCPFolderDateGroupingValue(
            enabled: writer.folderSort(folderID).groupsByDate,
            type: SQLiteNotesStore(refresh: true).folderDateHeadersType(folderID)
        ))
    case "get_default_paragraph_style":
        let style = try writer.defaultParagraphStyle()
        return try MCPNativeResult(value: ["style": style.rawValue, "value": String(style.value)])
    case "get_notes_settings":
        return try MCPNativeResult(value: writer.notesSettings())
    case "get_note_container_view":
        guard let view = try writer.noteContainerView() else {
            throw NotesError("view_state_unavailable", "Notes has not saved a main window state yet.")
        }
        return try MCPNativeResult(value: view)
    case "_journal_get_notes_preference":
        guard let setting = NativeNotesPreference(rawValue: string("setting") ?? "") else {
            throw NotesError("invalid_setting", "Unknown Notes preference.")
        }
        return try MCPNativeResult(value: writer.notesPreference(setting))
    case "set_query_date_grouping", "set_auto_format_markdown", "set_dark_backgrounds", "set_show_note_count",
         "_journal_set_notes_preference":
        let name = tool == "_journal_set_notes_preference" ? string("setting") : MCPServer.notesPreferenceTools[tool]
        guard let setting = NativeNotesPreference(rawValue: name ?? "") else {
            throw NotesError("invalid_setting", "Unknown Notes preference.")
        }
        let state: NativePreferenceState
        if tool == "_journal_set_notes_preference" {
            guard let parsed = NativePreferenceState(rawValue: string("state") ?? "") else {
                throw NotesError("invalid_journal", "The recorded Notes preference state is invalid.")
            }
            state = parsed
        } else {
            guard let enabled = boolean("enabled") else { throw NotesError("invalid_arguments", "enabled must be true or false.") }
            state = enabled ? .on : .off
        }
        let expected = try string("expected_state").map { value -> NativePreferenceState in
            guard let parsed = NativePreferenceState(rawValue: value) else {
                throw NotesError("invalid_journal", "The recorded Notes preference result is invalid.")
            }
            return parsed
        }
        return try result(writer.setNotesPreference(setting, state: state, expectedCurrent: expected))
    case "set_global_note_sort":
        guard let sort = NativeGlobalNoteSort(rawValue: string("sort") ?? "") else {
            throw NotesError("invalid_global_sort", "Use modified, created, or title.")
        }
        let expected = try string("expected_sort").map { value -> NativeGlobalNoteSort in
            guard let parsed = NativeGlobalNoteSort(rawValue: value) else {
                throw NotesError("invalid_journal", "The recorded global-sort result is invalid.")
            }
            return parsed
        }
        return try result(writer.setGlobalNoteSort(sort, expectedCurrent: expected))
    case "set_global_date_grouping":
        return try result(writer.setGlobalDateGrouping(boolean("enabled")!, expectedCurrent: boolean("expected_enabled")))
    case "set_default_text_size":
        return try result(writer.setDefaultTextSize(integer("points")!, expectedCurrent: integer("expected_points")))
    case "set_resume_last_quick_note":
        return try result(writer.setResumeLastQuickNote(boolean("enabled")!, expectedCurrent: boolean("expected_enabled")))
    case "set_auto_convert_tags":
        return try result(writer.setAutoConvertToTags(boolean("enabled")!, expectedCurrent: boolean("expected_enabled")))
    case "create_quick_note":
        let value = try writer.createQuickNote(title: string("title")!, markdown: string("body")!,
                                               folder: string("folder"), allowShared: allowShared)
        return try MCPNativeResult(result: value.write.writeResult, operationID: value.write.operationID, value: value)
    case "set_quick_note":
        return try result(writer.setQuickNote(try ref(), enabled: boolean("enabled")!,
                                              expectedCurrent: boolean("expected_enabled"), allowShared: allowShared))
    case "ocr_attachment":
        let note = try reader.note(try ref())
        let attachment = try OCRAttachmentResolver.resolve(note.attachments, attachmentID: string("attachment_id"))
        guard let path = attachment.filePath else { throw NotesError("attachment_unavailable", "The image attachment is not downloaded.") }
        return try MCPNativeResult(value: OCRRecognition.recognize(fileURL: URL(fileURLWithPath: path),
                                                                    languages: arguments["languages"] as? [String],
                                                                    title: string("title") ?? attachment.title))
    case "ocr_set":
        let clear = boolean("clear") ?? false
        guard clear != (string("text") != nil) else {
            throw NotesError("invalid_ocr_text", "Provide exactly one of text or clear=true.")
        }
        return try result(writer.setOCRSummary(
            try ref(), attachmentID: string("attachment_id")!, summary: clear ? nil : string("text"),
            allowShared: allowShared
        ))
    case "image_labels_set":
        let clear = boolean("clear") ?? false
        guard clear != (string("text") != nil) else {
            throw NotesError("invalid_image_labels", "Provide exactly one of text or clear=true.")
        }
        return try result(writer.setImageClassificationSummary(
            try ref(), attachmentID: string("attachment_id")!, summary: clear ? nil : string("text"),
            allowShared: allowShared
        ))
    case "handwriting_recognize":
        return try MCPNativeResult(value: writer.recognizeHandwriting(
            try ref(), attachmentID: string("attachment_id")!, locale: string("locale") ?? "en-US"
        ))
    case "handwriting_persist":
        let value = try writer.recognizeAndPersistHandwriting(
            try ref(), attachmentID: string("attachment_id")!, locale: string("locale") ?? "en-US",
            allowShared: allowShared
        )
        guard let write = value.write else { throw NotesError("invalid_native_result", "The handwriting write returned no result.") }
        return try MCPNativeResult(result: write.writeResult, operationID: write.operationID, value: value)
    case "handwriting_set":
        let clear = boolean("clear") ?? false
        guard clear != (string("text") != nil) else {
            throw NotesError("invalid_handwriting_text", "Provide exactly one of text or clear=true.")
        }
        return try result(writer.setHandwritingSummary(
            try ref(), attachmentID: string("attachment_id")!, summary: clear ? nil : string("text"),
            allowShared: allowShared
        ))
    case "paper_add":
        guard let encoded = string("pdf"), let data = Data(base64Encoded: encoded) else {
            throw NotesError("invalid_paper_pdf", "pdf must be valid base64.")
        }
        let frozen = try FrozenAttachmentInput(data: data, suggestedName: string("filename") ?? "paper.pdf")
        let value = try writer.insertPaperDocument(
            try ref(), frozen: frozen, subtype: string("subtype") ?? "pdf",
            position: integer("position"), allowShared: allowShared
        )
        return try MCPNativeResult(result: value.write.writeResult, operationID: value.write.operationID, value: value)
    case "paper_regenerate_fallback":
        let value = try writer.regenerateFallbackPDF(
            try ref(), attachmentID: string("attachment_id")!, allowShared: allowShared
        )
        return try MCPNativeResult(result: value.write.writeResult, operationID: value.write.operationID, value: value)
    case "map_add":
        guard let url = URL(string: string("url") ?? "") else { throw NotesError("invalid_map_url", "The Apple Maps URL is invalid.") }
        try NativeMapURL.validate(url)
        return try result(writer.insertMap(try ref(), url: url, position: integer("position"), allowShared: allowShared))
    case "scan_add":
        guard let encoded = arguments["pages"] as? [String], (1...NativeNotesWriter.maximumScanPages).contains(encoded.count) else {
            throw NotesError("invalid_scan_page_count", "A scanned document requires between 1 and 100 image pages.")
        }
        let encodedLimit = NativeNotesWriter.maximumScanBytes * 4 / 3 + encoded.count * 4
        guard encoded.reduce(0, { $0 + $1.utf8.count }) <= encodedLimit else {
            throw NotesError("scan_too_large", "Scanned documents are limited to 200 MB across all pages.")
        }
        let names = arguments["page_names"] as? [String] ?? encoded.indices.map { "page-\($0 + 1).png" }
        guard names.count == encoded.count else { throw NotesError("invalid_scan_page_names", "page_names must match pages.") }
        let sourcePages = try zip(encoded, names).map { value, name -> FrozenAttachmentInput in
            guard let data = Data(base64Encoded: value) else { throw NotesError("invalid_scan_page", "Every scan page must be valid base64.") }
            return try FrozenAttachmentInput(data: data, suggestedName: name)
        }
        guard boolean("perspective_correct") != true else {
            throw NotesError("scan_correction_not_prepared", "The MCP safety layer must prepare perspective-corrected pages before native dispatch.")
        }
        try ScanCorrection.validateImages(at: sourcePages.map(\.url), requireUpOrientation: false)
        return try result(writer.insertScan(try ref(), pages: sourcePages, position: integer("position"), allowShared: allowShared))
    case "scan_append":
        guard let encoded = arguments["pages"] as? [String], (1...NativeNotesWriter.maximumScanPages).contains(encoded.count) else {
            throw NotesError("invalid_scan_page_count", "A scanned document requires between 1 and 100 image pages.")
        }
        let names = arguments["page_names"] as? [String] ?? encoded.indices.map { "page-\($0 + 1).png" }
        guard names.count == encoded.count else { throw NotesError("invalid_scan_page_names", "page_names must match pages.") }
        let sourcePages = try zip(encoded, names).map { value, name -> FrozenAttachmentInput in
            guard let data = Data(base64Encoded: value) else { throw NotesError("invalid_scan_page", "Every scan page must be valid base64.") }
            return try FrozenAttachmentInput(data: data, suggestedName: name)
        }
        guard boolean("perspective_correct") != true else {
            throw NotesError("scan_correction_not_prepared", "The MCP safety layer must prepare perspective-corrected pages before native dispatch.")
        }
        try ScanCorrection.validateImages(at: sourcePages.map(\.url), requireUpOrientation: false)
        return try result(writer.appendScanPages(
            try ref(), attachmentID: string("attachment_id")!, pages: sourcePages,
            expectedPageIDs: arguments["expected_page_ids"] as? [String], allowShared: allowShared))
    case "set_folder_date_grouping":
        return try result(writer.setFolderDateGrouping(try ref(), type: boolean("enabled")! ? 2 : 1,
                                                       expectedCurrentType: integer("expected_type"), allowShared: allowShared))
    case "_journal_set_folder_date_grouping_type":
        return try result(writer.setFolderDateGrouping(try ref(), type: integer("type")!,
                                                       expectedCurrentType: integer("expected_type"), allowShared: allowShared))
    case "set_default_paragraph_style":
        guard let style = NativeDefaultParagraphStyle(rawValue: string("style") ?? "") else {
            throw NotesError("invalid_style", "Use title, heading, subheading, or body.")
        }
        let expected = try string("expected_style").map { value -> NativeDefaultParagraphStyle in
            guard let parsed = NativeDefaultParagraphStyle(rawValue: value) else {
                throw NotesError("invalid_journal", "The recorded default-style result is invalid.")
            }
            return parsed
        }
        return try result(writer.setDefaultParagraphStyle(style, expectedCurrent: expected))
    case "recording_add":
        guard !(boolean("transcribe") == true && string("transcript_path") != nil) else {
            throw NotesError("invalid_transcript_file", "Choose transcribe or transcript_path, not both.")
        }
        let prepared = try AudioTranscriber.prepareBlocking(URL(fileURLWithPath: NSString(string: string("path")!).expandingTildeInPath), title: string("title"))
        let segments = try mcpRecordingTranscript(arguments: arguments, prepared: prepared.url)
        let frozen = try FrozenAttachmentInput(file: prepared.url)
        return try result(writer.insertRecording(ref(), frozen: frozen, title: string("title"), duration: prepared.duration,
                                                 transcript: segments, allowShared: allowShared))
    case "recording_create":
        guard !(boolean("transcribe") == true && string("transcript_path") != nil) else {
            throw NotesError("invalid_transcript_file", "Choose transcribe or transcript_path, not both.")
        }
        let prepared = try AudioTranscriber.prepareBlocking(URL(fileURLWithPath: NSString(string: string("path")!).expandingTildeInPath), title: string("title"))
        let segments = try mcpRecordingTranscript(arguments: arguments, prepared: prepared.url)
        let frozen = try FrozenAttachmentInput(file: prepared.url)
        return try result(writer.createRecordingNote(folder: string("folder"), title: string("title")!, frozen: frozen,
                                                      duration: prepared.duration, transcript: segments, allowShared: allowShared))
    case "recording_transcribe":
        let note = try reader.note(ref())
        var recordings = note.attachments.filter { ($0.childAttachmentIDs?.isEmpty == false) && ($0.transcriptWords?.isEmpty != false) }
        if let selected = string("attachment") { recordings = recordings.filter { $0.id.caseInsensitiveCompare(selected) == .orderedSame } }
        guard !recordings.isEmpty else { throw NotesError("recording_not_found", "No matching recording without a transcript was found.") }
        if string("transcript_path") != nil, recordings.count != 1 {
            throw NotesError("invalid_transcript_file", "transcript_path requires exactly one matching recording; provide attachment.")
        }
        var transcripts: [String: [TranscriptWord]] = [:]
        if let path = string("transcript_path") {
            transcripts[recordings[0].id] = try AudioTranscriber.readTranscriptFile(URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)).segments
        } else {
            for recording in recordings {
                transcripts[recording.id] = try AudioTranscriber.transcribeRecordingBlocking(recording, locale: string("locale"))
            }
        }
        return try result(writer.writeRecordingTranscripts(note.summary.id.reference, transcripts: transcripts, allowShared: allowShared))
    case "recording_summary_clear":
        return try result(writer.deleteRecordingSummary(
            ref(), attachmentID: string("attachment_id")!, allowShared: allowShared
        ))
    case "create_note":
        let paths = arguments["attachments"] as? [String] ?? []
        let frozen = try paths.map { try FrozenAttachmentInput(file: URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath)) }
        let value = try writer.createNote(title: string("title")!, markdown: string("body")!, folder: string("folder"), attachments: frozen, allowShared: allowShared)
        return try MCPNativeResult(result: value.write.writeResult, operationID: value.write.operationID, value: value)
    case "create_report":
        let body = string("body"), file = string("file")
        guard (body == nil) != (file == nil) else {
            throw NotesError("invalid_report_source", "Provide exactly one of body or file.")
        }
        let markdown: String
        let base: URL
        if let file {
            let source = URL(fileURLWithPath: NSString(string: file).expandingTildeInPath).standardizedFileURL
            markdown = try readReportMarkdown(source)
            base = source.deletingLastPathComponent()
        } else {
            markdown = body!
            base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        }
        let value = try NotesReportWriter().create(NativeReportRequest(
            title: string("title")!, markdown: markdown, assetBaseDirectory: base,
            folder: string("folder"), tags: arguments["tags"] as? [String] ?? [],
            attachments: arguments["attachments"] as? [String] ?? [],
            replace: boolean("replace") == true, allowShared: allowShared
        ))
        return try MCPNativeResult(result: value.write.writeResult, operationID: value.write.operationID, value: value)
    case "scan_page_state":
        return try MCPNativeResult(value: writer.scanPageState(ref(), attachmentID: string("attachment_id")!, pageID: string("page_id")!))
    case "scan_filter":
        guard let filter = NativeScanFilter(rawValue: string("filter") ?? "") else { throw NotesError("invalid_scan_filter", "Unknown scan filter.") }
        let expected = string("expected_filter").flatMap(NativeScanFilter.init(rawValue:))
        return try result(writer.setScanFilter(ref(), attachmentID: string("attachment_id")!, pageID: string("page_id")!,
                                               filter: filter, expectedCurrent: expected, allowShared: allowShared))
    case "scan_rotate":
        guard let orientation = NativeScanOrientation(rawValue: string("orientation") ?? "") else { throw NotesError("invalid_scan_orientation", "Unknown scan orientation.") }
        let expected = string("expected_orientation").flatMap(NativeScanOrientation.init(rawValue:))
        return try result(writer.setScanOrientation(ref(), attachmentID: string("attachment_id")!, pageID: string("page_id")!,
                                                    orientation: orientation, expectedCurrent: expected, allowShared: allowShared))
    case "scan_crop":
        guard let blx = number("bottom_left_x"), let bly = number("bottom_left_y"),
              let brx = number("bottom_right_x"), let bry = number("bottom_right_y"),
              let tlx = number("top_left_x"), let tly = number("top_left_y"),
              let trx = number("top_right_x"), let tryValue = number("top_right_y") else {
            throw NotesError("invalid_scan_crop", "All eight scan crop coordinates are required.")
        }
        let value = ScanCrop(bottomLeft: ScanPoint(x: blx, y: bly), bottomRight: ScanPoint(x: brx, y: bry),
                             topLeft: ScanPoint(x: tlx, y: tly), topRight: ScanPoint(x: trx, y: tryValue))
        return try result(writer.setScanCrop(ref(), attachmentID: string("attachment_id")!, pageID: string("page_id")!,
                                             crop: value, expectedCurrent: crop("expected_crop"), allowShared: allowShared))
    case "scan_detect_edges":
        return try MCPNativeResult(value: writer.detectScanCrop(
            ref(), attachmentID: string("attachment_id")!, pageID: string("page_id")!))
    case "scan_move":
        return try result(writer.moveScanPage(ref(), attachmentID: string("attachment_id")!, pageID: string("page_id")!,
                                              toIndex: integer("to_index")!, expectedPageIDs: arguments["expected_page_ids"] as? [String],
                                              allowShared: allowShared))
    case "scan_reorder":
        guard let pageIDs = arguments["page_ids"] as? [String] else {
            throw NotesError("invalid_scan_page_order", "page_ids must be an array of strings.")
        }
        return try result(writer.reorderScanPages(
            ref(), attachmentID: string("attachment_id")!, pageIDs: pageIDs,
            expectedPageIDs: arguments["expected_page_ids"] as? [String], allowShared: allowShared
        ))
    case "scan_replace":
        guard let encoded = string("page"), let data = Data(base64Encoded: encoded) else {
            throw NotesError("invalid_scan_page", "page must be valid base64.")
        }
        let source = try FrozenAttachmentInput(data: data, suggestedName: string("page_name") ?? "replacement.png")
        let page = boolean("perspective_correct") == true ? try ScanCorrection.correctedPage(source) : source
        return try result(writer.replaceScanPage(
            ref(), attachmentID: string("attachment_id")!, pageID: string("page_id")!, page: page,
            expectedPageIDs: arguments["expected_page_ids"] as? [String], allowShared: allowShared
        ))
    case "scan_correct":
        return try result(writer.correctScanPage(
            ref(), attachmentID: string("attachment_id")!, pageID: string("page_id")!,
            expectedPageIDs: arguments["expected_page_ids"] as? [String], allowShared: allowShared
        ))
    case "scan_delete":
        return try result(writer.deleteScanPage(ref(), attachmentID: string("attachment_id")!, pageID: string("page_id")!,
                                                expectedPageIDs: arguments["expected_page_ids"] as? [String],
                                                allowShared: allowShared))
    case "_journal_restore_scan_page":
        return try result(writer.restoreScanPage(ref(), attachmentID: string("attachment_id")!, pageID: string("page_id")!,
                                                 toIndex: integer("to_index")!, expectedPageIDs: arguments["expected_page_ids"] as? [String],
                                                 allowShared: allowShared))
    case "_journal_delete_scan_pages":
        guard let pageIDs = arguments["page_ids"] as? [String] else {
            throw NotesError("invalid_arguments", "page_ids must be an array of strings.")
        }
        return try result(writer.deleteScanPages(ref(), attachmentID: string("attachment_id")!, pageIDs: pageIDs,
                                                expectedPageIDs: arguments["expected_page_ids"] as? [String],
                                                allowShared: allowShared))
    case "update_note", "write_markdown":
        return try result(writer.writeMarkdown(ref(), markdown: string("body")!, dryRun: false, backup: false,
                                                allowShared: allowShared, expected: reviewedNote()))
    case "append_to_note":
        return try result(writer.appendMarkdown(ref(), markdown: string("body")!, allowShared: allowShared, expected: reviewedNote()))
    case "prepend_to_note":
        return try result(writer.prependMarkdown(ref(), markdown: string("body")!, allowShared: allowShared, expected: reviewedNote()))
    case "insert_under_heading":
        return try result(writer.insertMarkdown(ref(), underHeading: string("heading")!, markdown: string("body")!,
                                                 allowShared: allowShared, expected: reviewedNote()))
    case "replace_section":
        return try result(writer.replaceSection(ref(), heading: string("heading")!, markdown: string("body")!,
                                                 allowShared: allowShared, expected: reviewedNote()))
    case "replace_text":
        return try result(writer.replaceText(ref(), find: string("find")!, replacement: string("replacement")!,
                                              allowShared: allowShared, expected: reviewedNote()))
    case "attach_pasteboard":
        let value = try writer.insertFrozenFile(ref(), frozen: frozenPasteboardInput(), position: integer("position"), imageView: string("view"), allowShared: allowShared)
        return try MCPNativeResult(result: value.write.writeResult, operationID: value.write.operationID, value: value)
    case "add_url":
        guard let url = URL(string: string("url") ?? "") else { throw NotesError("invalid_url", "The URL is invalid.") }
        return try result(writer.insertURL(ref(), url: url, card: boolean("card") ?? false, position: integer("position"), allowShared: allowShared))
    case "link_capture":
        guard let url = URL(string: string("url") ?? "") else { throw NotesError("invalid_url", "The URL is invalid.") }
        let title = string("title") ?? url.host ?? url.absoluteString
        return try result(writer.insertSynapseLink(ref(), url: url, title: title,
                                                  position: integer("position"), allowShared: allowShared))
    case "smart_folder_create":
        return try result(writer.createSmartFolder(name: string("name")!, tags: arguments["tags"] as! [String], matchAll: string("match") == "all"))
    case "smart_folder_rename":
        return try result(writer.renameSmartFolder(ref(), name: string("name")!, expectedCount: integer("expected_count")!))
    case "smart_folder_edit_rules":
        return try result(writer.editSmartFolderRules(ref(), queryJSON: string("query_json")!, expectedCount: integer("expected_count")!,
                                                      expectedCurrentQuery: string("expected_query_json")))
    case "smart_folder_edit_typed":
        func date(_ key: String) throws -> Date? { try string(key).map { try NotePresentation.date($0) } }
        func match(_ key: String, default fallback: SmartFolderRuleMatch) throws -> SmartFolderRuleMatch {
            guard let value = string(key) else { return fallback }
            guard let result = SmartFolderRuleMatch(rawValue: value) else { throw NotesError("invalid_smart_folder_rules", "\(key) must be all or any.") }
            return result
        }
        let sections = try (arguments["attachments"] as? [String] ?? []).map { value -> SmartFolderAttachmentSection in
            guard let section = SmartFolderAttachmentSection(name: value) else { throw NotesError("invalid_smart_folder_rules", "Unknown attachment rule: \(value).") }
            return section
        }
        let rules = SmartFolderRules(match: try match("match", default: .all), tags: arguments["tags"] as? [String] ?? [],
                                     tagsMatch: try match("tags_match", default: .any),
                                     createdFrom: try date("created_from"), createdTo: try date("created_to"),
                                     modifiedFrom: try date("modified_from"), modifiedTo: try date("modified_to"),
                                     folders: arguments["folders"] as? [String] ?? [], checklists: arguments["checklists"] as? Bool,
                                     attachmentSections: sections, shared: arguments["shared"] as? Bool, locked: arguments["locked"] as? Bool,
                                     mentions: arguments["mentions"] as? Bool, quickNotes: arguments["quick_notes"] as? Bool)
        return try result(writer.editSmartFolderRules(ref(), queryJSON: rules.json(), expectedCount: integer("expected_count")!,
                                                      expectedCurrentQuery: string("expected_query_json")))
    case "smart_folder_delete":
        return try result(writer.deleteSmartFolder(ref(), expectedCount: integer("expected_count")!))
    case "checklist_list": return try MCPNativeResult(value: writer.checklistItems(ref()))
    case "checklist_add": return try result(writer.insertChecklist(ref(), text: string("text")!, position: integer("position"), allowShared: (boolean("allow_shared") ?? false)))
    case "checklist_toggle":
        let selection: ChecklistSelection
        if let index = integer("index") { selection = .index(index) }
        else if let text = string("text") { selection = .text(text) }
        else { throw NotesError("invalid_arguments", "index or text is required.") }
        return try result(writer.toggleChecklist(ref(), selection: selection, done: boolean("done"), allowShared: (boolean("allow_shared") ?? false)))
    case "checklist_check_all": return try result(writer.setAllChecklist(ref(), done: true, allowShared: (boolean("allow_shared") ?? false)))
    case "checklist_uncheck_all": return try result(writer.setAllChecklist(ref(), done: false, allowShared: (boolean("allow_shared") ?? false)))
    case "checklist_clear_done": return try result(writer.deleteCompleted(ref(), allowShared: (boolean("allow_shared") ?? false)))
    case "checklist_auto_sort":
        return try result(writer.setChecklistAutoSort(boolean("enabled")!, expectedCurrent: boolean("expected_enabled")))
    case "pin_note": return try result(writer.setPinned(ref(), pinned: true, allowShared: (boolean("allow_shared") ?? false)))
    case "unpin_note": return try result(writer.setPinned(ref(), pinned: false, allowShared: (boolean("allow_shared") ?? false)))
    case "tag_add": return try result(writer.addTag(ref(), tag: string("tag")!, position: integer("position"), allowShared: (boolean("allow_shared") ?? false)))
    case "tag_remove": return try result(writer.removeTag(ref(), tag: string("tag")!, allowShared: (boolean("allow_shared") ?? false)))
    case "tag_rename": return try result(writer.renameTag(string("tag")!, to: string("new_name")!, expectedCount: integer("expected_count")!, allowShared: boolean("allow_shared") ?? false))
    case "tag_delete": return try result(writer.deleteTag(string("tag")!, expectedCount: integer("expected_count")!, allowShared: boolean("allow_shared") ?? false))
    case "link_add": return try result(writer.insertNoteLink(
        ref(), target: string("target")!, text: string("text"),
        paragraphID: string("paragraph_id"), paragraphName: string("paragraph_name"),
        position: integer("position"), allowShared: (boolean("allow_shared") ?? false)
    ))
    case "link_list": return try MCPNativeResult(value: writer.links(ref()))
    case "collaboration_activity":
        return try MCPNativeResult(value: writer.collaborationActivity(ref(), limits: CollaborationActivityLimits.events(integer("limit"))))
    case "text_find": return try MCPNativeResult(value: writer.searchOffsets(ref(), text: string("text")!, caseInsensitive: boolean("case_insensitive") ?? false))
    case "text_insert": return try result(writer.insertText(ref(), text: string("text")!, position: integer("position")!, allowShared: (boolean("allow_shared") ?? false)))
    case "text_delete": return try result(writer.deleteRange(ref(), range: UTF16Range(location: integer("start")!, length: integer("length")!), allowShared: (boolean("allow_shared") ?? false)))
    case "text_replace": return try result(writer.replaceRange(ref(), range: UTF16Range(location: integer("start")!, length: integer("length")!), text: string("text")!, allowShared: (boolean("allow_shared") ?? false)))
    case "format_paragraph":
        guard let style = NativeParagraphStyle(rawValue: string("style") ?? "") else { throw NotesError("invalid_style", "Unknown paragraph style.") }
        let alignment = try enumValue("alignment", as: NativeParagraphAlignment.self, choices: "left, right, center, justified, or natural")
        let direction = try enumValue("writing_direction", as: NativeWritingDirection.self, choices: "natural, left-to-right, or right-to-left")
        return try result(writer.setParagraphStyle(ref(), range: UTF16Range(location: integer("start")!, length: integer("length")!), style: style, indent: integer("indent"),
                                                   alignment: alignment, writingDirection: direction, collapsed: boolean("collapsed"), allowShared: (boolean("allow_shared") ?? false)))
    case "format_inline":
        let script = try scriptValue()
        let format = InlineFormat(bold: boolean("bold"), italic: boolean("italic"), underline: boolean("underline"), strike: boolean("strike"),
                                  link: string("link"), clearLink: boolean("clear_link") ?? false, color: string("color"), clearColor: boolean("clear_color") ?? false,
                                  superscript: script, fontName: string("font_name"), fontSize: (arguments["font_size"] as? NSNumber)?.doubleValue,
                                  highlight: try enumValue("highlight", as: HighlightColor.self, choices: "purple, pink, orange, mint, or blue"), clearHighlight: boolean("clear_highlight") ?? false)
        return try result(writer.setInlineFormat(ref(), range: UTF16Range(location: integer("start")!, length: integer("length")!), format: format, allowShared: (boolean("allow_shared") ?? false)))
    case "insert_divider": return try result(writer.insertDivider(ref(), position: integer("position"), allowShared: (boolean("allow_shared") ?? false)))
    case "insert_math": return try result(writer.insertMathExpression(ref(), expression: string("expression")!, position: integer("position"), allowShared: (boolean("allow_shared") ?? false)))
    case "evaluate_math": return try MCPNativeResult(value: writer.evaluateMath(string("expression")!))
    case "insert_math_result":
        let value = try writer.insertMathResult(ref(), expression: string("expression")!, position: integer("position"), allowShared: (boolean("allow_shared") ?? false))
        return try MCPNativeResult(result: value.write.writeResult, operationID: value.write.operationID, value: value)
    case "insert_mention": return try result(writer.insertMention(ref(), text: string("text")!, userRecordName: string("user_record_name")!, position: integer("position"), allowShared: (boolean("allow_shared") ?? false)))
    case "drawing_add":
        let input = try drawing()
        let value: NativeAttachmentResult
        if boolean("legacy") == true {
            value = try writer.insertLegacyDrawing(
                ref(), records: PaperStrokeRecord.records([input]).map(LegacyDrawingStrokeRecord.init),
                position: integer("position"), allowShared: allowShared
            )
        } else {
            value = try writer.insertDrawing(ref(), drawing: input, position: integer("position"), allowShared: allowShared)
        }
        return try MCPNativeResult(result: value.write.writeResult, operationID: value.write.operationID, value: value)
    case "drawing_create":
        let value = try writer.createDrawingNote(title: string("title")!, folder: string("folder"), drawing: drawing(), allowShared: allowShared)
        return try MCPNativeResult(result: value.write.writeResult, operationID: value.write.operationID, value: value)
    case "drawing_export":
        let reference = try reader.summary(ref()).id.reference
        let attachments = try writer.paperDrawings(reference, attachmentID: string("attachment_id"))
        let drawings = attachments.flatMap(\.drawings)
        let format = string("format") ?? "svg"
        let data: String
        let mediaType: String
        let encoding: String
        if format == "png" {
            data = try SVGDrawingConverter.png(from: drawings).base64EncodedString()
            mediaType = "image/png"
            encoding = "base64"
        } else {
            data = SVGDrawingConverter.svg(from: drawings)
            mediaType = "image/svg+xml"
            encoding = "utf-8"
        }
        let summaries = attachments.map {
            MCPDrawingExportAttachment(attachmentID: $0.attachmentID, typeUTI: $0.typeUTI,
                                       drawingCount: $0.drawings.count, strokeCount: $0.drawings.reduce(0) { $0 + $1.strokes.count })
        }
        return try MCPNativeResult(value: MCPDrawingExportValue(
            format: format, mediaType: mediaType, encoding: encoding, data: data,
            strokeCount: drawings.reduce(0) { $0 + $1.strokes.count }, attachments: summaries
        ))
    case "attach_upload":
        guard let frozen = arguments["_frozen"] as? FrozenAttachmentInput else {
            throw NotesError("invalid_attachment_data", "The upload has not been verified.")
        }
        let value = try writer.insertFrozenFile(ref(), frozen: frozen, position: integer("position"), imageView: string("view"),
                                                allowShared: allowShared, expected: reviewedNote())
        return try MCPNativeResult(result: value.write.writeResult, operationID: value.write.operationID, value: value)
    case "attach_file":
        let value = try writer.insertFile(ref(), file: URL(fileURLWithPath: string("path")!), position: integer("position"), imageView: string("view"), allowShared: (boolean("allow_shared") ?? false))
        return try MCPNativeResult(result: value.write.writeResult, operationID: value.write.operationID, value: value)
    case "diagram_add":
        guard let mode = DiagramInsertionMode(rawValue: string("as") ?? "image") else {
            throw NotesError("invalid_arguments", "Invalid as; use image or drawing.")
        }
        guard let background = DiagramBackground(rawValue: string("background") ?? "auto") else {
            throw NotesError("invalid_arguments", "Invalid background; use white, transparent, or auto.")
        }
        let renderOptions: DiagramRenderOptions
        do {
            renderOptions = try DiagramRenderOptions(width: integer("width") ?? 700, scale: integer("scale") ?? 2,
                                                     background: background, dark: boolean("dark") ?? false)
        } catch let error as DiagramError {
            throw NotesError("invalid_arguments", error.description)
        }
        let value = try DiagramWriteService().add(file: diagramFile(string("file")!), to: ref(), options: renderOptions,
                                                  mode: mode, allowShared: allowShared)
        return try MCPNativeResult(result: value.0.write.writeResult, operationID: value.0.write.operationID, value: value.0)
    case "attachment_markup_inspect":
        return try MCPNativeResult(value: writer.attachmentMarkupMetadata(
            ref(), attachmentID: string("attachment_id")!
        ))
    case "attachment_markup_list":
        return try MCPNativeResult(value: writer.attachmentMarkupAnnotations(
            ref(), attachmentID: string("attachment_id")!
        ))
    case "attachment_markup_add":
        guard let kind = AttachmentMarkupAnnotationKind(rawValue: string("kind") ?? "") else {
            throw NotesError("invalid_arguments", "Unknown markup annotation kind.")
        }
        let pointValues = arguments["points"] as? [[String: Any]] ?? []
        let points = try pointValues.map { value -> ScanPoint in
            guard let x = (value["x"] as? NSNumber)?.doubleValue,
                  let y = (value["y"] as? NSNumber)?.doubleValue else {
                throw NotesError("invalid_arguments", "Each markup point requires numeric x and y values.")
            }
            return ScanPoint(x: x, y: y)
        }
        let input = AttachmentMarkupAnnotationInput(
            kind: kind, x: number("x") ?? 0, y: number("y") ?? 0,
            width: number("width") ?? 0, height: number("height") ?? 0,
            text: string("text"), points: points, strokeWidth: number("stroke_width") ?? 2,
            color: string("color") ?? "007aff"
        )
        return try result(writer.addAttachmentMarkupAnnotation(
            ref(), attachmentID: string("attachment_id")!, input: input, allowShared: allowShared
        ))
    case "attachment_markup_remove":
        return try result(writer.removeAttachmentMarkupAnnotation(
            ref(), attachmentID: string("attachment_id")!, identifier: string("annotation_id")!,
            allowShared: allowShared
        ))
    case "attachment_markup_render":
        let data = try writer.renderAttachmentMarkup(ref(), attachmentID: string("attachment_id")!)
        let target = URL(fileURLWithPath: NSString(string: string("output")!).expandingTildeInPath).standardizedFileURL
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try data.write(to: target, options: .withoutOverwriting) }
        catch CocoaError.fileWriteFileExists { throw NotesError("file_exists", "Refusing to replace an existing render file.") }
        return try MCPNativeResult(value: MCPAttachmentMarkupRenderValue(path: target.path, byteCount: data.count))
    case "attachment_markup_export":
        let value = try writer.attachmentMarkupData(ref(), attachmentID: string("attachment_id")!)
        let output = URL(fileURLWithPath: NSString(string: string("output")!).expandingTildeInPath)
        let target = try value.write(to: output)
        return try MCPNativeResult(value: MCPAttachmentMarkupExportValue(metadata: value.metadata, path: target.path))
    case "attachment_markup_set":
        guard let data = arguments["_markup_data"] as? Data else {
            throw NotesError("invalid_attachment_markup", "The frozen markup payload is missing.")
        }
        return try result(writer.setAttachmentMarkup(
            ref(), attachmentID: string("attachment_id")!, payload: FrozenAttachmentMarkup(data: data),
            embedded: boolean("embedded") ?? false, allowShared: allowShared
        ))
    case "attachment_markup_copy":
        return try result(writer.copyAttachmentMarkup(
            ref(), attachmentID: string("attachment_id")!, sourceRef: string("source_ref")!,
            sourceAttachmentID: string("source_attachment_id")!, allowShared: allowShared
        ))
    case "attachment_markup_clear":
        return try result(writer.clearAttachmentMarkup(
            ref(), attachmentID: string("attachment_id")!, allowShared: allowShared
        ))
    case "delete_attachment": return try result(writer.deleteAttachment(ref(), attachmentID: string("attachment_id")!, allowShared: (boolean("allow_shared") ?? false)))
    case "table_create":
        guard let rows = arguments["rows"] as? [[String]] else { throw NotesError("invalid_arguments", "rows must be an array of string arrays.") }
        return try result(writer.createTable(ref(), rows: rows, position: integer("position"), allowShared: (boolean("allow_shared") ?? false)))
    case "table_set": return try result(writer.editTable(ref(), attachmentID: string("attachment_id")!, row: integer("row")!, column: integer("column")!, text: string("text")!, allowShared: (boolean("allow_shared") ?? false)))
    case "table_format_cell":
        let script = try scriptValue()
        let format = InlineFormat(bold: boolean("bold"), italic: boolean("italic"), underline: boolean("underline"), strike: boolean("strike"),
                                  link: string("link"), clearLink: boolean("clear_link") ?? false, color: string("color"), clearColor: boolean("clear_color") ?? false,
                                  superscript: script, fontName: string("font_name"), fontSize: (arguments["font_size"] as? NSNumber)?.doubleValue,
                                  highlight: try enumValue("highlight", as: HighlightColor.self, choices: "purple, pink, orange, mint, or blue"), clearHighlight: boolean("clear_highlight") ?? false)
        return try result(writer.formatTableCell(ref(), attachmentID: string("attachment_id")!, row: integer("row")!, column: integer("column")!,
                                                 range: UTF16Range(location: integer("start")!, length: integer("length")!), format: format,
                                                 allowShared: boolean("allow_shared") ?? false))
    case "table_convert_to_text": return try result(writer.convertTableToText(ref(), attachmentID: string("attachment_id")!, separator: string("separator") ?? "tab", allowShared: (boolean("allow_shared") ?? false)))
    case "get_folder_sort": return try MCPNativeResult(value: writer.folderSort(ref()))
    case "set_folder_sort":
        guard let order = NativeFolderSortOrder(rawValue: string("by")!), let direction = NativeFolderSortDirection(rawValue: string("direction")!) else { throw NotesError("invalid_folder_sort", "Unknown folder sort order or direction.") }
        let expectedOrder = try string("expected_by").map { value -> NativeFolderSortOrder in
            guard let parsed = NativeFolderSortOrder(rawValue: value) else {
                throw NotesError("invalid_journal", "The recorded folder-sort result is invalid.")
            }
            return parsed
        }
        let expectedDirection = try string("expected_direction").map { value -> NativeFolderSortDirection in
            guard let parsed = NativeFolderSortDirection(rawValue: value) else {
                throw NotesError("invalid_journal", "The recorded folder-sort direction is invalid.")
            }
            return parsed
        }
        return try result(writer.setFolderSort(ref(), order: order, direction: direction,
                                               expectedOrder: expectedOrder, expectedDirection: expectedDirection))
    case "set_default_account":
        let identifier = string("account_id")!
        guard try reader.accounts().contains(where: { $0.id.caseInsensitiveCompare(identifier) == .orderedSame }) else {
            throw NotesError("account_not_found", "The account was not found.")
        }
        return try result(writer.setDefaultAccount(identifier, expectedCurrent: string("expected_account_id")))
    case "table_add_row", "table_remove_row", "table_add_column", "table_remove_column":
        let axis = tool.contains("row") ? "row" : "column", add = tool.contains("add")
        return try result(writer.resizeTable(ref(), attachmentID: string("attachment_id")!, axis: axis, index: integer("index")!, add: add, allowShared: (boolean("allow_shared") ?? false)))
    case "duplicate_note": return try result(writer.duplicate(ref(), title: string("title"), allowShared: (boolean("allow_shared") ?? false)))
    case "restore_note": return try result(writer.restore(ref(), folder: string("folder"), allowShared: (boolean("allow_shared") ?? false)))
    case "_journal_restore_snapshot":
        guard let snapshot = arguments["_snapshot_note"] as? Note,
              let expectedRevision = arguments["_expected_revision"] as? String else {
            throw NotesError("invalid_snapshot", "The private snapshot restore payload is incomplete.")
        }
        return try result(writer.restoreSnapshot(
            ref(),
            snapshot: snapshot,
            material: arguments["_restore_material"] as? SnapshotRestoreMaterial,
            expectedRevision: expectedRevision,
            expectedModified: arguments["_expected_modified"] as? Date,
            allowShared: allowShared
        ))
    case "move_folder":
        guard let accountID = string("account"), !accountID.isEmpty else {
            throw NotesError("stale_folder", "The folder move needs a verified account.")
        }
        return try result(writer.moveFolder(ref(), parent: string("parent"), expectedAccountID: accountID, allowShared: allowShared))
    default: throw NotesError("unknown_tool", "Unknown native MCP tool.")
    }
}

private func mcpRecordingTranscript(arguments: [String: Any], prepared: URL) throws -> [TranscriptWord] {
    if let path = arguments["transcript_path"] as? String {
        return try AudioTranscriber.readTranscriptFile(URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)).segments
    }
    guard arguments["transcribe"] as? Bool == true else { return [] }
    return try AudioTranscriber.transcribeBlocking(prepared, locale: arguments["locale"] as? String)
}

struct MCPInstall: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "install", abstract: "Connect notescli to an MCP client.", discussion: "The agent skill is in skills/notescli/SKILL.md and is included by the Notes CLI Claude and Codex plugins.")
    @Option(help: "Client: claude-code, claude-desktop, codex, cursor, vscode, tailscale, or all.") var client: MCPClient = .all
    @OptionGroup var options: GlobalOptions
    @OptionGroup var toolOptions: MCPToolOptions
    private var mode: MCPToolMode { toolOptions.mode }
    @Flag(help: "Connect only the local apps found on this Mac.") var detected = false
    @Option(help: "Hard ceiling of comma-separated folder trees for Tailscale writes.")
    var writeFolders: String?

    private var resolvedReadOnly: Bool { options.readOnly || CommandLine.arguments.contains("--read-only") }
    private var resolvedAllowNative: Bool {
        toolOptions.allowNative || !resolvedReadOnly
    }

    func validate() throws {
        if detected && client != .all { throw ValidationError("Use --detected without a specific --client.") }
        if resolvedReadOnly && resolvedAllowNative {
            throw ValidationError("--read-only cannot be combined with --allow-native.")
        }
        if writeFolders != nil && client != .tailscale {
            throw ValidationError("--write-folders is supported only with --client tailscale.")
        }
        if let writeFolders,
           (!writeFolders.isEmpty && writeFolders.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) ||
           !WriteAllowlist(writeFolders).isValid {
            throw ValidationError("--write-folders contains an empty folder or path component.")
        }
    }

    func run() throws {
        guard options.backendName == "default" else {
            throw NotesError("invalid_backend", "Installing app connections requires the default Notes backend. To try sample notes, run notescli --backend fake mcp.")
        }
        if client == .tailscale {
            let config = try TailscaleMCP.install(executable: MCPConfiguration.executable,
                                                  readOnly: resolvedReadOnly, allowNative: resolvedAllowNative,
                                                  writeFolders: writeFolders, mode: mode)
            try InstallManifest.recordMCPClient(.tailscale, readOnly: resolvedReadOnly, allowNative: resolvedAllowNative, mode: mode.rawValue)
            try InstallManifest.recordFile(MCPHTTPPaths.config, category: .config)
            try InstallManifest.recordFile(MCPHTTPPaths.launchAgent, category: .runtime)
            try InstallManifest.recordFile(MCPHTTPPaths.log, category: .runtime)
            if options.json {
                try Output.json(["endpoint": config.endpoint, "token_file": MCPHTTPPaths.config.path])
            } else {
                print("Tailscale: installed at \(config.endpoint)")
                print("Token: run 'notescli mcp token show'")
            }
            return
        }
        try MCPConfiguration.apply(client: client) { selected in
            if detected && !MCPConfiguration.isAvailable(selected) { return "skipped (not found)" }
            if selected == .claudeCode, ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?.isEmpty == false {
                // The ownership record only covers the default profile. Even a
                // status lookup would run Claude with the other profile here.
                return "skipped (custom Claude Code profile)"
            }
            let existing = try MCPConfiguration.currentOwnership(selected)
            if existing != nil || MCPConfiguration.status(selected) == "installed" {
                guard let expected = try InstallManifest.mcpClientRecord(selected)?.entry else {
                    return "skipped existing entry (not owned by Notes CLI)"
                }
                guard existing == expected else { return "skipped existing entry (changed since installation)" }
            }
            let result = try MCPConfiguration.install(selected, readOnly: resolvedReadOnly, allowNative: resolvedAllowNative, mode: mode)
            if !result.hasPrefix("skipped") {
                guard let entry = try MCPConfiguration.currentOwnership(selected) else {
                    throw NotesError("mcp_entry_missing", "The \(selected.label) entry could not be verified after installation.")
                }
                try InstallManifest.recordMCPClient(selected, readOnly: resolvedReadOnly,
                                                    allowNative: resolvedAllowNative, entry: entry, mode: mode.rawValue)
            }
            return result
        }
        print("Agent skill: install the Notes CLI plugin or use skills/notescli/SKILL.md")
    }
}

struct MCPUninstall: ParsableCommand {
    enum Scope {
        case mcpClients
        case fullProduct
    }

    static let configuration = CommandConfiguration(commandName: "uninstall", abstract: "Disconnect notescli from an MCP client.")
    @Option(help: "Client: claude-code, claude-desktop, codex, cursor, vscode, tailscale, or all.") var client: MCPClient = .all
    @OptionGroup var options: GlobalOptions
    @Flag(help: "Show exactly what would be removed without changing files.") var dryRun = false
    @Flag(help: "Keep Notes CLI configuration and onboarding state.") var keepConfig = false

    func run() throws {
        try Self.execute(client: client, options: options, dryRun: dryRun, keepConfig: keepConfig)
    }

    static func execute(client: MCPClient, options: GlobalOptions, dryRun: Bool, keepConfig: Bool,
                        scope: Scope = .mcpClients) throws {
        try options.requireDefaultBackend()
        let actions = try removal(client: client, dryRun: dryRun, keepConfig: keepConfig, scope: scope)
        if options.json { try Output.json(actions) }
        else { Output.table(["KIND", "TARGET", "STATUS"], actions.map { [$0.kind, $0.target, $0.status] }) }
    }

    static func removal(client: MCPClient, dryRun: Bool, keepConfig: Bool, scope: Scope) throws -> [SetupRemoval] {
        // Verify the same app, editor and service files for preview and removal,
        // before disconnecting any clients. The host checks again at removal.
        let legacyAgent = scope == .fullProduct ? try LegacyHostAgent.installed() : nil
        if scope == .fullProduct {
            try HostInstallation.requireAccountHome()
            // Reject a bad path before disconnecting apps or stopping the host.
            _ = try InstallManifest.filesToRemove(keepConfig: keepConfig)
        }
        let installedApps = scope == .fullProduct ? HostInstallation.installedApps : []
        guard installedApps.allSatisfy(HostInstallation.validSignature) else {
            throw NotesError("uninstall_not_owned", "Refusing to remove a Notes CLI app that is not signed by the expected developer team.")
        }
        // A fresh install may be waiting for approval, with no socket or setup record yet.
        let service = installedApps.isEmpty ? HostAppService.State.notFound : try HostAppService.invoke(.status)
        let editorLogin = HostInstallation.editorForUninstall(installedApps)
        let editorEnabled = scope == .fullProduct ? try editorLogin.isEnabled() : false
        var actions = try clientRemovals(client: client, dryRun: dryRun, tailscale: {
            let result = dryRun ? "would_remove" : try TailscaleMCP.uninstall(keepConfig: keepConfig)
            var items = [UninstallAction(kind: "mcp_client", target: MCPClient.tailscale.rawValue, status: result)]
            // Full review lists these files with the rest of the manifest below.
            if !dryRun || scope == .mcpClients {
                let ownedPaths = Set([MCPHTTPPaths.config.path, MCPHTTPPaths.launchAgent.path, MCPHTTPPaths.log.path])
                for file in try InstallManifest.filesToRemove(keepConfig: keepConfig) where ownedPaths.contains(file.path) {
                    if !dryRun { try InstallManifest.removeRecordedFile(file) }
                    items.append(UninstallAction(kind: "file", target: file.path, status: dryRun ? "would_remove" : "removed"))
                }
            }
            return items
        })
        if scope == .fullProduct {
            let removeHost = !installedApps.isEmpty || legacyAgent != nil
            if removeHost {
                if let action = SetupRemoval.backgroundService(service, dryRun: dryRun) { actions.append(action) }
                if dryRun {
                    for app in installedApps {
                        actions.append(UninstallAction(kind: "app", target: app.path,
                            status: app == CapabilityHostPaths.sharedApp ? "kept_shared" : "would_remove"))
                    }
                    if FileManager.default.fileExists(atPath: CapabilityHostPaths.socket.path) {
                        actions.append(UninstallAction(kind: "socket", target: CapabilityHostPaths.socket.path, status: "would_remove"))
                    }
                } else {
                    try HostInstallation.uninstall(reportSharedApp: false)
                    for app in installedApps {
                        actions.append(UninstallAction(kind: "app", target: app.path,
                            status: app == CapabilityHostPaths.sharedApp ? "kept_shared" : "removed"))
                    }
                }
                if let legacyAgent {
                    actions.append(UninstallAction(kind: "launch_agent", target: legacyAgent.plist.path,
                                                   status: dryRun ? "would_remove" : "removed"))
                }
            }
            if editorEnabled {
                if !dryRun && !removeHost { try editorLogin.disable() }
                actions.append(UninstallAction(kind: "launch_agent", target: editorLogin.plist.path,
                                               status: dryRun ? "would_remove" : "removed"))
            }
            for file in try InstallManifest.filesToRemove(keepConfig: keepConfig) {
                if dryRun {
                    actions.append(UninstallAction(kind: "file", target: file.path, status: "would_remove"))
                } else {
                    try InstallManifest.removeRecordedFile(file)
                    actions.append(UninstallAction(kind: "file", target: file.path, status: "removed"))
                }
            }
        }
        if !dryRun { try InstallManifest.removeManifestIfEmpty(keepConfig: keepConfig) }
        return actions
    }

    static func clientRemovals(client: MCPClient, dryRun: Bool,
                               environment: [String: String] = ProcessInfo.processInfo.environment,
                               runClaude: (([String]) throws -> Int32)? = nil,
                               tailscale: () throws -> [SetupRemoval]) throws -> [SetupRemoval] {
        let manifest = InstallManifest.url(in: MCPConfiguration.homeDirectory(in: environment))
        let selectedClients = client == .all ? MCPClient.installable : [client]
        var actions: [SetupRemoval] = []
        for selected in selectedClients {
            func action(_ status: String) -> SetupRemoval {
                SetupRemoval(kind: "mcp_client", target: selected.rawValue, status: status)
            }
            guard let record = try InstallManifest.mcpClientRecord(selected, at: manifest) else {
                guard client == .all else {
                    throw NotesError("uninstall_not_owned", "Refusing to remove the \(selected.label) entry because Notes CLI did not record owning it.")
                }
                actions.append(action("not_recorded"))
                continue
            }
            if selected == .tailscale {
                actions += try tailscale()
            } else {
                do {
                    let status = try MCPConfiguration.uninstall(selected, expectedOwnership: record.entry, dryRun: dryRun,
                                                                environment: environment, runClaude: runClaude)
                    actions.append(action(status))
                } catch let error as NotesError {
                    guard client == .all else { throw error }
                    // Only deliberate ownership refusals are safe to skip. An operational
                    // failure must stop before removing the host or any remaining records.
                    switch error.code {
                    case "uninstall_entry_modified": actions.append(action(dryRun ? "would_keep_modified" : "kept_modified"))
                    case "uninstall_custom_profile": actions.append(action(dryRun ? "would_keep_custom_profile" : "kept_custom_profile"))
                    case "uninstall_ownership_unknown": actions.append(action(dryRun ? "would_keep_unverified" : "kept_unverified"))
                    default: throw error
                    }
                    continue
                } catch {
                    let operation = dryRun ? "check" : "disconnect"
                    throw NotesError("uninstall_client_failed", "Couldn’t \(operation) \(selected.label). \(error.localizedDescription)",
                                     hint: "Check the app’s settings and review removal again.")
                }
            }
            if !dryRun { try InstallManifest.removeMCPClient(record, at: manifest) }
        }
        return actions
    }
}

struct UninstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "uninstall", abstract: "Remove every Notes CLI-managed integration and service.")
    @OptionGroup var options: GlobalOptions
    @Flag(help: "Show exactly what would be removed without changing files.") var dryRun = false
    @Flag(help: "Keep Notes CLI configuration and onboarding state.") var keepConfig = false

    func run() throws {
        try MCPUninstall.execute(client: .all, options: options, dryRun: dryRun, keepConfig: keepConfig,
                                 scope: .fullProduct)
    }
}

private typealias UninstallAction = SetupRemoval

struct MCPStatus: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Show MCP client connections.")
    @OptionGroup var options: GlobalOptions
    @Option(help: "Client: claude-code, claude-desktop, codex, cursor, vscode, tailscale, or all.") var client: MCPClient = .all

    func run() throws {
        try options.requireDefaultBackend()
        let clients = client == .all ? MCPClient.installable : [client]
        let reports = clients.map { selected -> MCPClientStatusReport in
            if selected == .tailscale {
                let status = TailscaleMCP.endpointStatus()
                let configured = status["configured"] as? Bool == true
                let running = status["running"] as? Bool == true
                let mounted = status["mounted"] as? Bool == true
                let ready = configured && running && mounted
                return MCPClientStatusReport(client: selected.rawValue, label: selected.label,
                                             available: true, connected: ready,
                                             status: ready ? "installed" : "not ready",
                                             configured: configured, running: running, mounted: mounted,
                                             endpoint: status["endpoint"] as? String,
                                             readOnly: status["read_only"] as? Bool,
                                             writeFolders: status["write_folders"] as? String, mode: status["mode"] as? String)
            }
            let status = MCPConfiguration.status(selected)
            let recorded = try? InstallManifest.mcpClientRecord(selected)
            let current = try? MCPConfiguration.currentOwnership(selected)
            let verified = current != nil && current == recorded?.entry
            return MCPClientStatusReport(client: selected.rawValue, label: selected.label,
                                         available: MCPConfiguration.isAvailable(selected),
                                         connected: status == "installed", status: status,
                                         readOnly: verified ? recorded?.readOnly : nil,
                                         mode: verified ? recorded?.mode ?? "advanced" : nil)
        }
        if options.json { try Output.json(reports) }
        else {
            Output.table(["CLIENT", "STATUS", "TOOLS", "ACCESS"], reports.map { report in
                let access = report.configured == false ? nil : report.readOnly
                return [report.label, report.status, report.mode ?? "", access.map { $0 ? "read only" : "read and write" } ?? ""]
            })
        }
    }
}

private struct MCPClientStatusReport: Codable {
    var client: String
    var label: String
    var available: Bool
    var connected: Bool
    var status: String
    var configured: Bool?
    var running: Bool?
    var mounted: Bool?
    var endpoint: String?
    var readOnly: Bool?
    var writeFolders: String?
    var mode: String?

    private enum CodingKeys: String, CodingKey {
        case client, label, available, connected, status, configured, running, mounted, endpoint, mode
        case readOnly = "read_only"
        case writeFolders = "write_folders"
    }
}

struct Setup: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "onboard", abstract: "Resume Notes CLI setup and report readiness.", aliases: ["setup"])
    @OptionGroup var options: GlobalOptions
    @Flag(help: "Report setup state without changing files or requesting permissions.") var checkOnly = false
    @Flag(help: "Skip the setup window, editor offer and permission instructions.") var skipPermissionGuide = false
    @Flag(help: "Open Notes CLI Setup and app connections. Use --backend fake for an isolated preview.") var window = false

    func validate() throws {
        guard ["default", "fake"].contains(options.backendName) else {
            throw ValidationError("Use --backend default or --backend fake.")
        }
        guard window else { return }
        guard !checkOnly, !skipPermissionGuide, !options.json else {
            throw ValidationError("Use --window without --check-only, --skip-permission-guide or --json.")
        }
    }

    func run() throws {
        if window {
            guard Thread.isMainThread, OnboardingInteraction.isLocal(ProcessInfo.processInfo.environment) else {
                throw ValidationError("Open the setup window in a local Mac desktop session.")
            }
            let preview = options.backendName == "fake"
            if !preview { try SetupOperations.verifyLauncher() }
            let readOnly = options.readOnly
            _ = try MainActor.assumeIsolated { try SetupWindow.run(preview: preview, readOnly: readOnly) }
            return
        }
        let report = try Onboarding.run(options: options, checkOnly: checkOnly, skipPermissionGuide: skipPermissionGuide)
        if options.json {
            try Output.json(report)
        } else if checkOnly || skipPermissionGuide || (!report.complete && !report.needsNotesAccess) {
            Output.table(["STEP", "STATUS", "REQUIRED"], report.steps.map { [$0.id, $0.status, $0.required ? "yes" : "no"] })
        } else if report.complete {
            print(options.backendName == "fake" ? "Sample library ready. Try 'notescli list --backend fake'." : "Notes CLI is ready. Try 'notescli list'.")
        }
    }
}

enum PermissionScope: String, ExpressibleByArgument {
    case automation, camera, speech
}

struct Permissions: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Open Full Disk Access and request Notes Automation, Camera, and Speech Recognition access.")
    @OptionGroup var options: GlobalOptions
    @Option(help: "Request only automation, camera, or speech access.") var only: PermissionScope?
    func run() throws {
        try options.requireDefaultBackend()
        try PermissionGuide.run(only: only)
    }
}

enum MCPConfiguration {
    private static var fileManager: FileManager { .default }

    static var home: URL { homeDirectory(in: ProcessInfo.processInfo.environment) }

    static func homeDirectory(in environment: [String: String]) -> URL {
        let path = environment["HOME"] ?? NSHomeDirectory()
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    static var executable: String {
        if let url = Bundle.main.executableURL { return url.standardizedFileURL.path }
        let value = CommandLine.arguments[0]
        if value.hasPrefix("/") { return URL(fileURLWithPath: value).standardizedFileURL.path }
        return URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent(value).standardizedFileURL.path
    }

    static func isAvailable(_ client: MCPClient) -> Bool {
        switch client {
        case .claudeCode:
            return findExecutable("claude") != nil
        case .claudeDesktop:
            return applicationExists("Claude.app")
        case .codex:
            return applicationExists("Codex.app") || findExecutable("codex") != nil
        case .cursor:
            return applicationExists("Cursor.app") || findExecutable("cursor") != nil
        case .vscode:
            return applicationExists("Visual Studio Code.app") || findExecutable("code") != nil
        case .tailscale, .all:
            return true
        }
    }

    private static func applicationExists(_ name: String) -> Bool {
        [
            URL(fileURLWithPath: "/Applications", isDirectory: true).appendingPathComponent(name),
            home.appendingPathComponent("Applications", isDirectory: true).appendingPathComponent(name),
        ].contains { fileManager.fileExists(atPath: $0.path) }
    }

    static func apply(client: MCPClient, operation: (MCPClient) throws -> String) throws {
        let clients = client == .all ? MCPClient.concrete : [client]
        var failures: [String] = []
        for selected in clients {
            do { print("\(selected.label): \(try operation(selected))") }
            catch {
                failures.append(selected.label)
                Output.error("\(selected.label): \(error.localizedDescription)")
            }
        }
        if !failures.isEmpty {
            throw NotesError("mcp_config_failed", "Could not update: \(failures.joined(separator: ", ")).")
        }
    }

    static func install(_ client: MCPClient, readOnly: Bool, allowNative: Bool, mode: MCPToolMode = .advanced) throws -> String {
        switch client {
        case .claudeCode: return try installClaudeCode(readOnly: readOnly, allowNative: allowNative, mode: mode)
        case .claudeDesktop:
            return try installJSON(
                at: home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json"),
                serversKey: "mcpServers", readOnly: readOnly, allowNative: allowNative, includeType: false, mode: mode
            )
        case .codex:
            return try CodexConfig(at: codexPath).install(expected: InstallManifest.mcpClientRecord(.codex)?.entry,
                                                          readOnly: readOnly, allowNative: allowNative, mode: mode)
        case .cursor:
            return try installJSON(at: home.appendingPathComponent(".cursor/mcp.json"), serversKey: "mcpServers", readOnly: readOnly, allowNative: allowNative, includeType: false, mode: mode)
        case .vscode:
            return try installJSON(
                at: home.appendingPathComponent("Library/Application Support/Code/User/mcp.json"),
                serversKey: "servers", readOnly: readOnly, allowNative: allowNative, includeType: true, mode: mode
            )
        case .tailscale, .all: preconditionFailure("Expand managed clients before installing")
        }
    }

    static func uninstall(_ client: MCPClient, expectedOwnership: MCPEntryOwnership?, dryRun: Bool = false,
                          environment: [String: String] = ProcessInfo.processInfo.environment,
                          runClaude: (([String]) throws -> Int32)? = nil) throws -> String {
        // Claude follows this override, but the manifest can only attest to the default profile.
        if client == .claudeCode, environment["CLAUDE_CONFIG_DIR"]?.isEmpty == false {
            throw NotesError("uninstall_custom_profile", "Claude Code uses a custom profile. Unset CLAUDE_CONFIG_DIR to remove the default profile’s connection.")
        }
        guard let expectedOwnership else {
            throw NotesError("uninstall_ownership_unknown", "The older install record can’t confirm which entry Notes CLI added. Check the connection in \(client.label).")
        }
        let home = homeDirectory(in: environment)
        guard let current = try currentOwnership(client, home: home) else { return "already_absent" }
        try verifyOwnership(client, current: current, expected: expectedOwnership)
        if client == .claudeCode {
            try uninstallClaudeCode(at: home.appendingPathComponent(".claude.json"), expected: expectedOwnership,
                                    dryRun: dryRun, environment: environment, runClaude: runClaude)
        } else if !dryRun {
            if client == .codex {
                _ = try CodexConfig(at: home.appendingPathComponent(".codex/config.toml")).uninstall(expected: expectedOwnership)
            } else {
                let (path, key) = jsonSettings(client, home: home)
                try uninstallJSON(client, at: path, serversKey: key, expected: expectedOwnership)
            }
        }
        if dryRun { return "would_remove" }
        guard try currentOwnership(client, home: home) == nil else {
            throw NotesError("client_disconnect_failed", "Couldn’t confirm that \(client.label) disconnected. Check its settings and try again.")
        }
        return "removed"
    }

    private static func jsonSettings(_ client: MCPClient, home: URL) -> (URL, String) {
        switch client {
        case .claudeCode: return (home.appendingPathComponent(".claude.json"), "mcpServers")
        case .claudeDesktop:
            return (home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json"), "mcpServers")
        case .cursor: return (home.appendingPathComponent(".cursor/mcp.json"), "mcpServers")
        case .vscode: return (home.appendingPathComponent("Library/Application Support/Code/User/mcp.json"), "servers")
        case .codex, .tailscale, .all: preconditionFailure("Expected a JSON client")
        }
    }

    static func currentOwnership(_ client: MCPClient, home: URL = MCPConfiguration.home) throws -> MCPEntryOwnership? {
        switch client {
        case .codex: return try CodexConfig(at: home.appendingPathComponent(".codex/config.toml")).ownership
        case .tailscale, .all: return nil
        default:
            let (path, key) = jsonSettings(client, home: home)
            return try jsonOwnership(in: readJSON(at: path), at: path, serversKey: key)
        }
    }

    private static func verifyOwnership(_ client: MCPClient, current: MCPEntryOwnership?, expected: MCPEntryOwnership) throws {
        guard let current else {
            throw NotesError("removal_changed", "The \(client.label) entry disappeared during removal. Review the connections again.")
        }
        guard current == expected else {
            throw NotesError("uninstall_entry_modified", "Refusing to remove the \(client.label) entry because it no longer exactly matches the entry Notes CLI installed.")
        }
    }

    static func status(_ client: MCPClient) -> String {
        switch client {
        case .claudeCode:
            guard let claude = findExecutable("claude") else { return "unavailable (claude CLI not found)" }
            let result = try? run(claude, ["mcp", "get", "notescli"])
            return result?.status == 0 ? "installed" : "not installed"
        case .claudeDesktop:
            return jsonStatus(at: home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json"), serversKey: "mcpServers")
        case .codex:
            do { return try currentOwnership(.codex) == nil ? "not installed" : "installed" }
            catch { return "cannot verify settings" }
        case .cursor: return jsonStatus(at: home.appendingPathComponent(".cursor/mcp.json"), serversKey: "mcpServers")
        case .vscode: return jsonStatus(at: home.appendingPathComponent("Library/Application Support/Code/User/mcp.json"), serversKey: "servers")
        case .tailscale: return (TailscaleMCP.endpointStatus()["configured"] as? Bool == true) ? "installed" : "not installed"
        case .all: return ""
        }
    }

    private static func arguments(readOnly: Bool, allowNative: Bool, mode: MCPToolMode) -> [String] {
        ["mcp"] + (readOnly ? ["--read-only"] : []) + (allowNative ? ["--allow-native"] : []) + (mode == .advanced ? [] : ["--mode", mode.rawValue])
    }

    private static func installJSON(at path: URL, serversKey: String, readOnly: Bool, allowNative: Bool, includeType: Bool, mode: MCPToolMode) throws -> String {
        var root = try readJSON(at: path)
        if let value = root[serversKey], !(value is [String: Any]) {
            throw NotesError("invalid_client_config", "\(path.path): \(serversKey) must be an object.")
        }
        var servers = root[serversKey] as? [String: Any] ?? [:]
        var entry: [String: Any] = ["command": executable, "args": arguments(readOnly: readOnly, allowNative: allowNative, mode: mode)]
        if includeType { entry["type"] = "stdio" }
        servers["notescli"] = entry
        root[serversKey] = servers
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) + Data("\n".utf8)
        return try write(data, to: path)
    }

    private static func uninstallJSON(_ client: MCPClient, at path: URL, serversKey: String, expected: MCPEntryOwnership) throws {
        var root = try readJSON(at: path)
        // Compare the same snapshot we edit, even if the file changed after review.
        try verifyOwnership(client, current: jsonOwnership(in: root, at: path, serversKey: serversKey), expected: expected)
        var servers = root[serversKey] as? [String: Any] ?? [:]
        servers.removeValue(forKey: "notescli")
        root[serversKey] = servers
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) + Data("\n".utf8)
        _ = try write(data, to: path)
    }

    private static func readJSON(at path: URL) throws -> [String: Any] {
        let data: Data
        do { data = try Data(contentsOf: path) }
        catch CocoaError.fileReadNoSuchFile { return [:] }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NotesError("invalid_client_config", "\(path.path) must contain a JSON object.")
        }
        return root
    }

    private static func jsonOwnership(in root: [String: Any], at path: URL, serversKey: String) throws -> MCPEntryOwnership? {
        guard let value = root[serversKey] else { return nil }
        guard let servers = value as? [String: Any] else {
            throw NotesError("invalid_client_config", "\(path.path): \(serversKey) must be an object.")
        }
        guard let entry = servers["notescli"] else { return nil }
        guard let object = entry as? [String: Any], JSONSerialization.isValidJSONObject(object) else {
            throw NotesError("invalid_client_config", "\(path.path): notescli must be a JSON object.")
        }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return MCPEntryOwnership(format: "json", canonicalValue: String(decoding: data, as: UTF8.self))
    }

    private static func jsonStatus(at path: URL, serversKey: String) -> String {
        guard let root = try? readJSON(at: path), let servers = root[serversKey] as? [String: Any], servers["notescli"] != nil else {
            return "not installed"
        }
        return "installed"
    }

    private static var codexPath: URL { home.appendingPathComponent(".codex/config.toml") }

    struct CodexConfig {
        private let path: URL
        private let text: String
        private let section: Range<String.Index>?
        private static let ambiguous = NotesError("invalid_client_config", "Cannot safely identify the notescli entry in Codex settings.")

        init(at path: URL) throws {
            self.path = path
            do { text = try String(contentsOf: path, encoding: .utf8) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { text = "" }
            section = try Self.findSection(in: text)
        }

        var ownership: MCPEntryOwnership? {
            section.map { MCPEntryOwnership(format: "toml-section", canonicalValue: String(text[$0])) }
        }

        func install(expected: MCPEntryOwnership?, readOnly: Bool, allowNative: Bool, mode: MCPToolMode) throws -> String {
            let newline = text.contains("\r\n") ? "\r\n" : "\n"
            let args = arguments(readOnly: readOnly, allowNative: allowNative, mode: mode)
            let entry = ["[mcp_servers.notescli]", "command = \(tomlString(executable))", "args = \(tomlArray(args))"].joined(separator: newline)
            var updated = text
            if let section {
                guard ownership == expected else { return "skipped existing entry (not owned or changed since installation)" }
                updated.replaceSubrange(section, with: entry)
            } else if text.isEmpty || text.last == "\n" || text.last == "\r\n" {
                updated += entry + newline
            } else {
                updated += newline + entry
            }
            return try write(Data(updated.utf8), to: path)
        }

        func uninstall(expected: MCPEntryOwnership) throws -> String {
            guard let section else {
                throw NotesError("removal_changed", "The Codex entry disappeared during removal. Review the connections again.")
            }
            try verifyOwnership(.codex, current: ownership, expected: expected)
            var updated = text
            // Remove the one line break added on install, preserving the original end of file.
            if section.upperBound < text.endIndex {
                updated.removeSubrange(section.lowerBound...section.upperBound)
            } else if section.lowerBound > text.startIndex {
                updated.removeSubrange(text.index(before: section.lowerBound)..<text.endIndex)
            } else {
                updated = ""
            }
            _ = try write(Data(updated.utf8), to: path)
            return "removed from \(path.path)"
        }

        // Resolve key spellings for detection only. Ownership and edits use the original text.
        private static func findSection(in text: String) throws -> Range<String.Index>? {
            let target = ["mcp_servers", "notescli"]
            var table: [String] = []
            var range: Range<String.Index>?
            var closing: [Unicode.Scalar] = []
            var multiline: Unicode.Scalar?
            for line in text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
                var rest = line.drop(while: { $0 == " " || $0 == "\t" })
                if multiline == nil && closing.isEmpty {
                    guard !rest.isEmpty, rest.first != "#" else { continue }
                    if rest.first == "[" {
                        let array = rest.hasPrefix("[[")
                        rest.removeFirst(array ? 2 : 1)
                        table = try key(in: &rest)
                        guard rest.hasPrefix(array ? "]]" : "]") else { throw ambiguous }
                        rest.removeFirst(array ? 2 : 1)
                        rest = rest.drop(while: { $0 == " " || $0 == "\t" })
                        guard rest.isEmpty || rest.first == "#" else { throw ambiguous }
                        if array && table == ["mcp_servers"] { throw ambiguous }
                        if table.starts(with: target) {
                            guard table == target, !array, range == nil else { throw ambiguous }
                            range = line.startIndex..<line.endIndex
                        }
                        continue
                    }
                    let path = table + (try key(in: &rest))
                    // An inline parent, dotted definition or subtable cannot be edited as a single section.
                    guard rest.popFirst() == "=", path != ["mcp_servers"],
                          table == target || !path.starts(with: target) else { throw ambiguous }
                }
                try scanValue(rest, closing: &closing, multiline: &multiline)
                if table == target, let start = range?.lowerBound { range = start..<line.endIndex }
            }
            guard multiline == nil, closing.isEmpty else { throw ambiguous }
            return range
        }

        private static func key(in rest: inout Substring) throws -> [String] {
            var path: [String] = []
            while let match = rest.prefixMatch(of: #/[ \t]*([A-Za-z0-9_-]+|'[^']*'|"(?:[^"\\]|\\.)*")[ \t]*/#) {
                let part = match.1
                if part.first == "\"" {
                    guard let decoded = try? JSONDecoder().decode(String.self, from: Data(part.utf8)) else { throw ambiguous }
                    path.append(decoded)
                } else {
                    path.append(part.first == "'" ? String(part.dropFirst().dropLast()) : String(part))
                }
                rest = rest[match.range.upperBound...]
                guard rest.first == "." else { return path }
                rest.removeFirst()
            }
            throw ambiguous
        }

        // A line inside a string or array can look exactly like a table header.
        private static func scanValue(_ value: Substring, closing: inout [Unicode.Scalar], multiline: inout Unicode.Scalar?) throws {
            var rest = value.unicodeScalars[...]
            var quote = multiline
            while let ch = rest.popFirst() {
                if let delimiter = quote {
                    if ch == "\\" && delimiter == "\"" { _ = rest.popFirst() }
                    else if ch == delimiter {
                        if multiline == nil { quote = nil }
                        else if rest.first == ch && rest.dropFirst().first == ch {
                            rest = rest.drop(while: { $0 == ch })
                            multiline = nil
                            quote = nil
                        }
                    }
                } else if ch == "#" { break }
                else if ch == "\"" || ch == "'" {
                    quote = ch
                    if rest.first == ch && rest.dropFirst().first == ch {
                        rest.removeFirst(2)
                        multiline = ch
                    }
                } else if ch == "[" || ch == "{" { closing.append(ch == "[" ? "]" : "}") }
                else if ch == "]" || ch == "}" {
                    guard closing.popLast() == ch else { throw ambiguous }
                }
            }
            guard quote == multiline else { throw ambiguous }
        }
    }

    private static func tomlString(_ value: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes])
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }

    private static func tomlArray(_ values: [String]) -> String {
        "[" + values.map(tomlString).joined(separator: ", ") + "]"
    }

    private static func installClaudeCode(readOnly: Bool, allowNative: Bool, mode: MCPToolMode) throws -> String {
        guard let claude = findExecutable("claude") else { return "skipped (claude CLI not found)" }
        let current = try? run(claude, ["mcp", "get", "notescli"])
        if let current, current.status == 0, current.output.contains(executable), current.output.contains("mcp"),
           (mode == .advanced ? !current.output.contains("--mode") : current.output.contains("--mode \(mode.rawValue)")),
           current.output.contains("--read-only") == readOnly, current.output.contains("--allow-native") == allowNative {
            return "already installed"
        }
        let entry = try currentOwnership(.claudeCode)
        if let entry, try InstallManifest.mcpClientRecord(.claudeCode)?.entry != entry {
            return "skipped existing entry (changed since installation)"
        }
        _ = try backupIfPresent(home.appendingPathComponent(".claude.json"))
        if entry != nil {
            guard try run(claude, ["mcp", "remove", "--scope", "user", "notescli"]).status == 0 else {
                throw NotesError("client_command_failed", "Claude Code couldn’t update the Notes CLI connection.")
            }
        }
        let result = try run(claude, ["mcp", "add", "--scope", "user", "notescli", "--", executable] + arguments(readOnly: readOnly, allowNative: allowNative, mode: mode))
        guard result.status == 0 else { throw NotesError("client_command_failed", result.output) }
        return "installed with claude mcp"
    }

    private static func uninstallClaudeCode(at path: URL, expected: MCPEntryOwnership, dryRun: Bool,
                                            environment: [String: String], runClaude: (([String]) throws -> Int32)?) throws {
        let command: ([String]) throws -> Int32
        if let runClaude { command = runClaude }
        else {
            guard let claude = findExecutable("claude", environment: environment) else {
                throw NotesError("client_command_failed", "Claude Code is not available, so its MCP entry cannot be removed.")
            }
            // Use exactly the environment whose profile we checked before reading the entry.
            command = { try run(claude, $0, environment: environment).status }
        }
        guard !dryRun else { return }
        guard try command(["mcp", "get", "notescli"]) == 0 else {
            throw NotesError("client_command_failed", "Claude Code couldn’t check the Notes CLI connection. Check Claude Code and try again.")
        }
        let current = try jsonOwnership(in: readJSON(at: path), at: path, serversKey: "mcpServers")
        try verifyOwnership(.claudeCode, current: current, expected: expected)
        _ = try backupIfPresent(path)
        guard try command(["mcp", "remove", "--scope", "user", "notescli"]) == 0 else {
            throw NotesError("client_command_failed", "Claude Code couldn’t remove the Notes CLI connection. Check Claude Code and try again.")
        }
    }

    private static func findExecutable(_ name: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let path = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        for directory in path.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory), isDirectory: true).appendingPathComponent(name).path
            if fileManager.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    private static func run(_ executable: String, _ arguments: [String], environment: [String: String]? = nil) throws -> (status: Int32, output: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }

    private static func write(_ data: Data, to path: URL) throws -> String {
        if let current = try? Data(contentsOf: path), current == data { return "already installed" }
        let backup = try backupIfPresent(path)
        try fileManager.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: path, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        if let backup { return "installed in \(path.path) (backup: \(backup.path))" }
        return "installed in \(path.path)"
    }

    private static func backupIfPresent(_ path: URL) throws -> URL? {
        guard fileManager.fileExists(atPath: path.path) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let backup = URL(fileURLWithPath: path.path + ".backup-" + formatter.string(from: Date()) + "-" + UUID().uuidString.prefix(8))
        try fileManager.copyItem(at: path, to: backup)
        return backup
    }
}

enum PermissionGuide {
    private static let settingsArguments = ["x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"]
    private static let accessibilityArguments = ["x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]
    static let notesFolder = "~/Library/Group Containers/group.com.apple.notes"

    static func supportsFolderSelection(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> Bool {
        version.majorVersion > 27 || (version.majorVersion == 27 && version.minorVersion >= 3)
    }

    static func openNotesAccess(revealing app: URL?, folderOnly: Bool = supportsFolderSelection(), silent: Bool = false,
                                launch: ([String]) -> Bool = open, show: (String) -> Void = { print($0) }) {
        guard folderOnly else {
            openFullDiskAccess(revealing: app, silent: silent, launch: launch, show: show)
            return
        }
        _ = launch(settingsArguments)
        guard !silent else { return }
        if app == nil { show("Install the signed Notes CLI app with 'notescli onboard' before choosing a folder.") }
        show("In System Settings > Privacy & Security > Full Disk Access, click +.")
        let target = (app ?? CapabilityHostPaths.sharedApp).path
        show("Select \(target), then click Choose Folders.")
        show("Press Shift-Command-G (Go to Folder), paste the path below and select only this folder:")
        show(notesFolder)
        show("Then run 'notescli onboard' again to check access.")
    }

    static func openSettings(accessibility: Bool = false, launch: ([String]) -> Bool = open) -> Bool {
        launch(accessibility ? accessibilityArguments : settingsArguments)
    }

    static func usesEditorApp(at app: URL, supports: (URL) -> Bool = NotesCLIApplication.supportsEmbeddedEditor,
                              verify: (URL) -> Bool = HostInstallation.validSignature) throws -> Bool {
        guard supports(app) else { return false }
        guard verify(app) else {
            throw NotesError("invalid_host_signature", "Couldn’t verify Notes CLI.app. Reinstall the signed app before granting Accessibility access.")
        }
        return true
    }

    static func showEditorAccessibility(interactive: Bool) throws {
        let app = CapabilityHostPaths.app
        let usesApp = try usesEditorApp(at: app)
        if interactive, Thread.isMainThread, usesApp {
            do {
                _ = try MainActor.assumeIsolated { try SetupWindow.run(preview: false, readOnly: true, flow: .accessibility) }
                return
            } catch let error as NotesError where error.code == "setup_unavailable" {
                // Keep the text instructions available on a Mac without a desktop.
            }
        }
        openEditorAccessibility(usesApp: usesApp, app: app)
    }

    static func openEditorAccessibility(usesApp: Bool,
                                        app: URL = CapabilityHostPaths.app,
                                        launch: ([String]) -> Bool = open,
                                        show: (String) -> Void = { print($0) }) {
        if !launch(accessibilityArguments) {
            show("In System Settings > Privacy & Security, look for Accessibility or Device Control and Data Access.")
        }
        if usesApp {
            let folder = app == CapabilityHostPaths.personalApp ? "~/Applications" : app.deletingLastPathComponent().path
            show("Turn on Notes CLI. If it isn’t listed, click + and choose Notes CLI.app in \(folder).")
        } else {
            show("Allow the app that runs notescli, such as Terminal.")
        }
    }

    static func openFullDiskAccess(revealing app: URL?, silent: Bool = false,
                                   launch: ([String]) -> Bool = open, show: (String) -> Void = { print($0) }) {
        let openedSettings = launch(settingsArguments)
        let revealedInFinder = app.map { launch(["-R", $0.path]) } ?? false
        guard !silent else { return }

        if !openedSettings {
            show("Open System Settings > Privacy & Security > Full Disk Access.")
        }
        if let app {
            show("Turn on Notes CLI in the Full Disk Access list so it can read your notes.")
            if revealedInFinder {
                show("Don't see Notes CLI in the list? Drag it from the Finder window into the list, then turn it on.")
            } else {
                show("""
                    Don't see Notes CLI in the list? Run this to find it, then drag it into the list:
                      open -R '\(app.path.replacingOccurrences(of: "'", with: "'\\''"))'
                    """)
            }
        } else {
            show("In the Full Disk Access list, turn on the app you're running this command from (for example, Terminal).")
        }
        show("Then run 'notescli onboard' again.")
    }

    private static func open(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    static func run(silent: Bool = false, only: PermissionScope? = nil) throws {
        func info(_ message: String) { if !silent { print(message) } }
        func warning(_ message: String) { if !silent { Output.error(message) } }
        if only == nil || only == .speech {
            let speech = AudioTranscriber.authorizationStatus == .notDetermined
                ? try AudioTranscriber.requestAuthorizationBlocking()
                : AudioTranscriber.authorizationStatus
            if only != nil, speech != .authorized {
                throw NotesError("speech_not_authorized", "Speech Recognition is not allowed. Check System Settings.")
            }
            switch speech {
            case .authorized: info("Speech Recognition: authorized.")
            case .denied: warning("Speech Recognition: denied. Open System Settings > Privacy & Security > Speech Recognition.")
            case .restricted: warning("Speech Recognition: restricted by system policy.")
            case .notDetermined: warning("Speech Recognition: no decision was recorded.")
            @unknown default: warning("Speech Recognition: unknown status.")
            }
        }

        if only == nil || only == .camera {
            do {
                try AVCaptureCameraImageSource.requestAccessForPermissions()
                info("Camera: authorized for Notes CLI.")
            } catch let error as NotesError where error.code == "camera_access_denied" {
                if only != nil { throw error }
                warning("Camera: \(error.message)")
                if let hint = error.hint { warning(hint) }
            } catch {
                if only != nil { throw error }
                warning("Camera permission could not be checked: \(error.localizedDescription)")
            }
        }

        if only == nil {
            let hostActive = ProcessInfo.processInfo.environment["NOTESCLI_HOST_ACTIVE"] == "1"
            if !hostActive && !supportsFolderSelection() { info("Run 'notescli onboard' to install the signed Notes CLI app first.") }
            openNotesAccess(revealing: hostActive ? CapabilityHostPaths.app : nil, silent: silent)
        }

        if only == nil || only == .automation {
            info("Requesting Automation access for Notes. No note content is read.")
            do {
                try ensureNotesIsRunning()
                try NotesAutomationPermission.request()
                info("Automation: authorized for Notes.")
            } catch {
                if only != nil { throw error }
                warning("Automation was not authorized: \(error)")
                warning("Open System Settings > Privacy & Security > Automation and allow Notes for the same terminal or MCP host app.")
            }
        }
    }

    private static func ensureNotesIsRunning() throws {
        let bundleIdentifier = "com.apple.Notes"
        guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty else { return }
        let launch = Process()
        launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        launch.arguments = ["-g", "-b", bundleIdentifier]
        try launch.run()
        launch.waitUntilExit()
        guard launch.terminationStatus == 0 else {
            throw NotesError("app_not_running", "Notes could not be launched before requesting Automation access.")
        }
        let deadline = Date().addingTimeInterval(5)
        while NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty,
              Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty else {
            throw NotesError("app_not_running", "Notes did not finish launching before the Automation request.")
        }
    }
}
