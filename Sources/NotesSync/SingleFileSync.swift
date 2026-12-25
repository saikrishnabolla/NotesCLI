import CryptoKit
import Foundation
import NotesCore

public struct FileSyncReport: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable { case pull, push, updateLocal, conflict, unchanged, refused, pending }
    public var action: Action
    public var noteID: String
    public var path: String
    public var changed: Bool
    public var conflicts: Int
    public var refusedAttachments: Bool
    public var message: String
    public var revision: String?
    public var fileSHA256: String?

    public init(action: Action, noteID: String, path: String, changed: Bool, conflicts: Int = 0,
                refusedAttachments: Bool = false, message: String) {
        self.action = action; self.noteID = noteID; self.path = path; self.changed = changed
        self.conflicts = conflicts; self.refusedAttachments = refusedAttachments; self.message = message
    }
}

private struct FileSyncState: Codable {
    var version = 1
    var noteID: String
    var base: String
    var hash: String
    var pendingHash: String?
    var pendingBody: String?
    var pendingLocalHash: String?
    var pendingLocalBody: String?
    var needsPull: Bool?
    var conflicted: Bool?
}

public final class SingleFileSync {
    private let reader: any NotesReading
    private let writer: (any NotesWriting)?
    private let fileManager: FileManager

    public init(reader: any NotesReading, writer: (any NotesWriting)?, fileManager: FileManager = .default) {
        self.reader = reader; self.writer = writer; self.fileManager = fileManager
    }

    public func pull(note reference: String, to path: URL, dryRun: Bool = false) throws -> FileSyncReport {
        let note = try reader.note(reference)
        guard !note.summary.isLocked, note.document != nil else { throw NotesSyncError.invalidState("The note body is unavailable.") }
        let noteID = note.summary.id.uuid
        let remote = markdown(note), remoteHash = StableHash.hex(remote)
        let sidecar = try sidecarURL(for: path)
        let state = try loadState(sidecar)
        if let state, state.noteID != noteID { throw NotesSyncError.invalidState("The file sidecar belongs to another note.") }

        try Self.checkPath(path, fileManager: fileManager)
        guard fileManager.fileExists(atPath: path.path) else {
            if state?.pendingHash != nil { return pendingReview(noteID, path) }
            if !dryRun {
                // A first pull must never replace a file created after the check.
                let file = MarkdownFile(noteID: noteID, title: note.summary.title, modified: note.summary.modified, body: remote)
                try fileManager.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(file.rendered().utf8).write(to: path, options: .withoutOverwriting)
                try save(FileSyncState(noteID: noteID, base: remote, hash: remoteHash), to: sidecar)
            }
            return report(.pull, noteID, path, changed: true, "Write the Notes copy to the Markdown file.")
        }

        let original = try Self.readSource(at: path, fileManager: fileManager)
        let localFile = MarkdownFile.parse(original, fallbackTitle: path.deletingPathExtension().lastPathComponent)
        guard localFile.noteID == noteID else {
            throw NotesSyncError.invalidState("The existing file needs a matching notes-id. Pull to a new file to keep both copies.")
        }
        let localHash = StableHash.hex(localFile.body)
        guard var state else {
            guard localHash == remoteHash else {
                throw NotesSyncError.invalidState("Sync history is missing and the text differs. Pull to a new file to keep both copies.")
            }
            if !dryRun {
                try requireCurrentFile(path, original: original)
                try save(FileSyncState(noteID: noteID, base: remote, hash: remoteHash), to: sidecar)
            }
            return report(.unchanged, noteID, path, changed: false, "The file and note match. Keep the file and rebuild sync history.")
        }
        if Diff3.hasConflictMarkers(localFile.body, resolving: state.conflicted == true) {
            return report(.conflict, noteID, path, changed: false, conflicts: 1, "Resolve the existing conflict markers before pulling again.")
        }
        if state.pendingHash != nil {
            switch recovery(state, localHash: localHash, remote: remote, remoteHash: remoteHash) {
            case .unconfirmed, .missingBase: return pendingReview(noteID, path)
            case .merge(let base): state = base
            case .updateLocal: state = FileSyncState(noteID: noteID, base: localFile.body, hash: localHash)
            case .keepLocal:
                if !dryRun {
                    try requireCurrentFile(path, original: original)
                    try save(FileSyncState(noteID: noteID, base: remote, hash: remoteHash), to: sidecar)
                }
                return report(.unchanged, noteID, path, changed: false, "The prior push succeeded. Keep the current file.")
            }
        }
        let localChanged = localHash != state.hash, remoteChanged = remoteHash != state.hash
        if !localChanged && !remoteChanged { return report(.unchanged, noteID, path, changed: false, "The file and note are unchanged.") }
        if localChanged && !remoteChanged { return report(.unchanged, noteID, path, changed: false, "Keep the local edit; Notes has not changed.") }

        var output = remote
        if localChanged && remoteChanged {
            let merge = Diff3.merge(base: state.base, local: localFile.body, remote: remote)
            output = merge.text
            if merge.hadConflicts {
                if !dryRun {
                    try requireCurrentFile(path, original: original)
                    try write(MarkdownFile(noteID: noteID, title: localFile.title, modified: note.summary.modified, body: output), to: path, original: original)
                    try save(FileSyncState(noteID: noteID, base: remote, hash: remoteHash, conflicted: true), to: sidecar)
                }
                return report(.conflict, noteID, path, changed: true, conflicts: 1,
                              dryRun ? "Both copies changed the same lines. A pull would write conflict markers locally." : "Both copies changed the same lines; conflict markers were written locally.")
            }
        }
        if !dryRun {
            try requireCurrentFile(path, original: original)
            try write(MarkdownFile(noteID: noteID, title: note.summary.title, modified: note.summary.modified, body: output), to: path, original: original)
            try save(FileSyncState(noteID: noteID, base: remote, hash: remoteHash), to: sidecar)
        }
        return report(.pull, noteID, path, changed: true, "Apply the Notes changes to the Markdown file.")
    }

