import Foundation

/// Resolve one account and one folder tree for the preview, backups and move.
package struct FolderMovePlan {
    package let source: Folder
    package let destination: Folder?
    private let subtreeIDs: Set<String>

    package var affectedPaths: [[String]] { [source.path, (destination?.path ?? []) + [source.name]] }

    package init(reader: any NotesReading, ref: String, parent: String?, account: String?) throws {
        let accountID = try account.map { reference in
            let matches = try reader.accounts().filter { $0.id.caseInsensitiveCompare(reference) == .orderedSame || $0.name == reference }
            guard matches.count == 1 else {
                throw NotesError(matches.isEmpty ? "account_not_found" : "ambiguous_account", "Account must resolve uniquely.")
            }
            return matches[0].id
        }
        // A path alone cannot distinguish accounts or same-named siblings.
        let folders = try reader.folders(account: nil).filter { accountID == nil || $0.accountID == accountID }
        func resolve(_ reference: String) throws -> Folder {
            let matches = folders.filter {
                $0.id.caseInsensitiveCompare(reference) == .orderedSame || $0.coreDataID == reference ||
                    $0.name == reference || $0.path.joined(separator: " > ") == reference
            }
            guard matches.count == 1 else {
                throw NotesError(matches.isEmpty ? "folder_not_found" : "ambiguous_folder", "Folder must resolve uniquely.")
            }
            guard !matches[0].id.isEmpty, !matches[0].accountID.isEmpty, !matches[0].path.isEmpty else {
                throw NotesError("stale_folder", "The folder or its account has no stable identifier or path.")
            }
            return matches[0]
        }
        let source = try resolve(ref), destination = try parent.map(resolve)
        if let destination, destination.accountID != source.accountID {
            throw NotesError("invalid_folder_move", "Folders move only within one account.")
        }
        let children = Dictionary(grouping: folders.filter { $0.accountID == source.accountID }, by: \.parentID)
        var subtreeIDs = Set<String>(), pending = [source.id]
        while let id = pending.popLast() {
            guard subtreeIDs.insert(id).inserted else { continue }
            pending.append(contentsOf: children[id, default: []].map(\.id))
        }
        if let destination, subtreeIDs.contains(destination.id) {
            throw NotesError("invalid_folder_move", "A folder cannot move inside itself.")
        }
        self.source = source
        self.destination = destination
        self.subtreeIDs = subtreeIDs
    }

    package func notesForBackup(reader: any NotesReading) throws -> [Note] {
        try reader.notes(NoteQuery(account: source.accountID)).filter { summary in
            guard let folderID = summary.folderID, !folderID.isEmpty else { return false }
            return summary.accountID == source.accountID && subtreeIDs.contains(folderID)
        }.map { summary in
            let note = try reader.note(summary.id.reference)
            guard note.summary.id.reference == summary.id.reference,
                  note.summary.accountID == source.accountID, note.summary.folderID == summary.folderID else {
                throw NotesError("stale_note", "A note moved while preparing the folder backup.")
            }
            return note
        }
    }

    package func checkFolders(reader: any NotesReading) throws {
        let folders = try reader.folders(account: nil)
        for planned in [source, destination].compactMap({ $0 }) {
            let matches = folders.filter { $0.id == planned.id && $0.accountID == planned.accountID }
            guard matches.count == 1, matches[0].path == planned.path, matches[0].parentID == planned.parentID else {
                throw NotesError("stale_folder", "A folder changed while preparing the move. Review the move again.")
            }
        }
    }
}
