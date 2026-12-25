import Foundation
import NotesCore
import XCTest
@testable import NotesSync

final class SyncTests: XCTestCase {
    private final class AssetDirectoryRecorder: @unchecked Sendable {
        var values: [URL] = []
        var reviewed: [String] = []
    }

    private final class AssetResolvingWriter: MarkdownAssetResolvingWriting, @unchecked Sendable {
        let notes: InMemoryNotes
        let recorder: AssetDirectoryRecorder
        let assetDirectory: URL?

        init(_ notes: InMemoryNotes, recorder: AssetDirectoryRecorder = AssetDirectoryRecorder(),
             assetDirectory: URL? = nil) {
            self.notes = notes
            self.recorder = recorder
            self.assetDirectory = assetDirectory
        }

        func resolvingMarkdownAssets(relativeTo directory: URL) -> any NotesWriting {
            AssetResolvingWriter(notes, recorder: recorder, assetDirectory: directory)
        }

        func resolvingMarkdownAssets(relativeTo directory: URL, reviewedNote: Note) -> any NotesWriting {
            recorder.reviewed.append(NoteRevision.value(reviewedNote))
            return resolvingMarkdownAssets(relativeTo: directory)
        }

        func createNote(title: String, markdown: String, folder: String?) throws -> WriteResult {
            if let assetDirectory { recorder.values.append(assetDirectory) }
            return try notes.createNote(title: title, markdown: markdown, folder: folder)
        }
        func replaceBody(_ ref: String, markdown: String) throws -> WriteResult {
            if let assetDirectory { recorder.values.append(assetDirectory) }
            return try notes.replaceBody(ref, markdown: markdown)
        }
        func appendToNote(_ ref: String, markdown: String) throws -> WriteResult {
            try notes.appendToNote(ref, markdown: markdown)
        }
        func renameNote(_ ref: String, title: String) throws -> WriteResult { try notes.renameNote(ref, title: title) }
        func moveNote(_ ref: String, toFolder: String) throws -> WriteResult { try notes.moveNote(ref, toFolder: toFolder) }
        func deleteNote(_ ref: String) throws -> WriteResult { try notes.deleteNote(ref) }
        func createFolder(name: String, parent: String?, account: String?) throws -> WriteResult {
            try notes.createFolder(name: name, parent: parent, account: account)
        }
        func renameFolder(_ ref: String, name: String) throws -> WriteResult { try notes.renameFolder(ref, name: name) }
        func deleteFolder(_ ref: String) throws -> WriteResult { try notes.deleteFolder(ref) }
    }

    private final class UnknownAfterWrite: NotesWriting, @unchecked Sendable {
        enum Operation { case create, replace, rename, move, delete, createFolder }
        let notes: InMemoryNotes, operation: Operation
        var outcome = WriteOutcome.unknown
        var omitCreatedID = false
        var onCreate: (() throws -> Void)?
        var onReplace: (() throws -> Void)?
        private(set) var calls: [Operation: Int] = [:]
        init(_ notes: InMemoryNotes, operation: Operation) { self.notes = notes; self.operation = operation }
        private func result(_ value: WriteResult, for candidate: Operation) -> WriteResult {
            calls[candidate, default: 0] += 1
            return operation == candidate ? WriteResult(outcome: outcome, noteID: value.noteID, folderID: value.folderID) : value
        }
        func createNote(title: String, markdown: String, folder: String?) throws -> WriteResult {
            var value = result(try notes.createNote(title: title, markdown: markdown, folder: folder), for: .create)
            try onCreate?()
            if omitCreatedID { value.noteID = nil }
            return value
        }
        func replaceBody(_ ref: String, markdown: String) throws -> WriteResult {
            let value = result(try notes.replaceBody(ref, markdown: markdown), for: .replace)
            try onReplace?()
            return value
        }
        func appendToNote(_ ref: String, markdown: String) throws -> WriteResult { try notes.appendToNote(ref, markdown: markdown) }
        func renameNote(_ ref: String, title: String) throws -> WriteResult { result(try notes.renameNote(ref, title: title), for: .rename) }
        func moveNote(_ ref: String, toFolder: String) throws -> WriteResult { result(try notes.moveNote(ref, toFolder: toFolder), for: .move) }
        func deleteNote(_ ref: String) throws -> WriteResult { result(try notes.deleteNote(ref), for: .delete) }
        func createFolder(name: String, parent: String?, account: String?) throws -> WriteResult {
            result(try notes.createFolder(name: name, parent: parent, account: account), for: .createFolder)
        }
        func renameFolder(_ ref: String, name: String) throws -> WriteResult { try notes.renameFolder(ref, name: name) }
        func deleteFolder(_ ref: String) throws -> WriteResult { try notes.deleteFolder(ref) }
    }

    private func fixture() -> InMemoryNotes {
        let account = Account(id: "a", name: "A", kind: "local")
        let folder = Folder(id: "f", name: "Sync", accountID: "a", parentID: nil, path: ["Sync"], isSmartFolder: false, isRecentlyDeleted: false, noteCount: 1)
        let summary = NoteSummary(id: NoteID(uuid: "n1"), title: "Draft", snippet: "one", folderID: "f", folderPath: ["Sync"], accountID: "a", created: Date(timeIntervalSince1970: 1), modified: Date(timeIntervalSince1970: 1), isPinned: false, isLocked: false, isDeleted: false, hasChecklist: false, attachmentCount: 0, tags: [])
        return InMemoryNotes(accounts: [account], folders: [folder], notes: [Note(summary: summary, document: NoteDocument(text: "one\ntwo\nthree", runs: []), attachments: [])])
    }

