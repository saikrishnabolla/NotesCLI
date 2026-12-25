import Foundation
import NotesCore

public protocol LosslessAttachmentWriting: NotesWriting {
    var supportsLosslessAttachmentRoundTrip: Bool { get }
}

public protocol MarkdownAssetResolvingWriting: NotesWriting {
    func resolvingMarkdownAssets(relativeTo directory: URL) -> any NotesWriting
    func resolvingMarkdownAssets(relativeTo directory: URL, reviewedNote: Note) -> any NotesWriting
}

public extension MarkdownAssetResolvingWriting {
    func resolvingMarkdownAssets(relativeTo directory: URL, reviewedNote: Note) -> any NotesWriting {
        resolvingMarkdownAssets(relativeTo: directory)
    }
}

public struct SyncOptions: Sendable {
    public var directory: URL
    public var folder: String
    public var propagateDeletes: Bool
    public var dryRun: Bool
    public var expectedRoot: Folder?

    public init(directory: URL, folder: String, propagateDeletes: Bool = false, dryRun: Bool = false, expectedRoot: Folder? = nil) {
        self.directory = directory; self.folder = folder
        self.propagateDeletes = propagateDeletes; self.dryRun = dryRun
        self.expectedRoot = expectedRoot
    }
}

public struct SyncAction: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case createLocal, createNote, updateLocal, updateNote, rename, move, restore, deleteLocal, deleteNote, conflict, skip }
    public var kind: Kind
    public var noteID: String?
    public var path: String?
    public var message: String
    public init(_ kind: Kind, noteID: String? = nil, path: String? = nil, message: String) {
        self.kind = kind; self.noteID = noteID; self.path = path; self.message = message
    }
}

public struct SyncReport: Codable, Equatable, Sendable {
    public var actions: [SyncAction]
    public var conflicts: Int
    public var refusedAttachments: Int
    public init(actions: [SyncAction] = [], conflicts: Int = 0, refusedAttachments: Int = 0) {
        self.actions = actions; self.conflicts = conflicts; self.refusedAttachments = refusedAttachments
    }
}

private struct SyncState: Codable {
    struct PendingOperation: Codable, Equatable {
        enum Kind: String, Codable { case folderCreate, update, rename, move, delete }
        var kind: Kind
        var noteID: String?
        var expected: String
    }
    struct Entry: Codable, Equatable {
        struct SubmittedName: Codable, Equatable {
            var filename: String
            var headerTitle: String
        }
        var path: String
        var hash: String
        var base: String
        var title: String
        var folder: [String]
        var modified: Date?
        var conflicted: Bool?
        var pendingCreate: Bool?
        var replacedID: String?
        var sourceHash: String?
        var needsIDRepair: Bool?
        var needsFileRefresh: Bool?
        var submittedName: SubmittedName?
        var noteRevision: String?
    }
    var version = 1
    var rootFolder: String
    var accountID: String? = nil
    var rootFolderID: String? = nil
    var entries: [String: Entry]
    var pending: [PendingOperation]? = nil
}

private struct LocalNote {
    var url: URL
    var relativePath: String
    var markdown: MarkdownFile
    let source: String

    init(url: URL, relativePath: String) throws {
        source = try InputFile.readRegularText(url, kind: "Markdown file")
        let parsed = MarkdownFile.parseWithIDCheck(source, fallbackTitle: url.deletingPathExtension().lastPathComponent)
        guard !parsed.duplicateID else { throw NotesSyncError.invalidState("Duplicate notes-id fields in \(relativePath).") }
        self.url = url; self.relativePath = relativePath; self.markdown = parsed.file
    }

    func requireCurrent() throws {
        guard let current = try? InputFile.readRegularText(url, kind: "Markdown file"), current.utf8.elementsEqual(source.utf8) else {
            throw NotesError("stale_file", "\(relativePath) changed during sync. Check both copies before continuing.")
        }
    }
}

// Keep filenames distinct even on case-insensitive volumes. Reserve every proposed
// path during the pass, including in dry runs where no file exists on disk yet.
private struct SyncPaths {
    private var taken: Set<String>

    static func key(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    init(local: [LocalNote], history: [String: SyncState.Entry]) throws {
        let tracked = Set(history.values.map { Self.key($0.path) })
        guard tracked.count == history.count else { throw NotesSyncError.invalidState("Two notes share a path in the sync history.") }
        taken = Set(local.map { Self.key($0.relativePath) })
        guard taken.count == local.count else { throw NotesSyncError.invalidState("Two Markdown files have the same name apart from case.") }
        taken.formUnion(tracked)
    }

    mutating func reserve(title: String, folder: [String], id: String, replacing old: String? = nil) -> String {
        let parts = folder.map { SafePath.component($0) }, stem = SafePath.component(title)
        let unique = stem + "--" + SafePath.component(id, limit: 24)
        var attempt = 0
        while true {
            let name = attempt == 0 ? stem : unique + (attempt == 1 ? "" : "-\(attempt)")
            let path = (parts + [name + ".md"]).joined(separator: "/")
            let key = Self.key(path)
            if let old, Self.key(old) == key { return old }
            if taken.insert(key).inserted { return path }
            attempt += 1
        }
    }
}

private struct SyncFolders {
    let root: Folder
    var byPath: [[String]: String] = [:]
    let foreignIDs: Set<String>