    public func push(from path: URL, dryRun: Bool = false,
                      reviewed: (file: String, note: Note)? = nil) throws -> FileSyncReport {
        let original = try Self.readSource(at: path, fileManager: fileManager)
        let localFile = MarkdownFile.parse(original, fallbackTitle: path.deletingPathExtension().lastPathComponent)
        // The caller may have checked a folder policy and backed up a note before
        // dispatch. Refuse a file swap or a changed target during that interval.
        if let reviewed, !reviewed.file.utf8.elementsEqual(original.utf8) {
            throw NotesError("stale_file", "The Markdown file changed during review. Check it again before pushing.")
        }
        guard let noteID = localFile.noteID else { throw NotesSyncError.invalidState("The Markdown file must contain notes-id front matter.") }
        let note = try reader.noteForWriteCheck(id: noteID)
        if let reviewed, NoteRevision.value(reviewed.note) != NoteRevision.value(note) {
            throw NotesError("stale_note", "The note changed during review. Check it again before pushing.")
        }
        guard !note.summary.isLocked, note.document != nil else { throw NotesSyncError.invalidState("The note body is unavailable.") }
        let sidecar = try sidecarURL(for: path)
        var state = try loadState(sidecar) ?? FileSyncState(noteID: noteID, base: markdown(note), hash: StableHash.hex(markdown(note)))
        guard state.noteID == noteID else { throw NotesSyncError.invalidState("The file sidecar belongs to another note.") }
        let remote = markdown(note), remoteHash = StableHash.hex(remote)
        let localHash = StableHash.hex(localFile.body)
        let localChanged = localHash != state.hash, remoteChanged = remoteHash != state.hash
        if Diff3.hasConflictMarkers(localFile.body, resolving: state.conflicted == true) {
            return report(.conflict, noteID, path, changed: false, conflicts: 1,
                          remoteChanged ? "The conflict is unresolved and Notes changed again." : "Resolve the existing conflict markers before pushing.")
        }

        if state.needsPull == true {
            if remoteChanged {
                return report(.pending, noteID, path, changed: false,
                              "The prior push succeeded. Pull the merged changes from Notes before pushing again.")
            }
            state.needsPull = nil
        }
        if state.pendingHash != nil {
            let updateLocal: Bool
            switch recovery(state, localHash: localHash, remote: remote, remoteHash: remoteHash) {
            case .unconfirmed:
                throw NotesSyncError.writeUnknown("A prior file push still has an unknown outcome. No write was retried.")
            case .missingBase: return pendingReview(noteID, path)
            case .merge(let base):
                if !dryRun {
                    try requireCurrentFile(path, original: original)
                    try save(base, to: sidecar)
                }
                return report(.pending, noteID, path, changed: false,
                              "The prior push succeeded. Review both copies and pull changes from Notes before pushing again.")
            case .updateLocal: updateLocal = true
            case .keepLocal: updateLocal = false
            }
            if !dryRun {
                try requireCurrentFile(path, original: original)
                if updateLocal {
                    try write(MarkdownFile(noteID: noteID, title: localFile.title, modified: note.summary.modified, body: remote), to: path, original: original)
                }
                try save(FileSyncState(noteID: noteID, base: remote, hash: remoteHash), to: sidecar)
            }
            if !updateLocal && localHash != remoteHash {
                return report(.pending, noteID, path, changed: false,
                              "The prior push succeeded. Review the newer local edits and push again to send them.")
            }
            return report(updateLocal ? .updateLocal : .unchanged, noteID, path, changed: updateLocal,
                          updateLocal ? "The prior push succeeded. Update the file from Notes." : "The file and note are unchanged.")
        }
        if !localChanged && !remoteChanged {
            if !dryRun { try save(state, to: sidecar) }
            return report(.unchanged, noteID, path, changed: false, "The file and note are unchanged.")
        }
        if hasAttachments(note), (writer as? any LosslessAttachmentWriting)?.supportsLosslessAttachmentRoundTrip != true {
            return report(.refused, noteID, path, changed: false, refusedAttachments: true,
                          "Refused: replacing the body would lose attachments.")
        }

        var merged = localFile.body
        if remoteChanged {
            if localChanged {
                let result = Diff3.merge(base: state.base, local: localFile.body, remote: remote)
                merged = result.text
                if result.hadConflicts {
                    if !dryRun {
                        try requireCurrentFile(path, original: original)
                        try write(MarkdownFile(noteID: noteID, title: localFile.title, modified: note.summary.modified, body: merged), to: path, original: original)
                        state.base = remote; state.hash = remoteHash; state.conflicted = true
                        try save(state, to: sidecar)
                    }
                    return report(.conflict, noteID, path, changed: true, conflicts: 1,
                                  dryRun ? "Both copies changed the same lines. A push would write conflict markers locally." : "Both copies changed the same lines; conflict markers were written locally.")
                }
            } else {
                if !dryRun {
                    try requireCurrentFile(path, original: original)
                    try write(MarkdownFile(noteID: noteID, title: note.summary.title, modified: note.summary.modified, body: remote), to: path, original: original)
                    state.base = remote; state.hash = remoteHash; try save(state, to: sidecar)
                }
                return report(.updateLocal, noteID, path, changed: true, "Notes changed; update the local file before pushing.")
            }
        }
        if dryRun { return report(.push, noteID, path, changed: true, "Push the merged Markdown body to Notes.") }
        guard let writer else { throw NotesSyncError.invalidState("A writer is required for file push.") }
        try requireCurrentFile(path, original: original)
        let result = try writer.replaceBody(note.summary.id.reference, markdown: merged)
        if result.outcome == .unknown || result.outcome == .unverified {
            state.pendingHash = StableHash.hex(merged)
            state.pendingBody = merged
            state.pendingLocalHash = localHash
            state.pendingLocalBody = state.pendingHash == localHash ? nil : localFile.body
            try save(state, to: sidecar)
            throw NotesSyncError.writeUnknown("The outcome of file push is unknown. Read both sides before retrying.")
        }
        guard result.outcome == .verified else { throw NotesSyncError.invalidState("The file push was not verified.") }
        if merged != localFile.body {
            guard fileIsCurrent(path, original: original) else {
                // The editor and the verified merge both started from the file we read.
                // Using the merge as the base would treat unseen Notes edits as deletions.
                try save(FileSyncState(noteID: noteID, base: localFile.body, hash: localHash, needsPull: true), to: sidecar)
                return report(.pending, noteID, path, changed: true,
                              "Notes saved the merge. The file changed during the push, so we kept it. Pull before pushing again.")
            }
            try write(MarkdownFile(noteID: noteID, title: localFile.title, modified: Date(), body: merged), to: path, original: original)
        }
        state.base = merged; state.hash = StableHash.hex(merged); state.pendingHash = nil; state.conflicted = false
        try save(state, to: sidecar)
        return report(.push, noteID, path, changed: true, "Pushed the Markdown body to Notes.")
    }