    private func twoAccounts() throws -> InMemoryNotes {
        let first = fixture(), other = Account(id: "b", name: "B", kind: "local", isDefault: true)
        let folder = Folder(id: "other", name: "Sync", accountID: "b", parentID: nil, path: ["Sync"],
                            isSmartFolder: false, isRecentlyDeleted: false, noteCount: 0)
        let notes = try InMemoryNotes(accounts: [other] + first.accounts(), folders: [folder] + first.folders(account: nil),
                                      notes: [first.note("id:n1")])
        _ = try notes.createNote(title: "Private", markdown: "other account", folder: "other")
        return notes
    }

    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("notescli-sync-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testRemoteRenamesReserveDistinctPathsInPreviewAndOnDisk() throws {
        let notes = fixture(), root = try root(), sync = MarkdownSync(reader: notes, writer: notes)
        let options = SyncOptions(directory: root, folder: "Sync")
        let other = try XCTUnwrap(notes.createNote(title: "Other", markdown: "second", folder: "f").noteID)
        _ = try sync.run(options)
        _ = try notes.renameNote("id:n1", title: "Revised")
        _ = try notes.renameNote(other.reference, title: "Revised")
        let preview = try sync.run(SyncOptions(directory: root, folder: "Sync", dryRun: true))
        let planned = preview.actions.compactMap(\.path)
        XCTAssertEqual(Set(planned).count, 2)
        XCTAssertEqual(try sync.run(options).actions.compactMap(\.path), planned)
        let texts = try planned.map { try String(contentsOf: root.appendingPathComponent($0), encoding: .utf8) }
        XCTAssertEqual(Set(texts.map { MarkdownFile.parse($0, fallbackTitle: "").body }), ["one\n\ntwo\n\nthree", "second"])
        XCTAssertTrue(try sync.run(options).actions.isEmpty)
    }

