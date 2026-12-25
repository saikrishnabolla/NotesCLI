import NotesCore

/// Capture this from the note that passed review, before taking backups or queuing the write.
public struct NativeWriteExpectation: Sendable {
    private let approved: NoteSummary
    private let revision: String
    var noteID: String { approved.id.uuid }

    public init(note: Note) {
        approved = note.summary
        revision = NoteRevision.value(note)
    }

    func requireTarget(noteID nativeID: String, folderID nativeFolderID: String?) throws {
        guard !noteID.isEmpty, nativeID == noteID, let folderID = approved.folderID, !folderID.isEmpty,
              nativeFolderID == folderID, !approved.folderPath.isEmpty else {
            throw NotesError("stale_note", "The native note or folder does not match the reviewed note.")
        }
    }

    func requireLocation(_ summary: NoteSummary) throws {
        try requireTarget(noteID: summary.id.uuid, folderID: summary.folderID)
        guard summary.folderPath == approved.folderPath, summary.accountID == approved.accountID,
              summary.isShared == approved.isShared, summary.participants == approved.participants,
              !summary.isDeleted, !summary.isLocked else {
            throw NotesError("stale_note", "The note or its folder changed after review.")
        }
    }

    func requireRevision(_ current: Note, savedMediaIDs: Set<String> = []) throws {
        try requireLocation(current.summary)
        // Adding media can persist earlier attachments in this edit before the body.
        // Compare the original revision after removing only those new records and
        // the fields Notes derives from them. Keep all existing attachments and runs.
        var comparable = current
        if !savedMediaIDs.isEmpty {
            for item in current.attachments where savedMediaIDs.contains(item.id) {
                comparable.summary.modified = approved.modified
                comparable.summary.syncState = approved.syncState
                if !item.typeUTI.contains("inlinetextattachment") { comparable.summary.attachmentCount -= 1 }
                if item.typeUTI == "com.apple.notes.table" {
                    comparable.document?.tables?[item.id] = nil
                    comparable.document?.tableCells?[item.id] = nil
                    if comparable.document?.tables?.isEmpty == true { comparable.document?.tables = nil }
                    if comparable.document?.tableCells?.isEmpty == true { comparable.document?.tableCells = nil }
                }
                if item.typeUTI == "com.apple.notes.inlinetextattachment.hashtag", let text = item.displayText ?? item.title {
                    let tag = text.hasPrefix("#") ? String(text.dropFirst()) : text
                    if !approved.tags.contains(tag) { comparable.summary.tags.removeAll { $0 == tag } }
                }
            }
            comparable.attachments.removeAll { savedMediaIDs.contains($0.id) }
        }
        guard NoteRevision.value(comparable) == revision else {
            throw NotesError("stale_note", "The note changed after review.")
        }
    }
}
