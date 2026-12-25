import Foundation
import NotesCore
import NotesIndex
import NotesNative
import NotesSafety
import NotesStore
import NotesSync
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

public struct MCPNativeResult {
    public var result: WriteResult?
    public var operationID: String?
    public var value: Data
    public init<T: Encodable>(result: WriteResult? = nil, operationID: String? = nil, value: T) throws {
        self.result = result
        self.operationID = operationID
        self.value = try JSONEncoder().encode(value)
    }
}

public typealias MCPNativeHandler = (_ tool: String, _ arguments: [String: Any]) throws -> MCPNativeResult
public typealias MCPSyncWaiter = (_ noteID: String, _ modifiedAfter: Date, _ timeout: TimeInterval) throws -> Bool

public final class MCPServer: @unchecked Sendable {
    public let reader: any NotesReading
    public let writer: (any NotesWriting)?
    public let readOnly: Bool
    public let allowNative: Bool
    public let preferNativeWrites: Bool
    public let exposureProfile: MCPToolExposureProfile
    public let toolMode: MCPToolMode
    public let readFidelity: String
    public let unavailableReadFields: [String]
    public static let textLimit = 48 * 1024
    /// Caps the base64 page text in one scan_add call so the whole JSON-RPC request,
    /// including its envelope and escaped slashes, fits the default 4 MiB HTTP body limit.
    /// The CLI keeps its separate 200 MB local-file limit.
    public static let maximumScanEncodedBytes = 4_000_000
    public static let maximumScanDecodedBytes = 3_000_000
    public static let maximumStdioLineBytes = 4 * 1024 * 1024
    public static let versions = MCPProtocol.legacyVersions

    private let nativeHandler: MCPNativeHandler?
    private let nativeAvailability: (() -> Bool)?
    private let syncWaiter: MCPSyncWaiter?
    private let writeFolders: String?
    private let stateRoot: URL
    private let isolatedSample: Bool
    private let snapshotStore: SnapshotStore
    private let defaultConnection = MCPConnection()
    private let executionGate = MCPExecutionGate()
    private let tasks = MCPTasks()
    private let uploads: MCPUploads
    private let searchIndex: LocalNotesIndex
    private let indexProgressURL: URL
    var scanPageCorrector: (FrozenAttachmentInput) throws -> FrozenAttachmentInput = ScanCorrection.correctedPage

    private static let cameraTools: Set<String> = ["camera_devices", "camera_photo", "camera_scan"]
    private static let bodyEdits: Set<String> = ["append_to_note", "prepend_to_note", "update_note", "write_markdown", "insert_under_heading", "replace_section", "replace_text"]
    private static let remoteLocalResourceTools: Set<String> = cameraTools.union([
        "doctor", "attach_pasteboard", "attachment_markup_export", "attachment_markup_render", "attachment_markup_set",
    ])

    public init(reader: any NotesReading, writer: (any NotesWriting)? = nil, readOnly: Bool = false,
                allowNative: Bool = false, nativeHandler: MCPNativeHandler? = nil,
                nativeAvailable: (() -> Bool)? = nil, syncWaiter: MCPSyncWaiter? = nil,
                preferNativeWrites: Bool? = nil,
                writeFolders: String? = nil, stateRoot: URL? = nil,
                exposureProfile: MCPToolExposureProfile = .local,
                toolMode: MCPToolMode = .advanced,
                searchIndexURL: URL? = nil, indexProgressURL: URL? = nil,
                uploads: MCPUploads = MCPUploads(),
                readFidelity: String = "full", unavailableReadFields: [String] = []) {
        self.reader = reader
        self.writer = writer
        self.readOnly = readOnly
        self.allowNative = allowNative
        self.preferNativeWrites = preferNativeWrites ?? allowNative
        self.exposureProfile = exposureProfile
        self.toolMode = toolMode
        self.uploads = uploads
        self.readFidelity = readFidelity
        self.unavailableReadFields = unavailableReadFields
        self.nativeHandler = nativeHandler
        self.nativeAvailability = nativeAvailable
        self.syncWaiter = syncWaiter
        self.writeFolders = writeFolders
        self.stateRoot = stateRoot ?? FileManager.default.temporaryDirectory.appendingPathComponent("notescli-mcp-" + UUID().uuidString)
        // An explicit sample library must never probe Apple Notes, even with a test native handler.
        self.isolatedSample = stateRoot != nil && reader is InMemoryNotes
        self.snapshotStore = SnapshotStore(rootURL: self.stateRoot.appendingPathComponent("snapshots"),
                                           attachmentRoots: self.isolatedSample ? [] : nil)
        self.searchIndex = LocalNotesIndex(url: searchIndexURL ?? self.stateRoot.appendingPathComponent("index.sqlite"))
        self.indexProgressURL = indexProgressURL ?? self.stateRoot.appendingPathComponent("index-progress.json")
    }

    private struct Tool {
        let name: String
        let description: String
        let write: Bool
        let native: Bool
        let destructive: Bool
        let required: [String]
        let properties: [String: [String: Any]]
        var schema: [String: Any] { ["type": "object", "properties": properties, "required": required, "additionalProperties": false] }
    }

    private struct AttachmentResourceReference: Codable {
        var ref: String
        var attachmentID: String
    }

    private var resourceTemplates: [[String: Any]] {
        [
            ["uriTemplate": "notes://note/{uuid}", "name": "Apple Note", "mimeType": "application/json"],
            ["uriTemplate": "notes://attachment/{token}", "name": "Apple Notes attachment"],
        ]
    }