    init(_ folders: [Folder], root: Folder) throws {
        guard !root.id.isEmpty, !root.accountID.isEmpty, !root.path.isEmpty, !root.isSmartFolder, !root.isRecentlyDeleted else {
            throw NotesSyncError.invalidState("Choose an active Notes folder with a known account.")
        }
        self.root = root
        let other = folders.filter { $0.accountID != root.accountID }
        foreignIDs = Set(other.map(\.id) + other.compactMap(\.coreDataID))
        for folder in folders where folder.accountID == root.accountID && folder.path.starts(with: root.path) {
            let id = folder.coreDataID ?? folder.id
            guard !id.isEmpty, !foreignIDs.contains(id), byPath[folder.path] == nil else {
                throw NotesSyncError.invalidState("Sync folder is ambiguous: \(folder.path.joined(separator: " > "))")
            }
            byPath[folder.path] = id
        }
    }
}

public final class MarkdownSync {
    private let reader: any NotesReading
    private let writer: (any NotesWriting)?
    private let fileManager: FileManager
    private let checkRoot: ((Folder) throws -> Void)?
    private let checkWrite: ((Note) throws -> Void)?

    public init(reader: any NotesReading, writer: (any NotesWriting)?, fileManager: FileManager = .default,
                checkRoot: ((Folder) throws -> Void)? = nil,
                checkWrite: ((Note) throws -> Void)? = nil) {
        self.reader = reader; self.writer = writer; self.fileManager = fileManager
        self.checkRoot = checkRoot
        self.checkWrite = checkWrite
    }

    public static func syncedFolder(at directory: URL) -> String? {
        guard let url = try? SafePath.child(".notescli-sync.json", of: directory) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url), let state = try? decoder.decode(SyncState.self, from: data) else { return nil }
        return state.rootFolder
    }