    public func diff(_ path: URL) throws -> FileSyncReport {
        let local = MarkdownFile.parse(try Self.readSource(at: path, fileManager: fileManager), fallbackTitle: path.deletingPathExtension().lastPathComponent)
        guard let noteID = local.noteID else { throw NotesSyncError.invalidState("The Markdown file must contain notes-id front matter.") }
        let note = try reader.note("id:" + noteID)
        guard !note.summary.isLocked, note.document != nil else { throw NotesSyncError.invalidState("The note body is unavailable.") }
        let remote = markdown(note)
        guard let state = try loadState(sidecarURL(for: path)) else {
            return report(.pending, noteID, path, changed: local.body != remote,
                          local.body == remote ? "The copies match. Pull to rebuild sync history." : "Sync history is missing. Pull to a new file to compare both copies.")
        }
        guard state.noteID == noteID else { throw NotesSyncError.invalidState("The file sidecar belongs to another note.") }
        if Diff3.hasConflictMarkers(local.body, resolving: state.conflicted == true) {
            return report(.conflict, noteID, path, changed: false, conflicts: 1,
                          "Resolve the existing conflict markers before pushing.")
        }
        let localHash = StableHash.hex(local.body), remoteHash = StableHash.hex(remote)
        if state.pendingHash != nil {
            switch recovery(state, localHash: localHash, remote: remote, remoteHash: remoteHash) {
            case .unconfirmed, .missingBase: return pendingReview(noteID, path)
            default: return report(.pending, noteID, path, changed: localHash != remoteHash,
                                   "The prior push succeeded. Pull to reconcile the file and its sync history.")
            }
        }
        let localChanged = localHash != state.hash
        let remoteChanged = remoteHash != state.hash
        if !localChanged && !remoteChanged { return report(.unchanged, noteID, path, changed: false, "The file and note are unchanged.") }
        if localChanged && remoteChanged {
            let merge = Diff3.merge(base: state.base, local: local.body, remote: remote)
            if state.needsPull == true && !merge.hadConflicts {
                return report(.pending, noteID, path, changed: local.body != remote,
                              "Pull the merged changes from Notes before pushing again.")
            }
            return report(merge.hadConflicts ? .conflict : .push, noteID, path, changed: true,
                          conflicts: merge.hadConflicts ? 1 : 0,
                          merge.hadConflicts ? "Both copies changed the same lines." : "Both copies changed and merge cleanly.")
        }
        return report(localChanged ? .push : .updateLocal, noteID, path, changed: true,
                      localChanged ? "Only the local file changed." : "Only Notes changed.")
    }