    private var tools: [Tool] {
        let string: [String: Any] = ["type": "string"]
        let bool: [String: Any] = ["type": "boolean"]
        let integer: [String: Any] = ["type": "integer", "minimum": 0]
        let coordinate: [String: Any] = ["type": "number", "minimum": 0, "maximum": 1]
        let strings: [String: Any] = ["type": "array", "items": string]
        let rows: [String: Any] = ["type": "array", "items": ["type": "array", "items": string]]
        let alignment: [String: Any] = ["type": "string", "enum": ["left", "right", "center", "justified", "natural"]]
        let writingDirection: [String: Any] = ["type": "string", "enum": ["natural", "left-to-right", "right-to-left"]]
        let highlight: [String: Any] = ["type": "string", "enum": ["purple", "pink", "orange", "mint", "blue"]]
        // MARK: w9-paper begin
        let drawingInput: [String: [String: Any]] = [
            "svg": string,
            "ink": ["type": "string", "enum": ["pen", "marker", "pencil", "monoline"]],
            "width": ["type": "number", "exclusiveMinimum": 0],
            "color": string,
            "bw": bool,
            "size": string,
            "fit": ["type": "string", "enum": ["contain", "stretch"]],
            "fill": ["type": "string", "enum": ["outline", "hatch"]],
            "legacy": bool,
        ]
        // MARK: w9-paper end
        let page = ["offset": integer, "limit": integer]
        let cursorPage = ["cursor": string, "limit": integer]
        let writeCommon = ["dry_run": bool, "idempotency_key": string, "if_modified": string,
                           "expect_revision": string, "write_folders": string, "allow_attachment_loss": bool,
                           "allow_downgrade": bool, "engine": ["type": "string", "enum": ["scripting", "native"]],
                           "allow_shared": bool, "wait_sync": bool, "sync_timeout": ["type": "number", "minimum": 0]]
        func t(_ name: String, _ description: String, _ required: [String] = [], _ properties: [String: [String: Any]] = [:],
               write: Bool = false, native: Bool = false, destructive: Bool = false) -> Tool {
            Tool(name: name, description: description, write: write, native: native, destructive: destructive,
                 required: required, properties: write ? properties.merging(writeCommon) { old, _ in old } : properties)
        }
        let filters: [String: [String: Any]] = ["folder": string, "account": string, "pinned": bool, "tag": string, "has": string,
            "since": string, "until": string, "include_deleted": bool,
            "sort": ["type": "string", "enum": ["modified", "created", "opened", "title", "display"]]]
        var values: [Tool] = [
            t("list_accounts", "List Notes accounts."),
            t("list_folders", "List folders.", [], ["account": string]),
            t("list_notes", "List notes with filters and stable cursor paging.", [], filters.merging(cursorPage) { old, _ in old }),
            t("search_notes", "Search note titles and bodies with stable cursor paging.", ["query"], ["query": string, "folder": string, "has": string].merging(cursorPage) { old, _ in old }),
            t("query_notes", "Search the index. Combine words:>250, checklist:open, modified:yesterday, tag:, folder:, has:, pinned and locked using AND, OR and NOT.", ["query"], ["query": string, "folder": string, "rebuild": bool, "group_by": ["type": "string", "enum": SearchGrouping.allCases.map(\.rawValue)]].merging(cursorPage) { old, _ in old }),
            t("get_note", "Read one note in Markdown, text, HTML, JSON, or outline form.", ["ref"], ["ref": string, "format": ["type": "string", "enum": ["markdown", "text", "html", "json", "outline"]], "attachments": bool].merging(page) { old, _ in old }),
            t("history", "List the exact pre-write snapshots retained for a note.", ["ref"], ["ref": string]),
            t("diff", "Compare a retained snapshot with the current note using a line diff.", ["ref"], ["ref": string, "snapshot": string]),
            t("get_notes", "Read several notes.", ["refs"], ["refs": strings, "format": ["type": "string", "enum": ["markdown", "text", "html", "json"]]].merging(page) { old, _ in old }),
            t("list_tags", "List tags and note counts."),
            t("list_attachments", "List attachment metadata for a note.", ["ref"], ["ref": string]),
            t("save_attachment", "Copy one attachment original to a new file.", ["ref", "attachment_id", "output"], ["ref": string, "attachment_id": string, "output": string], write: true),
            t("list_backlinks", "List notes that link to a note.", ["ref"], ["ref": string]),
            t("get_deeplink", "Get an applenotes deep link.", ["ref"], ["ref": string]),
            t("list_smart_folders", "List smart folders and decoded rules.", [], ["evaluate": bool]),
            t("list_deleted", "List notes in Recently Deleted.", [], page),
            t("recent_notes", "List recently modified notes.", [], ["days": integer].merging(page) { old, _ in old }),
            t("today_notes", "List notes modified today.", [], page),
            // MARK: w9-ux begin
            t("pinned_notes", "List pinned notes.", [], ["limit": integer]),
            // MARK: w9-ux end
            t("count_notes", "Count notes matching filters.", [], filters),
            t("get_stats", "Get note, folder, account, and attachment-kind counts."),
            t("doctor", "Probe the native private-framework, Core Data, and SQLite contracts."),
            // MARK: w9-ux begin
            t("get_capabilities", "Report Apple Notes feature, engine, permission, and native selector support.", [], ["write": string]),
            // MARK: w9-ux end
            t("get_raw_note", "Read decoded raw note protobuf data with paging.", ["ref"], ["ref": string].merging(page) { old, _ in old }),
            t("related_notes", "Find notes related by links or tags.", ["ref"], ["ref": string].merging(page) { old, _ in old }),
            t("get_write_policy", "Show read-only, native, and write-folder policy."),
            // MARK: w3-export begin
            t("export_notes", "Export notes with optional templates and attachments.", ["output"], ["output": string, "folder": string,
                "format": ["type": "string", "enum": ["markdown", "html", "json", "ndjson", "sqlite", "zip", "pdf", "docx", "rtf", "epub", "bear", "joplin", "quiver"]],
                "template": string, "filename_template": string, "include_attachments": bool, "embed_media": bool,
                "obsidian": bool, "prune": bool, "combine": bool, "scans_pdf": bool,
                "order": ["type": "string", "enum": ["display", "modified", "created", "title"]]], write: true),
            t("file_pull", "Pull one note into a Markdown file with a three-way merge base.", ["ref", "path"],
              ["ref": string, "path": string, "dry_run": bool], write: true),
            t("file_push", "Push one Markdown file identified by notes-id with three-way merge safety.", ["path"],
              ["path": string, "dry_run": bool, "expect_file_sha256": string], write: true, destructive: true),
            t("file_diff", "Compare one Markdown file with its note and stored merge base.", ["path"], ["path": string]),
            // MARK: w3-export end
            t("sync_notes", "Run one two-way Markdown folder sync pass.", ["directory", "folder"], ["directory": string, "folder": string, "propagate_deletes": bool], write: true, destructive: true),
            t("create_note", "Create a note from Markdown.", ["title", "body"], ["title": string, "body": string, "folder": string, "attachments": strings], write: true),
            t("create_report", "Create one verified native report from Markdown, remote assets, diagrams, tags, and attachments.",
              ["title"], ["title": string, "body": string, "file": string, "folder": string,
                            "tags": strings, "attachments": strings, "replace": bool],
              write: true, native: true, destructive: true),
            t("append_to_note", "Append Markdown. Set preserve_line_breaks to keep single line breaks.", ["ref", "body"], ["ref": string, "body": string, "preserve_line_breaks": bool], write: true),
            t("prepend_to_note", "Prepend Markdown while preserving supported rich content.", ["ref", "body"], ["ref": string, "body": string], write: true, destructive: true),
            t("update_note", "Replace a note body. Set preserve_line_breaks to keep single line breaks.", ["ref", "body"], ["ref": string, "body": string, "preserve_line_breaks": bool], write: true, destructive: true),
            t("insert_under_heading", "Insert Markdown below a heading.", ["ref", "heading", "body"], ["ref": string, "heading": string, "body": string], write: true, destructive: true),
            t("replace_section", "Replace a heading section.", ["ref", "heading", "body"], ["ref": string, "heading": string, "body": string], write: true, destructive: true),
            t("replace_text", "Replace exact text in a note.", ["ref", "find", "replacement"], ["ref": string, "find": string, "replacement": string], write: true, destructive: true),
            t("rename_note", "Rename a note.", ["ref", "title"], ["ref": string, "title": string], write: true),
            t("move_note", "Move a note to a folder. When confirming a preview, reuse its folder and expect_destination.", ["ref", "folder"],
              ["ref": string, "folder": string, "expect_destination": ["type": "object", "additionalProperties": false,
               "required": ["id", "accountID", "path"], "properties": ["id": string, "accountID": string, "path": strings]]], write: true),
            t("delete_note", "Move a note to Recently Deleted.", ["ref"], ["ref": string], write: true, destructive: true),
            t("batch_move_notes", "Move several notes.", ["refs", "folder"], ["refs": strings, "folder": string], write: true),
            t("batch_delete_notes", "Move several notes to Recently Deleted.", ["refs"], ["refs": strings], write: true, destructive: true),
            t("create_folder", "Create a folder.", ["name"], ["name": string, "parent": string, "account": string], write: true),
            t("rename_folder", "Rename a folder.", ["ref", "name"], ["ref": string, "name": string], write: true),
            t("move_folder", "Move a folder within one account. Omit parent to move it to the account root.", ["ref"], ["ref": string, "parent": string, "account": string], write: true, native: true),
            t("delete_folder", "Delete an empty folder.", ["ref"], ["ref": string], write: true, destructive: true),
            t("write_markdown", "Replace a note with Markdown.", ["ref", "body"], ["ref": string, "body": string], write: true, destructive: true)
        ]
        if allowNative {
            values += [
                // MARK: w9-audio begin
                t("recording_add", "Add a native Apple Notes recording from an audio file.", ["ref", "path"], ["ref": string, "path": string, "title": string, "transcribe": bool, "locale": string, "transcript_path": string], write: true, native: true),
                t("recording_create", "Create a note containing a native Apple Notes recording.", ["folder", "title", "path"], ["folder": string, "title": string, "path": string, "transcribe": bool, "locale": string, "transcript_path": string], write: true, native: true),
                t("recording_transcribe", "Transcribe native recordings that lack a transcript.", ["ref"], ["ref": string, "attachment": string, "locale": string, "transcript_path": string], write: true, native: true),
                t("recording_summary_clear", "Delete an Apple-generated recording summary without changing recording or call metadata.",
                  ["ref", "attachment_id"], ["ref": string, "attachment_id": string],
                  write: true, native: true, destructive: true),
                // MARK: w9-audio end
                // MARK: w3-write begin
                t("attach_pasteboard", "Attach the frozen pasteboard bytes to a note.", ["ref"], ["ref": string, "position": integer, "view": string], write: true, native: true),
                t("add_url", "Add a URL link or native preview card.", ["ref", "url"], ["ref": string, "url": string, "card": bool, "position": integer], write: true, native: true),
                t("link_capture", "Insert the native rich link Notes uses for shared web content.", ["ref", "url"],
                  ["ref": string, "url": string, "title": string, "position": integer],
                  write: true, native: true),
                t("smart_folder_create", "Create a tag-based Smart Folder.", ["name", "tags", "match"], ["name": string, "tags": strings, "match": ["type": "string", "enum": ["any", "all"]]], write: true, native: true),
                t("smart_folder_rename", "Rename one Smart Folder after an expected-count check.", ["ref", "name", "expected_count"], ["ref": string, "name": string, "expected_count": integer], write: true, native: true),
                // MARK: w4-format begin
                t("smart_folder_edit_rules", "Replace a Smart Folder query JSON after an expected-count check.", ["ref", "query_json", "expected_count"], ["ref": string, "query_json": string, "expected_count": integer], write: true, native: true, destructive: true),
                t("smart_folder_edit_typed", "Replace Smart Folder rules from typed predicates.", ["ref", "expected_count"], ["ref": string, "expected_count": integer, "match": ["type": "string", "enum": ["all", "any"]], "tags": strings, "tags_match": ["type": "string", "enum": ["all", "any"]], "created_from": string, "created_to": string, "modified_from": string, "modified_to": string, "folders": strings, "checklists": bool, "attachments": strings, "shared": bool, "locked": bool, "mentions": bool, "quick_notes": bool], write: true, native: true, destructive: true),
                // MARK: w4-format end
                t("smart_folder_delete", "Delete one Smart Folder after an expected-count check.", ["ref", "expected_count"], ["ref": string, "expected_count": integer], write: true, native: true, destructive: true),
                // MARK: w3-write end
                t("checklist_list", "List native checklist items.", ["ref"], ["ref": string], native: true),
                t("checklist_add", "Add a native checklist item.", ["ref", "text"], ["ref": string, "text": string, "position": integer], write: true, native: true),
                t("checklist_toggle", "Toggle a native checklist item.", ["ref"], ["ref": string, "index": integer, "text": string, "done": bool], write: true, native: true),
                t("checklist_check_all", "Check all native checklist items.", ["ref"], ["ref": string], write: true, native: true),
                t("checklist_uncheck_all", "Uncheck all native checklist items.", ["ref"], ["ref": string], write: true, native: true),
                t("checklist_clear_done", "Delete completed checklist items.", ["ref"], ["ref": string], write: true, native: true, destructive: true),
                // MARK: w4-format begin
                t("checklist_auto_sort", "Set whether Notes moves checked checklist items to the bottom.", ["enabled"], ["enabled": bool], write: true, native: true),
                // MARK: w4-format end
                t("pin_note", "Pin a note.", ["ref"], ["ref": string], write: true, native: true),
                t("unpin_note", "Unpin a note.", ["ref"], ["ref": string], write: true, native: true),
                t("tag_add", "Add a native tag.", ["ref", "tag"], ["ref": string, "tag": string, "position": integer], write: true, native: true),
                t("tag_remove", "Remove a native tag.", ["ref", "tag"], ["ref": string, "tag": string], write: true, native: true),
                t("tag_rename", "Rename a native tag after checking its note count.", ["tag", "new_name", "expected_count"], ["tag": string, "new_name": string, "expected_count": integer], write: true, native: true),
                t("tag_delete", "Delete a native tag after checking its note count.", ["tag", "expected_count"], ["tag": string, "expected_count": integer], write: true, native: true, destructive: true),
                t("link_add", "Insert a native note or paragraph link.", ["ref", "target"],
                  ["ref": string, "target": string, "text": string, "paragraph_id": string,
                   "paragraph_name": string, "position": integer], write: true, native: true),
                t("link_list", "List native note links.", ["ref"], ["ref": string], native: true),
                t("collaboration_activity", "Export a note's stored collaboration activity events as raw, hashed payloads. Read-only; JSON is shown only when the bytes parse as JSON.", ["ref"], ["ref": string, "limit": ["type": "integer", "minimum": 1, "maximum": CollaborationActivityLimits.maximumEventLimit]], native: true),
                t("text_find", "Find native UTF-16 text ranges.", ["ref", "text"], ["ref": string, "text": string, "case_insensitive": bool], native: true),
                t("text_insert", "Insert text at a UTF-16 position.", ["ref", "text", "position"], ["ref": string, "text": string, "position": integer], write: true, native: true),
                t("text_delete", "Delete a UTF-16 range.", ["ref", "start", "length"], ["ref": string, "start": integer, "length": integer], write: true, native: true, destructive: true),
                t("text_replace", "Replace a UTF-16 range.", ["ref", "start", "length", "text"], ["ref": string, "start": integer, "length": integer, "text": string], write: true, native: true, destructive: true),
                // MARK: w4-format begin
                t("format_paragraph", "Apply native paragraph formatting.", ["ref", "start", "length", "style"], ["ref": string, "start": integer, "length": integer, "style": string, "indent": integer, "alignment": alignment, "writing_direction": writingDirection, "collapsed": bool], write: true, native: true),
                t("format_inline", "Apply native inline formatting.", ["ref", "start", "length"], ["ref": string, "start": integer, "length": integer, "bold": bool, "italic": bool, "underline": bool, "strike": bool, "link": string, "color": string, "clear_link": bool, "clear_color": bool, "superscript": bool, "subscript": bool, "clear_script": bool, "font_name": string, "font_size": ["type": "number"], "highlight": highlight, "clear_highlight": bool], write: true, native: true),
                t("insert_divider", "Insert a native divider line.", ["ref"], ["ref": string, "position": integer], write: true, native: true),
                t("insert_math", "Insert a native math graph expression.", ["ref", "expression"], ["ref": string, "expression": string, "position": integer], write: true, native: true),
                t("evaluate_math", "Evaluate an expression with Apple's Calculate framework.", ["expression"], ["expression": string], native: true),
                t("insert_math_result", "Insert an evaluated expression as Notes-compatible plain text.", ["ref", "expression"], ["ref": string, "expression": string, "position": integer], write: true, native: true),
                t("insert_mention", "Insert a participant mention in a shared note.", ["ref", "text", "user_record_name"], ["ref": string, "text": string, "user_record_name": string, "position": integer], write: true, native: true),
                t("table_format_cell", "Apply native inline formatting inside a table cell.", ["ref", "attachment_id", "row", "column", "start", "length"], ["ref": string, "attachment_id": string, "row": integer, "column": integer, "start": integer, "length": integer, "bold": bool, "italic": bool, "underline": bool, "strike": bool, "link": string, "color": string, "highlight": highlight, "clear_link": bool, "clear_color": bool, "clear_highlight": bool, "superscript": bool, "subscript": bool, "clear_script": bool, "font_name": string, "font_size": ["type": "number", "exclusiveMinimum": 0]], write: true, native: true),
                t("table_convert_to_text", "Replace a native table with tab- or comma-separated text.", ["ref", "attachment_id"], ["ref": string, "attachment_id": string, "separator": ["type": "string", "enum": ["tab", "comma"]]], write: true, native: true, destructive: true),
                t("get_folder_sort", "Read a folder's native custom sort.", ["ref"], ["ref": string], native: true),
                t("set_folder_sort", "Set a folder's native custom sort.", ["ref", "by", "direction"], ["ref": string, "by": string, "direction": string], write: true, native: true),
                t("set_default_account", "Set the account Notes uses for new notes.", ["account_id"], ["account_id": string], write: true, native: true),
                t("get_folder_date_grouping", "Read whether a folder groups notes by date.", ["ref"], ["ref": string], native: true),
                t("set_folder_date_grouping", "Set whether a folder groups notes by date.", ["ref", "enabled"], ["ref": string, "enabled": bool], write: true, native: true),
                t("get_default_paragraph_style", "Read the paragraph style used for new notes.", native: true),
                t("set_default_paragraph_style", "Set the paragraph style used for new notes.", ["style"],
                  ["style": ["type": "string", "enum": ["title", "heading", "subheading", "body"]]], write: true, native: true),
                t("get_notes_settings", "Read every supported Notes setting: global sort, date grouping, default text size, Quick Note resume, automatic tag conversion, default style, checklist auto-sort, default account, query date grouping, Markdown auto-format, dark backgrounds, note counts, and the saved list or gallery mode.", native: true),
                t("get_note_container_view", "Read Notes' window-wide list or gallery mode from its last saved window state. Read-only.", native: true),
                t("set_query_date_grouping", "Set whether tag, search, and Smart Folder results group notes by date.", ["enabled"],
                  ["enabled": bool], write: true, native: true),
                t("set_auto_format_markdown", "Set whether Notes formats Markdown as you type.", ["enabled"],
                  ["enabled": bool], write: true, native: true),
                t("set_dark_backgrounds", "Set Notes' \"Use dark backgrounds for note content\" setting.", ["enabled"],
                  ["enabled": bool], write: true, native: true),
                t("set_show_note_count", "Set whether the Notes folder list shows note counts.", ["enabled"],
                  ["enabled": bool], write: true, native: true),
                t("set_global_note_sort", "Set the global note sort.", ["sort"],
                  ["sort": ["type": "string", "enum": ["modified", "created", "title"]]], write: true, native: true),
                t("set_global_date_grouping", "Set whether Notes groups notes by date globally.", ["enabled"],
                  ["enabled": bool], write: true, native: true),
                t("set_default_text_size", "Set the default note text size.", ["points"],
                  ["points": ["type": "integer", "enum": [10, 12, 14, 18, 24]]], write: true, native: true),
                t("set_resume_last_quick_note", "Set whether Quick Note resumes the last Quick Note.", ["enabled"],
                  ["enabled": bool], write: true, native: true),
                t("set_auto_convert_tags", "Set whether Notes automatically converts typed hashtags to tags.", ["enabled"],
                  ["enabled": bool], write: true, native: true),
                t("create_quick_note", "Create a native Quick Note from Markdown.", ["title", "body"],
                  ["title": string, "body": string, "folder": string], write: true, native: true),
                t("set_quick_note", "Convert a note to or from a native Quick Note.", ["ref", "enabled"],
                  ["ref": string, "enabled": bool], write: true, native: true, destructive: true),
                t("ocr_attachment", "Recognize text in a downloaded image attachment without changing Notes.", ["ref"],
                  ["ref": string, "attachment_id": string, "languages": strings, "title": string], native: true),
                t("ocr_set", "Replace or clear an image attachment's stored OCR text.", ["ref", "attachment_id"],
                  ["ref": string, "attachment_id": string, "text": string, "clear": bool], write: true, native: true),
                t("image_labels_set", "Replace or clear an image attachment's stored classification labels.", ["ref", "attachment_id"],
                  ["ref": string, "attachment_id": string, "text": string, "clear": bool], write: true, native: true),
                t("handwriting_recognize", "Recognize text in editable Paper strokes without changing Notes.", ["ref", "attachment_id"],
                  ["ref": string, "attachment_id": string, "locale": string], native: true),
                t("handwriting_persist", "Recognize editable Paper strokes and store the result in Notes.", ["ref", "attachment_id"],
                  ["ref": string, "attachment_id": string, "locale": string], write: true, native: true),
                t("handwriting_set", "Replace or clear a Paper attachment's stored handwriting text.", ["ref", "attachment_id"],
                  ["ref": string, "attachment_id": string, "text": string, "clear": bool], write: true, native: true),
                t("paper_add", "Create a native Paper PDF or Paper scan from a base64-encoded PDF.", ["ref", "pdf"],
                  ["ref": string,
                   "pdf": ["type": "string", "contentEncoding": "base64", "minLength": 1,
                           "maxLength": Self.maximumScanEncodedBytes],
                   "subtype": ["type": "string", "enum": ["pdf", "scan"]],
                   "filename": string, "position": integer], write: true, native: true),
                t("paper_regenerate_fallback", "Regenerate a native Paper attachment's fallback PDF.", ["ref", "attachment_id"],
                  ["ref": string, "attachment_id": string], write: true, native: true),
                t("map_add", "Insert a native Apple Maps location card.", ["ref", "url"],
                  ["ref": string, "url": string, "position": integer], write: true, native: true),
                t("camera_devices", "List AVCapture video devices. Continuity Camera entries are iPhone webcams, not Notes' Scan Documents UI.",
                  [], [:], native: true),
                t("camera_photo", "Capture and insert one or more native photo attachments.", ["ref"],
                  ["ref": string, "device": string, "delay": ["type": "number", "minimum": 0, "maximum": 300],
                   "count": ["type": "integer", "minimum": 1, "maximum": 100], "position": integer],
                  write: true, native: true),
                t("camera_scan", "Capture, detect edges, perspective-correct, and insert a native scanned document.", ["ref"],
                  ["ref": string, "device": string, "delay": ["type": "number", "minimum": 0, "maximum": 300],
                   "count": ["type": "integer", "minimum": 1, "maximum": 100], "position": integer],
                  write: true, native: true),
                t("scan_add", "Create a native scanned document from 1 to 100 base64-encoded image pages. All pages together may hold at most 4,000,000 base64 characters (3,000,000 decoded bytes). Use the notescli scan add command with local files for larger scans.", ["ref", "pages"],
                  ["ref": string,
                   "pages": ["type": "array", "minItems": 1, "maxItems": 100,
                             "items": ["type": "string", "contentEncoding": "base64", "minLength": 1, "maxLength": Self.maximumScanEncodedBytes],
                             "description": "Base64 image pages. Total length across all pages must not exceed 4,000,000 characters."],
                   "page_names": ["type": "array", "maxItems": 100, "items": string], "position": integer,
                   "perspective_correct": bool], write: true, native: true),
                t("scan_append", "Append 1 to 100 base64-encoded image pages to an existing scanned document. page_id may identify any current page.", ["ref", "attachment_id", "page_id", "pages"],
                  ["ref": string, "attachment_id": string, "page_id": string,
                   "pages": ["type": "array", "minItems": 1, "maxItems": 100,
                             "items": ["type": "string", "contentEncoding": "base64", "minLength": 1, "maxLength": Self.maximumScanEncodedBytes]],
                   "page_names": ["type": "array", "maxItems": 100, "items": string],
                   "perspective_correct": bool], write: true, native: true),
                t("scan_page_state", "Read native filter, orientation, crop, markup, and page order for a scanned-document page.", ["ref", "attachment_id", "page_id"],
                  ["ref": string, "attachment_id": string, "page_id": string], native: true),
                t("scan_filter", "Apply a native filter to a scanned-document page.", ["ref", "attachment_id", "page_id", "filter"],
                  ["ref": string, "attachment_id": string, "page_id": string,
                   "filter": ["type": "string", "enum": ["photo", "color", "grayscale", "black-and-white", "whiteboard"]]], write: true, native: true),
                t("scan_rotate", "Set a scanned-document page orientation.", ["ref", "attachment_id", "page_id", "orientation"],
                  ["ref": string, "attachment_id": string, "page_id": string,
                   "orientation": ["type": "string", "enum": ["upright", "upside-down", "left", "right"]]], write: true, native: true),
                t("scan_crop", "Set explicit scan crop coordinates or detect document edges with Vision.",
                  ["ref", "attachment_id", "page_id"],
                  ["ref": string, "attachment_id": string, "page_id": string,
                   "detect_edges": bool,
                   "bottom_left_x": coordinate, "bottom_left_y": coordinate,
                   "bottom_right_x": coordinate, "bottom_right_y": coordinate,
                   "top_left_x": coordinate, "top_left_y": coordinate,
                   "top_right_x": coordinate, "top_right_y": coordinate], write: true, native: true),
                t("scan_move", "Move a scanned-document page to a zero-based index.", ["ref", "attachment_id", "page_id", "to_index"],
                  ["ref": string, "attachment_id": string, "page_id": string, "to_index": ["type": "integer", "minimum": 0]], write: true, native: true),
                t("scan_reorder", "Set the complete scanned-document page order in one checked operation.",
                  ["ref", "attachment_id", "page_id", "page_ids"],
                  ["ref": string, "attachment_id": string, "page_id": string, "page_ids": strings],
                  write: true, native: true),
                t("scan_replace", "Replace one scanned-document page from a base64 image.",
                  ["ref", "attachment_id", "page_id", "page"],
                  ["ref": string, "attachment_id": string, "page_id": string,
                   "page": ["type": "string", "contentEncoding": "base64", "minLength": 1,
                            "maxLength": Self.maximumScanEncodedBytes],
                   "page_name": string, "perspective_correct": bool], write: true, native: true, destructive: true),
                t("scan_correct", "Re-detect edges and perspective-correct an existing scanned-document page.",
                  ["ref", "attachment_id", "page_id"],
                  ["ref": string, "attachment_id": string, "page_id": string],
                  write: true, native: true, destructive: true),
                t("scan_delete", "Delete one page from a multi-page scanned document.", ["ref", "attachment_id", "page_id"],
                  ["ref": string, "attachment_id": string, "page_id": string], write: true, native: true, destructive: true),
                // MARK: w4-format end
                // MARK: w9-paper begin
                t("drawing_add", "Convert an SVG to an editable Paper drawing or legacy Notes sketch and add it to a note.", ["ref", "svg"],
                  drawingInput.merging(["ref": string, "position": integer]) { old, _ in old }, write: true, native: true),
                t("drawing_create", "Create a note containing an editable Paper drawing.", ["folder", "title", "svg"],
                  drawingInput.merging(["folder": string, "title": string]) { old, _ in old }, write: true, native: true),
                t("drawing_export", "Export editable drawing strokes as SVG or base64-encoded PNG.", ["ref"],
                  ["ref": string, "attachment_id": string, "format": ["type": "string", "enum": ["svg", "png"]]], native: true),
                // MARK: w9-paper end
                t("attach_file", "Insert a file or positioned image.", ["ref", "path"], ["ref": string, "path": string, "position": integer, "view": string], write: true, native: true),
                t("attach_upload", "Attach a file sent by the client. Never pass a path on this Mac.", ["ref", "file"],
                  ["ref": string, "file": MCPUploads.fileSchema, "position": integer,
                   "view": ["type": "string", "enum": ["small", "large"]]], write: true, native: true),
                // MARK: w9-diagram begin
                t("diagram_add", "Render SVG or HTML as an image, or convert SVG to an editable drawing.", ["ref", "file"],
                  ["ref": string, "file": string, "as": ["type": "string", "enum": ["image", "drawing"]],
                   "width": ["type": "integer", "minimum": 1, "maximum": 2400],
                   "scale": ["type": "integer", "enum": [2, 3]],
                   "background": ["type": "string", "enum": ["white", "transparent", "auto"]],
                   "dark": bool], write: true, native: true),
                // MARK: w9-diagram end
                t("attachment_markup_inspect", "Inspect bounded editable markup metadata for an image or PDF attachment.",
                  ["ref", "attachment_id"], ["ref": string, "attachment_id": string], native: true),
                t("attachment_markup_list", "List individual editable annotations in an image or PDF attachment.",
                  ["ref", "attachment_id"], ["ref": string, "attachment_id": string], native: true),
                t("attachment_markup_add", "Add a basic editable annotation to an image or PDF attachment. Coordinates are points measured from the bottom-left corner of the image or PDF page.",
                  ["ref", "attachment_id", "kind"],
                  ["ref": string, "attachment_id": string,
                   "kind": ["type": "string", "enum": AttachmentMarkupAnnotationKind.allCases.map(\.rawValue)],
                   "x": ["type": "number", "minimum": 0], "y": ["type": "number", "minimum": 0],
                   "width": ["type": "number", "minimum": 0], "height": ["type": "number", "minimum": 0],
                   "text": string,
                   "points": ["type": "array", "items": ["type": "object", "required": ["x", "y"],
                                                                  "properties": ["x": ["type": "number"], "y": ["type": "number"]]]],
                   "stroke_width": ["type": "number", "exclusiveMinimum": 0], "color": string],
                  write: true, native: true),
                t("attachment_markup_remove", "Remove one editable annotation from an image or PDF attachment.",
                  ["ref", "attachment_id", "annotation_id"],
                  ["ref": string, "attachment_id": string, "annotation_id": string],
                  write: true, native: true, destructive: true),
                t("attachment_markup_render", "Render image or PDF attachment markup to a new PNG file.",
                  ["ref", "attachment_id", "output"], ["ref": string, "attachment_id": string, "output": string],
                  write: true, native: true),
                t("attachment_markup_export", "Export an image or PDF attachment's bounded editable markup payload to a new file.",
                  ["ref", "attachment_id", "output"], ["ref": string, "attachment_id": string, "output": string],
                  write: true, native: true),
                t("attachment_markup_set", "Set recognized editable markup from a frozen local file.",
                  ["ref", "attachment_id", "path"], ["ref": string, "attachment_id": string, "path": string, "embedded": bool],
                  write: true, native: true, destructive: true),
                t("attachment_markup_copy", "Copy recognized editable markup from another image or PDF attachment.",
                  ["ref", "attachment_id", "source_ref", "source_attachment_id"],
                  ["ref": string, "attachment_id": string, "source_ref": string, "source_attachment_id": string],
                  write: true, native: true, destructive: true),
                t("attachment_markup_clear", "Clear editable markup from an image or PDF attachment.",
                  ["ref", "attachment_id"], ["ref": string, "attachment_id": string],
                  write: true, native: true, destructive: true),
                t("delete_attachment", "Delete a native attachment.", ["ref", "attachment_id"], ["ref": string, "attachment_id": string], write: true, native: true, destructive: true),
                t("table_create", "Create a native table.", ["ref", "rows"], ["ref": string, "rows": rows, "position": integer], write: true, native: true),
                t("table_set", "Set a native table cell.", ["ref", "attachment_id", "row", "column", "text"], ["ref": string, "attachment_id": string, "row": integer, "column": integer, "text": string], write: true, native: true),
                t("table_add_row", "Add a native table row.", ["ref", "attachment_id", "index"], ["ref": string, "attachment_id": string, "index": integer], write: true, native: true),
                t("table_add_column", "Add a native table column.", ["ref", "attachment_id", "index"], ["ref": string, "attachment_id": string, "index": integer], write: true, native: true),
                t("table_remove_row", "Remove a native table row.", ["ref", "attachment_id", "index"], ["ref": string, "attachment_id": string, "index": integer], write: true, native: true, destructive: true),
                t("table_remove_column", "Remove a native table column.", ["ref", "attachment_id", "index"], ["ref": string, "attachment_id": string, "index": integer], write: true, native: true, destructive: true),
                t("duplicate_note", "Duplicate a note.", ["ref"], ["ref": string, "title": string], write: true, native: true),
                t("restore_note", "Restore a note from Recently Deleted.", ["ref"], ["ref": string, "folder": string], write: true, native: true),
                t("undo", "Undo one journaled write when its recorded post-state still matches.", ["operation_id"],
                  ["operation_id": string, "allow_shared": bool], write: true, native: true, destructive: true),
                t("revert", "Restore one exact retained snapshot after taking a new safety snapshot.", ["ref"],
                  ["ref": string, "snapshot": string, "allow_shared": bool], write: true, native: true, destructive: true)
            ]
        }
        // MARK: w3-read begin
        values += [
            // MARK: w9-audio begin
            t("recording_transcript", "Read native recording transcripts with timing and speakers.", ["ref"],
              ["ref": string, "format": ["type": "string", "enum": ["text", "srt", "vtt", "json"]]]),
            // MARK: w9-audio end
            t("index_status", "Get search index and background job progress."),
            t("get_attachment", "Return an attachment as an image/audio content block or resource link.", ["ref", "attachment_id"], ["ref": string, "attachment_id": string]),
            t("anchor_add", "Create a persistent paragraph anchor.", ["ref"], ["ref": string, "heading": string, "offset": integer], write: true),
            t("anchor_list", "List persistent paragraph anchors.", [], ["ref": string]),
            t("anchor_resolve", "Resolve a persistent paragraph anchor after edits.", ["id"], ["id": string]),
            t("anchor_prune", "Remove anchors whose note or paragraph no longer exists.", write: true),
            t("table_get", "Read decoded native tables.", ["ref"], ["ref": string, "attachment_id": string, "format": ["type": "string", "enum": ["markdown", "json", "csv"]]])
        ]
        // MARK: w3-read end
        var exposed = values.filter { toolMode.includes($0.name) && (!readOnly || !$0.write) && (!$0.native || allowNative) }
        if readOnly { exposed.removeAll { Self.cameraTools.contains($0.name) } }
        guard exposureProfile == .remote else { return exposed }
        let pathTools: Set<String> = [
            "save_attachment", "export_notes", "file_pull", "file_push", "file_diff", "sync_notes",
            "recording_add", "recording_create", "attach_file", "diagram_add", "drawing_add", "drawing_create",
            "attachment_markup_export", "attachment_markup_render", "attachment_markup_set",
        ]
        exposed.removeAll { pathTools.contains($0.name) || Self.remoteLocalResourceTools.contains($0.name) }
        exposed = exposed.map { tool in
            guard ["create_note", "create_report", "recording_transcribe"].contains(tool.name) else { return tool }
            var properties = tool.properties
            if tool.name == "create_report" {
                properties.removeValue(forKey: "file")
                properties.removeValue(forKey: "attachments")
            } else {
                properties.removeValue(forKey: tool.name == "create_note" ? "attachments" : "transcript_path")
            }
            return Tool(name: tool.name, description: tool.description, write: tool.write, native: tool.native,
                        destructive: tool.destructive, required: tool.required, properties: properties)
        }
        return exposed
    }