    func testCaseOnlyRenameAndExistingSuffixedDraftNeverLoseText() throws {
        let notes = fixture(), root = try root(), sync = MarkdownSync(reader: notes, writer: notes)
        let options = SyncOptions(directory: root, folder: "Sync")
        _ = try sync.run(options)
        _ = try notes.renameNote("id:n1", title: "draft")
        let report = try sync.run(options)
        let path = root.appendingPathComponent(try XCTUnwrap(report.actions.first?.path))
        let text = try String(contentsOf: path, encoding: .utf8)
        XCTAssertEqual(MarkdownFile.parse(text, fallbackTitle: "").title, "draft")
        _ = try notes.renameNote("id:n1", title: "Existing")
        for name in ["EXISTING.md", "Existing--n1.md"] {
            try "my draft".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        _ = try sync.run(options)
        for name in ["EXISTING.md", "Existing--n1.md"] {
            let updated = try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
            XCTAssertEqual(MarkdownFile.parse(updated, fallbackTitle: "").body, "my draft")
        }
        XCTAssertEqual(try notes.notes(NoteQuery()).count, 3)
        XCTAssertTrue(try sync.run(options).actions.isEmpty)
    }

    func testFolderSyncPreservesCustomFieldsDuringCreateRenameUpdateAndConflict() throws {
        let notes = fixture(), root = try root(), sync = MarkdownSync(reader: notes, writer: notes)
        let options = SyncOptions(directory: root, folder: "Sync")
        let fields = "author: Ada\neditor:\n  title: Nested\n  notes-id: private\n# keep this comment"
        let initial = root.appendingPathComponent("Article.md"), renamed = root.appendingPathComponent("Story.md")
        try "---\n\(fields)\n---\nfirst".write(to: initial, atomically: true, encoding: .utf8)
        _ = try sync.run(options)
        XCTAssertTrue(try String(contentsOf: initial, encoding: .utf8).contains(fields))
        let id = try notes.note("title:Article").summary.id.reference
        _ = try notes.renameNote(id, title: "Story")
        _ = try notes.replaceBody(id, markdown: "second")
        _ = try sync.run(options)
        let source = try String(contentsOf: renamed, encoding: .utf8)
        XCTAssertTrue(source.contains(fields))
        try source.replacingOccurrences(of: "second", with: "local").write(to: renamed, atomically: true, encoding: .utf8)
        _ = try notes.replaceBody(id, markdown: "remote")
        XCTAssertEqual(try sync.run(options).conflicts, 1)
        XCTAssertTrue(try String(contentsOf: renamed, encoding: .utf8).contains(fields))
    }

    func testFolderSyncKeepsEditsMadeWhileNotesWritesAndNeverRepeatsCreation() throws {
        let notes = fixture(), root = try root(), writer = UnknownAfterWrite(notes, operation: .delete)
        let sync = MarkdownSync(reader: notes, writer: writer), options = SyncOptions(directory: root, folder: "Sync")
        _ = try notes.replaceBody("id:n1", markdown: "one")
        _ = try sync.run(options)
        let file = root.appendingPathComponent("Draft.md"), new = root.appendingPathComponent("New.md")
        let source = try String(contentsOf: file, encoding: .utf8)
        try source.replacingOccurrences(of: "one", with: "submitted").write(to: file, atomically: true, encoding: .utf8)
        let newer = source.replacingOccurrences(of: "one", with: "newer")
        writer.onReplace = { try newer.write(to: file, atomically: true, encoding: .utf8) }
        XCTAssertThrowsError(try sync.run(options))
        writer.onReplace = nil
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), newer)
        _ = try sync.run(options)
        XCTAssertEqual(try notes.note("id:n1").document?.text, "newer")
        try "submitted".write(to: new, atomically: true, encoding: .utf8)
        writer.onCreate = { try "newer".write(to: new, atomically: true, encoding: .utf8) }
        XCTAssertThrowsError(try sync.run(options))
        writer.onCreate = nil
        XCTAssertEqual(try String(contentsOf: new, encoding: .utf8), "newer")
        _ = try sync.run(options)
        XCTAssertEqual(try notes.note("title:New").document?.text, "newer")
        XCTAssertEqual(writer.calls[.create], 1)
    }

    func testBodyEditsDoNotUndoRemoteMovesOrRenames() throws {
        let notes = fixture(), root = try root(), sync = MarkdownSync(reader: notes, writer: notes)
        let options = SyncOptions(directory: root, folder: "Sync")
        _ = try notes.replaceBody("id:n1", markdown: "one")
        _ = try sync.run(options)
        let file = root.appendingPathComponent("Draft.md")
        let text = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "one", with: "edited")
        try text.write(to: file, atomically: true, encoding: .utf8)
        _ = try notes.createFolder(name: "Child", parent: "f", account: "a")
        _ = try notes.moveNote("id:n1", toFolder: "Child")
        _ = try notes.renameNote("id:n1", title: "Revised")
        _ = try sync.run(options)
        let note = try notes.note("id:n1")
        XCTAssertEqual(note.summary.title, "Revised")
        XCTAssertEqual(note.summary.folderPath, ["Sync", "Child"])
        let updated = try String(contentsOf: root.appendingPathComponent("Child/Revised.md"), encoding: .utf8)
        XCTAssertEqual(MarkdownFile.parse(updated, fallbackTitle: "").body, "edited")
        XCTAssertTrue(try sync.run(options).actions.isEmpty)
    }

    func testFolderSyncRejectsReusedRootNameAndNotesMovedOutOfScope() throws {
        let notes = fixture(), root = try root(), sync = MarkdownSync(reader: notes, writer: notes)
        let options = SyncOptions(directory: root, folder: "Sync", propagateDeletes: true)
        _ = try sync.run(options)
        _ = try notes.createFolder(name: "Outside", parent: nil, account: "a")
        _ = try notes.moveNote("id:n1", toFolder: "Outside")
        XCTAssertThrowsError(try sync.run(options))
        _ = try notes.renameFolder("f", name: "Original")
        _ = try notes.createFolder(name: "Sync", parent: nil, account: "a")
        XCTAssertThrowsError(try sync.run(options))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Draft.md").path))
    }

    func testReviewChecksRootIdentityAccountAndPathBeforeCreatingFiles() throws {
        let notes = fixture(), root = try root(), sync = MarkdownSync(reader: notes, writer: notes)
        let selected = try XCTUnwrap(notes.folders(account: nil).first)
        var changedID = selected, changedAccount = selected, moved = selected
        changedID.id = "other"; changedAccount.accountID = "other"; moved.path.insert("Parent", at: 0)
        for expected in [changedID, changedAccount, moved] {
            XCTAssertThrowsError(try sync.run(SyncOptions(directory: root, folder: "Sync", expectedRoot: expected))) {
                XCTAssertEqual(($0 as? NotesError)?.code, "stale_folder")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Draft.md").path))
        }
        XCTAssertEqual(try sync.run(SyncOptions(directory: root, folder: "Sync", expectedRoot: selected)).actions.count, 1)
    }

    func testIncompleteScanCannotPropagateDeletes() throws {
        let notes = fixture(), root = try root(), sync = MarkdownSync(reader: notes, writer: notes)
        let options = SyncOptions(directory: root, folder: "Sync", propagateDeletes: true)
        _ = try sync.run(options)
        let state = root.appendingPathComponent(".notescli-sync.json"), before = try Data(contentsOf: state)
        try FileManager.default.removeItem(at: root.appendingPathComponent("Draft.md"))
        let bad = root.appendingPathComponent("Other.md")
        try Data([0xff]).write(to: bad)
        XCTAssertThrowsError(try sync.run(options))
        try FileManager.default.removeItem(at: bad)
        try FileManager.default.createSymbolicLink(at: bad, withDestinationURL: state)
        XCTAssertThrowsError(try sync.run(options))
        try FileManager.default.removeItem(at: bad)
        let blocked = root.appendingPathComponent("Restricted")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0])
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }
        if !FileManager.default.isReadableFile(atPath: blocked.path) { XCTAssertThrowsError(try sync.run(options)) }
        XCTAssertFalse(try notes.note("id:n1").summary.isDeleted)
        XCTAssertEqual(try Data(contentsOf: state), before)
    }

    func testDeletingOneCopyNeverDiscardsNewerEditsToTheOther() throws {
        for change in ["header", "body", "note"] {
            let notes = fixture(), root = try root(), sync = MarkdownSync(reader: notes, writer: notes)
            let options = SyncOptions(directory: root, folder: "Sync", propagateDeletes: true)
            _ = try sync.run(options)
            let file = root.appendingPathComponent("Draft.md")
            if change == "note" {
                try FileManager.default.removeItem(at: file)
                _ = try notes.replaceBody("id:n1", markdown: "new text")
                XCTAssertEqual(try sync.run(options).conflicts, 1)
                XCTAssertFalse(try notes.note("id:n1").summary.isDeleted)
            } else {
                let source = try String(contentsOf: file, encoding: .utf8)
                let text = change == "header" ? source.replacingOccurrences(of: "notes-id:", with: "author: Ada\nnotes-id:") : source + "edit"
                try text.write(to: file, atomically: true, encoding: .utf8)
                _ = try notes.deleteNote("id:n1")
                XCTAssertEqual(try sync.run(options).conflicts, 1)
                XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
            }
        }
    }

    func testFolderPreviewIncludesNewFoldersOnceWithoutWritingThem() throws {
        let notes = fixture(), root = try root(), sync = MarkdownSync(reader: notes, writer: notes)
        let sub = root.appendingPathComponent("Child/Leaf")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        for filename in ["One.md", "Two.md"] {
            try "text".write(to: sub.appendingPathComponent(filename), atomically: true, encoding: .utf8)
        }
        let preview = try MarkdownSync(reader: notes, writer: nil).run(SyncOptions(directory: root, folder: "Sync", dryRun: true))
        XCTAssertEqual(preview.actions.filter { $0.kind == .move }.count, 2)
        XCTAssertEqual(try notes.folders(account: nil).count, 1)
        XCTAssertEqual(preview, try sync.run(SyncOptions(directory: root, folder: "Sync")))
        XCTAssertEqual(try notes.folders(account: nil).count, 3)
    }

    func testDeletionKeepsAChangedNoteEvenWhenItsMarkdownIsIdentical() throws {
        for pinned in [false, true] {
            let notes = fixture(), root = try root()
            let options = SyncOptions(directory: root, folder: "Sync", propagateDeletes: true)
            _ = try MarkdownSync(reader: notes, writer: notes).run(options)
            try FileManager.default.removeItem(at: root.appendingPathComponent("Draft.md"))
            var note = try notes.note("id:n1")
            note.summary.isPinned = pinned
            note.summary.lastOpened = Date()
            note.summary.syncState = NoteSyncState(lastSyncDate: Date())
            let current = try InMemoryNotes(accounts: notes.accounts(), folders: notes.folders(account: nil), notes: [note])
            let report = try MarkdownSync(reader: current, writer: current).run(options)
            XCTAssertEqual(report.conflicts, pinned ? 1 : 0)
            XCTAssertEqual(try current.note("id:n1").summary.isDeleted, !pinned)
        }
    }

    func testSyncRejectsAnUnidentifiedReplacementAtATrackedPath() throws {
        let notes = fixture(), root = try root(), sync = MarkdownSync(reader: notes, writer: notes)
        let options = SyncOptions(directory: root, folder: "Sync")
        _ = try sync.run(options)
        let file = root.appendingPathComponent("Draft.md")
        try "another draft".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try sync.run(options))
        XCTAssertEqual(try notes.note("id:n1").document?.text, "one\ntwo\nthree")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "another draft")
    }

    func testUnverifiedCreationWithIDRequiresMatchingContents() throws {
        let notes = fixture(), root = try root(), writer = UnknownAfterWrite(notes, operation: .create)
        writer.outcome = .unverified
        let options = SyncOptions(directory: root, folder: "Sync"), sync = MarkdownSync(reader: notes, writer: writer)
        let file = root.appendingPathComponent("New.md")
        try "original".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try sync.run(options))
        let saved = try Data(contentsOf: file)
        _ = try notes.replaceBody("title:New", markdown: "different text")
        XCTAssertThrowsError(try sync.run(options)) { error in
            guard case NotesSyncError.writeUnknown = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: file), saved)
        _ = try notes.replaceBody("title:New", markdown: "original")
        _ = try sync.run(options)
        XCTAssertEqual(writer.calls[.create], 1)
    }

    func testFolderSyncKeepsUnverifiedWritesPendingUntilConfirmed() throws {
        let notes = fixture(), root = try root(), writer = UnknownAfterWrite(notes, operation: .replace)
        writer.outcome = .unverified
        let options = SyncOptions(directory: root, folder: "Sync"), sync = MarkdownSync(reader: notes, writer: writer)
        _ = try sync.run(options)
        let file = root.appendingPathComponent("Draft.md")
        let draft = MarkdownFile(noteID: "n1", title: "Draft", modified: nil, body: "submitted")
        try draft.rendered().write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try sync.run(options))
        _ = try notes.replaceBody("id:n1", markdown: "unexpected")
        let history = root.appendingPathComponent(".notescli-sync.json"), saved = try Data(contentsOf: history)
        XCTAssertThrowsError(try sync.run(SyncOptions(directory: root, folder: "Sync", dryRun: true)))
        XCTAssertEqual(try Data(contentsOf: history), saved)
        XCTAssertThrowsError(try sync.run(options))
        _ = try notes.replaceBody("id:n1", markdown: "submitted")
        _ = try sync.run(options)
        XCTAssertEqual(writer.calls[.replace], 1)
    }

    func testSyncNeverAdoptsAnUncertainCreationBasedOnTitleAlone() throws {
        let notes = fixture(), root = try root(), writer = UnknownAfterWrite(notes, operation: .create)
        writer.omitCreatedID = true
        let options = SyncOptions(directory: root, folder: "Sync"), sync = MarkdownSync(reader: notes, writer: writer)
        let file = root.appendingPathComponent("Article.md")
        try "my draft".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try sync.run(options))
        let pending = try Data(contentsOf: file)
        _ = try notes.replaceBody("title:Article", markdown: "someone else's text")
        XCTAssertTrue(try sync.run(options).actions.contains { $0.kind == .skip })
        XCTAssertEqual(try Data(contentsOf: file), pending)
        XCTAssertEqual(writer.calls[.create], 1)
    }

    func testFolderIDScopesReadsCreatesAndMovesAcrossMatchingAccountPaths() throws {
        let notes = try twoAccounts(), root = try root(), options = SyncOptions(directory: root, folder: "f")
        let archive = try notes.createFolder(name: "Archive", parent: "f", account: "a")
        _ = try notes.createFolder(name: "Archive", parent: "other", account: "b")
        _ = try notes.createFolder(name: "Child", parent: "other", account: "b")
        let other = try notes.notes(NoteQuery(account: "b"))
        let writer = UnknownAfterWrite(notes, operation: .move), sync = MarkdownSync(reader: notes, writer: writer)
        let report = try sync.run(options)
        XCTAssertEqual(report.actions.compactMap(\.noteID), ["n1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Private.md").path))

        for name in ["Archive", "Child"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try FileManager.default.moveItem(at: root.appendingPathComponent("Draft.md"), to: root.appendingPathComponent("Archive/Draft.md"))
        try "root".write(to: root.appendingPathComponent("New.md"), atomically: true, encoding: .utf8)
        try "---\neditor:\n  notes-id: n1\n---\nchild".write(to: root.appendingPathComponent("Child/Nested.md"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try sync.run(options)) { error in
            guard case NotesSyncError.writeUnknown = error else { return XCTFail("Unexpected error: \(error)") }
        }
        _ = try sync.run(options)
        XCTAssertEqual(writer.calls[.move], 1)
        XCTAssertEqual(try notes.note("id:n1").summary.folderID, archive.folderID)
        XCTAssertEqual(try notes.note("title:New").summary.folderID, "f")
        let nested = try notes.note("title:Nested")
        XCTAssertEqual(nested.summary.accountID, "a")
        XCTAssertEqual(nested.summary.folderPath, ["Sync", "Child"])
        XCTAssertEqual(try notes.notes(NoteQuery(account: "b")), other)
    }

    func testTrackedNoteInAnotherAccountIsNeverTreatedAsDeleted() throws {
        let notes = try twoAccounts(), root = try root(), sync = MarkdownSync(reader: notes, writer: notes)
        _ = try sync.run(SyncOptions(directory: root, folder: "f"))
        let file = root.appendingPathComponent("Draft.md"), state = root.appendingPathComponent(".notescli-sync.json")
        let original = try Data(contentsOf: file), history = try Data(contentsOf: state)
        _ = try notes.moveNote("id:n1", toFolder: "other")
        let before = try notes.notes(NoteQuery())
        for deletes in [false, true] {
            XCTAssertThrowsError(try sync.run(SyncOptions(directory: root, folder: "f", propagateDeletes: deletes))) { error in
                guard case NotesSyncError.invalidState = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertEqual(try notes.notes(NoteQuery()), before)
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertEqual(try Data(contentsOf: state), history)
        }
    }

    func testMissingNoteFromLegacyHistoryWithSharedPathNeedsAnAccount() throws {
        let notes = try twoAccounts(), root = try root(), sync = MarkdownSync(reader: notes, writer: notes)
        let history = #"{"version":1,"rootFolder":"f","entries":{"gone":{"path":"Old.md","title":"Old","folder":[],"base":"old","hash":"old"}}}"#
        let file = root.appendingPathComponent("Old.md")
        try Data(history.utf8).write(to: root.appendingPathComponent(".notescli-sync.json"))
        try "---\nnotes-id: gone\n---\nold".write(to: file, atomically: true, encoding: .utf8)
        for deletes in [false, true] {
            XCTAssertThrowsError(try sync.run(SyncOptions(directory: root, folder: "f", propagateDeletes: deletes))) { error in
                guard case NotesSyncError.invalidState = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
            XCTAssertThrowsError(try notes.note("title:Old"))
        }
    }

    func testAmbiguousDestinationStopsBeforeApplyingAnEditOrRename() throws {
        let notes = fixture(), root = try root(), options = SyncOptions(directory: root, folder: "f")
        _ = try MarkdownSync(reader: notes, writer: notes).run(options)
        let original = try notes.note("id:n1")
        let children = ["one", "two"].map {
            Folder(id: $0, name: "Child", accountID: "a", parentID: "f", path: ["Sync", "Child"],
                   isSmartFolder: false, isRecentlyDeleted: false, noteCount: 0)
        }
        let ambiguous = try InMemoryNotes(accounts: notes.accounts(), folders: notes.folders(account: nil) + children, notes: [original])
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Child"), withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: root.appendingPathComponent("Draft.md"))
        try "---\nnotes-id: n1\n---\nchanged".write(to: root.appendingPathComponent("Child/Renamed.md"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try MarkdownSync(reader: ambiguous, writer: ambiguous).run(options))
        XCTAssertEqual(try ambiguous.note("id:n1").summary, original.summary)
        XCTAssertEqual(try ambiguous.note("id:n1").document?.text, original.document?.text)
    }

    func testFolderSyncRefusesDuplicateAndConflictingHeaderIDsBeforeWriting() throws {
        let notes = fixture(), root = try root(), sync = MarkdownSync(reader: notes, writer: notes)
        let options = SyncOptions(directory: root, folder: "Sync")
        _ = try sync.run(options)
        let state = root.appendingPathComponent(".notescli-sync.json"), history = try Data(contentsOf: state)
        try "---\nnotes-id: n1\n---\nwaiting".write(to: root.appendingPathComponent("Draft.md"), atomically: true, encoding: .utf8)
        for (name, fields) in [("New.md", "notes-id: n1\nnotes-id: other"), ("Draft.md", "notes-id: n1\nnotes-id: n1"),
                               ("Draft.md", "notes-id: different")] {
            let file = root.appendingPathComponent(name), text = "---\n\(fields)\n---\nchanged"
            try text.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try sync.run(options)) { error in
                guard case NotesSyncError.invalidState = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), text)
            XCTAssertEqual(try Data(contentsOf: state), history)
            XCTAssertEqual(try notes.notes(NoteQuery()).count, 1)
            XCTAssertEqual(try notes.note("id:n1").document?.text, "one\ntwo\nthree")
            if name == "New.md" { try FileManager.default.removeItem(at: file) }
        }
    }

    func testPendingCreateChecksTheHeaderBeforeRecoveringWithinItsAccount() throws {
        let notes = try twoAccounts(), root = try root(), writer = UnknownAfterWrite(notes, operation: .create)
        writer.omitCreatedID = true
        let sync = MarkdownSync(reader: notes, writer: writer), options = SyncOptions(directory: root, folder: "f")
        let file = root.appendingPathComponent("Private.md")
        try "local".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try sync.run(options)) { error in
            guard case NotesSyncError.writeUnknown = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let pending = try Data(contentsOf: file)
        let conflict = "---\nnotes-id: unrelated\n---\nchanged"
        try conflict.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try sync.run(options))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), conflict)
        try pending.write(to: file)
        _ = try sync.run(options)
        let recovered = MarkdownFile.parse(try String(contentsOf: file, encoding: .utf8), fallbackTitle: "Private")
        let selected = try notes.notes(NoteQuery(account: "a")).first { $0.title == "Private" }
        XCTAssertEqual(recovered.noteID, try XCTUnwrap(selected).id.uuid)
        XCTAssertEqual(writer.calls[.create], 1)
    }

    func testSyncRecoversWritesAcrossFoldersWhenATitleMatchesAnID() throws {
        let notes = InMemoryNotes.sample(), root = try root()
        _ = try notes.createFolder(name: "Archive", parent: "Notes", account: nil)
        _ = try notes.moveNote("shopping", toFolder: "Notes > Archive")
        _ = try notes.renameNote("shopping", title: "welcome")
        let other = try notes.note("id:shopping")
        func recover(_ operation: UnknownAfterWrite.Operation) throws {
            let writer = UnknownAfterWrite(notes, operation: operation)
            let sync = MarkdownSync(reader: notes, writer: writer)
            let options = SyncOptions(directory: root, folder: "Notes", propagateDeletes: operation == .delete)
            XCTAssertThrowsError(try sync.run(options)) { error in
                guard case NotesSyncError.writeUnknown = error else { return XCTFail("Unexpected error: \(error)") }
            }
            _ = try sync.run(options)
            XCTAssertEqual(writer.calls[operation], 1)
        }

        _ = try MarkdownSync(reader: notes, writer: notes).run(SyncOptions(directory: root, folder: "Notes"))
        let file = root.appendingPathComponent("Welcome.md"), archived = root.appendingPathComponent("Archive/welcome.md")
        var local = MarkdownFile.parse(try String(contentsOf: file, encoding: .utf8), fallbackTitle: "draft")
        XCTAssertEqual(local.noteID, "welcome")
        XCTAssertEqual(MarkdownFile.parse(try String(contentsOf: archived, encoding: .utf8), fallbackTitle: "archive").noteID, "shopping")
        local.body = "Updated draft"
        try local.rendered().write(to: file, atomically: true, encoding: .utf8)

        try recover(.replace)
        XCTAssertEqual(try notes.note("id:welcome").document?.text, local.body)

        let renamed = root.appendingPathComponent("Draft.md"), moved = root.appendingPathComponent("Archive/Draft.md")
        try FileManager.default.moveItem(at: file, to: renamed)
        try recover(.rename)
        XCTAssertEqual(try notes.note("id:welcome").summary.title, "Draft")
        try FileManager.default.moveItem(at: renamed, to: moved)
        try recover(.move)
        XCTAssertEqual(try notes.note("id:welcome").summary.folderPath, ["Notes", "Archive"])
        try FileManager.default.removeItem(at: moved)
        try recover(.delete)
        XCTAssertTrue(try notes.note("id:welcome").summary.isDeleted)
        XCTAssertEqual(try notes.note("id:shopping").summary, other.summary)
        XCTAssertEqual(try notes.note("id:shopping").document?.text, other.document?.text)
    }

    func testMissingSyncIDDoesNotReassignItsFileToAnUnrelatedTitle() throws {
        let notes = InMemoryNotes.sample(), root = try root()
        _ = try notes.renameNote("welcome", title: "Draft")
        let options = SyncOptions(directory: root, folder: "Notes")
        _ = try MarkdownSync(reader: notes, writer: notes).run(options)
        _ = try notes.renameNote("shopping", title: "welcome")
        let other = try notes.note("id:shopping")
        let remaining = InMemoryNotes(accounts: try notes.accounts(), folders: try notes.folders(account: nil), notes: [other])

        let report = try MarkdownSync(reader: remaining, writer: remaining).run(options)
        XCTAssertTrue(report.actions.contains { $0.kind == .restore && $0.noteID == "welcome" })
        XCTAssertEqual(try remaining.note("title:Draft").document?.text, try notes.note("id:welcome").document?.text)
        XCTAssertEqual(try remaining.note("id:shopping").document?.text, other.document?.text)
    }

    func testMergesEditsOnBothSides() throws {
        let fake = fixture(), root = try root(), sync = MarkdownSync(reader: fake, writer: fake)
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        let file = root.appendingPathComponent("Draft.md")
        var local = MarkdownFile.parse(try String(contentsOf: file), fallbackTitle: "Draft")
        local.body = "ONE\ntwo\nthree"; try local.rendered().write(to: file, atomically: true, encoding: .utf8)
        _ = try fake.replaceBody("n1", markdown: "one\ntwo\nTHREE")
        let report = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        XCTAssertEqual(report.conflicts, 0)
        XCTAssertEqual(try fake.note("n1").document?.text, "ONE\ntwo\nTHREE")
        XCTAssertTrue(try String(contentsOf: file).contains("ONE\ntwo\nTHREE"))
    }

    func testDefaultRestoresOneSidedDeleteAndPropagateDeletesSoftly() throws {
        let fake = fixture(), root = try root(), sync = MarkdownSync(reader: fake, writer: fake)
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        let file = root.appendingPathComponent("Draft.md")
        try FileManager.default.removeItem(at: file)
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.removeItem(at: file)
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync", propagateDeletes: true))
        XCTAssertTrue(try fake.note("n1").summary.isDeleted)
    }

    func testRenameAndMoveCreatesFolder() throws {
        let fake = fixture(), root = try root(), sync = MarkdownSync(reader: fake, writer: fake)
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        let source = root.appendingPathComponent("Draft.md")
        let child = root.appendingPathComponent("Child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let destination = child.appendingPathComponent("Renamed.md")
        try FileManager.default.moveItem(at: source, to: destination)
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        let note = try fake.note("n1")
        XCTAssertEqual(note.summary.title, "Renamed")
        XCTAssertEqual(note.summary.folderPath, ["Sync", "Child"])
    }

    func testNewMarkdownCreatesNoteAndDryRunDoesNotMutate() throws {
        let fake = fixture(), root = try root(), sync = MarkdownSync(reader: fake, writer: fake)
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        try "new body".write(to: root.appendingPathComponent("New.md"), atomically: true, encoding: .utf8)
        let dry = try sync.run(SyncOptions(directory: root, folder: "Sync", dryRun: true))
        XCTAssertTrue(dry.actions.contains { $0.kind == .createNote })
        XCTAssertThrowsError(try fake.note("New"))
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        XCTAssertEqual(try fake.note("New").document?.text, "new body")
    }

    func testNestedMarkdownCreatesAndUpdatesWithAssetsResolvedFromItsOwnDirectory() throws {
        let fake = fixture(), root = try root()
        let writer = AssetResolvingWriter(fake)
        let sync = MarkdownSync(reader: fake, writer: writer)
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        let child = root.appendingPathComponent("Child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let movedDraft = child.appendingPathComponent("Draft.md")
        try FileManager.default.moveItem(at: root.appendingPathComponent("Draft.md"), to: movedDraft)
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        let reviewed = try NoteRevision.value(fake.note("id:n1"))
        var draft = MarkdownFile.parse(try String(contentsOf: movedDraft), fallbackTitle: "Draft")
        draft.body = "updated\n\n![diagram](image.png)"
        try draft.rendered().write(to: movedDraft, atomically: true, encoding: .utf8)
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync"))

        try "![diagram](image.png)".write(
            to: child.appendingPathComponent("Nested.md"), atomically: true, encoding: .utf8
        )
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync"))

        XCTAssertEqual(writer.recorder.values, [child.standardizedFileURL, child.standardizedFileURL])
        XCTAssertEqual(writer.recorder.reviewed, [reviewed])
    }

    func testOverlappingEditsWriteConflictMarkersAndDoNotOverwriteNotes() throws {
        let fake = fixture(), root = try root(), sync = MarkdownSync(reader: fake, writer: fake)
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        let file = root.appendingPathComponent("Draft.md")
        var local = MarkdownFile.parse(try String(contentsOf: file), fallbackTitle: "Draft")
        local.body = "one\nLOCAL\nthree"; try local.rendered().write(to: file, atomically: true, encoding: .utf8)
        _ = try fake.replaceBody("n1", markdown: "one\nREMOTE\nthree")
        let report = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        XCTAssertEqual(report.conflicts, 1)
        let conflicted = try String(contentsOf: file)
        XCTAssertTrue(conflicted.contains("<<<<<<< LOCAL")); XCTAssertTrue(conflicted.contains("REMOTE"))
        XCTAssertEqual(try fake.note("n1").document?.text, "one\nREMOTE\nthree")
        let repeated = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        XCTAssertEqual(repeated.conflicts, 1)
        try conflicted.replacingOccurrences(of: "<<<<<<< LOCAL\n", with: "").write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(try sync.run(SyncOptions(directory: root, folder: "Sync")).conflicts, 1)
        XCTAssertEqual(try fake.note("n1").document?.text, "one\nREMOTE\nthree")
        var resolved = MarkdownFile.parse(try String(contentsOf: file), fallbackTitle: "Draft")
        resolved.body = "one\nLOCAL and REMOTE\nthree"
        try resolved.rendered().write(to: file, atomically: true, encoding: .utf8)
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        XCTAssertEqual(try fake.note("n1").document?.text, resolved.body)
    }

    func testRemoteDeleteIsRestoredByDefault() throws {
        let fake = fixture(), root = try root(), sync = MarkdownSync(reader: fake, writer: fake)
        _ = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        _ = try fake.deleteNote("n1")
        let report = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        XCTAssertTrue(report.actions.contains { $0.kind == .restore })
        let active = try fake.notes(NoteQuery(folder: "Sync"))
        XCTAssertEqual(active.count, 1); XCTAssertEqual(active[0].title, "Draft")
    }

    func testRefusesAttachmentRoundTrip() throws {
        let fake = fixture(), root = try root()
        var note = try fake.note("n1")
        note.attachments = [Attachment(id: "a", typeUTI: "public.png")]
        note.summary.attachmentCount = 1
        let withAttachment = InMemoryNotes(accounts: try fake.accounts(), folders: try fake.folders(account: nil), notes: [note])
        let report = try MarkdownSync(reader: withAttachment, writer: withAttachment).run(SyncOptions(directory: root, folder: "Sync"))
        XCTAssertEqual(report.refusedAttachments, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Draft.md").path))
    }

    func testUnknownCreateIsReadBeforeAnyRetry() throws {
        let fake = fixture(), root = try root()
        _ = try MarkdownSync(reader: fake, writer: fake).run(SyncOptions(directory: root, folder: "Sync"))
        try "new".write(to: root.appendingPathComponent("New.md"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try MarkdownSync(reader: fake, writer: UnknownAfterWrite(fake, operation: .create))
            .run(SyncOptions(directory: root, folder: "Sync"))) { error in
                guard case NotesSyncError.writeUnknown = error else { return XCTFail("Unexpected error: \(error)") }
            }
        _ = try MarkdownSync(reader: fake, writer: fake).run(SyncOptions(directory: root, folder: "Sync"))
        XCTAssertEqual(try fake.notes(NoteQuery(folder: "Sync")).filter { $0.title == "New" }.count, 1)
    }

    func testUnknownReplaceConvergesWithoutRepeatingBodyWrite() throws {
        let fake = fixture(), root = try root(), file = root.appendingPathComponent("Draft.md")
        _ = try MarkdownSync(reader: fake, writer: fake).run(SyncOptions(directory: root, folder: "Sync"))
        var markdown = MarkdownFile.parse(try String(contentsOf: file), fallbackTitle: "Draft")
        markdown.body = "changed"; try markdown.rendered().write(to: file, atomically: true, encoding: .utf8)
        let writer = UnknownAfterWrite(fake, operation: .replace), sync = MarkdownSync(reader: fake, writer: writer)
        XCTAssertThrowsError(try sync.run(SyncOptions(directory: root, folder: "Sync")))
        let report = try sync.run(SyncOptions(directory: root, folder: "Sync"))
        XCTAssertTrue(report.actions.contains { $0.message.contains("same body") })
        XCTAssertEqual(try fake.note("n1").document?.text, "changed")
        XCTAssertEqual(writer.calls[.replace], 1)
    }

    func testRecoveryOfAnUncertainFolderWriteKeepsALaterUndo() throws {
        for merged in [false, true] {
            let notes = fixture(), root = try root(), file = root.appendingPathComponent("Draft.md")
            let options = SyncOptions(directory: root, folder: "Sync")
            let writer = UnknownAfterWrite(notes, operation: .replace)
            let sync = MarkdownSync(reader: notes, writer: writer)
            if !merged { _ = try notes.replaceBody("id:n1", markdown: "one") }
            _ = try sync.run(options)
            let original = try String(contentsOf: file, encoding: .utf8)
            try Data(original.replacingOccurrences(of: "one", with: "submitted").utf8).write(to: file)
            if merged {
                _ = try notes.replaceBody("id:n1", markdown: "one\ntwo\nremote")
                // Model the native conversion of Markdown paragraphs to Notes text.
                writer.onReplace = {
                    let text = try XCTUnwrap(notes.note("id:n1").document?.text)
                    _ = try notes.replaceBody("id:n1", markdown: text.replacingOccurrences(of: "\n\n", with: "\n"))
                }
            }
            XCTAssertThrowsError(try sync.run(options)) { error in
                guard case NotesSyncError.writeUnknown = error else { return XCTFail("Unexpected error: \(error)") }
            }
            try Data(original.utf8).write(to: file)
            let preview = try sync.run(SyncOptions(directory: root, folder: "Sync", dryRun: true))
            XCTAssertEqual(preview.actions.map(\.kind), [.updateNote])
            XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8))
            XCTAssertEqual(writer.calls[.replace], 1)
            writer.outcome = .verified
            _ = try sync.run(options)
            XCTAssertEqual(try notes.note("id:n1").document?.text, merged ? "one\ntwo\nremote" : "one")
            XCTAssertTrue(try sync.run(options).actions.isEmpty)
            XCTAssertEqual(writer.calls[.replace], 2)
        }
    }

    func testUndoingAnUncertainRenameOrMoveDoesNotLoseTheLaterFileChange() throws {
        for change in ["filename", "header", "folder"] {
            let notes = fixture(), root = try root(), original = root.appendingPathComponent("Draft.md")
            let operation: UnknownAfterWrite.Operation = change == "folder" ? .move : .rename
            let writer = UnknownAfterWrite(notes, operation: operation), sync = MarkdownSync(reader: notes, writer: writer)
            let options = SyncOptions(directory: root, folder: "Sync")
            _ = try notes.createFolder(name: "Child", parent: "f", account: "a")
            _ = try sync.run(options)
            let source = try String(contentsOf: original, encoding: .utf8)
            let edited = root.appendingPathComponent(change == "folder" ? "Child/Draft.md" : "Updated.md")
            if change == "header" {
                try Data(source.replacingOccurrences(of: "title: \"Draft\"", with: "title: \"Updated\"").utf8).write(to: original)
            } else {
                try FileManager.default.createDirectory(at: edited.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: original, to: edited)
            }
            XCTAssertThrowsError(try sync.run(options)) { error in
                guard case NotesSyncError.writeUnknown = error else { return XCTFail("Unexpected error: \(error)") }
            }
            if change == "header" { try Data(source.utf8).write(to: original) }
            else { try FileManager.default.moveItem(at: edited, to: original) }
            let preview = try sync.run(SyncOptions(directory: root, folder: "Sync", dryRun: true))
            XCTAssertEqual(preview.actions.map(\.kind), [.updateNote], change)
            XCTAssertEqual(try Data(contentsOf: original), Data(source.utf8))
            writer.outcome = .verified
            _ = try sync.run(options)
            let summary = try notes.note("id:n1").summary
            XCTAssertEqual(summary.title, "Draft", change)
            XCTAssertEqual(summary.folderPath, ["Sync"], change)
            XCTAssertTrue(FileManager.default.fileExists(atPath: original.path), change)
            XCTAssertTrue(try sync.run(options).actions.isEmpty, change)
            XCTAssertEqual(writer.calls[operation], 2, change)
        }
    }

    func testUnknownRenameMoveDeleteAndFolderCreateArePersistedBeforeReturn() throws {
        func expectUnknown(_ operation: UnknownAfterWrite.Operation, mutate: (URL, InMemoryNotes) throws -> SyncOptions,
                           verify: (InMemoryNotes) throws -> Void) throws {
            let fake = fixture(), root = try root()
            _ = try MarkdownSync(reader: fake, writer: fake).run(SyncOptions(directory: root, folder: "Sync"))
            let options = try mutate(root, fake), writer = UnknownAfterWrite(fake, operation: operation)
            let sync = MarkdownSync(reader: fake, writer: writer)
            XCTAssertThrowsError(try sync.run(options)) { error in
                guard case NotesSyncError.writeUnknown = error else { return XCTFail("Unexpected error: \(error)") }
            }
            _ = try sync.run(options)
            XCTAssertEqual(writer.calls[operation], 1)
            try verify(fake)
        }

        try expectUnknown(.rename, mutate: { root, _ in
            try FileManager.default.moveItem(at: root.appendingPathComponent("Draft.md"), to: root.appendingPathComponent("Renamed.md"))
            return SyncOptions(directory: root, folder: "Sync")
        }, verify: { XCTAssertEqual(try $0.note("n1").summary.title, "Renamed") })

        try expectUnknown(.createFolder, mutate: { root, _ in
            let child = root.appendingPathComponent("Child", isDirectory: true)
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: root.appendingPathComponent("Draft.md"), to: child.appendingPathComponent("Draft.md"))
            return SyncOptions(directory: root, folder: "Sync")
        }, verify: { XCTAssertEqual(try $0.note("n1").summary.folderPath, ["Sync", "Child"]) })

        try expectUnknown(.move, mutate: { root, fake in
            _ = try fake.createFolder(name: "Existing", parent: "Sync", account: "A")
            let child = root.appendingPathComponent("Existing", isDirectory: true)
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: root.appendingPathComponent("Draft.md"), to: child.appendingPathComponent("Draft.md"))
            return SyncOptions(directory: root, folder: "Sync")
        }, verify: { XCTAssertEqual(try $0.note("n1").summary.folderPath, ["Sync", "Existing"]) })

        try expectUnknown(.delete, mutate: { root, _ in
            try FileManager.default.removeItem(at: root.appendingPathComponent("Draft.md"))
            return SyncOptions(directory: root, folder: "Sync", propagateDeletes: true)
        }, verify: { XCTAssertTrue(try $0.note("n1").summary.isDeleted) })
    }
}