    private enum Recovery {
        case unconfirmed, missingBase, keepLocal, updateLocal, merge(FileSyncState)
    }

    private func recovery(_ state: FileSyncState, localHash: String, remote: String, remoteHash: String) -> Recovery {
        guard let pending = state.pendingHash, pending == remoteHash || state.pendingBody.map({ markdownEquivalent($0, remote) }) == true else {
            return .unconfirmed
        }
        if localHash == remoteHash { return .keepLocal }
        guard let originalHash = state.pendingLocalHash else { return .missingBase }
        if localHash == originalHash { return .updateLocal }
        if originalHash == pending { return .keepLocal }
        // The editor and the successful merge both started from this local text.
        // The older shared version would mistake a later undo for an untouched file.
        guard let original = state.pendingLocalBody, StableHash.hex(original) == originalHash else { return .missingBase }
        return .merge(FileSyncState(noteID: state.noteID, base: original, hash: originalHash, needsPull: true))
    }

    private func pendingReview(_ noteID: String, _ path: URL) -> FileSyncReport {
        report(.pending, noteID, path, changed: false,
               "The sync history cannot confirm a safe merge. Pull to a new file and compare both copies.")
    }

    private func report(_ action: FileSyncReport.Action, _ noteID: String, _ path: URL, changed: Bool,
                        conflicts: Int = 0, refusedAttachments: Bool = false, _ message: String) -> FileSyncReport {
        FileSyncReport(action: action, noteID: noteID, path: path.path, changed: changed, conflicts: conflicts,
                       refusedAttachments: refusedAttachments, message: message)
    }