    public func run(_ options: SyncOptions) throws -> SyncReport {
        let root = options.directory.standardizedFileURL.resolvingSymlinksInPath()
        let stateURL = try SafePath.child(".notescli-sync.json", of: root)
        var state = try loadState(stateURL, folder: options.folder)
        let folders = try reader.folders(account: nil)
        let rootFolder = try resolveRoot(options.folder, in: folders)
        try checkRoot?(rootFolder)
        if let expected = options.expectedRoot,
           expected.id != rootFolder.id || expected.accountID != rootFolder.accountID || expected.path != rootFolder.path {
            throw NotesError("stale_folder", "The sync folder changed. Check the account and folder again.")
        }
        if let id = state.rootFolderID, id != rootFolder.id {
            throw NotesSyncError.invalidState("This directory was synced with a different Notes folder.")
        }
        if let accountID = state.accountID, accountID != rootFolder.accountID {
            throw NotesSyncError.invalidState("This directory was synced with a different Notes account.")
        }
        // Older runs could record notes from both accounts under the same folder path.
        let sharedLegacyPath = state.accountID == nil && folders.contains {
            $0.accountID != rootFolder.accountID && $0.path == rootFolder.path
        }
        var knownFolders = try SyncFolders(folders, root: rootFolder)
        let remoteSummaries = try reader.notes(NoteQuery(account: rootFolder.accountID)).filter {
            !$0.isDeleted && $0.accountID == rootFolder.accountID && $0.folderPath.starts(with: rootFolder.path)
        }
        var remoteByID: [String: NoteSummary] = [:]
        for summary in remoteSummaries {
            guard !summary.id.uuid.isEmpty, remoteByID.updateValue(summary, forKey: summary.id.uuid) == nil else {
                throw NotesSyncError.invalidState("A note in the sync folder has a missing or duplicate ID.")
            }
        }
        let local = try scan(root)
        var paths = try SyncPaths(local: local, history: state.entries)
        var localByID: [String: LocalNote] = [:], localByPath: [String: LocalNote] = [:]
        for item in local {
            localByPath[item.relativePath] = item
            if let id = item.markdown.noteID, localByID.updateValue(item, forKey: id) != nil {
                throw NotesSyncError.invalidState("Two Markdown files contain the same notes-id.")
            }
        }

        // Validate every tracked path before repairing IDs or applying any changes.
        var oldEntries = state.entries
        for (id, entry) in state.entries {
            var atPath = localByPath[entry.path]
            if atPath == nil, localByID[id] == nil {
                let url = try SafePath.child(entry.path, of: root)
                if fileManager.fileExists(atPath: url.path) { atPath = try LocalNote(url: url, relativePath: entry.path) }
            }
            var stableID = id
            if remoteByID[id] == nil {
                let resolved = try storedSummary(id, accountID: rootFolder.accountID)
                if let resolved, !resolved.id.uuid.isEmpty, remoteByID[resolved.id.uuid] != nil {
                    stableID = resolved.id.uuid
                } else if let resolved, !resolved.isDeleted {
                    throw NotesSyncError.invalidState("The note for \(entry.path) is outside the selected folder. Check both copies.")
                } else if entry.pendingCreate == true, id.hasPrefix("pending:") {
                    let candidates = remoteSummaries.filter {
                        $0.title == entry.title && relativeFolder($0, rootFolder: rootFolder) == entry.folder
                    }
                    if candidates.count == 1, let candidate = candidates.first, !candidate.isLocked,
                       let note = try? reader.note(candidate.id.reference), note.document != nil,
                       note.summary.accountID == rootFolder.accountID, StableHash.hex(markdown(note)) == entry.hash {
                        stableID = candidate.id.uuid
                    }
                } else if resolved == nil, sharedLegacyPath, localByID[id] != nil || atPath != nil {
                    throw NotesSyncError.invalidState("Cannot verify which account owns \(entry.path) in the old sync history.")
                }
            }
            if let explicitID = atPath?.markdown.noteID, explicitID != id && explicitID != stableID && explicitID != entry.replacedID {
                throw NotesSyncError.invalidState("The notes-id in \(entry.path) does not match its sync history.")
            }
            if let atPath, atPath.markdown.noteID == nil, localByID[id] == nil, localByID[stableID] == nil,
               entry.needsIDRepair != true, StableHash.hex(atPath.markdown.body) != entry.hash {
                throw NotesSyncError.invalidState("The notes-id is missing from \(entry.path) and the text changed. Check both copies.")
            }
            if stableID != id {
                guard oldEntries[stableID] == nil, localByID[id] == nil || localByID[stableID] == nil else {
                    throw NotesSyncError.invalidState("Two files would sync to the same note.")
                }
                oldEntries.removeValue(forKey: id); oldEntries[stableID] = entry
                localByID[stableID] = localByID.removeValue(forKey: id) ?? localByID[stableID] ?? atPath
            } else if localByID[id] == nil { localByID[id] = atPath }
            if entry.pendingCreate == true, let remote = remoteByID[stableID] {
                guard remote.title == entry.title, relativeFolder(remote, rootFolder: rootFolder) == entry.folder,
                      !remote.isLocked, let note = try? reader.note(remote.id.reference), note.document != nil,
                      note.summary.accountID == rootFolder.accountID, StableHash.hex(markdown(note)) == entry.hash else {
                    throw NotesSyncError.writeUnknown("The previous creation of \(entry.path) could not be confirmed. Check both copies.")
                }
                oldEntries[stableID]?.pendingCreate = nil
            }
        }
        for (id, file) in localByID where remoteByID[id] != nil && oldEntries[id] == nil {
            throw NotesSyncError.invalidState("\(file.relativePath) already identifies a note in this folder but has no sync history. Check both copies.")
        }
        state.accountID = rootFolder.accountID
        state.rootFolderID = rootFolder.id
        if !options.dryRun { try fileManager.createPrivateDirectory(at: root) }
        try reconcilePending(&state, stateURL: stateURL, folders: knownFolders, dryRun: options.dryRun)
        state.entries = oldEntries
        // If a later file fails, retain the history for earlier, completed
        // changes. Otherwise a successful export can look like an unrelated file.
        var completed = false
        defer {
            if !completed, !options.dryRun, state.entries != oldEntries {
                try? saveState(state, to: stateURL)
            }
        }
        var report = SyncReport(), handledLocal: Set<String> = [], handledRemote: Set<String> = []
        let lossless = (writer as? any LosslessAttachmentWriting)?.supportsLosslessAttachmentRoundTrip == true

        for (id, previous) in oldEntries.sorted(by: { $0.key < $1.key }) {
            let remote = remoteByID[id]
            let localNote = localByID[id]
            if remote != nil { handledRemote.insert(id) }
            if let localNote { handledLocal.insert(localNote.relativePath) }

            if remote == nil && localNote == nil {
                state.entries.removeValue(forKey: id)
                continue
            }
            if remote == nil, previous.pendingCreate == true {
                report.actions.append(.init(.skip, noteID: id, path: localNote?.relativePath,
                                            message: "A prior create had no verified outcome. No retry was made."))
                continue
            }
            if let localNote, Diff3.hasConflictMarkers(localNote.markdown.body, resolving: previous.conflicted == true) {
                report.conflicts += 1
                report.actions.append(.init(.conflict, noteID: id, path: localNote.relativePath,
                                            message: "Resolve the existing conflict markers before syncing."))
                continue
            }
            if remote == nil, let localNote {
                if previous.conflicted == true {
                    report.conflicts += 1
                    report.actions.append(.init(.conflict, noteID: id, path: localNote.relativePath, message: "The Notes copy disappeared during a conflict. Review the file before restoring it."))
                    continue
                }
                if options.propagateDeletes {
                    // Older histories recorded only the body. A custom header may be the only copy of an edit.
                    let unchanged = previous.sourceHash.map { SingleFileSync.sourceSHA256(localNote.source) == $0 }
                        ?? localNote.source.utf8.elementsEqual(MarkdownFile(noteID: id, title: previous.title, modified: previous.modified, body: previous.base).rendered().utf8)
                    if previous.needsFileRefresh == true || !unchanged || localNote.relativePath != previous.path || StableHash.hex(localNote.markdown.body) != previous.hash {
                        report.conflicts += 1
                        report.actions.append(.init(.conflict, noteID: id, path: localNote.relativePath, message: "Notes deleted the note, but the file changed. Keep the file for review."))
                        continue
                    }
                    report.actions.append(.init(.deleteLocal, noteID: id, path: localNote.relativePath, message: "Delete local file because the Notes copy was deleted."))
                    if !options.dryRun {
                        try localNote.requireCurrent()
                        try fileManager.removeItem(at: localNote.url)
                        state.entries.removeValue(forKey: id)
                    }
                } else {
                    report.actions.append(.init(.restore, noteID: id, path: localNote.relativePath, message: "Recreate the missing Notes copy."))
                    let folder = try ensureFolder(for: localNote.relativePath, report: &report, known: &knownFolders, state: &state, stateURL: stateURL, dryRun: options.dryRun)
                    if !options.dryRun {
                        try createNote(from: localNote, folder: folder.id, replacing: id, state: &state, stateURL: stateURL)
                    }
                }
                continue
            }
            guard let remote else { continue }
            guard let remoteNote = try readableNote(remote, report: &report) else { continue }
            if hasUnsupportedAttachments(remoteNote, summary: remote, lossless: lossless) {
                report.refusedAttachments += 1
                report.actions.append(.init(.skip, noteID: id, path: localNote?.relativePath, message: "Refused: attachments cannot be round-tripped losslessly."))
                continue
            }
            let reference = "id:" + id
            let remoteBody = markdown(remoteNote)
            if localNote == nil {
                if options.propagateDeletes {
                    if previous.conflicted == true || previous.needsFileRefresh == true || remote.title != previous.title || relativeFolder(remote, rootFolder: rootFolder) != previous.folder ||
                        StableHash.hex(remoteBody) != previous.hash || previous.noteRevision != deletionRevision(remoteNote) {
                        report.conflicts += 1
                        report.actions.append(.init(.conflict, noteID: id, path: previous.path, message: "The file was deleted, but sync cannot confirm the note is unchanged. Keep the note for review."))
                        continue
                    }
                    report.actions.append(.init(.deleteNote, noteID: id, path: previous.path, message: "Move the Notes copy to Recently Deleted because the local file was deleted."))
                    try requireCurrentNote(remoteNote, dryRun: options.dryRun)
                    if !options.dryRun {
                        let missing = try SafePath.child(previous.path, of: root)
                        guard !fileManager.fileExists(atPath: missing.path) else { throw NotesError("stale_file", "The missing file reappeared during sync.") }
                        try verify(requireWriter().deleteNote(reference), action: "delete note", pending: .init(kind: .delete, noteID: id, expected: ""), state: &state, stateURL: stateURL)
                        state.entries.removeValue(forKey: id)
                    }
                } else {
                    let path = previous.path
                    report.actions.append(.init(.restore, noteID: id, path: path, message: "Restore the missing local file."))
                    if !options.dryRun {
                        let file = MarkdownFile(noteID: id, title: remote.title, modified: remote.modified, body: remoteBody)
                        let hash = try write(file, to: SafePath.child(path, of: root))
                        state.entries[id] = entry(file: file, path: path, folder: relativeFolder(remote, rootFolder: rootFolder), sourceHash: hash, note: remoteNote)
                    }
                }
                continue
            }
            guard let localNote else { continue }
            let localHash = StableHash.hex(localNote.markdown.body), remoteHash = StableHash.hex(remoteBody)
            let localFolder = relativeFolder(localNote.relativePath)
            let localMoved = localFolder != relativeFolder(previous.path)
            // After a filename-only rename, the file header can still have its old
            // title until the Notes write is confirmed. Track both inputs separately.
            let lastName = previous.submittedName?.filename ?? (previous.path as NSString).lastPathComponent
            let lastHeader = previous.submittedName?.headerTitle ?? previous.title
            let localTitle: String
            if localNote.markdown.title != lastHeader { localTitle = localNote.markdown.title }
            else if localNote.url.lastPathComponent != lastName { localTitle = localNote.url.deletingPathExtension().lastPathComponent }
            else { localTitle = previous.title }
            let localRenamed = localTitle != previous.title
            let remoteFolder = relativeFolder(remote, rootFolder: rootFolder)
            let remoteMoved = remoteFolder != previous.folder, remoteRenamed = remote.title != previous.title
            let localChanged = localHash != previous.hash
            let remoteChanged = remoteHash != previous.hash

            if (localRenamed && remoteRenamed && localTitle != remote.title) || (localMoved && remoteMoved && localFolder != remoteFolder) {
                report.conflicts += 1
                report.actions.append(.init(.conflict, noteID: id, path: localNote.relativePath,
                                            message: "The two copies have different new names or folders. Choose the same name and folder before syncing."))
                continue
            }
            guard localChanged || remoteChanged || localMoved || localRenamed || remoteMoved || remoteRenamed || previous.needsFileRefresh == true ||
                    localNote.markdown.noteID != id || previous.conflicted == true || localNote.relativePath != previous.path else {
                // Upgrade old histories only while both copies are present.
                if previous.noteRevision == nil { state.entries[id]?.noteRevision = deletionRevision(remoteNote) }
                continue
            }

            let merged = Diff3.merge(base: previous.base, local: localNote.markdown.body, remote: remoteBody)
            if merged.hadConflicts {
                report.conflicts += 1
                report.actions.append(.init(.conflict, noteID: id, path: localNote.relativePath,
                                            message: options.dryRun ? "Both copies changed the same lines. Sync would mark the conflict in the file." : "Both copies changed the same lines. Resolve the conflict markers in the file."))
                if !options.dryRun {
                    var conflict = localNote.markdown
                    conflict.noteID = id; conflict.body = merged.text
                    var history = previous
                    history.sourceHash = try write(conflict, to: localNote.url, replacing: localNote)
                    history.hash = remoteHash; history.base = remoteBody; history.conflicted = true
                    state.entries[id] = history
                }
                continue
            }

            // Resolve the title, folder and text independently. A text edit must
            // not silently reverse a move or rename made on the other side.
            let title = localRenamed ? localTitle : remote.title
            let folder = localMoved ? localFolder : remoteFolder
            let updateBody = merged.text != remoteBody
            let updateNote = updateBody || title != remote.title || folder != remoteFolder
            let moveFile = (remoteMoved && !localMoved) || (remoteRenamed && !localRenamed)
            let path = moveFile ? paths.reserve(title: title, folder: folder, id: id, replacing: localNote.relativePath) : localNote.relativePath
            let message: String
            if localNote.markdown.body == remoteBody && (previous.needsFileRefresh == true || (localChanged && remoteChanged)) {
                message = "Both copies already contain the same body; reconcile metadata only."
            } else if localChanged && remoteChanged {
                message = "Merge non-overlapping edits into both copies."
            } else { message = updateNote ? "Apply the local Markdown changes to Notes." : "Apply the Notes changes to the local Markdown file." }
            report.actions.append(.init(updateNote ? .updateNote : .updateLocal, noteID: id, path: path, message: message))
            if updateNote { try requireCurrentNote(remoteNote, dryRun: options.dryRun) }
            try localNote.requireCurrent()
            let target = try SafePath.child(path, of: root)
            let destination = try folder != remoteFolder
                ? ensureFolder(for: localNote.relativePath, report: &report, known: &knownFolders, state: &state, stateURL: stateURL, dryRun: options.dryRun)
                : nil
            if options.dryRun { continue }
            if destination != nil {
                try localNote.requireCurrent()
                try requireCurrentNote(remoteNote, dryRun: false)
            }
            if updateBody {
                let result = try markdownWriter(for: localNote.url, reviewedNote: remoteNote).replaceBody(reference, markdown: merged.text)
                // Save the submitted file before verify records an uncertain write.
                // Once Notes confirms it, a later undo must count as a new edit.
                if result.outcome != .rolledBack {
                    state.entries[id]?.base = localNote.markdown.body
                    state.entries[id]?.hash = localHash
                    state.entries[id]?.needsFileRefresh = true
                }
                try verify(result, action: "update note", pending: .init(kind: .update, noteID: id, expected: StableHash.hex(merged.text)), state: &state, stateURL: stateURL)
            }
            if title != remote.title {
                try localNote.requireCurrent()
                let result = try requireWriter().renameNote(reference, title: title)
                if result.outcome != .rolledBack {
                    state.entries[id]?.title = title
                    state.entries[id]?.submittedName = .init(filename: localNote.url.lastPathComponent, headerTitle: localNote.markdown.title)
                    state.entries[id]?.needsFileRefresh = true
                }
                try verify(result, action: "rename note", pending: .init(kind: .rename, noteID: id, expected: title), state: &state, stateURL: stateURL)
            }
            if let destination {
                try localNote.requireCurrent()
                let result = try requireWriter().moveNote(reference, toFolder: destination.id)
                if result.outcome != .rolledBack {
                    state.entries[id]?.path = localNote.relativePath
                    state.entries[id]?.folder = folder
                    state.entries[id]?.needsFileRefresh = true
                }
                try verify(result, action: "move note", pending: .init(kind: .move, noteID: id, expected: destination.path), state: &state, stateURL: stateURL)
            }
            let file = MarkdownFile(noteID: id, title: title, modified: updateNote ? Date() : remote.modified, body: merged.text)
            let hash = try write(file, to: target, replacing: localNote)
            let saved = updateNote ? try? reader.noteForWriteCheck(id: id) : remoteNote
            state.entries[id] = entry(file: file, path: path, folder: folder, sourceHash: hash, note: saved)
        }

        for summary in remoteSummaries where !handledRemote.contains(summary.id.uuid) {
            guard let note = try readableNote(summary, report: &report) else { continue }
            if hasUnsupportedAttachments(note, summary: summary, lossless: lossless) {
                report.refusedAttachments += 1
                report.actions.append(.init(.skip, noteID: summary.id.uuid, message: "Refused: attachments cannot be round-tripped losslessly."))
                continue
            }
            let path = paths.reserve(title: summary.title, folder: relativeFolder(summary, rootFolder: rootFolder), id: summary.id.uuid)
            report.actions.append(.init(.createLocal, noteID: summary.id.uuid, path: path, message: "Create a Markdown file for the Notes copy."))
            if !options.dryRun {
                let file = MarkdownFile(noteID: summary.id.uuid, title: summary.title, modified: summary.modified, body: markdown(note))
                let hash = try write(file, to: SafePath.child(path, of: root))
                state.entries[summary.id.uuid] = entry(file: file, path: path, folder: relativeFolder(summary, rootFolder: rootFolder), sourceHash: hash, note: note)
            }
        }

        for item in local where item.markdown.noteID == nil && !handledLocal.contains(item.relativePath) {
            if Diff3.hasConflictMarkers(item.markdown.body, resolving: false) {
                report.conflicts += 1
                report.actions.append(.init(.conflict, path: item.relativePath, message: "Resolve the conflict markers before creating a note."))
                continue
            }
            report.actions.append(.init(.createNote, path: item.relativePath, message: "Create a Notes copy for the new Markdown file."))
            let folder = try ensureFolder(for: item.relativePath, report: &report, known: &knownFolders, state: &state, stateURL: stateURL, dryRun: options.dryRun)
            if !options.dryRun {
                try createNote(from: item, folder: folder.id, replacing: nil, state: &state, stateURL: stateURL)
            }
        }

        if !options.dryRun { try saveState(state, to: stateURL) }
        completed = true
        return report
    }