    private func availableTools(_ context: MCPRequestContext, inlineFile: Bool = false) -> [Tool] {
        var available = tools
        // Modern clients can send inline bytes without negotiating PUT support.
        if nativeHandler == nil || context.era != .modern || (!inlineFile && context.settings(for: MCPProtocol.filesExtension) == nil) {
            available.removeAll { $0.name == "attach_upload" }
        }
        if context.apps {
            available.append(Tool(name: "workspace_overview", description: "Browse folders, tags, recent activity and saved searches.",
                                  write: false, native: false, destructive: false, required: [], properties: ["offset": ["type": "integer", "minimum": 0]]))
            if !readOnly {
                available.append(Tool(name: "save_search", description: "Save a named indexed search, or remove it with remove=true.",
                                      write: true, native: false, destructive: true, required: ["name"],
                                      properties: ["name": ["type": "string"], "query": ["type": "string"], "remove": ["type": "boolean"], "dry_run": ["type": "boolean"]]))
            }
        }
        return available
    }

    public func makeConnection() -> MCPConnection { MCPConnection() }

    public func handleLine(_ line: String, connection: MCPConnection? = nil) -> String? {
        let response: [String: Any]?
        do {
            let value = try JSONSerialization.jsonObject(with: Data(line.utf8), options: [.fragmentsAllowed])
            guard let request = value as? [String: Any] else {
                return encode(error(id: NSNull(), code: -32600, message: "Invalid request"))
            }
            response = handle(request, connection: connection ?? defaultConnection)
        } catch {
            response = self.error(id: NSNull(), code: -32700, message: "Parse error")
        }
        return response.map(encode)
    }