    private func markdown(_ note: Note) -> String { note.document.map { NoteRenderer.markdown($0, attachments: note.attachments) } ?? "" }
    private func markdownEquivalent(_ lhs: String, _ rhs: String) -> Bool {
        let left = NotesMarkdownDocument(parsing: lhs), right = NotesMarkdownDocument(parsing: rhs)
        return left.paragraphs == right.paragraphs
    }
    private func hasAttachments(_ note: Note) -> Bool { note.summary.attachmentCount > 0 || !note.attachments.isEmpty }

    private static func checkPath(_ path: URL, fileManager: FileManager) throws {
        guard (try? fileManager.destinationOfSymbolicLink(atPath: path.path)) == nil else {
            throw NotesSyncError.invalidState("Choose a regular Markdown file instead of a symbolic link.")
        }
    }

    public static func sourceSHA256(_ source: String) -> String {
        SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func readSource(at path: URL, expectSHA256: String? = nil, fileManager: FileManager = .default) throws -> String {
        try checkPath(path, fileManager: fileManager)
        guard fileManager.fileExists(atPath: path.path) else { throw NotesSyncError.invalidState("Markdown file not found: \(path.path)") }
        let source = try InputFile.readRegularText(path, kind: "Markdown file")
        if let expectSHA256, sourceSHA256(source) != expectSHA256 {
            throw NotesError("stale_file", "The Markdown file changed after the preview. Check both copies again.")
        }
        return source
    }

    // The Markdown parser discards unknown fields. Compare the complete source before replacing either copy.
    private func fileIsCurrent(_ path: URL, original: String) -> Bool {
        guard let current = try? Self.readSource(at: path, fileManager: fileManager) else { return false }
        return current.utf8.elementsEqual(original.utf8)
    }

    private func requireCurrentFile(_ path: URL, original: String) throws {
        guard fileIsCurrent(path, original: original) else {
            throw NotesError("stale_file", "The Markdown file changed during sync. Check both copies again.")
        }
    }

    private func sidecarURL(for path: URL) throws -> URL {
        let relative = ".notescli/" + SafePath.component(path.lastPathComponent) + ".json"
        return try SafePath.child(relative, of: path.deletingLastPathComponent())
    }

    private func loadState(_ url: URL) throws -> FileSyncState? {
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(FileSyncState.self, from: Data(contentsOf: url))
    }

    private func save(_ state: FileSyncState, to url: URL) throws {
        try fileManager.createPrivateDirectory(at: url.deletingLastPathComponent())
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(state).write(to: url, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func write(_ file: MarkdownFile, to url: URL, original: String) throws {
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(file.rendered(preservingHeaderFrom: original).utf8).write(to: url, options: .atomic)
    }
}