    private func resolveRoot(_ reference: String, in folders: [Folder]) throws -> Folder {
        let matches = folders.filter {
            $0.id == reference || $0.coreDataID == reference || $0.name == reference || $0.path.joined(separator: " > ") == reference
        }
        guard matches.count == 1 else {
            throw NotesSyncError.invalidState(matches.isEmpty ? "Sync folder not found: \(reference)" : "Sync folder is ambiguous: \(reference)")
        }
        return matches[0]
    }

    private func storedSummary(_ id: String, accountID: String) throws -> NoteSummary? {
        let reference = "id:" + id
        do {
            let summary: NoteSummary
            do { summary = try reader.summary(reference) }
            catch let error as NotesError where error.code == "limited_read_unsupported" {
                summary = try reader.note(reference).summary
            }
            guard summary.accountID == accountID else {
                throw NotesSyncError.invalidState("The sync history includes a note from another account: \(id).")
            }
            return summary
        } catch let error as NotesError where error.code == "note_not_found" { return nil }
    }

    private func loadState(_ url: URL, folder: String) throws -> SyncState {
        guard fileManager.fileExists(atPath: url.path) else { return SyncState(rootFolder: folder, entries: [:]) }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let state = try decoder.decode(SyncState.self, from: Data(contentsOf: url))
        guard state.rootFolder == folder else { throw NotesSyncError.invalidState("This directory is already synced with \(state.rootFolder).") }
        return state
    }