    private func encode(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed]) else {
            return #"{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"Encoding failed"}}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func error(id: Any, code: Int, message: String, data: [String: Any]? = nil) -> [String: Any] {
        var value: [String: Any] = ["code": code, "message": message]
        if let data { value["data"] = data }
        return ["jsonrpc": "2.0", "id": id, "error": value]
    }

    public func handle(_ request: [String: Any]) -> [String: Any]? {
        handle(request, connection: defaultConnection)
    }

    /// Transport-neutral request entrypoint. HTTP transports can keep one
    /// connection per legacy session and use a fresh connection for modern,
    /// stateless requests.
    public func handle(_ request: [String: Any], connection: MCPConnection) -> [String: Any]? {
        let id = request["id"] ?? NSNull()
        guard request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String,
              request["id"] == nil || MCPProtocol.isValidRequestID(id) else {
            return error(id: NSNull(), code: -32600, message: "Invalid request")
        }
        guard request["params"] == nil || request["params"] is [String: Any] else {
            return request["id"] == nil ? nil : error(id: id, code: -32602, message: "Parameters must be an object")
        }
        let params = request["params"] as? [String: Any] ?? [:]
        if request["id"] == nil {
            handleNotification(method: method, params: params, connection: connection)
            return nil
        }
        guard let cancellation = connection.reserve(id) else {
            return error(id: id, code: -32600, message: "This request id is already running")
        }
        defer { connection.release(id, cancellation: cancellation) }
        return handleReserved(id: id, method: method, params: params, connection: connection,
                              cancellation: cancellation)
    }

    private func handleReserved(id: Any, method: String, params: [String: Any],
                                connection: MCPConnection, cancellation: MCPRequestCancellation) -> [String: Any]? {
        do {
            let context = try requestContext(method: method, params: params, connection: connection,
                                             cancellation: cancellation)
            var result: [String: Any]
            switch method {
            case "initialize":
                guard context.era == .legacy else {
                    throw MCPRPCError(code: -32601,
                                      message: "initialize is a legacy method; use server/discover.",
                                      data: ["supported": MCPProtocol.supportedVersions])
                }
                guard let version = params["protocolVersion"] as? String else { return error(id: id, code: -32602, message: "protocolVersion is required") }
                let selected = Self.versions.contains(version) ? version : Self.versions[0]
                let capabilities = params["capabilities"] as? [String: Any] ?? [:]
                connection.updateLegacy(version: selected, capabilities: capabilities)
                result = ["protocolVersion": selected, "capabilities": serverCapabilities(),
                          "serverInfo": serverInfo(),
                          "instructions": "Read and write Apple Notes through typed tools."]
            case "server/discover":
                result = cacheable([
                    "supportedVersions": MCPProtocol.supportedVersions,
                    "capabilities": serverCapabilities(modern: true),
                    "instructions": "Use get_write_policy before editing. Preview changes with dry_run, show them to the user, then use expect_revision when applying approved edits.",
                ], context: context, scope: "public")
            case "ping": result = [:]
            case "tools/list":
                result = cacheable(["tools": availableTools(context).map { toolDescriptor($0, context: context) }],
                                   context: context, scope: "public")
            case "tools/call":
                // Upload negotiation must return input_required directly to the client.
                if context.settings(for: MCPProtocol.tasksExtension) != nil, let name = params["name"] as? String, name != "attach_upload" {
                    result = try tasks.perform(name: name, token: cancellation) { [self] in
                        do { return try decorate(executeTool(params: params, context: context), context: context) }
                        catch is MCPRequestCancelled { throw MCPRequestCancelled() }
                        catch { throw Self.rpcError(error) }
                    }
                } else { result = try executeTool(params: params, context: context) }
            case "tasks/get", "tasks/update", "tasks/cancel":
                guard context.settings(for: MCPProtocol.tasksExtension) != nil else {
                    throw MCPRPCError(code: -32021, message: "The client must declare the tasks extension.",
                                      data: ["requiredCapabilities": ["extensions": [MCPProtocol.tasksExtension: [String: Any]()]]])
                }
                result = try tasks.handle(method, id: params["taskId"] as? String, inputResponses: params["inputResponses"] as? [String: Any])
            case "skills/list", "skills/get":
                guard context.era == .modern else { return error(id: id, code: -32601, message: "Method not found") }
                if method == "skills/list" { result = cacheable(["skills": [NotesSkill.descriptor]], context: context, scope: "public") }
                else {
                    guard params["uri"] as? String == NotesSkill.uri else { return error(id: id, code: -32602, message: "Unknown skill.") }
                    result = ["skill": NotesSkill.descriptor]
                }
            case "resources/list":
                var resources: [[String: Any]] = [["uri": "notes://folders", "name": "Apple Notes folders", "mimeType": "application/json"]]
                if context.apps { resources.append(NotesMCPWidget.descriptor) }
                result = cacheable(["resources": resources, "resourceTemplates": resourceTemplates],
                                   context: context, scope: "public")
            case "resources/templates/list":
                result = cacheable(["resourceTemplates": resourceTemplates],
                                   context: context, scope: "public")
            case "resources/read":
                do {
                    if context.cancellation.isCancelled { throw MCPRequestCancelled() }
                    guard executionGate.acquire(.read, cancellation: context.cancellation) else { throw MCPRequestCancelled() }
                    defer { executionGate.release(.read) }
                    if context.cancellation.isCancelled { throw MCPRequestCancelled() }
                    result = cacheable(try readResource(params), context: context, scope: "private")
                } catch let value as NotesError {
                    let code = context.era == .legacy && value.code == "resource_not_found" ? -32002 : -32602
                    throw MCPRPCError(code: code, message: value.message,
                                      data: (try? NotePresentation.object(value)) as? [String: Any])
                }
            case "prompts/list":
                result = cacheable(["prompts": [["name": "find_note", "description": "Find and summarize matching notes", "arguments": [["name": "query", "required": true]]],
                                                     ["name": "weekly_review", "description": "Review notes modified in the last seven days", "arguments": []]]],
                                   context: context, scope: "public")
            case "prompts/get":
                do { result = try getPrompt(params) }
                catch let value as NotesError {
                    throw MCPRPCError(code: -32602, message: value.message,
                                      data: (try? NotePresentation.object(value)) as? [String: Any])
                }
            default: return error(id: id, code: -32601, message: "Method not found")
            }
            return ["jsonrpc": "2.0", "id": id, "result": decorate(result, context: context)]
        } catch is MCPRequestCancelled {
            return nil
        } catch {
            let value = Self.rpcError(error)
            return self.error(id: id, code: value.code, message: value.message, data: value.data)
        }
    }

    private static func rpcError(_ error: Error) -> MCPRPCError {
        if let error = error as? MCPRPCError { return error }
        let value = error as? NotesError ?? NotesError("internal_error", String(describing: error))
        return MCPRPCError(code: -32603, message: value.message, data: (try? NotePresentation.object(value)) as? [String: Any])
    }

    private func requestContext(method: String, params: [String: Any], connection: MCPConnection,
                                cancellation: MCPRequestCancellation) throws -> MCPRequestContext {
        if let rawMeta = params["_meta"], !(rawMeta is [String: Any]) {
            throw MCPRPCError(code: -32602, message: "params._meta must be an object", data: nil)
        }
        let meta = params["_meta"] as? [String: Any] ?? [:]
        let hasVersion = meta[MCPProtocol.protocolVersionKey] != nil
        let hasCapabilities = meta[MCPProtocol.clientCapabilitiesKey] != nil
        if method == "server/discover" || hasVersion || hasCapabilities {
            if hasVersion, meta[MCPProtocol.protocolVersionKey] as? String != MCPProtocol.modernVersion {
                throw MCPRPCError(code: MCPProtocol.unsupportedVersionError,
                                  message: "UnsupportedProtocolVersion",
                                  data: ["supported": MCPProtocol.supportedVersions,
                                         "requested": meta[MCPProtocol.protocolVersionKey] ?? NSNull()])
            }
            if !hasVersion || !hasCapabilities {
                throw MCPRPCError(code: -32602,
                                  message: "Modern requests require protocolVersion and clientCapabilities in params._meta.",
                                  data: ["supported": MCPProtocol.supportedVersions])
            }
            guard !hasCapabilities || meta[MCPProtocol.clientCapabilitiesKey] is [String: Any] else {
                throw MCPRPCError(code: -32602, message: "clientCapabilities must be an object",
                                  data: ["supported": MCPProtocol.supportedVersions])
            }
            let capabilities = meta[MCPProtocol.clientCapabilitiesKey] as? [String: Any] ?? [:]
            return MCPRequestContext(era: .modern, version: MCPProtocol.modernVersion,
                                     apps: MCPProtocol.supportsApps(capabilities), legacyAliases: false,
                                     capabilities: capabilities, cancellation: cancellation)
        }
        let state = connection.legacyState()
        let apps = MCPProtocol.supportsApps(state.capabilities)
        return MCPRequestContext(era: .legacy, version: state.version, apps: apps,
                                 legacyAliases: true, capabilities: state.capabilities,
                                 cancellation: cancellation)
    }

    private func handleNotification(method: String, params: [String: Any], connection: MCPConnection) {
        guard method == "notifications/cancelled", let requestID = params["requestId"] else { return }
        connection.cancel(requestID)
    }

    private func serverInfo() -> [String: Any] { ["name": "notescli", "version": notesCLIVersion] }

    private func serverCapabilities(modern: Bool = false) -> [String: Any] {
        var extensions: [String: Any] = [MCPProtocol.appsExtension: ["mimeTypes": [MCPProtocol.appsMIMEType]]]
        if modern {
            extensions[MCPProtocol.skillsExtension] = [String: Any]()
            extensions[MCPProtocol.tasksExtension] = [String: Any]()
            if !readOnly, allowNative, nativeHandler != nil, toolMode.includes("attach_upload") {
                extensions[MCPProtocol.filesExtension] = uploads.capabilities
            }
        }
        return [
            "tools": ["listChanged": false],
            "resources": ["subscribe": false, "listChanged": false],
            "prompts": ["listChanged": false],
            "extensions": extensions,
        ]
    }

    private func cacheable(_ result: [String: Any], context: MCPRequestContext, scope: String) -> [String: Any] {
        guard context.era == .modern else { return result }
        var value = result
        value["ttlMs"] = MCPProtocol.listTTL
        value["cacheScope"] = scope
        return value
    }

    private func decorate(_ result: [String: Any], context: MCPRequestContext) -> [String: Any] {
        var value = result
        if context.era == .modern && value["resultType"] == nil { value["resultType"] = "complete" }
        var meta = value["_meta"] as? [String: Any] ?? [:]
        meta[MCPProtocol.serverInfoKey] = serverInfo()
        meta["net.notescli/readFidelity"] = ["fidelity": readFidelity,
                                                   "unavailableFields": unavailableReadFields]
        value["_meta"] = meta
        return value
    }

    private func toolDescriptor(_ tool: Tool, context: MCPRequestContext) -> [String: Any] {
        var descriptor: [String: Any] = [
            "name": tool.name,
            "description": tool.description,
            "inputSchema": tool.schema,
            "annotations": ["readOnlyHint": !tool.write, "destructiveHint": tool.destructive],
        ]
        var meta = widgetMetadata(context: context, includeResultHint: false)
        if ["workspace_overview", "save_search"].contains(tool.name) {
            meta["ui"] = ["resourceUri": MCPProtocol.widgetURI, "visibility": ["app"]]
        }
        if !meta.isEmpty { descriptor["_meta"] = meta }
        return descriptor
    }

    private func widgetMetadata(context: MCPRequestContext, includeResultHint: Bool) -> [String: Any] {
        var meta: [String: Any] = [:]
        if context.apps { meta["ui"] = ["resourceUri": MCPProtocol.widgetURI] }
        if context.legacyAliases {
            meta["ui/resourceUri"] = MCPProtocol.widgetURI
            meta["openai/outputTemplate"] = MCPProtocol.widgetURI
            meta["openai/widgetAccessible"] = true
            meta["openai/widgetDescription"] = "Interactive Apple Notes results."
        }
        if context.apps && includeResultHint {
            meta["net.notescli/ui"] = ["resourceUri": MCPProtocol.widgetURI, "view": "notes"]
        }
        return meta
    }

    private func executeTool(params: [String: Any], context: MCPRequestContext) throws -> [String: Any] {
        guard let name = params["name"] as? String else {
            throw MCPRPCError(code: -32602, message: "Unknown or unavailable tool", data: nil)
        }
        if exposureProfile == .remote, Self.remoteLocalResourceTools.contains(name) {
            let error = NotesError(
                "remote_local_resource_denied",
                "Remote MCP cannot access the clipboard, cameras, diagnostics or file-backed markup tools."
            )
            return try content(["error": NotePresentation.object(error)], isError: true)
        }
        let file = (params["arguments"] as? [String: Any])?["file"] as? [String: Any]
        let inlineFile = name == "attach_upload" && file?["data"] is String && params["requestState"] == nil
        guard let tool = availableTools(context, inlineFile: inlineFile).first(where: { $0.name == name }) else {
            throw MCPRPCError(code: -32602, message: "Unknown or unavailable tool", data: nil)
        }
        if params["requestState"] != nil && name != "attach_upload" {
            throw MCPRPCError(code: -32602, message: "This tool does not accept a file upload retry.", data: nil)
        }
        guard params["arguments"] == nil || params["arguments"] is [String: Any] else {
            throw MCPRPCError(code: -32602, message: "arguments must be an object", data: nil)
        }
        let arguments = params["arguments"] as? [String: Any] ?? [:]
        if let issue = validate(arguments, tool: tool) {
            throw MCPRPCError(code: -32602, message: issue, data: nil)
        }
        if ["scan_add", "scan_append"].contains(tool.name), let issue = scanPayloadIssue(arguments) {
            throw MCPRPCError(code: -32602, message: issue.message, data: (try? NotePresentation.object(issue)) as? [String: Any])
        }
        if context.cancellation.isCancelled { throw MCPRequestCancelled() }
        let access: MCPExecutionGate.Access = tool.write ? .write : .read
        guard executionGate.acquire(access, cancellation: context.cancellation) else { throw MCPRequestCancelled() }
        defer { executionGate.release(access) }
        if context.cancellation.isCancelled { throw MCPRequestCancelled() }
        if tool.write, !context.cancellation.startWrite() { throw MCPRequestCancelled() }
        var result: [String: Any]
        do {
            if name == "attach_upload" {
                result = try attachUpload(tool, params: params, arguments: arguments, context: context)
            } else if arguments["preserve_line_breaks"] as? Bool == true {
                result = try NotesMarkdownDocument.preservingLineBreaks {
                    try call(tool, arguments, context: context)
                }
            } else {
                result = try call(tool, arguments, context: context)
            }
        } catch let error as MCPRPCError {
            throw error
        } catch is MCPRequestCancelled {
            throw MCPRequestCancelled()
        } catch {
            let value = error as? NotesError ?? NotesError("internal_error", String(describing: error))
            result = try content(["error": NotePresentation.object(value)], isError: true)
        }
        if context.cancellation.isCancelled {
            if tool.write {
                var meta = result["_meta"] as? [String: Any] ?? [:]
                meta["cancellationRequested"] = true
                result["_meta"] = meta
            } else {
                throw MCPRequestCancelled()
            }
        }
        var meta = result["_meta"] as? [String: Any] ?? [:]
        for (key, value) in widgetMetadata(context: context, includeResultHint: true) { meta[key] = value }
        if !meta.isEmpty { result["_meta"] = meta }
        return result
    }


    private func validate(_ args: [String: Any], tool: Tool) -> String? {
        for key in tool.required where args[key] == nil { return "Missing argument: \(key)" }
        for (key, value) in args {
            guard let spec = tool.properties[key] else { return "Unknown argument: \(key)" }
            switch spec["type"] as? String {
            case "string": if !(value is String) { return "\(key) must be a string" }
            case "boolean": if !(value is NSNumber) || String(cString: (value as! NSNumber).objCType) != "c" { return "\(key) must be a boolean" }
            case "integer":
                guard let number = value as? NSNumber, String(cString: number.objCType) != "c", number.doubleValue >= 0,
                      number.doubleValue < Double(Int.max), number.doubleValue.rounded() == number.doubleValue else { return "\(key) must be a nonnegative integer" }
            // MARK: w9-paper begin
            case "number":
                guard let number = value as? NSNumber, String(cString: number.objCType) != "c", number.doubleValue.isFinite else {
                    return "\(key) must be a number"
                }
                if let minimum = spec["exclusiveMinimum"] as? NSNumber, number.doubleValue <= minimum.doubleValue {
                    return "\(key) must be greater than \(minimum)"
                }
                if let minimum = spec["minimum"] as? NSNumber, number.doubleValue < minimum.doubleValue {
                    return "\(key) must be at least \(minimum)"
                }
                if let maximum = spec["maximum"] as? NSNumber, number.doubleValue > maximum.doubleValue {
                    return "\(key) must be at most \(maximum)"
                }
            // MARK: w9-paper end
            case "array": if !(value is [Any]) { return "\(key) must be an array" }
            case "object": if !(value is [String: Any]) { return "\(key) must be an object" }
            default: break
            }
            if let values = spec["enum"] as? [String], !values.contains(value as? String ?? "") {
                let last = values.last ?? ""
                let choices = values.count == 2 ? "\(values[0]) or \(values[1])" :
                    values.dropLast().joined(separator: ", ") + (values.count > 1 ? ", or " : "") + last
                return "Invalid \(key); use \(choices)."
            }
            if let values = spec["enum"] as? [Int],
               let number = value as? NSNumber, !values.contains(number.intValue) {
                let last = values.last.map(String.init) ?? ""
                let choices = values.count == 2 ? "\(values[0]) or \(values[1])" :
                    values.dropLast().map(String.init).joined(separator: ", ") +
                    (values.count > 1 ? ", or " : "") + last
                return "Invalid \(key); use \(choices)."
            }
        }
        if ["format_inline", "table_format_cell"].contains(tool.name) {
            let scripts = ["superscript", "subscript", "clear_script"].filter { args[$0] as? Bool == true }
            if scripts.count > 1 { return "Choose one of superscript, subscript, or clear_script." }
        }
        // MARK: w9-diagram begin
        if tool.name == "diagram_add" {
            if let width = (args["width"] as? NSNumber)?.intValue, !(1...2400).contains(width) {
                return "width must be between 1 and 2400"
            }
            if let scale = (args["scale"] as? NSNumber)?.intValue, ![2, 3].contains(scale) {
                return "Invalid scale; use 2 or 3."
            }
        }
        // MARK: w9-diagram end
        if ["scan_add", "scan_append"].contains(tool.name) {
            guard let pages = args["pages"] as? [String], (1...100).contains(pages.count) else {
                return "pages must contain between 1 and 100 base64 strings"
            }
            if let names = args["page_names"] as? [String], names.count != pages.count {
                return "page_names must have the same count as pages"
            }
        }
        if ["camera_photo", "camera_scan"].contains(tool.name) {
            let count = (args["count"] as? NSNumber)?.intValue ?? 1
            if !(1...CameraCaptureRequest.maximumCount).contains(count) {
                return "count must be between 1 and \(CameraCaptureRequest.maximumCount)"
            }
        }
        if tool.name == "scan_reorder" {
            guard let pageIDs = args["page_ids"] as? [String], !pageIDs.isEmpty,
                  Set(pageIDs).count == pageIDs.count else {
                return "page_ids must contain unique page IDs"
            }
        }
        if tool.name == "scan_replace" {
            guard let encoded = args["page"] as? String,
                  encoded.utf8.count <= Self.maximumScanEncodedBytes,
                  let data = Data(base64Encoded: encoded),
                  data.count <= Self.maximumScanDecodedBytes else {
                return "page must be a valid base64 image within the MCP scan limits"
            }
        }
        if tool.name == "scan_crop" {
            let coordinateKeys = ["bottom_left_x", "bottom_left_y", "bottom_right_x", "bottom_right_y",
                                  "top_left_x", "top_left_y", "top_right_x", "top_right_y"]
            let coordinateCount = coordinateKeys.filter { args[$0] != nil }.count
            let detects = args["detect_edges"] as? Bool == true
            if detects && coordinateCount > 0 { return "Choose detect_edges or explicit scan crop coordinates, not both." }
            if !detects && coordinateCount != coordinateKeys.count {
                return "Provide detect_edges or all eight scan crop coordinates."
            }
        }
        return nil
    }

    private static let scanTooLarge = NotesError("scan_too_large",
        "MCP scan_add accepts at most 4,000,000 base64 characters (3,000,000 decoded bytes) across all pages. Use the notescli scan add command with local files for larger scans.")
    private static let correctedScanTooLarge = NotesError("scan_corrected_payload_too_large",
        "Perspective-corrected MCP scan pages exceed the 4,000,000 base64-character or 3,000,000 decoded-byte limit. Use the notescli scan command with local files.")

    /// Checks scan_add pages before any write: aggregate size first, then every page must decode.
    private func scanPayloadIssue(_ args: [String: Any]) -> NotesError? {
        guard let pages = args["pages"] as? [String] else { return nil }
        guard pages.reduce(0, { $0 + $1.utf8.count }) <= Self.maximumScanEncodedBytes else { return Self.scanTooLarge }
        var decoded = 0
        var pixels: [Int] = []
        pixels.reserveCapacity(pages.count)
        let requiresUpOrientation = args["perspective_correct"] as? Bool == true
        for (index, page) in pages.enumerated() {
            guard let data = Data(base64Encoded: page), !data.isEmpty else {
                return NotesError("invalid_scan_page", "pages[\(index)] is not valid nonempty base64.")
            }
            decoded += data.count
            do {
                pixels.append(try ScanCorrection.validateImageData(data, requireUpOrientation: requiresUpOrientation))
            } catch let error as NotesError {
                return error
            } catch {
                return NotesError("invalid_scan_image_metadata", "pages[\(index)] does not contain readable image metadata.")
            }
        }
        guard decoded <= Self.maximumScanDecodedBytes else { return Self.scanTooLarge }
        do {
            try ScanCorrection.validatePixelTotal(pixels)
            return nil
        } catch let error as NotesError {
            return error
        } catch {
            return NotesError("invalid_scan_image_metadata", "The scan pages do not contain readable image metadata.")
        }
    }

    private func content(_ structured: [String: Any], isError: Bool = false) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: structured, options: [.sortedKeys])
        var text = String(decoding: data, as: UTF8.self)
        if text.utf8.count > Self.textLimit {
            var prefix = Data(data.prefix(Self.textLimit - 96))
            while String(data: prefix, encoding: .utf8) == nil { prefix.removeLast() }
            text = String(decoding: prefix, as: UTF8.self) + "\n[Result truncated; use offset and limit.]"
        }
        let bounded: [String: Any]
        if data.count <= Self.textLimit {
            bounded = structured
        } else {
            bounded = ["truncated": true, "message": "Structured result exceeded the 48 KB budget; use paging or narrower arguments."]
        }
        return ["content": [["type": "text", "text": text]], "structuredContent": bounded, "isError": isError]
    }

    /// Keep the write outcome, journal ID and conflict counts even when the action list is too long.
    private func syncContent(_ report: SyncReport, key: String, response: [String: Any], isError: Bool = false) throws -> [String: Any] {
        var response = response, page = report
        // Even an action with an empty message needs more than 24 JSON bytes.
        page.actions = Array(report.actions.prefix(Self.textLimit / 24))
        while true {
            if page.actions.count < report.actions.count {
                response["truncated"] = true
                response["total_actions"] = report.actions.count
            }
            response[key] = try NotePresentation.object(page)
            if try page.actions.isEmpty || JSONSerialization.data(withJSONObject: response).count <= Self.textLimit {
                return try content(response, isError: isError)
            }
            page.actions.removeLast((page.actions.count + 1) / 2)
        }
    }

    private func page<T>(_ values: [T], offset: Int, limit: Int, encode: ([T]) throws -> Any) throws -> [String: Any] {
        let maximum = min(limit, 1000)
        var valuesPage = Array(values.dropFirst(offset).prefix(maximum))
        while valuesPage.count > 1 {
            let object: [String: Any] = ["items": try encode(valuesPage)]
            if try JSONSerialization.data(withJSONObject: object).count < Self.textLimit / 2 { break }
            valuesPage.removeLast()
        }
        let next = offset + valuesPage.count
        var result: [String: Any] = ["items": try encode(valuesPage), "offset": offset, "limit": maximum, "total": values.count, "truncated": next < values.count]
        if next < values.count { result["next_offset"] = next }
        return result
    }

    private func attachmentKinds(_ raw: String?) throws -> [String] {
        guard let raw else { return [] }
        let allowed = Set(["image", "audio", "pdf", "scan", "drawing", "table", "checklist", "link", "file"])
        let values = raw.split(separator: "|").map { String($0).lowercased() }
        guard values.allSatisfy(allowed.contains) else { throw NotesError("invalid_attachment_kind", "Invalid attachment kind.") }
        return values
    }

    private func stableNotePage(_ page: NotePage, sort: NoteSort, limit: Int) throws -> [String: Any] {
        var selected = page.notes
        while selected.count > 1,
              try JSONSerialization.data(withJSONObject: ["items": NotePresentation.object(selected)]).count >= Self.textLimit / 2 { selected.removeLast() }
        let more = page.nextCursor != nil || selected.count < page.notes.count
        var result: [String: Any] = ["items": try NotePresentation.object(selected), "limit": min(limit, 1000), "truncated": more]
        if more, let last = selected.last { result["next_cursor"] = try StableCursor.encode(ReadCursorPaging.payload(last, sort: sort)) }
        return result
    }

    private func stableHitPage(_ page: SearchHitPage, limit: Int) throws -> [String: Any] {
        var selected = page.hits
        while selected.count > 1,
              try JSONSerialization.data(withJSONObject: ["items": NotePresentation.object(selected)]).count >= Self.textLimit / 2 { selected.removeLast() }
        let more = page.nextCursor != nil || selected.count < page.hits.count
        var result: [String: Any] = ["items": try NotePresentation.object(selected), "limit": min(limit, 1000), "truncated": more]
        if more, let last = selected.last { result["next_cursor"] = try last.cursor() }
        return result
    }

    private func tableText(_ rows: [[String]], format: String) -> String {
        if format == "csv" {
            return rows.map { $0.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",") }.joined(separator: "\n")
        }
        guard let first = rows.first else { return "" }
        func row(_ cells: [String]) -> String { "| " + cells.map { $0.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: "<br>") }.joined(separator: " | ") + " |" }
        return ([row(first), "| " + first.map { _ in "---" }.joined(separator: " | ") + " |"] + rows.dropFirst().map(row)).joined(separator: "\n")
    }

    private func attachmentContent(ref: String, attachmentID: String) throws -> [String: Any] {
        let matches = try reader.attachments(ref).filter { $0.id.caseInsensitiveCompare(attachmentID) == .orderedSame }
        guard matches.count == 1 else { throw NotesError("attachment_not_found", "No attachment matches the id.") }
        let attachment = matches[0]
        guard let path = attachment.filePath ?? attachment.fallbackRasterPath else { throw NotesError("attachment_unavailable", "The attachment file is not downloaded.") }
        let url = URL(fileURLWithPath: path)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = (attributes[.size] as? NSNumber)?.intValue else {
            throw NotesError("attachment_unavailable", "The attachment size is unavailable.")
        }
        let budget = 34 * 1024
        var blocks: [[String: Any]] = []
        var mime = mimeType(attachment, url: url)
        if attachment.kind == "image" || attachment.kind == "drawing" || attachment.kind == "scan" {
            if let resized = resizedImage(url, maximumDimension: 1600, maximumBytes: budget) {
                blocks.append(["type": "image", "data": resized.base64EncodedString(), "mimeType": "image/jpeg"]); mime = "image/jpeg"
            }
        } else if attachment.kind == "audio", size <= budget {
            let data = try Data(contentsOf: url)
            blocks.append(["type": "audio", "data": data.base64EncodedString(), "mimeType": mime])
        }
        if blocks.isEmpty {
            let resourceURI = try attachmentResourceURI(ref: ref, attachmentID: attachment.id)
            blocks.append(["type": "resource_link", "name": attachment.filename ?? attachment.id, "uri": resourceURI,
                           "description": "Attachment exceeds the inline 48 KB budget.", "mimeType": mime, "size": size])
        }
        let structured: [String: Any] = ["id": attachment.id, "kind": attachment.kind, "filename": attachment.filename ?? NSNull(),
                                         "inline": blocks.first?["type"] as? String != "resource_link", "mime_type": mime, "size": size,
                                         "resource_uri": blocks.first?["uri"] ?? NSNull()]
        return ["content": blocks, "structuredContent": structured, "isError": false]
    }

    private func attachmentResourceURI(ref: String, attachmentID: String) throws -> String {
        let data = try JSONEncoder().encode(AttachmentResourceReference(ref: ref, attachmentID: attachmentID))
        let token = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "notes://attachment/\(token)"
    }

    private func attachmentResource(_ uri: String) throws -> [String: Any] {
        let suffix = String(uri.dropFirst("notes://attachment/".count))
        let tokenPart = String(suffix.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0])
        var token = tokenPart
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        token += String(repeating: "=", count: (4 - token.count % 4) % 4)
        guard let encoded = Data(base64Encoded: token),
              let reference = try? JSONDecoder().decode(AttachmentResourceReference.self, from: encoded) else {
            throw NotesError("resource_not_found", "The attachment resource is invalid.")
        }
        let matches = try reader.attachments(reference.ref).filter {
            $0.id.caseInsensitiveCompare(reference.attachmentID) == .orderedSame
        }
        guard matches.count == 1 else { throw NotesError("attachment_not_found", "No attachment matches the id.") }
        let attachment = matches[0]
        guard let path = attachment.filePath ?? attachment.fallbackRasterPath else {
            throw NotesError("attachment_unavailable", "The attachment file is not downloaded.")
        }
        let url = URL(fileURLWithPath: path)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let total = (attributes[.size] as? NSNumber)?.intValue, total >= 0 else {
            throw NotesError("attachment_unavailable", "The attachment size is unavailable.")
        }
        let components = URLComponents(string: uri)
        let offsetText = components?.queryItems?.first { $0.name == "offset" }?.value ?? "0"
        guard let offset = Int(offsetText), offset >= 0, offset <= total else {
            throw NotesError("invalid_resource", "The attachment resource offset is invalid.")
        }
        let chunkLimit = 1_048_576
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        let data = try handle.read(upToCount: min(chunkLimit, total - offset)) ?? Data()
        let nextOffset = offset + data.count
        let nextURI = nextOffset < total ? "notes://attachment/\(tokenPart)?offset=\(nextOffset)" : nil
        var metadata: [String: Any] = ["offset": offset, "bytes": data.count, "totalBytes": total,
                                       "complete": nextURI == nil]
        if let nextURI { metadata["nextUri"] = nextURI }
        return ["contents": [["uri": uri, "mimeType": mimeType(attachment, url: url),
                               "blob": data.base64EncodedString(), "_meta": metadata]]]
    }

    private func mimeType(_ attachment: Attachment, url: URL) -> String {
        if let type = UTType(attachment.typeUTI), let mime = type.preferredMIMEType { return mime }
        return UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    }

    private func resizedImage(_ url: URL, maximumDimension: Int, maximumBytes: Int) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumDimension
              ] as CFDictionary) else { return nil }
        for quality in [0.75, 0.55, 0.35, 0.2] {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            if CGImageDestinationFinalize(destination), data.length <= maximumBytes { return data as Data }
        }
        return nil
    }

    private func textPage(_ text: String, offset: Int, limit: Int) throws -> (String, Int?) {
        guard let start = text.index(text.startIndex, offsetBy: offset, limitedBy: text.endIndex),
              start < text.endIndex else { return ("", nil) }
        var end = start, position = offset, remaining = min(limit, 32_000)
        while end < text.endIndex {
            let next = text.index(after: end), bytes = text[end..<next].utf8.count
            guard bytes <= remaining else { break }
            remaining -= bytes; position += 1; end = next
        }
        guard end > start else {
            throw NotesError("page_too_small", "The next character exceeds the page size. Increase limit or use a local export.")
        }
        return (String(text[start..<end]), end < text.endIndex ? position : nil)
    }

    private func workspaceOverview(offset: Int, context: MCPRequestContext) throws -> [String: Any] {
        // Keep all counts and navigation data on the same version of the library.
        let snapshot = try (reader as? any IndexSnapshotSource)?.indexSnapshot()
        let source = (snapshot as (any NotesReading)?) ?? reader
        let notes = try source.notes(NoteQuery())
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let today = calendar.startOfDay(for: Date())
        let start = calendar.date(byAdding: .day, value: -365, to: today) ?? today
        var activity: [String: Int] = [:]
        if offset == 0 {
            for note in notes {
                if context.cancellation.isCancelled { throw MCPRequestCancelled() }
                guard let date = note.modified, date >= start else { continue }
                let parts = calendar.dateComponents([.year, .month, .day], from: date)
                if let y = parts.year, let m = parts.month, let d = parts.day {
                    activity[String(format: "%04d-%02d-%02d", y, m, d), default: 0] += 1
                }
            }
        }
        let accounts = try source.accounts(), folders = try source.folders(account: nil)
        let tags = try (unavailableReadFields.contains("tags") ? [:] : source.tags()).sorted { $0.key < $1.key }
        let saved = try SavedSearches(directory: stateRoot).list().sorted { $0.key < $1.key }
        let total = accounts.count + folders.count + tags.count + saved.count
        // Plain-text Automation reads cannot prove that a replacement preserves
        // attachments, formatting or sharing. Keep this workspace view-only.
        let viewOnly = readOnly || readFidelity == "limited"
        let visible = availableTools(context).filter { !viewOnly || !$0.write }
        var result: [String: Any] = ["activity": activity, "total": notes.count, "read_only": viewOnly,
                                     "mode": toolMode.rawValue, "tools": visible.map(\.name), "fidelity": readFidelity]
        // Split large folder trees and saved queries before the transport's 48 KB limit.
        var count = min(200, max(0, total - offset))
        while true {
            var skip = offset, remaining = count
            func slice<T>(_ items: [T]) -> ArraySlice<T> {
                let chunk = items.dropFirst(skip).prefix(remaining)
                skip = max(0, skip - items.count); remaining -= chunk.count
                return chunk
            }
            result["accounts"] = try NotePresentation.object(Array(slice(accounts)))
            result["folders"] = try NotePresentation.object(Array(slice(folders)))
            result["tags"] = Dictionary(uniqueKeysWithValues: slice(tags).map { ($0.key, $0.value) })
            result["saved"] = Dictionary(uniqueKeysWithValues: slice(saved).map { ($0.key, $0.value) })
            if offset + count < total { result["next_offset"] = offset + count }
            if try count <= 1 || JSONSerialization.data(withJSONObject: result).count < Self.textLimit { break }
            count /= 2
        }
        return try content(result)
    }

    private func call(_ tool: Tool, _ a: [String: Any], context: MCPRequestContext) throws -> [String: Any] {
        func s(_ key: String) -> String? { a[key] as? String }
        func b(_ key: String) -> Bool { a[key] as? Bool ?? false }
        func i(_ key: String, _ fallback: Int = 0) -> Int { (a[key] as? NSNumber)?.intValue ?? fallback }
        let offset = i("offset"), limit = max(1, i("limit", 100))
        // MARK: w3-write begin
        let nativeRoutableTools = Self.bodyEdits.union(["create_note"])
        let markdownBodyTools = nativeRoutableTools.subtracting(["replace_text"])
        let nativeSelected = s("engine") == "native"
            || (s("engine") == nil && allowNative && preferNativeWrites && nativeRoutableTools.contains(tool.name))
        if tool.name == "create_report", exposureProfile == .remote {
            if a["file"] != nil || a["attachments"] != nil ||
                s("body").map({ !NotesMarkdownDocument(parsing: $0).localResources.isEmpty }) == true {
                throw NotesError("remote_local_resource_denied",
                                 "Remote MCP reports cannot read files from this Mac.")
            }
        }
        if tool.native, s("engine") == "scripting" {
            throw NotesError("native_required", "\(tool.name) has no scripting implementation.")
        }
        if ["file_push", "sync_notes"].contains(tool.name), s("engine") == "native" {
            throw NotesError("unsupported_engine", "The native engine is not available for MCP file or folder sync. Use write_markdown for an explicit native body replacement.")
        }
        if markdownBodyTools.contains(tool.name), let body = s("body") {
            let markdown = NotesMarkdownDocument(parsing: body)
            let titleHasLocalResources = tool.name == "create_note"
                && s("title").map { !NotesMarkdownDocument(parsing: $0).localResources.isEmpty } == true
            if exposureProfile == .remote,
               !markdown.localResources.isEmpty || titleHasLocalResources {
                throw NotesError(
                    "remote_local_resource_denied",
                    "Remote MCP Markdown cannot read files from this Mac.",
                    hint: "Transfer the file through an approved channel, then use the local CLI or local MCP server."
                )
            }
            if markdown.requiresNativeWriter, !nativeSelected {
                throw NotesError(
                    "native_required",
                    "This Markdown contains native Notes elements that scripting cannot place without loss.",
                    hint: "Use a write-enabled MCP server or set engine to native."
                )
            }
        }
        if nativeSelected, !tool.native {
            guard nativeRoutableTools.contains(tool.name) else {
                throw NotesError("unsupported_engine", "\(tool.name) has no native implementation.")
            }
            guard allowNative else { throw NotesError("native_unavailable", "Native MCP writes are disabled.") }
            let requiresNativeBody = markdownBodyTools.contains(tool.name)
                && (s("body").map { NotesMarkdownDocument(parsing: $0).requiresNativeWriter } ?? false)
            if s("engine") == nil, a["attachments"] == nil, !requiresNativeBody,
               nativeAvailability?() == false {
                return try callScriptingWrite(tool, a)
            }
            return try callNative(tool, a)
        }
        if tool.name == "create_note", a["attachments"] != nil {
            guard s("engine") != "scripting", allowNative else {
                throw NotesError("native_required", "Attachments require the native engine.", hint: "Use a write-enabled MCP server or set engine to native.")
            }
            return try callNative(tool, a)
        }
        // MARK: w3-write end
        if tool.native { return try callNative(tool, a) }
        if isolatedSample, tool.name == "doctor" || tool.name == "get_capabilities" {
            throw NotesError("native_unavailable", "Apple Notes diagnostics are unavailable with the sample library.")
        }
        if tool.write && b("dry_run") && ["save_attachment", "export_notes"].contains(tool.name) {
            return try content(["dry_run": true, "tool": tool.name, "engine": "filesystem", "arguments": a, "message": "No changes made."])
        }
        switch tool.name {
        case "workspace_overview":
            return try workspaceOverview(offset: offset, context: context)
        case "save_search":
            let searches = SavedSearches(directory: stateRoot)
            guard let name = s("name"), b("remove") != (s("query") != nil) else {
                throw NotesError("invalid_search", "Pass a query or remove=true.")
            }
            if let query = s("query") { try LocalNotesIndex.validateQuery(query) }
            if !b("dry_run") { try searches.set(name, query: s("query")) }
            return try content(["saved": searches.list(), "dry_run": b("dry_run")])
        case "list_accounts": return try content(["accounts": NotePresentation.object(reader.accounts()), "default_location": try reader.defaultLocation().map(NotePresentation.object) ?? NSNull()])
        case "list_folders": return try content(["folders": NotePresentation.object(reader.folders(account: s("account")))])
        case "list_tags": return try content(["tags": reader.tags()])
        case "get_write_policy":
            let effectiveWriteFolders: Any
            if let configured = writeFolders ?? ProcessInfo.processInfo.environment["NOTESCLI_WRITE_FOLDERS"] { effectiveWriteFolders = configured }
            else { effectiveWriteFolders = NSNull() }
            return try content(["read_only": readOnly, "allow_native": allowNative, "write_folders": effectiveWriteFolders, "mode": toolMode.rawValue])
        case "get_note":
            let note = try reader.note(s("ref")!), format = s("format") ?? "markdown"
            let rendered = format == "outline"
                ? String(decoding: try NotePresentation.json(note.document?.outline() ?? []), as: UTF8.self)
                : try NotePresentation.render(note, format: format, attachments: a["attachments"] as? Bool ?? true)
            let value = try textPage(rendered, offset: offset, limit: min(a["limit"] == nil ? 16_000 : limit, 16_000))
            var result: [String: Any] = ["summary": try NotePresentation.object(note.summary), "format": format, "body": value.0, "offset": offset, "truncated": value.1 != nil]
            result["revision"] = ConcurrencyGuard.revision(note)
            if let next = value.1 { result["next_offset"] = next }
            if offset == 0, value.1 == nil, format == "json" || format == "outline" {
                result[format == "json" ? "note" : "outline"] = try JSONSerialization.jsonObject(with: Data(rendered.utf8))
            }
            if !note.attachments.isEmpty || note.document?.tables?.isEmpty == false { result["has_attachments"] = true }
            return try content(result)
        case "history":
            let note = try reader.note(s("ref")!)
            let snapshots = try snapshotStore.history(note.summary.id.uuid)
            return try content(["note_id": note.summary.id.uuid, "snapshots": NotePresentation.object(snapshots)])
        case "diff":
            let note = try reader.note(s("ref")!)
            let snapshot = try snapshotStore.load(note.summary.id.uuid, snapshot: s("snapshot"))
            let current = note.document?.markdown(attachments: note.attachments) ?? ""
            return try content(["note_id": note.summary.id.uuid, "snapshot": snapshot.info.id,
                                "diff": SnapshotLineDiff.unified(snapshot: snapshot.markdown, current: current)])
        case "get_notes":
            let refs = a["refs"] as! [String], format = s("format") ?? "markdown", maximum = min(limit, 100)
            let selected = Array(refs.dropFirst(offset).prefix(maximum))
            let values = try selected.map { ref -> [String: Any] in
                let note = try reader.note(ref)
                let rendered = try NotePresentation.render(note, format: format, attachments: true)
                let page = try textPage(rendered, offset: 0, limit: max(1_000, 16_000 / max(1, selected.count)))
                var item: [String: Any] = ["summary": try NotePresentation.object(note.summary), "format": format,
                                           "revision": ConcurrencyGuard.revision(note),
                                           "body": page.0, "offset": 0, "truncated": page.1 != nil]
                if let next = page.1 { item["next_offset"] = next }
                return item
            }
            let next = offset + selected.count
            var result: [String: Any] = ["notes": values, "offset": offset, "limit": maximum, "total": refs.count, "truncated": next < refs.count]
            if next < refs.count { result["next_offset"] = next }
            return try content(result)
        case "list_notes", "search_notes":
            let sort = NoteSort(rawValue: s("sort") ?? "modified") ?? .modified
            let query = NoteQuery(folder: s("folder"), account: s("account"), text: s("query"), includeDeleted: b("include_deleted"),
                                  pinnedOnly: b("pinned"), tag: s("tag"), modifiedAfter: try s("since").map { try NotePresentation.date($0) },
                                  modifiedBefore: try s("until").map { try NotePresentation.date($0) },
                                  attachmentKinds: try attachmentKinds(s("has")))
            let page = try ReadCursorPaging.page(reader, query: query, sort: sort, cursor: s("cursor"), limit: min(limit, 1000))
            var result = try stableNotePage(page, sort: sort, limit: limit)
            result["notes"] = result.removeValue(forKey: "items")
            return try content(result)
        case "query_notes":
            let check = { if context.cancellation.isCancelled { throw MCPRequestCancelled() } }
            _ = try searchIndex.update(from: reader, rebuild: b("rebuild"), checkCancellation: check)
            let hits = try searchIndex.searchPage(s("query")!, folder: s("folder"), cursor: s("cursor"), limit: min(limit, 1000), groupBy: s("group_by").flatMap(SearchGrouping.init), checkCancellation: check)
            var result = try stableHitPage(hits, limit: limit)
            result["coverage"] = try NotePresentation.object(hits.coverage)
            result["groups"] = hits.groups
            result["hits"] = result.removeValue(forKey: "items")
            return try content(result)
        case "list_attachments": return try content(["attachments": NotePresentation.object(reader.attachments(s("ref")!))])
        case "save_attachment":
            var result = try saveAttachment(ref: s("ref")!, attachmentID: s("attachment_id")!, output: s("output")!)
            result["engine"] = "filesystem"
            return try content(result)
        case "list_backlinks": return try content(["notes": NotePresentation.object(reader.backlinks(s("ref")!))])
        case "get_deeplink":
            let summary = try reader.summary(s("ref")!)
            return try content(["url": summary.deepLink ?? "applenotes://showNote?identifier=\(summary.id.uuid)"])
        case "list_smart_folders": return try content(["folders": NotePresentation.object(reader.smartFolders(evaluate: b("evaluate")))])
        case "list_deleted":
            let all = try reader.notes(NoteQuery(includeDeleted: true)).filter(\.isDeleted)
            var result = try page(all, offset: offset, limit: limit) { try NotePresentation.object($0) }; result["notes"] = result.removeValue(forKey: "items")
            return try content(result)
        case "recent_notes", "today_notes":
            let calendar = Calendar.current
            let start = tool.name == "today_notes" ? calendar.startOfDay(for: Date()) : calendar.date(byAdding: .day, value: -max(1, i("days", 7)), to: Date())!
            let all = try reader.notes(NoteQuery(modifiedAfter: start), sort: .modified)
            var result = try page(all, offset: offset, limit: limit) { try NotePresentation.object($0) }; result["notes"] = result.removeValue(forKey: "items")
            return try content(result)
        // MARK: w9-ux begin
        case "pinned_notes":
            let requested = a["limit"] == nil ? 100 : i("limit")
            let notes = try reader.notes(NoteQuery(pinnedOnly: true, limit: requested), sort: .modified)
            return try content(["notes": NotePresentation.object(notes), "limit": requested, "total": notes.count])
        // MARK: w9-ux end
        case "count_notes":
            let query = NoteQuery(folder: s("folder"), account: s("account"), includeDeleted: b("include_deleted"), pinnedOnly: b("pinned"), tag: s("tag"), modifiedAfter: try s("since").map { try NotePresentation.date($0) }, modifiedBefore: try s("until").map { try NotePresentation.date($0) })
            return try content(["count": reader.notes(query).count])
        case "get_stats":
            let notes = try reader.notes(NoteQuery(includeDeleted: true))
            var folders: [String: Int] = [:], accounts: [String: Int] = [:]
            for note in notes { folders[note.folderPath.joined(separator: " > "), default: 0] += 1; accounts[note.accountID, default: 0] += 1 }
            return try content(["total": notes.count, "by_folder": folders, "by_account": accounts, "by_kind": reader.attachmentKindCounts()])
        case "doctor":
            return try content(try NotePresentation.object(NativeNotesWriter().doctor(forceContractProbe: true)) as! [String: Any])
        // MARK: w9-ux begin
        case "get_capabilities":
            if let feature = s("write") { try CapabilityCatalog.requireWrite(feature) }
            return try content(try NotePresentation.object(CapabilityReporter.report()) as! [String: Any])
        // MARK: w9-ux end
        case "get_raw_note":
            let raw = try String(decoding: NotePresentation.json(reader.rawNote(s("ref")!)), as: UTF8.self)
            let value = try textPage(raw, offset: offset, limit: min(a["limit"] == nil ? 16_000 : limit, 16_000))
            var result: [String: Any] = ["json": value.0, "offset": offset, "truncated": value.1 != nil]
            if let next = value.1 { result["next_offset"] = next }
            return try content(result)
        case "related_notes":
            let note = try reader.note(s("ref")!), backlinks = try reader.backlinks("id:" + note.summary.id.uuid)
            let candidates = try reader.notes(NoteQuery()).filter { $0.id.uuid != note.summary.id.uuid }
            let tagSet = Set(note.summary.tags)
            let related = candidates.filter { !tagSet.isDisjoint(with: $0.tags) || backlinks.contains($0) }
            var result = try page(related, offset: offset, limit: limit) { try NotePresentation.object($0) }; result["notes"] = result.removeValue(forKey: "items")
            return try content(result)
        // MARK: w3-export begin
        case "export_notes":
            let format = NotesExportFormat(rawValue: s("format") ?? "markdown") ?? .markdown
            let order = NotesExportOrder(rawValue: s("order") ?? "display") ?? .display
            let report = try NotesExporter(reader: reader).run(ExportOptions(output: URL(fileURLWithPath: s("output")!), folder: s("folder"), format: format,
                includeAttachments: a["include_attachments"] as? Bool ?? true, embedMedia: b("embed_media"), template: s("template"),
                filenameTemplate: s("filename_template"), obsidian: b("obsidian"), prune: b("prune"), combine: b("combine"),
                scansPDF: b("scans_pdf"), order: order))
            return try content(["engine": "filesystem", "report": NotePresentation.object(report)])
        case "file_pull":
            let report = try SingleFileSync(reader: reader, writer: nil).pull(note: s("ref")!, to: URL(fileURLWithPath: s("path")!), dryRun: b("dry_run"))
            return try content(["engine": "filesystem", "report": NotePresentation.object(report)])
        case "file_diff":
            let report = try SingleFileSync(reader: reader, writer: nil).diff(URL(fileURLWithPath: s("path")!))
            return try content(["engine": "filesystem", "report": NotePresentation.object(report)])
        case "file_push":
            guard readFidelity == "full" else { throw NotesError("limited_read_unsupported", "File push needs full Notes access to check attachments and sharing.") }
            let path = URL(fileURLWithPath: s("path")!)
            let source = try SingleFileSync.readSource(at: path, expectSHA256: s("expect_file_sha256"))
            let markdown = MarkdownFile.parse(source, fallbackTitle: path.deletingPathExtension().lastPathComponent)
            guard let noteID = markdown.noteID else { throw NotesError("invalid_file", "The Markdown file must contain notes-id front matter.") }
            let note = try reader.note("id:" + noteID), paths = [note.summary.folderPath]
            if b("dry_run") {
                try checkWrite(tool: tool, arguments: a, note: note, paths: paths, engine: "scripting")
                let report = try SingleFileSync(reader: reader, writer: nil).push(from: path, dryRun: true, reviewed: (source, note))
                return try content(["engine": "scripting", "dry_run": true, "report": NotePresentation.object(report),
                                    "revision": ConcurrencyGuard.revision(note), "file_sha256": SingleFileSync.sourceSHA256(source)])
            }
            guard !readOnly, let writer else { throw NotesError("read_only", "Writing is disabled.") }
            return try safeWrite(tool: tool, arguments: a, note: note, paths: paths, engine: "scripting", snapshotNotes: [note]) {
                do {
                    let guarded = ScriptingRewriteGuard(writer: writer, reader: reader, allowDowngrade: b("allow_downgrade"))
                    let report = try SingleFileSync(reader: reader, writer: guarded).push(from: path, reviewed: (source, note))
                    return (WriteResult(outcome: .verified, noteID: note.summary.id, message: report.message), try NotePresentation.object(report), nil)
                } catch NotesSyncError.writeUnknown(let message) {
                    return (WriteResult(outcome: .unknown, noteID: note.summary.id, message: message), nil, nil)
                }
            }
        // MARK: w3-export end
        case "sync_notes":
            guard !readOnly, let writer else { throw NotesError("read_only", "Writing is disabled.") }
            guard readFidelity == "full" else { throw NotesError("limited_read_unsupported", "Folder sync needs full Notes access to check attachments and sharing.") }
            let reference = s("folder")!, root = try folder(reference)
            guard !root.id.isEmpty, !root.accountID.isEmpty, !root.path.isEmpty, !root.isSmartFolder, !root.isRecentlyDeleted else {
                throw NotesError("invalid_folder", "Choose an active Notes folder with a known account.")
            }
            try checkWrite(tool: tool, arguments: a, note: nil, paths: [root.path], engine: "scripting")
            let options = SyncOptions(directory: URL(fileURLWithPath: s("directory")!), folder: reference,
                                      propagateDeletes: b("propagate_deletes"), dryRun: b("dry_run"), expectedRoot: root)
            func validate(_ note: Note) throws {
                try self.checkWrite(tool: tool, arguments: a, note: note, paths: [note.summary.folderPath], engine: "scripting")
            }
            if options.dryRun {
                let report = try MarkdownSync(reader: reader, writer: nil, checkWrite: validate).run(options)
                let clean = a.filter { !["dry_run", "idempotency_key", "if_modified", "expect_revision", "write_folders"].contains($0.key) }
                let preview: [String: Any] = ["dry_run": true, "tool": tool.name, "engine": "scripting",
                                              "arguments": clean, "message": "No changes made."]
                return try syncContent(report, key: "report", response: preview)
            }

            var snapshots: [String: Note] = [:]
            for summary in try reader.notes(NoteQuery(account: root.accountID))
                where summary.accountID == root.accountID && summary.folderPath.starts(with: root.path)
                    && !summary.isDeleted && !summary.isLocked {
                guard !summary.id.uuid.isEmpty, snapshots[summary.id.reference] == nil else {
                    throw NotesError("invalid_note", "A note in the sync folder has a missing or duplicate ID.")
                }
                let note: Note
                do { note = try reader.note(summary.id.reference) }
                catch let error as NotesError where error.code == "body_unavailable" { continue }
                guard note.summary.id.uuid == summary.id.uuid, note.summary.accountID == root.accountID,
                      note.summary.folderPath == summary.folderPath, note.summary.folderID == summary.folderID, !note.summary.isDeleted else {
                    throw NotesError("stale_note", "A note moved or changed identity before sync.")
                }
                if !note.summary.isLocked, note.document != nil { snapshots[summary.id.reference] = note }
            }

            return try safeWrite(tool: tool, arguments: a, note: nil, paths: [root.path], engine: "scripting", snapshotNotes: Array(snapshots.values)) {
                let guarded = ScriptingRewriteGuard(writer: writer, reader: reader, allowDowngrade: b("allow_downgrade"))
                let sync = MarkdownSync(reader: reader, writer: guarded, checkWrite: { [snapshots] note in
                    guard let saved = snapshots[note.summary.id.reference], NoteRevision.value(saved) == NoteRevision.value(note) else {
                        throw NotesError("stale_note", "The note has changed since the backup for this sync pass.")
                    }
                    try validate(note)
                })
                do {
                    let report = try sync.run(options)
                    return (WriteResult(outcome: .verified, message: "Sync pass completed."), report, nil)
                } catch NotesSyncError.writeUnknown(let message) {
                    return (WriteResult(outcome: .unknown, message: message), nil, nil)
                }
            }
        // MARK: w3-read begin
        case "index_status":
            return try content(["index": NotePresentation.object(try searchIndex.status()), "job": NotePresentation.object(NotesIndexJobs.status(at: indexProgressURL))])
        case "get_attachment":
            return try attachmentContent(ref: s("ref")!, attachmentID: s("attachment_id")!)
        case "anchor_add":
            guard (s("heading") != nil) != (a["offset"] != nil) else { throw NotesError("invalid_anchor", "Choose one of heading or offset.") }
            let anchor = try ParagraphAnchorStore(url: stateRoot.appendingPathComponent("anchors.sqlite"))
                .add(note: reader.note(s("ref")!), heading: s("heading"), offset: a["offset"].map { _ in i("offset") })
            return try content(["anchor": NotePresentation.object(anchor)])
        case "anchor_list":
            let anchors = try ParagraphAnchorStore(url: stateRoot.appendingPathComponent("anchors.sqlite"), readOnly: readOnly).list(noteRef: s("ref"))
            return try content(["anchors": NotePresentation.object(anchors)])
        case "anchor_resolve":
            let resolved = try ParagraphAnchorStore(url: stateRoot.appendingPathComponent("anchors.sqlite"), readOnly: readOnly).resolve(s("id")!, reader: reader)
            return try content(["resolution": NotePresentation.object(resolved)])
        case "anchor_prune":
            let count = try ParagraphAnchorStore(url: stateRoot.appendingPathComponent("anchors.sqlite")).prune(reader: reader)
            return try content(["pruned": count])
        case "table_get":
            let note = try reader.note(s("ref")!), tables = note.document?.tables ?? [:]
            let selected: [String: [[String]]]
            if let id = s("attachment_id") {
                guard let rows = tables[id] else { throw NotesError("table_not_found", "No table matches the attachment id.") }
                selected = [id: rows]
            } else { selected = tables }
            guard !selected.isEmpty else { throw NotesError("table_not_found", "The note has no decoded table.") }
            let format = s("format") ?? "json"
            if format == "json" {
                let rich = note.document?.tableCells?.filter { selected[$0.key] != nil } ?? [:]
                return try content(["tables": NotePresentation.object(selected), "table_cells": NotePresentation.object(rich), "format": format])
            }
            let rendered = selected.sorted { $0.key < $1.key }.map { tableText($0.value, format: format) }.joined(separator: "\n\n")
            return try content(["tables": NotePresentation.object(selected), "format": format, "body": rendered])
        // MARK: w9-audio begin
        case "recording_transcript":
            let note = try reader.note(s("ref")!)
            let format = RecordingTranscriptFormat(rawValue: s("format") ?? "text") ?? .text
            let recordings = note.attachments.filter { $0.childAttachmentIDs?.isEmpty == false }.map {
                RecordingTranscript(attachmentID: $0.id, duration: $0.duration, segments: $0.transcriptWords ?? [])
            }
            guard !recordings.isEmpty else { throw NotesError("recording_not_found", "The note has no native recordings.") }
            return try content(["format": format.rawValue, "body": RecordingTranscriptRenderer.render(recordings, format: format)])
        // MARK: w9-audio end
        // MARK: w3-read end
        default: return try callScriptingWrite(tool, a)
        }
    }

    private func checkedMoveDestination(id: String, accountID: String, path: [String]) throws -> Folder {
        // A deleted folder's ID must never resolve to another folder's display name.
        let matches = try reader.folders(account: nil).filter { $0.id == id }
        guard matches.count == 1, let current = matches.first, current.accountID == accountID, current.path == path else {
            throw NotesError("stale_folder", "The destination folder changed. Review the move again.")
        }
        return current
    }

    private func callScriptingWrite(_ tool: Tool, _ a: [String: Any]) throws -> [String: Any] {
        func s(_ key: String) -> String? { a[key] as? String }
        func b(_ key: String) -> Bool { a[key] as? Bool ?? false }
        if ["batch_move_notes", "batch_delete_notes"].contains(tool.name) {
            let refs = a["refs"] as! [String]
            var results: [[String: Any]] = []
            for ref in refs {
                var item = a; item.removeValue(forKey: "refs"); item["ref"] = ref
                if let key = a["idempotency_key"] as? String { item["idempotency_key"] = "\(key):\(ref)" }
                let itemTool = tools.first { $0.name == (tool.name == "batch_move_notes" ? "move_note" : "delete_note") }!
                do { results.append(["ref": ref, "response": try callScriptingWrite(itemTool, item)]) }
                catch { results.append(["ref": ref, "error": try NotePresentation.object(error as? NotesError ?? NotesError("internal_error", String(describing: error)))]) }
            }
            return try content(["results": results])
        }
        let noteTools = Self.bodyEdits.union(["rename_note", "move_note", "delete_note"])
        let note = try noteTools.contains(tool.name) ? s("ref").flatMap { try reader.note($0) } : nil
        if Self.bodyEdits.contains(tool.name), let note {
            try SnapshotRestorePolicy.requireScriptingBodyRewriteAllowed(note, allowDowngrade: b("allow_downgrade"))
        }
        var arguments = a
        let destination: Folder?
        let paths: [[String]]
        if tool.name == "move_note", let note, let ref = s("folder") {
            let target: Folder
            if let expected = a["expect_destination"] {
                guard let expected = expected as? [String: Any], expected.count == 3,
                      expected["id"] as? String == ref, let accountID = expected["accountID"] as? String,
                      let path = expected["path"] as? [String] else {
                    throw NotesError("stale_folder", "Use the destination ID, account and path from the move preview.")
                }
                target = try checkedMoveDestination(id: ref, accountID: accountID, path: path)
            } else {
                target = try folder(ref)
            }
            if b("dry_run") {
                arguments["folder"] = target.id
                arguments["expect_destination"] = ["id": target.id, "accountID": target.accountID, "path": target.path] as [String: Any]
            }
            destination = target
            paths = [note.summary.folderPath, target.path]
        } else {
            destination = nil
            paths = try writePaths(tool: tool, arguments: a, note: note)
        }
        return try safeWrite(tool: tool, arguments: arguments, note: note, paths: paths, engine: "scripting") {
            guard !readOnly, let writer else { throw NotesError("read_only", "Writing is disabled.") }
            let result: WriteResult
            // MARK: w9-ux begin
            let resolvedRef = note?.summary.id.reference ?? s("ref")
            switch tool.name {
            case "create_note": result = try writer.createNote(title: s("title")!, markdown: s("body")!, folder: s("folder"))
            case "append_to_note": result = try writer.appendToNote(resolvedRef!, markdown: s("body")!)
            case "prepend_to_note": result = try writer.prependToNote(resolvedRef!, markdown: s("body")!, allowAttachmentLoss: b("allow_attachment_loss"))
            case "update_note", "write_markdown": result = try writer.replaceBody(resolvedRef!, markdown: s("body")!, allowAttachmentLoss: b("allow_attachment_loss"))
            case "insert_under_heading": result = try writer.insertUnderHeading(resolvedRef!, heading: s("heading")!, markdown: s("body")!, allowAttachmentLoss: b("allow_attachment_loss"))
            case "replace_section": result = try writer.replaceSection(resolvedRef!, heading: s("heading")!, markdown: s("body")!, allowAttachmentLoss: b("allow_attachment_loss"))
            case "replace_text": result = try writer.replaceText(resolvedRef!, find: s("find")!, replacement: s("replacement")!, allowAttachmentLoss: b("allow_attachment_loss"))
            case "rename_note": result = try writer.renameNote(resolvedRef!, title: s("title")!)
            case "move_note":
                guard let destination else { throw NotesError("folder_not_found", "A destination folder is required.") }
                let current = try checkedMoveDestination(id: destination.id, accountID: destination.accountID, path: destination.path)
                result = try writer.moveNote(resolvedRef!, toFolder: current.coreDataID ?? current.id)
            case "delete_note": result = try writer.deleteNote(resolvedRef!)
            case "create_folder": result = try writer.createFolder(name: s("name")!, parent: s("parent"), account: s("account"))
            case "rename_folder": result = try writer.renameFolder(s("ref")!, name: s("name")!)
            case "delete_folder": result = try writer.deleteFolder(s("ref")!)
            default: throw NotesError("unknown_tool", "Unknown tool.")
            }
            // MARK: w9-ux end
            return (result, nil, nil)
        }
    }

    private struct NativeUndoDispatch {
        var note: Note?
        var paths: [[String]]
        var tool: String
        var arguments: [String: Any]
    }

    public static let notesPreferenceTools: [String: String] = [
        "set_query_date_grouping": "query-date-grouping", "set_auto_format_markdown": "auto-format-markdown",
        "set_dark_backgrounds": "dark-backgrounds", "set_show_note_count": "show-note-count",
    ]

    private func nativeUndoDispatch(_ action: JournalRestoreAction, allowShared: Bool) throws -> NativeUndoDispatch {
        var arguments: [String: Any] = ["allow_shared": allowShared]
        func noteDispatch(_ noteID: String, tool: String, values: [String: Any]) throws -> NativeUndoDispatch {
            let note = try reader.note("id:" + noteID)
            return NativeUndoDispatch(note: note, paths: [note.summary.folderPath], tool: tool,
                                      arguments: arguments.merging(values.merging(["ref": note.summary.id.reference]) { _, new in new }) { _, new in new })
        }
        func cropText(_ value: ScanCrop) -> String {
            "\(value.bottomLeft.x),\(value.bottomLeft.y);\(value.bottomRight.x),\(value.bottomRight.y);\(value.topLeft.x),\(value.topLeft.y);\(value.topRight.x),\(value.topRight.y)"
        }
        switch action {
        case .checklistAutoSort(let enabled):
            arguments["enabled"] = enabled
            return NativeUndoDispatch(note: nil, paths: [], tool: "checklist_auto_sort", arguments: arguments)
        case .folderSort(let folderID, let order, let direction):
            let folder = try folder(folderID)
            arguments.merge(["ref": folder.id, "by": order, "direction": direction]) { _, new in new }
            return NativeUndoDispatch(note: nil, paths: [folder.path], tool: "set_folder_sort", arguments: arguments)
        case .folderDateGrouping(let folderID, let type):
            let folder = try folder(folderID)
            arguments.merge(["ref": folder.id, "type": type]) { _, new in new }
            return NativeUndoDispatch(note: nil, paths: [folder.path], tool: "_journal_set_folder_date_grouping_type", arguments: arguments)
        case .defaultParagraphStyle(let style):
            arguments["style"] = style
            return NativeUndoDispatch(note: nil, paths: [], tool: "set_default_paragraph_style", arguments: arguments)
        case .globalNoteSort(let sort):
            arguments["sort"] = sort
            return NativeUndoDispatch(note: nil, paths: [], tool: "set_global_note_sort", arguments: arguments)
        case .globalDateGrouping(let enabled):
            arguments["enabled"] = enabled
            return NativeUndoDispatch(note: nil, paths: [], tool: "set_global_date_grouping", arguments: arguments)
        case .defaultTextSize(let points):
            arguments["points"] = points
            return NativeUndoDispatch(note: nil, paths: [], tool: "set_default_text_size", arguments: arguments)
        case .resumeLastQuickNote(let enabled):
            arguments["enabled"] = enabled
            return NativeUndoDispatch(note: nil, paths: [], tool: "set_resume_last_quick_note", arguments: arguments)
        case .autoConvertToTags(let enabled):
            arguments["enabled"] = enabled
            return NativeUndoDispatch(note: nil, paths: [], tool: "set_auto_convert_tags", arguments: arguments)
        case .notesPreference(let setting, let state):
            arguments.merge(["setting": setting, "state": state]) { _, new in new }
            return NativeUndoDispatch(note: nil, paths: [], tool: "_journal_set_notes_preference", arguments: arguments)
        case .quickNote(let noteID, let enabled):
            return try noteDispatch(noteID, tool: "set_quick_note", values: ["enabled": enabled])
        case .defaultAccount(let identifier):
            arguments["account_id"] = identifier
            return NativeUndoDispatch(note: nil, paths: [], tool: "set_default_account", arguments: arguments)
        case .smartFolderQuery(let folderID, let queryJSON):
            let folder = try folder(folderID)
            arguments.merge(["ref": folder.id, "query_json": queryJSON, "expected_count": 1]) { _, new in new }
            return NativeUndoDispatch(note: nil, paths: [folder.path], tool: "smart_folder_edit_rules", arguments: arguments)
        case .scanFilter(let noteID, let attachmentID, let pageID, let filter, let expected):
            var values: [String: Any] = ["attachment_id": attachmentID, "page_id": pageID, "filter": filter]
            if let expected { values["expected_filter"] = expected }
            return try noteDispatch(noteID, tool: "scan_filter", values: values)
        case .scanOrientation(let noteID, let attachmentID, let pageID, let orientation, let expected):
            var values: [String: Any] = ["attachment_id": attachmentID, "page_id": pageID, "orientation": orientation]
            if let expected { values["expected_orientation"] = expected }
            return try noteDispatch(noteID, tool: "scan_rotate", values: values)
        case .scanCrop(let noteID, let attachmentID, let pageID, let crop, let expected):
            var values: [String: Any] = [
                "attachment_id": attachmentID, "page_id": pageID,
                "bottom_left_x": crop.bottomLeft.x, "bottom_left_y": crop.bottomLeft.y,
                "bottom_right_x": crop.bottomRight.x, "bottom_right_y": crop.bottomRight.y,
                "top_left_x": crop.topLeft.x, "top_left_y": crop.topLeft.y,
                "top_right_x": crop.topRight.x, "top_right_y": crop.topRight.y,
            ]
            if let expected { values["expected_crop"] = cropText(expected) }
            return try noteDispatch(noteID, tool: "scan_crop", values: values)
        case .scanMove(let noteID, let attachmentID, let pageID, let index, let expectedPageIDs):
            var values: [String: Any] = ["attachment_id": attachmentID, "page_id": pageID, "to_index": index]
            if let expectedPageIDs { values["expected_page_ids"] = expectedPageIDs }
            return try noteDispatch(noteID, tool: "scan_move", values: values)
        case .scanUndelete(let noteID, let attachmentID, let pageID, let index, let expectedPageIDs):
            var values: [String: Any] = ["attachment_id": attachmentID, "page_id": pageID, "to_index": index]
            if let expectedPageIDs { values["expected_page_ids"] = expectedPageIDs }
            return try noteDispatch(noteID, tool: "_journal_restore_scan_page", values: values)
        case .scanDeletePages(let noteID, let attachmentID, let pageIDs, let expectedPageIDs):
            return try noteDispatch(noteID, tool: "_journal_delete_scan_pages",
                                    values: ["attachment_id": attachmentID, "page_ids": pageIDs,
                                             "expected_page_ids": expectedPageIDs])
        }
    }

    private func callNativeUndo(_ tool: Tool, _ arguments: [String: Any], nativeHandler: MCPNativeHandler) throws -> [String: Any] {
        guard let operationID = arguments["operation_id"] as? String,
              let entry = try WriteJournal.openReadOnlyIfExists(url: stateRoot.appendingPathComponent("journal.sqlite"))?.entry(id: operationID) else {
            throw NotesError("journal_not_found", "The journal operation was not found.")
        }
        guard entry.outcome == .verified else {
            throw NotesError("unsafe_undo", "Only a verified journal operation can be undone automatically.")
        }
        let allowShared = arguments["allow_shared"] as? Bool ?? false
        if let action = try entry.restoreAction() {
            var dispatch = try nativeUndoDispatch(action, allowShared: allowShared)
            if let expected = try entry.restoreExpectation() {
                switch expected {
                case .checklistAutoSort(let value), .globalDateGrouping(let value),
                     .resumeLastQuickNote(let value), .autoConvertToTags(let value), .quickNote(let value):
                    dispatch.arguments["expected_enabled"] = value
                case .folderSort(let order, let direction):
                    dispatch.arguments["expected_by"] = order
                    dispatch.arguments["expected_direction"] = direction
                case .folderDateGrouping(let type):
                    dispatch.arguments["expected_type"] = type
                case .defaultParagraphStyle(let value):
                    dispatch.arguments["expected_style"] = value
                case .globalNoteSort(let value):
                    dispatch.arguments["expected_sort"] = value
                case .defaultTextSize(let value):
                    dispatch.arguments["expected_points"] = value
                case .defaultAccount(let value):
                    dispatch.arguments["expected_account_id"] = value
                case .smartFolderQuery(let value):
                    dispatch.arguments["expected_query_json"] = value
                case .notesPreference(let value):
                    dispatch.arguments["expected_state"] = value
                }
            }
            return try safeWrite(tool: tool, arguments: arguments, note: dispatch.note, paths: dispatch.paths,
                                 engine: "native", snapshotNotes: dispatch.note.map { [$0] } ?? []) {
                let value = try nativeHandler(dispatch.tool, dispatch.arguments)
                guard let result = value.result else { throw NotesError("invalid_native_result", "The native undo did not return a write result.") }
                return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
            }
        }
        guard let noteID = entry.noteID ?? entry.stableDispatchIdentity,
              let snapshotID = entry.snapshotID, let postRevision = entry.postRevision else {
            throw NotesError("journal_preimage_missing", "The operation has no exact snapshot and verified post-write revision.")
        }
        let current = try reader.note("id:" + noteID)
        guard ConcurrencyGuard.revision(current) == postRevision else {
            throw NotesError("undo_conflict", "The note changed after journal operation \(entry.id); refusing to overwrite later edits.")
        }
        let snapshot = try snapshotStore.loadRestorable(current.summary.id.uuid, snapshot: snapshotID)
        var dispatch: [String: Any] = ["ref": current.summary.id.reference,
                                       "_snapshot_note": snapshot.note,
                                       "_expected_revision": ConcurrencyGuard.revision(current),
                                       "allow_shared": allowShared]
        if let modified = current.summary.modified { dispatch["_expected_modified"] = modified }
        if let material = try snapshotStore.restoreMaterial(for: snapshot) {
            dispatch["_restore_material"] = material
        }
        if let writeFolders = arguments["write_folders"] { dispatch["write_folders"] = writeFolders }
        return try safeWrite(tool: tool, arguments: arguments, note: current, paths: [current.summary.folderPath, snapshot.note.summary.folderPath],
                             engine: "native", snapshotNotes: [current]) {
            let value = try nativeHandler("_journal_restore_snapshot", dispatch)
            guard let result = value.result else { throw NotesError("invalid_native_result", "The native undo did not return a write result.") }
            return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
        }
    }

    private func callNativeRevert(_ tool: Tool, _ arguments: [String: Any], nativeHandler: MCPNativeHandler) throws -> [String: Any] {
        let current = try reader.note(arguments["ref"] as! String)
        let snapshot = try snapshotStore.loadRestorable(current.summary.id.uuid, snapshot: arguments["snapshot"] as? String)
        var dispatch: [String: Any] = ["ref": current.summary.id.reference,
                                      "_snapshot_note": snapshot.note,
                                      "_expected_revision": ConcurrencyGuard.revision(current),
                                      "allow_shared": arguments["allow_shared"] as? Bool ?? false]
        if let modified = current.summary.modified { dispatch["_expected_modified"] = modified }
        if let material = try snapshotStore.restoreMaterial(for: snapshot) {
            dispatch["_restore_material"] = material
        }
        return try safeWrite(tool: tool, arguments: arguments, note: current,
                             paths: [current.summary.folderPath, snapshot.note.summary.folderPath],
                             engine: "native", snapshotNotes: [current]) {
            let value = try nativeHandler("_journal_restore_snapshot", dispatch)
            guard let result = value.result else { throw NotesError("invalid_native_result", "The native revert did not return a write result.") }
            return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
        }
    }

    private func callNative(_ tool: Tool, _ arguments: [String: Any]) throws -> [String: Any] {
        guard allowNative else { throw NotesError("native_required", "This tool requires the private native engine.", hint: "Use a write-enabled MCP server.") }
        guard let nativeHandler else { throw NotesError("native_unavailable", "The native engine is not available.") }
        if ["ocr_set", "image_labels_set"].contains(tool.name) {
            let clear = arguments["clear"] as? Bool ?? false
            guard clear != (arguments["text"] is String) else {
                let code = tool.name == "ocr_set" ? "invalid_ocr_text" : "invalid_image_labels"
                throw NotesError(code, "Provide exactly one of text or clear=true.")
            }
        }
        if tool.name == "undo" { return try callNativeUndo(tool, arguments, nativeHandler: nativeHandler) }
        if tool.name == "revert" { return try callNativeRevert(tool, arguments, nativeHandler: nativeHandler) }
        if ["attachment_markup_export", "attachment_markup_render"].contains(tool.name) {
            let note = try reader.note(arguments["ref"] as! String)
            if arguments["dry_run"] as? Bool == true {
                return try content(["dry_run": true, "tool": tool.name, "engine": "native",
                                    "arguments": arguments, "message": "No changes made."])
            }
            var dispatch = arguments
            dispatch["ref"] = note.summary.id.reference
            let value = try nativeHandler(tool.name, dispatch)
            return try content(["engine": "native", "value": try JSONSerialization.jsonObject(with: value.value)])
        }
        if !tool.write {
            var dispatch = arguments
            if ["attachment_markup_inspect", "attachment_markup_list"].contains(tool.name) {
                dispatch["ref"] = try reader.note(arguments["ref"] as! String).summary.id.reference
            }
            let value = try nativeHandler(tool.name, dispatch)
            return try content(["engine": "native", "value": try JSONSerialization.jsonObject(with: value.value)])
        }
        if tool.name == "attachment_markup_set" {
            let note = try reader.note(arguments["ref"] as! String)
            let source = URL(fileURLWithPath: NSString(string: arguments["path"] as! String).expandingTildeInPath)
            let frozen = try FrozenAttachmentMarkup(file: source)
            var dispatch = arguments
            dispatch.removeValue(forKey: "path")
            dispatch["ref"] = note.summary.id.reference
            dispatch["_markup_data"] = frozen.data
            var recorded = arguments
            recorded.removeValue(forKey: "path")
            recorded["markup_sha256"] = frozen.sha256
            recorded["markup_bytes"] = frozen.byteCount
            return try safeWrite(tool: tool, arguments: recorded, note: note,
                                 paths: [note.summary.folderPath], engine: "native", snapshotNotes: [note]) {
                let value = try nativeHandler(tool.name, dispatch)
                guard let result = value.result else {
                    throw NotesError("invalid_native_result", "The native markup write did not return a write result.")
                }
                return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
            }
        }
        if tool.name == "attachment_markup_copy" {
            let note = try reader.note(arguments["ref"] as! String)
            let source = try reader.note(arguments["source_ref"] as! String)
            var dispatch = arguments
            dispatch["ref"] = note.summary.id.reference
            dispatch["source_ref"] = source.summary.id.reference
            var recorded = arguments
            recorded["source_ref"] = source.summary.id.uuid
            return try safeWrite(tool: tool, arguments: recorded, note: note,
                                 paths: [note.summary.folderPath], engine: "native", snapshotNotes: [note]) {
                let value = try nativeHandler(tool.name, dispatch)
                guard let result = value.result else {
                    throw NotesError("invalid_native_result", "The native markup copy did not return a write result.")
                }
                return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
            }
        }
        if tool.name == "checklist_auto_sort" {
            let current = try nativeHandler("journal_get_checklist_auto_sort", [:])
            guard let previous = try JSONSerialization.jsonObject(with: current.value, options: .fragmentsAllowed) as? Bool else {
                throw NotesError("invalid_native_result", "The native engine did not return the checklist auto-sort preimage.")
            }
            var recorded = arguments
            recorded["previous_enabled"] = previous
            var dispatch = arguments
            dispatch["expected_enabled"] = previous
            return try safeWrite(tool: tool, arguments: recorded, note: nil, paths: [], engine: "native") {
                let value = try nativeHandler(tool.name, dispatch)
                guard let result = value.result else { throw NotesError("invalid_native_result", "The native write did not return a write result.") }
                return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
            }
        }
        if tool.name == "set_default_account" {
            let current = try nativeHandler("journal_get_default_account", [:])
            guard let previous = try JSONSerialization.jsonObject(with: current.value, options: .fragmentsAllowed) as? String else {
                throw NotesError("invalid_native_result", "The native engine did not return the default-account preimage.")
            }
            var recorded = arguments
            recorded["previous_account_id"] = previous
            var dispatch = arguments
            dispatch["expected_account_id"] = previous
            return try safeWrite(tool: tool, arguments: recorded, note: nil, paths: [], engine: "native") {
                let value = try nativeHandler(tool.name, dispatch)
                guard let result = value.result else { throw NotesError("invalid_native_result", "The native write did not return a write result.") }
                return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
            }
        }
        if let setting = Self.notesPreferenceTools[tool.name] {
            let current = try nativeHandler("_journal_get_notes_preference", ["setting": setting])
            guard let value = try JSONSerialization.jsonObject(with: current.value) as? [String: Any],
                  let previous = value["state"] as? String else {
                throw NotesError("invalid_native_result", "The native engine did not return the \(setting) preimage.")
            }
            guard let enabled = arguments["enabled"] as? Bool else {
                throw NotesError("invalid_arguments", "enabled must be true or false.")
            }
            var recorded = arguments
            recorded["setting"] = setting
            recorded["state"] = enabled ? "on" : "off"
            recorded["previous_state"] = previous
            var dispatch = arguments
            dispatch["expected_state"] = previous
            return try safeWrite(tool: tool, arguments: recorded, note: nil, paths: [], engine: "native") {
                let value = try nativeHandler(tool.name, dispatch)
                guard let result = value.result else { throw NotesError("invalid_native_result", "The native write did not return a write result.") }
                return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
            }
        }
        if tool.name == "set_default_paragraph_style" {
            let current = try nativeHandler("get_default_paragraph_style", [:])
            guard let value = try JSONSerialization.jsonObject(with: current.value) as? [String: Any],
                  let previous = value["style"] as? String else {
                throw NotesError("invalid_native_result", "The native engine did not return the default-style preimage.")
            }
            var recorded = arguments
            recorded["previous_style"] = previous
            var dispatch = arguments
            dispatch["expected_style"] = previous
            return try safeWrite(tool: tool, arguments: recorded, note: nil, paths: [], engine: "native") {
                let value = try nativeHandler(tool.name, dispatch)
                guard let result = value.result else { throw NotesError("invalid_native_result", "The native write did not return a write result.") }
                return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
            }
        }
        if ["set_global_note_sort", "set_global_date_grouping", "set_default_text_size", "set_resume_last_quick_note", "set_auto_convert_tags"].contains(tool.name) {
            let current = try nativeHandler("get_notes_settings", [:])
            guard let settings = try JSONSerialization.jsonObject(with: current.value) as? [String: Any] else {
                throw NotesError("invalid_native_result", "The native engine did not return the Notes settings preimage.")
            }
            var recorded = arguments
            var dispatch = arguments
            switch tool.name {
            case "set_global_note_sort":
                guard let previous = settings["sort"] as? String else {
                    throw NotesError("invalid_native_result", "The native engine did not return the global-sort preimage.")
                }
                recorded["previous_sort"] = previous
                dispatch["expected_sort"] = previous
            case "set_global_date_grouping":
                guard let previous = settings["groupsByDate"] as? Bool else {
                    throw NotesError("invalid_native_result", "The native engine did not return the date-grouping preimage.")
                }
                recorded["previous_enabled"] = previous
                dispatch["expected_enabled"] = previous
            case "set_default_text_size":
                guard let previous = settings["defaultTextSize"] as? Int else {
                    throw NotesError("invalid_native_result", "The native engine did not return the text-size preimage.")
                }
                recorded["previous_points"] = previous
                dispatch["expected_points"] = previous
            case "set_resume_last_quick_note":
                guard let previous = settings["resumesLastQuickNote"] as? Bool else {
                    throw NotesError("invalid_native_result", "The native engine did not return the Quick Note resume preimage.")
                }
                recorded["previous_enabled"] = previous
                dispatch["expected_enabled"] = previous
            case "set_auto_convert_tags":
                guard let previous = settings["autoConvertsToTags"] as? Bool else {
                    throw NotesError("invalid_native_result", "The native engine did not return the automatic-tag-conversion preimage.")
                }
                recorded["previous_enabled"] = previous
                dispatch["expected_enabled"] = previous
            default: break
            }
            return try safeWrite(tool: tool, arguments: recorded, note: nil, paths: [], engine: "native") {
                let value = try nativeHandler(tool.name, dispatch)
                guard let result = value.result else { throw NotesError("invalid_native_result", "The native write did not return a write result.") }
                return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
            }
        }
        if tool.name == "move_folder" {
            let move = try FolderMovePlan(reader: reader, ref: arguments["ref"] as! String,
                                          parent: arguments["parent"] as? String, account: arguments["account"] as? String)
            var dispatch = arguments
            dispatch["ref"] = move.source.id
            dispatch["parent"] = move.destination?.id
            dispatch["account"] = move.source.accountID
            try checkWrite(tool: tool, arguments: dispatch, note: nil, paths: move.affectedPaths, engine: "native")
            let notes = try dispatch["dry_run"] as? Bool == true ? [] : move.notesForBackup(reader: reader)
            return try safeWrite(tool: tool, arguments: dispatch, note: nil, paths: move.affectedPaths, engine: "native", snapshotNotes: notes) {
                try move.checkFolders(reader: reader)
                let value = try nativeHandler(tool.name, dispatch)
                guard let result = value.result else { throw NotesError("invalid_native_result", "The native write did not return a write result.") }
                return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
            }
        }
        // MARK: w9-audio begin
        if tool.name == "recording_create" {
            let paths = try folderPaths(arguments["folder"] as! String)
            return try safeWrite(tool: tool, arguments: arguments, note: nil, paths: paths, engine: "native") {
                let value = try nativeHandler(tool.name, arguments)
                guard let result = value.result else { throw NotesError("invalid_native_result", "The native write did not return a write result.") }
                return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
            }
        }
        // MARK: w9-audio end
        // MARK: w4-format begin
        if ["smart_folder_create", "smart_folder_rename", "smart_folder_edit_rules", "smart_folder_edit_typed", "smart_folder_delete"].contains(tool.name) {
            var dispatch = arguments
            var recorded = arguments
            var paths: [[String]] = []
            if tool.name == "smart_folder_create" { paths = [[arguments["name"] as! String]] }
            else {
                let target = try folder(arguments["ref"] as! String)
                guard target.isSmartFolder else { throw NotesError("smart_folder_not_found", "No Smart Folder matches the reference.") }
                dispatch["ref"] = target.id; paths = [target.path]
                recorded["stable_id"] = target.id
                if ["smart_folder_edit_rules", "smart_folder_edit_typed"].contains(tool.name) {
                    let current = try nativeHandler("journal_get_smart_folder_query", ["ref": target.id])
                    guard let query = try JSONSerialization.jsonObject(with: current.value, options: .fragmentsAllowed) as? String else {
                        throw NotesError("invalid_native_result", "The native engine did not return the Smart Folder query preimage.")
                    }
                    recorded["previous_query_json"] = query
                    dispatch["expected_query_json"] = query
                }
            }
            return try safeWrite(tool: tool, arguments: recorded, note: nil, paths: paths, engine: "native") {
                let value = try nativeHandler(tool.name, dispatch)
                guard let result = value.result else { throw NotesError("invalid_native_result", "The native write did not return a write result.") }
                return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
            }
        }
        if tool.name == "set_folder_sort" {
            let target = try folder(arguments["ref"] as! String)
            guard !target.isSmartFolder, !target.isRecentlyDeleted else { throw NotesError("folder_not_found", "No writable folder matches the reference.") }
            var dispatch = arguments
            dispatch["ref"] = target.id
            let current = try nativeHandler("get_folder_sort", ["ref": target.id])
            guard let setting = try JSONSerialization.jsonObject(with: current.value) as? [String: Any],
                  let previousOrder = setting["order"] as? String, let previousDirection = setting["direction"] as? String else {
                throw NotesError("invalid_native_result", "The native engine did not return the folder-sort preimage.")
            }
            var recorded = arguments
            recorded["stable_id"] = target.id
            recorded["previous_by"] = previousOrder
            recorded["previous_direction"] = previousDirection
            dispatch["expected_by"] = previousOrder
            dispatch["expected_direction"] = previousDirection
            return try safeWrite(tool: tool, arguments: recorded, note: nil, paths: [target.path], engine: "native") {
                let value = try nativeHandler(tool.name, dispatch)
                guard let result = value.result else { throw NotesError("invalid_native_result", "The native write did not return a write result.") }
                return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
            }
        }
        if tool.name == "set_folder_date_grouping" {
            let target = try folder(arguments["ref"] as! String)
            guard !target.isSmartFolder, !target.isRecentlyDeleted else { throw NotesError("folder_not_found", "No writable folder matches the reference.") }
            let current = try nativeHandler("get_folder_date_grouping", ["ref": target.id])
            guard let value = try JSONSerialization.jsonObject(with: current.value) as? [String: Any],
                  let previousType = value["type"] as? Int, (0...2).contains(previousType) else {
                throw NotesError("invalid_native_result", "The native engine did not return the folder-grouping preimage.")
            }
            var dispatch = arguments
            dispatch["ref"] = target.id
            dispatch["expected_type"] = previousType
            var recorded = arguments
            recorded["stable_id"] = target.id
            recorded["previous_type"] = String(previousType)
            return try safeWrite(tool: tool, arguments: recorded, note: nil, paths: [target.path], engine: "native") {
                let value = try nativeHandler(tool.name, dispatch)
                guard let result = value.result else { throw NotesError("invalid_native_result", "The native write did not return a write result.") }
                return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
            }
        }
        // MARK: w4-format end
        var targetNotes: [Note] = []
        if let ref = arguments["ref"] as? String { targetNotes = [try reader.note(ref)] }
        else if let tag = arguments["tag"] as? String { targetNotes = try reader.notes(NoteQuery(tag: tag)).map { try reader.note("id:" + $0.id.uuid) } }
        var paths = targetNotes.map(\.summary.folderPath)
        var dispatchArguments = arguments
        if tool.name == "create_report", let title = arguments["title"] as? String {
            let target = try NotesReportWriter.resolveTarget(
                title: title, folder: arguments["folder"] as? String,
                replacing: arguments["replace"] as? Bool == true, reader: reader
            )
            paths.append(target.folder.path)
            if arguments["replace"] as? Bool == true, let existing = target.existing.first {
                targetNotes = [existing]
            }
            dispatchArguments["folder"] = target.folder.id
        } else if tool.name == "create_note", let folder = arguments["folder"] as? String {
            paths += try folderPaths(folder)
        }
        if tool.name == "create_quick_note", let folder = arguments["folder"] as? String { paths += try folderPaths(folder) }
        if tool.name == "restore_note", let folder = arguments["folder"] as? String { paths += try folderPaths(folder) }
        // MARK: w9-paper begin
        if tool.name == "drawing_create", let folder = arguments["folder"] as? String { paths += try folderPaths(folder) }
        // MARK: w9-paper end
        let note = targetNotes.first
        if let note { dispatchArguments["ref"] = note.summary.id.reference }
        if let note, Self.bodyEdits.contains(tool.name) {
            dispatchArguments["_reviewedNote"] = NativeWriteExpectation(note: note)
        }
        if tool.name == "link_add", let target = arguments["target"] as? String {
            dispatchArguments["target"] = try reader.summary(target).id.reference
        }
        var recordedArguments = arguments
        if tool.name == "set_quick_note", let note {
            let previous = note.summary.isSystemPaper == true
            recordedArguments["previous_enabled"] = previous
            dispatchArguments["expected_enabled"] = previous
        }
        if ["scan_filter", "scan_rotate", "scan_crop", "scan_move", "scan_reorder", "scan_replace", "scan_correct", "scan_delete", "scan_append"].contains(tool.name) {
            let current = try nativeHandler("scan_page_state", dispatchArguments)
            let state = try JSONDecoder().decode(NativeScanPageState.self, from: current.value)
            guard state.noteID == note?.summary.id.uuid,
                  let pageID = dispatchArguments["page_id"] as? String else {
                throw NotesError("invalid_native_result", "The native engine did not return the scanned-page preimage.")
            }
            func encode(_ value: ScanCrop) -> String {
                "\(value.bottomLeft.x),\(value.bottomLeft.y);\(value.bottomRight.x),\(value.bottomRight.y);\(value.topLeft.x),\(value.topLeft.y);\(value.topRight.x),\(value.topRight.y)"
            }
            switch tool.name {
            case "scan_filter":
                let previous = state.filter.rawValue
                recordedArguments["previous_filter"] = previous
                dispatchArguments["expected_filter"] = previous
            case "scan_rotate":
                let previous = state.orientation.rawValue
                recordedArguments["previous_orientation"] = previous
                dispatchArguments["expected_orientation"] = previous
            case "scan_crop":
                func coordinate(_ key: String) -> Double? { (arguments[key] as? NSNumber)?.doubleValue }
                guard let previous = state.crop else {
                    throw NotesError("invalid_native_result", "The native engine did not return the scan-crop preimage.")
                }
                let target: ScanCrop
                if arguments["detect_edges"] as? Bool == true {
                    let detected = try nativeHandler("scan_detect_edges", dispatchArguments)
                    target = try JSONDecoder().decode(ScanCrop.self, from: detected.value)
                    dispatchArguments["bottom_left_x"] = target.bottomLeft.x
                    dispatchArguments["bottom_left_y"] = target.bottomLeft.y
                    dispatchArguments["bottom_right_x"] = target.bottomRight.x
                    dispatchArguments["bottom_right_y"] = target.bottomRight.y
                    dispatchArguments["top_left_x"] = target.topLeft.x
                    dispatchArguments["top_left_y"] = target.topLeft.y
                    dispatchArguments["top_right_x"] = target.topRight.x
                    dispatchArguments["top_right_y"] = target.topRight.y
                    recordedArguments["edge_detection"] = "vision"
                } else {
                    guard let blx = coordinate("bottom_left_x"), let bly = coordinate("bottom_left_y"),
                          let brx = coordinate("bottom_right_x"), let bry = coordinate("bottom_right_y"),
                          let tlx = coordinate("top_left_x"), let tly = coordinate("top_left_y"),
                          let trx = coordinate("top_right_x"), let tryValue = coordinate("top_right_y") else {
                        throw NotesError("invalid_scan_crop", "All eight scan crop coordinates are required.")
                    }
                    target = ScanCrop(
                        bottomLeft: ScanPoint(x: blx, y: bly), bottomRight: ScanPoint(x: brx, y: bry),
                        topLeft: ScanPoint(x: tlx, y: tly), topRight: ScanPoint(x: trx, y: tryValue))
                }
                try ScanCorrection.validate(target)
                recordedArguments["previous_crop"] = encode(previous)
                recordedArguments["crop"] = encode(target)
                dispatchArguments["expected_crop"] = encode(previous)
            case "scan_move":
                guard let previous = state.pageIDs.firstIndex(of: pageID),
                      let target = arguments["to_index"] as? Int, state.pageIDs.indices.contains(target) else {
                    throw NotesError("invalid_native_result", "The native engine did not return the scan-page order preimage.")
                }
                var applied = state.pageIDs
                applied.remove(at: previous)
                applied.insert(pageID, at: target)
                recordedArguments["previous_index"] = previous
                recordedArguments["previous_page_order"] = state.pageIDs
                recordedArguments["applied_page_order"] = applied
                dispatchArguments["expected_page_ids"] = state.pageIDs
            case "scan_reorder":
                guard let target = arguments["page_ids"] as? [String] else {
                    throw NotesError("invalid_scan_page_order", "page_ids must contain every page ID.")
                }
                try NativeNotesWriter.validateScanOrder(current: state.pageIDs, requested: target)
                recordedArguments["previous_page_order"] = state.pageIDs
                recordedArguments["applied_page_order"] = target
                dispatchArguments["expected_page_ids"] = state.pageIDs
            case "scan_replace", "scan_correct":
                recordedArguments["previous_page_order"] = state.pageIDs
                dispatchArguments["expected_page_ids"] = state.pageIDs
            case "scan_delete":
                guard state.pageIDs.count > 1,
                      let previous = state.pageIDs.firstIndex(of: pageID) else {
                    throw NotesError("scan_last_page_refused", "Refusing to delete the only page in a scanned document.")
                }
                recordedArguments["previous_index"] = previous
                recordedArguments["previous_page_order"] = state.pageIDs
                recordedArguments["applied_page_order"] = state.pageIDs.filter { $0 != pageID }
                dispatchArguments["expected_page_ids"] = state.pageIDs
            case "scan_append":
                recordedArguments["previous_page_order"] = state.pageIDs
                dispatchArguments["expected_page_ids"] = state.pageIDs
            default: break
            }
        }
        if tool.name == "scan_replace", let encoded = arguments["page"] as? String,
           let data = Data(base64Encoded: encoded) {
            recordedArguments.removeValue(forKey: "page")
            recordedArguments["source_page_sha256"] = FrozenAttachmentInput.hash(data)
            recordedArguments["page_bytes"] = data.count
        }
        if ["scan_add", "scan_append"].contains(tool.name), let pages = arguments["pages"] as? [String] {
            recordedArguments.removeValue(forKey: "pages")
            recordedArguments.removeValue(forKey: "page_names")
            recordedArguments["page_count"] = pages.count
            var sourceHashes: [String] = []
            sourceHashes.reserveCapacity(pages.count)
            for page in pages {
                guard let data = Data(base64Encoded: page) else {
                    throw NotesError("invalid_scan_page", "Every scan page must be valid base64.")
                }
                sourceHashes.append(FrozenAttachmentInput.hash(data))
            }
            let joined = sourceHashes.joined(separator: ",")
            recordedArguments["source_page_sha256"] = joined
            if arguments["perspective_correct"] as? Bool != true {
                recordedArguments["page_sha256"] = joined
            }
        }
        var finishedScanArguments: [String: Any] = [:]
        return try safeWrite(tool: tool, arguments: recordedArguments, note: note, paths: paths, engine: "native",
                             snapshotNotes: targetNotes, finishArguments: { finishedScanArguments }) {
            if ["scan_add", "scan_append"].contains(tool.name),
               arguments["perspective_correct"] as? Bool == true,
               let pages = arguments["pages"] as? [String] {
                let names = arguments["page_names"] as? [String] ?? pages.indices.map { "page-\($0 + 1).png" }
                var encodedPages: [String] = []
                var correctedNames: [String] = []
                var correctedHashes: [String] = []
                var totalDecodedBytes = 0
                var totalEncodedBytes = 0
                encodedPages.reserveCapacity(pages.count)
                correctedNames.reserveCapacity(pages.count)
                correctedHashes.reserveCapacity(pages.count)
                for (encoded, name) in zip(pages, names) {
                    guard let data = Data(base64Encoded: encoded) else {
                        throw NotesError("invalid_scan_page", "Every scan page must be valid base64.")
                    }
                    let source = try FrozenAttachmentInput(data: data, suggestedName: name)
                    let corrected = try scanPageCorrector(source)
                    let correctedData = try Data(contentsOf: corrected.url, options: .mappedIfSafe)
                    totalDecodedBytes += correctedData.count
                    guard totalDecodedBytes <= Self.maximumScanDecodedBytes else {
                        throw Self.correctedScanTooLarge
                    }
                    let correctedEncoded = correctedData.base64EncodedString()
                    totalEncodedBytes += correctedEncoded.utf8.count
                    guard totalEncodedBytes <= Self.maximumScanEncodedBytes else {
                        throw Self.correctedScanTooLarge
                    }
                    encodedPages.append(correctedEncoded)
                    correctedNames.append(corrected.sourceName)
                    correctedHashes.append(FrozenAttachmentInput.hash(correctedData))
                }
                dispatchArguments["pages"] = encodedPages
                dispatchArguments["page_names"] = correctedNames
                dispatchArguments["perspective_correct"] = false
                finishedScanArguments["page_sha256"] = correctedHashes.joined(separator: ",")
            }
            let value = try nativeHandler(tool.name, dispatchArguments)
            guard let result = value.result else { throw NotesError("invalid_native_result", "The native write did not return a write result.") }
            return (result, try JSONSerialization.jsonObject(with: value.value), value.operationID)
        }
    }

    private func attachUpload(_ tool: Tool, params: [String: Any], arguments: [String: Any],
                              context: MCPRequestContext) throws -> [String: Any] {
        guard let nativeHandler, let ref = arguments["ref"] as? String, arguments["engine"] as? String != "scripting" else {
            throw NotesError("native_required", "Attachments require the native engine.")
        }
        let note = try reader.note(ref)
        guard !note.summary.isLocked else { throw NotesError("note_locked", "Unlock the note in Apple Notes first.") }
        let paths = [note.summary.folderPath]
        // Reject forbidden targets before reserving space. A retry resolves the
        // note again and checks its current revision, sharing state and folder.
        try checkWrite(tool: tool, arguments: arguments, note: note, paths: paths, engine: "native")
        let canUpload = context.settings(for: MCPProtocol.filesExtension)?["upload"] is [String: Any]
        switch try uploads.prepare(params: params, canUpload: canUpload, target: note) {
        case .pending(let next): return next
        case .ready(let file):
            var recorded = arguments
            recorded.removeValue(forKey: "file")
            recorded["filename"] = file.sourceName
            recorded["file_bytes"] = file.byteCount
            recorded["source_sha256"] = file.sha256
            return try safeWrite(tool: tool, arguments: recorded, note: note, paths: paths, engine: "native", snapshotNotes: [note]) {
                var dispatch = recorded
                dispatch["ref"] = note.summary.id.reference
                dispatch["_frozen"] = file
                dispatch["_reviewedNote"] = NativeWriteExpectation(note: note)
                let value: MCPNativeResult
                do { value = try nativeHandler(tool.name, dispatch) }
                catch {
                    // Cocoa errors can include the private URL in their message.
                    throw NotesError((error as? NotesError)?.code ?? "attachment_failed", "Could not attach the uploaded file. Check the note before retrying.")
                }
                guard var result = value.result else { throw NotesError("invalid_native_result", "No attachment write result.") }
                if result.message != nil { result.message = "Attachment write: \(result.outcome.rawValue). Check the note before retrying." }
                var details: [String: Any] = ["size": file.byteCount, "sha256": file.sha256]
                if let info = try? JSONDecoder().decode(NativeAttachmentResult.self, from: value.value) {
                    details["attachmentID"] = info.attachmentID
                    details["position"] = info.position
                }
                return (result, details, value.operationID)
            }
        }
    }

    private func checkWrite(tool: Tool, arguments: [String: Any], note: Note?, paths: [[String]], engine: String) throws {
        let serverAllowlist = WriteAllowlist(writeFolders ?? ProcessInfo.processInfo.environment["NOTESCLI_WRITE_FOLDERS"])
        let requestAllowlist = WriteAllowlist(arguments["write_folders"] as? String)
        let allowlists = [serverAllowlist, requestAllowlist].filter(\.isRestricted)
        if tool.name == "restore_note", !allowlists.isEmpty,
           (arguments["folder"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            throw NotesError("write_not_allowed", "A destination folder is required to restore a note under a write allowlist.")
        }
        if !allowlists.isEmpty && paths.isEmpty { throw NotesError("write_not_allowed", "The target folder could not be resolved for the write allowlist.") }
        for allowlist in allowlists {
            for path in paths { try allowlist.require(path) }
        }
        if let note {
            try ConcurrencyGuard.require(note, ifModified: arguments["if_modified"] as? String, expectRevision: arguments["expect_revision"] as? String)
            if note.summary.isShared == true {
                guard arguments["allow_shared"] as? Bool == true else {
                    throw NotesError("shared_write_refused", "The note is shared. Set allow_shared to confirm the write.")
                }
                guard engine == "native" else { throw NotesError("native_required", "Shared-note writes require MCP native mode so Notes can check write permission.") }
            }
        }
    }

    private func prependPreview(_ body: String, to before: String, document: NoteDocument, engine: String) -> String {
        guard !body.isEmpty else { return before }
        // Notes' native editor keeps the first paragraph. Automation inserts after
        // the first title, or at the very start if the document has no title.
        var line = 0
        if engine == "scripting" {
            guard let title = document.outline().first(where: { $0.level == 1 }) else {
                return body + (before.isEmpty || body.hasSuffix("\n") ? "" : "\n") + before
            }
            line = (document.text as NSString).substring(to: title.offset).utf8.lazy.filter { $0 == 10 }.count
        }
        var lines = before.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        lines.insert(body, at: min(line + 1, lines.count))
        return lines.joined(separator: "\n") + (before.hasSuffix("\n") && lines.count > line + 2 ? "\n" : "")
    }

    private func safeWrite(tool: Tool, arguments: [String: Any], note: Note?, paths: [[String]], engine: String,
                           snapshotNotes: [Note] = [],
                           finishArguments: (() -> [String: Any])? = nil,
                           action: () throws -> (WriteResult, Any?, String?)) throws -> [String: Any] {
        try checkWrite(tool: tool, arguments: arguments, note: note, paths: paths, engine: engine)
        if arguments["dry_run"] as? Bool == true {
            var clean = arguments
            for key in ["dry_run", "idempotency_key", "if_modified", "expect_revision", "write_folders"] { clean.removeValue(forKey: key) }
            var preview: [String: Any] = ["dry_run": true, "tool": tool.name, "engine": engine, "arguments": clean, "message": "No changes made."]
            if let note {
                preview["revision"] = ConcurrencyGuard.revision(note)
                preview["summary"] = try NotePresentation.object(note.summary)
                if ["append_to_note", "update_note", "prepend_to_note", "write_markdown"].contains(tool.name),
                   !note.summary.isLocked, let body = clean["body"] as? String, let document = note.document {
                    // Use exactly the Markdown shown by get_note, including paragraph spacing.
                    let before = try NotePresentation.render(note, format: "markdown", attachments: true)
                    let after: String
                    switch tool.name {
                    case "prepend_to_note": after = prependPreview(body, to: before, document: document, engine: engine)
                    case "append_to_note":
                        let separator = before.isEmpty || before.hasSuffix("\n") || body.isEmpty ? "" : "\n"
                        after = before + separator + body
                    default: after = body
                    }
                    // Count JSON escaping too. A large draft is already in the
                    // editor, so send just enough to verify both local strings.
                    if before.utf8.count + after.utf8.count + body.utf8.count <= Self.textLimit {
                        preview["preview"] = ["before": before, "after": after]
                        if try JSONSerialization.data(withJSONObject: preview).count <= Self.textLimit {
                            return try content(preview)
                        }
                    }
                    clean.removeValue(forKey: "body")
                    preview["arguments"] = clean
                    preview["preview"] = ["before_sha256": FrozenAttachmentInput.hash(Data(before.utf8)),
                                          "body_sha256": FrozenAttachmentInput.hash(Data(body.utf8))]
                }
            }
            return try content(preview)
        }
        try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var recorded = arguments
        recorded["tool"] = tool.name; recorded["engine"] = engine
        if let note { recorded["stable_id"] = note.summary.id.uuid }
        let data = try JSONSerialization.data(withJSONObject: recorded, options: [.sortedKeys])
        let journal = try WriteJournal(url: stateRoot.appendingPathComponent("journal.sqlite"))
        let begun = try journal.begin(operation: tool.name, arguments: data, idempotencyKey: arguments["idempotency_key"] as? String)
        if begun.replayed {
            if let result = begun.entry.result {
                return try content(["engine": engine, "result": NotePresentation.object(result), "replayed": true, "journalID": begun.entry.id],
                                   isError: result.outcome == .unknown || result.outcome == .rolledBack)
            }
            throw NotesError("write_outcome_unknown", "The recorded operation has an unresolved outcome.")
        }
        do {
            var snapshotIDs: [String: String] = [:]
            var targets = snapshotNotes
            if targets.isEmpty, tool.destructive, let note { targets = [note] }
            let captureNativePayloads = engine == "native" && !isolatedSample
            for note in targets {
                let payloads = captureNativePayloads && note.attachments.contains(where: { $0.kind == "drawing" })
                    ? try NativeNotesWriter().snapshotDrawingPayloads(note.summary.id.reference) : [:]
                let scanMarkupPayloads = captureNativePayloads
                    && note.attachments.contains(where: { $0.kind == "scan" || ($0.markupDataBytes ?? 0) > 0 })
                    ? try SQLiteNotesStore(refresh: true).scanMarkupPayloads(note.summary.id.reference) : [:]
                let paperBundlePayloads = captureNativePayloads
                    && note.attachments.contains(where: { $0.typeUTI.lowercased().contains("paper") })
                    ? try NativeNotesWriter().snapshotPaperBundlePayloads(note.summary.id.reference) : [:]
                let linkPayloads = captureNativePayloads && note.attachments.contains(where: {
                    $0.url != nil || ($0.synapseDataBytes ?? 0) > 0 || ($0.linkPreviewMetadataBytes ?? 0) > 0
                }) ? try NativeNotesWriter().snapshotLinkPayloads(note.summary.id.reference) : [:]
                snapshotIDs[note.summary.id.uuid] = try snapshotStore.save(
                    note, drawingPayloads: payloads, paperBundlePayloads: paperBundlePayloads,
                    linkPayloads: linkPayloads,
                    scanMarkupPayloads: scanMarkupPayloads
                ).id
            }
            if let note, let snapshotID = snapshotIDs[note.summary.id.uuid] { recorded["snapshot_id"] = snapshotID }
            if snapshotIDs.count > 1 || (note == nil && !snapshotIDs.isEmpty) { recorded["snapshot_ids"] = snapshotIDs }
            if !snapshotIDs.isEmpty {
                let snapshotArguments = try JSONSerialization.data(withJSONObject: recorded, options: [.sortedKeys])
                try journal.updateRecordedArguments(begun.entry.id, arguments: snapshotArguments)
            }
            // Snapshotting attachments can take time. Recheck the exact note we
            // backed up before handing an edit to either writer.
            if let note, arguments["expect_revision"] != nil || arguments["if_modified"] != nil ||
                Self.bodyEdits.contains(tool.name) || ["move_note", "attach_upload"].contains(tool.name) {
                let current = try reader.noteForWriteCheck(id: note.summary.id.uuid)
                try ConcurrencyGuard.require(current, ifModified: nil, expectRevision: ConcurrencyGuard.revision(note))
                try checkWrite(tool: tool, arguments: arguments, note: current, paths: paths + [current.summary.folderPath], engine: engine)
            }
            let started = Date().addingTimeInterval(-1)
            var (result, details, operationID) = try action()
            var undoMetadataChanged = false
            if let extra = finishArguments?(), !extra.isEmpty {
                recorded.merge(extra) { _, new in new }
                undoMetadataChanged = true
            }
            if tool.name == "scan_append",
               let detail = details as? [String: Any],
               let created = detail["pageAttachmentIDs"] as? [String],
               let previous = recorded["previous_page_order"] as? [String],
               !created.isEmpty {
                recorded["created_page_ids"] = created
                recorded["applied_page_order"] = previous + created
                undoMetadataChanged = true
            }
            if ["smart_folder_edit_rules", "smart_folder_edit_typed"].contains(tool.name),
               let detail = details as? [String: Any],
               let verification = detail["verification"] as? [String: Any],
               let native = verification["nativeReadback"] as? [String: Any],
               let query = native["queryJSON"] as? String, !query.isEmpty {
                recorded["query_json"] = query
                undoMetadataChanged = true
            }
            if let note,
               let current = try? reader.noteForWriteCheck(id: note.summary.id.uuid) {
                recorded["post_revision"] = ConcurrencyGuard.revision(current)
                undoMetadataChanged = true
            }
            if undoMetadataChanged {
                do {
                    let finalArguments = try JSONSerialization.data(withJSONObject: recorded, options: [.sortedKeys])
                    try journal.updateRecordedArguments(begun.entry.id, arguments: finalArguments)
                } catch {
                    let warning = "The write succeeded, but its undo metadata could not be completed."
                    result.message = [result.message, warning].compactMap { $0 }.joined(separator: " ")
                }
            }
            result.journalID = begun.entry.id
            if arguments["wait_sync"] as? Bool == true, result.outcome == .verified,
               let noteID = result.noteID?.uuid, !noteID.isEmpty {
                let timeout = (arguments["sync_timeout"] as? NSNumber)?.doubleValue ?? 30
                result.syncPending = !((try? syncWaiter?(noteID, started, timeout)) ?? false)
            }
            let outcome = JournalOutcome(rawValue: result.outcome.rawValue) ?? .failed
            let identity = result.noteID.flatMap { $0.uuid.isEmpty ? $0.coreDataID : $0.uuid } ?? result.folderID
            try journal.finish(begun.entry.id, outcome: outcome, noteID: identity, result: result, message: result.message)
            var value: [String: Any] = ["engine": engine, "result": try NotePresentation.object(result)]
            if let operationID { value["operationID"] = operationID }
            value["journalID"] = begun.entry.id
            let isError = result.outcome == .unknown || result.outcome == .rolledBack
            if let report = details as? SyncReport {
                return try syncContent(report, key: "details", response: value, isError: isError)
            }
            if let details { value["details"] = details }
            return try content(value, isError: isError)
        } catch {
            try? journal.finish(begun.entry.id, outcome: .failed, message: String(describing: error))
            throw error
        }
    }

    private func writePaths(tool: Tool, arguments: [String: Any], note: Note?) throws -> [[String]] {
        if let note {
            var values = [note.summary.folderPath]
            if let folder = arguments["folder"] as? String { values += try folderPaths(folder) }
            return values
        }
        if tool.name == "create_note", let folder = arguments["folder"] as? String { return try folderPaths(folder) }
        if ["create_folder", "rename_folder", "delete_folder"].contains(tool.name) {
            var values: [[String]] = []
            if let ref = arguments["ref"] as? String { values += try folderPaths(ref) }
            if let parent = arguments["parent"] as? String { values += try folderPaths(parent) }
            if tool.name == "create_folder" {
                let parent = (arguments["parent"] as? String).map { $0.split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces) } } ?? []
                values.append(parent + [arguments["name"] as! String])
            }
            return values
        }
        return []
    }

    private func folderPaths(_ ref: String) throws -> [[String]] {
        [try folder(ref).path]
    }

    private func folder(_ ref: String) throws -> Folder {
        let matches = try reader.folders(account: nil).filter { $0.id == ref || $0.coreDataID == ref || $0.name == ref || $0.path.joined(separator: " > ") == ref }
        guard matches.count == 1 else { throw NotesError(matches.isEmpty ? "folder_not_found" : "ambiguous_folder", "Folder must resolve uniquely.") }
        return matches[0]
    }

    private func saveAttachment(ref: String, attachmentID: String, output: String) throws -> [String: Any] {
        let attachment = try reader.attachments(ref).first { $0.id == attachmentID }
        guard let attachment else { throw NotesError("attachment_not_found", "The attachment was not found.") }
        guard let path = attachment.filePath else { throw NotesError("attachment_unavailable", "The attachment original is not available on disk.") }
        let source = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let target = URL(fileURLWithPath: output).standardizedFileURL
        guard !FileManager.default.fileExists(atPath: target.path) else { throw NotesError("file_exists", "Refusing to replace an existing file.") }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: target)
        return ["attachment_id": attachmentID, "path": target.path, "bytes": (try Data(contentsOf: target)).count]
    }

    private func readResource(_ params: [String: Any]) throws -> [String: Any] {
        guard let uri = params["uri"] as? String else { throw NotesError("invalid_resource", "uri is required.") }
        if uri == NotesSkill.uri { return ["contents": [["uri": uri, "mimeType": "text/markdown", "text": NotesSkill.markdown]]] }
        if uri == MCPProtocol.widgetURI {
            return ["contents": [["uri": uri, "mimeType": MCPProtocol.appsMIMEType,
                                   "text": NotesMCPWidget.html, "_meta": NotesMCPWidget.contentMetadata]]]
        }
        if uri == "notes://folders" {
            let text = String(decoding: try NotePresentation.json(reader.folders(account: nil)), as: UTF8.self)
            return ["contents": [["uri": uri, "mimeType": "application/json", "text": text]]]
        }
        if uri.hasPrefix("notes://attachment/") { return try attachmentResource(uri) }
        guard uri.hasPrefix("notes://note/") else { throw NotesError("resource_not_found", "Unknown Notes resource.") }
        let ref = String(uri.dropFirst("notes://note/".count)).removingPercentEncoding ?? ""
        let text = String(decoding: try NotePresentation.json(reader.note(ref)), as: UTF8.self)
        return ["contents": [["uri": uri, "mimeType": "application/json", "text": text]]]
    }

    private func getPrompt(_ params: [String: Any]) throws -> [String: Any] {
        guard let name = params["name"] as? String else { throw NotesError("invalid_prompt", "name is required.") }
        let arguments = params["arguments"] as? [String: Any] ?? [:]
        switch name {
        case "find_note":
            guard let query = arguments["query"] as? String else { throw NotesError("invalid_prompt", "query is required.") }
            return ["description": "Find and summarize matching notes", "messages": [["role": "user", "content": ["type": "text", "text": "Use search_notes for \"\(query)\". Summarize only the matching Notes content and cite note titles."]]]]
        case "weekly_review":
            return ["description": "Review recent notes", "messages": [["role": "user", "content": ["type": "text", "text": "Use list_notes with since=7d. Group the results by topic and list unresolved checklist items."]]]]
        default: throw NotesError("prompt_not_found", "Unknown prompt.")
        }
    }

    public func run(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) {
        guard Thread.isMainThread else {
            runBlocking(input: input, output: output)
            return
        }
        let stopped = DispatchSemaphore(value: 0)
        DispatchQueue(label: "notescli.mcp.input", qos: .userInitiated).async { [self] in
            defer { stopped.signal() }
            runBlocking(input: input, output: output)
        }
        MCPRunLoopWaiter.wait(for: stopped)
    }

    private func runBlocking(input: FileHandle, output: FileHandle) {
        let connection = makeConnection()
        let writer = MCPOutputWriter(output)
        let queue = DispatchQueue(label: "notescli.mcp.requests", qos: .userInitiated, attributes: .concurrent)
        let group = DispatchGroup()

        func submit(_ line: Data) {
            guard !line.isEmpty else { return }
            let value: Any
            do {
                value = try JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed])
            } catch {
                writer.send(self.error(id: NSNull(), code: -32700, message: "Parse error"))
                return
            }
            guard let request = value as? [String: Any] else {
                writer.send(self.error(id: NSNull(), code: -32600, message: "Invalid request"))
                return
            }
            let id = request["id"] ?? NSNull()
            guard request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String,
                  request["id"] == nil || MCPProtocol.isValidRequestID(id),
                  request["params"] == nil || request["params"] is [String: Any] else {
                writer.send(self.handle(request, connection: connection))
                return
            }
            let params = request["params"] as? [String: Any] ?? [:]
            if request["id"] == nil {
                _ = self.handle(request, connection: connection)
                return
            }
            guard let cancellation = connection.reserve(id) else {
                writer.send(self.error(id: id, code: -32600, message: "This request id is already running"))
                return
            }
            let prepared = MCPPreparedRequest(id: id, method: method, params: params, cancellation: cancellation)
            group.enter()
            queue.async { [self] in
                let response = handleReserved(id: prepared.id, method: prepared.method, params: prepared.params,
                                              connection: connection, cancellation: prepared.cancellation)
                writer.send(response)
                connection.release(prepared.id, cancellation: prepared.cancellation)
                group.leave()
            }
        }

        var buffer = Data()
        var discardingOversizedLine = false
        while true {
            let chunk = input.availableData
            if chunk.isEmpty { break }
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let newline = chunk[start...].firstIndex(of: 0x0a)
                let end = newline ?? chunk.endIndex
                let segment = chunk[start..<end]
                if !discardingOversizedLine {
                    if buffer.count + segment.count > Self.maximumStdioLineBytes {
                        buffer.removeAll(keepingCapacity: false)
                        discardingOversizedLine = true
                        writer.send(self.error(id: NSNull(), code: -32600, message: "Request exceeds the 4 MiB stdio limit"))
                    } else {
                        buffer.append(contentsOf: segment)
                    }
                }
                guard let newline else { break }
                if !discardingOversizedLine {
                    if buffer.last == 0x0d { buffer.removeLast() }
                    submit(buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
                discardingOversizedLine = false
                start = chunk.index(after: newline)
            }
        }
        if !discardingOversizedLine, !buffer.isEmpty { submit(buffer) }
        group.wait()
        tasks.drain()
    }

    package func finishBackgroundTools() {
        guard Thread.isMainThread else { tasks.drain(); return }
        let stopped = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { [tasks] in tasks.drain(); stopped.signal() }
        MCPRunLoopWaiter.wait(for: stopped)
    }
}