    private func saveState(_ state: SyncState, to url: URL) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: url, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func scan(_ root: URL) throws -> [LocalNote] {
        guard fileManager.fileExists(atPath: root.path) else { return [] }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        var failure: Error?
        guard let enumerator = fileManager.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles], errorHandler: { _, error in
            failure = error
            return false
        }) else { throw NotesSyncError.invalidState("Could not read the sync directory.") }
        var notes: [LocalNote] = []
        for case let url as URL in enumerator where url.pathExtension.lowercased() == "md" && !url.lastPathComponent.contains(".conflict-") {
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isSymbolicLink != true else { throw NotesSyncError.invalidPath(url.path) }
            guard values.isRegularFile == true else { continue }
            let resolved = url.resolvingSymlinksInPath()
            let rootComponents = root.resolvingSymlinksInPath().pathComponents
            let components = resolved.pathComponents
            guard components.starts(with: rootComponents) else { throw NotesSyncError.invalidPath(url.path) }
            let relative = components.dropFirst(rootComponents.count).joined(separator: "/")
            notes.append(try LocalNote(url: resolved, relativePath: relative))
        }
        if let failure { throw failure }
        return notes.sorted { $0.relativePath < $1.relativePath }
    }

    private func write(_ file: MarkdownFile, to url: URL, replacing original: LocalNote? = nil) throws -> String {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let source = file.rendered(preservingHeaderFrom: original?.source)
        let data = Data(source.utf8)
        try original?.requireCurrent()
        if let original, original.url.standardizedFileURL.path == url.standardizedFileURL.path {
            try data.write(to: original.url, options: .atomic)
        } else {
            try data.write(to: url, options: .withoutOverwriting)
            if let original {
                try original.requireCurrent()
                try fileManager.removeItem(at: original.url)
            }
        }
        return SingleFileSync.sourceSHA256(source)
    }

    private func markdown(_ note: Note) -> String { note.document.map { NoteRenderer.markdown($0, attachments: note.attachments) } ?? "" }
    private func deletionRevision(_ note: Note) -> String {
        // Pins, formatting and attachments can change without changing Markdown.
        // Opening a note and an iCloud acknowledgement are not user edits.
        var content = note
        content.summary.lastOpened = nil
        content.summary.syncState = nil
        content.summary.displayOrder = nil
        return NoteRevision.value(content)
    }

    private func entry(file: MarkdownFile, path: String, folder: [String], sourceHash: String? = nil, note: Note? = nil) -> SyncState.Entry {
        .init(path: path, hash: StableHash.hex(file.body), base: file.body, title: file.title, folder: folder,
              modified: file.modified, sourceHash: sourceHash, noteRevision: note.map(deletionRevision))
    }
    private func relativeFolder(_ path: String) -> [String] { Array(path.split(separator: "/").dropLast().map(String.init)) }
    private func relativeFolder(_ summary: NoteSummary, rootFolder: Folder) -> [String] { Array(summary.folderPath.dropFirst(rootFolder.path.count)) }

    private func requireCurrentNote(_ original: Note, dryRun: Bool) throws {
        let current = try dryRun ? original : reader.noteForWriteCheck(id: original.summary.id.uuid)
        guard NoteRevision.value(current) == NoteRevision.value(original) else {
            throw NotesError("stale_note", "The note changed during sync. Check both copies again.")
        }
        try checkWrite?(current)
        guard current.summary.isShared != true else {
            throw NotesError("shared_write_refused", "Folder sync cannot change a shared note.")
        }
    }

    private func ensureFolder(for relativePath: String, report: inout SyncReport,
                              known: inout SyncFolders, state: inout SyncState, stateURL: URL, dryRun: Bool) throws -> (id: String, path: String) {
        var path = known.root.path
        var parent = known.root.coreDataID ?? known.root.id
        for part in relativeFolder(relativePath) {
            path.append(part)
            if let id = known.byPath[path] { parent = id; continue }
            let label = path.joined(separator: " > ")
            report.actions.append(.init(.move, path: relativePath, message: "Create Notes folder \(label)."))
            if dryRun {
                // Subsequent actions in this preview can reuse the planned folder.
                known.byPath[path] = ""
                parent = ""
                continue
            }
            let result = try requireWriter().createFolder(name: part, parent: parent, account: known.root.accountID)
            try verify(result, action: "create folder", pending: .init(kind: .folderCreate, noteID: nil, expected: label),
                       state: &state, stateURL: stateURL)
            guard let id = result.folderID, !id.isEmpty, !known.foreignIDs.contains(id) else {
                throw NotesSyncError.invalidState("Could not verify the destination folder: \(label).")
            }
            known.byPath[path] = id
            parent = id
        }
        return (parent, path.joined(separator: " > "))
    }

    private func hasUnsupportedAttachments(_ note: Note, summary: NoteSummary, lossless: Bool) -> Bool {
        !lossless && (summary.attachmentCount > 0 || !note.attachments.isEmpty)
    }

    private func readableNote(_ summary: NoteSummary, report: inout SyncReport) throws -> Note? {
        if summary.isLocked {
            report.actions.append(.init(.skip, noteID: summary.id.uuid, message: "Refused: the note is locked."))
            return nil
        }
        do {
            let note = try reader.note("id:" + summary.id.uuid)
            guard note.summary.accountID == summary.accountID, note.summary.id.uuid == summary.id.uuid,
                  note.summary.folderID == summary.folderID, note.summary.folderPath == summary.folderPath,
                  note.summary.title == summary.title, !note.summary.isDeleted else {
                throw NotesSyncError.invalidState("The note or its folder changed during sync. Check both copies again.")
            }
            guard note.document != nil else {
                report.actions.append(.init(.skip, noteID: summary.id.uuid, message: "Refused: the note body is not downloaded."))
                return nil
            }
            return note
        } catch let error as NotesError where error.code == "body_unavailable" {
            report.actions.append(.init(.skip, noteID: summary.id.uuid, message: "Refused: the note body is not downloaded."))
            return nil
        }
    }

    private func requireWriter() throws -> any NotesWriting {
        guard let writer else { throw NotesSyncError.invalidState("A writer is required for this sync action.") }
        return writer
    }

    private func markdownWriter(for file: URL, reviewedNote: Note? = nil) throws -> any NotesWriting {
        let writer = try requireWriter()
        guard let resolver = writer as? any MarkdownAssetResolvingWriting else { return writer }
        if let reviewedNote { return resolver.resolvingMarkdownAssets(relativeTo: file.deletingLastPathComponent(), reviewedNote: reviewedNote) }
        return resolver.resolvingMarkdownAssets(relativeTo: file.deletingLastPathComponent())
    }

    private func verify(_ result: WriteResult, action: String, pending: SyncState.PendingOperation,
                        state: inout SyncState, stateURL: URL) throws {
        switch result.outcome {
        case .verified: return
        case .rolledBack: throw NotesSyncError.invalidState("Notes rolled back the change: \(action).")
        case .unknown, .unverified:
            var operations = state.pending ?? []
            operations.append(pending)
            state.pending = operations
            try saveState(state, to: stateURL)
            throw NotesSyncError.writeUnknown("The outcome of \(action) is unknown. Read both sides before retrying.")
        }
    }

    private func reconcilePending(_ state: inout SyncState, stateURL: URL, folders: SyncFolders, dryRun: Bool) throws {
        guard let pending = state.pending, !pending.isEmpty else { return }
        var unresolved: [SyncState.PendingOperation] = []
        for operation in pending {
            let summary = try operation.noteID.flatMap { try storedSummary($0, accountID: folders.root.accountID) }
            let applied: Bool
            switch operation.kind {
            case .folderCreate:
                applied = folders.byPath.keys.contains { $0.joined(separator: " > ") == operation.expected }
            case .update:
                applied = summary.flatMap { try? reader.note($0.id.reference) }
                    .map { $0.summary.accountID == folders.root.accountID && StableHash.hex(markdown($0)) == operation.expected } ?? false
            case .rename:
                applied = summary?.title == operation.expected
            case .move:
                applied = summary?.folderPath.joined(separator: " > ") == operation.expected
            case .delete:
                applied = operation.noteID != nil && (summary?.isDeleted ?? true)
            }
            if !applied { unresolved.append(operation) }
        }
        state.pending = unresolved.isEmpty ? nil : unresolved
        if !dryRun { try saveState(state, to: stateURL) }
        if !unresolved.isEmpty {
            throw NotesSyncError.writeUnknown("A prior sync write still has an unknown outcome. No write was retried.")
        }
    }

    private func resultID(_ result: WriteResult) -> String? {
        if let uuid = result.noteID?.uuid, !uuid.isEmpty { return uuid }
        return result.noteID?.coreDataID
    }

    private func createNote(from local: LocalNote, folder: String, replacing oldID: String?,
                            state: inout SyncState, stateURL: URL) throws {
        try local.requireCurrent()
        var file = local.markdown
        if file.title.isEmpty { file.title = local.url.deletingPathExtension().lastPathComponent }
        let result = try markdownWriter(for: local.url).createNote(title: file.title, markdown: file.body, folder: folder)
        if result.outcome == .rolledBack { throw NotesSyncError.invalidState("Notes rolled back the new note.") }
        let id = resultID(result) ?? "pending:" + UUID().uuidString
        file.noteID = id
        if result.outcome == .verified { file.modified = Date() }
        // Record the creation before adding the returned ID to the file. A newer
        // local edit must survive, and the next pass must never create a duplicate.
        if let oldID { state.entries.removeValue(forKey: oldID) }
        var history = entry(file: file, path: local.relativePath, folder: relativeFolder(local.relativePath))
        history.replacedID = oldID
        history.needsIDRepair = true
        if result.outcome != .verified || resultID(result) == nil { history.pendingCreate = true }
        state.entries[id] = history
        try saveState(state, to: stateURL)
        state.entries[id]?.sourceHash = try write(file, to: local.url, replacing: local)
        state.entries[id]?.replacedID = nil
        state.entries[id]?.needsIDRepair = nil
        if result.outcome != .verified || resultID(result) == nil {
            throw NotesSyncError.writeUnknown("The outcome of create note is unknown. Read both sides before retrying.")
        }
        if let saved = try? reader.noteForWriteCheck(id: id) { state.entries[id]?.noteRevision = deletionRevision(saved) }
    }
}
