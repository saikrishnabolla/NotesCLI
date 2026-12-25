import Foundation
import NotesCore
import XCTest
@testable import NotesSync

final class SingleFileSyncTests: XCTestCase {
    private final class PushBackend: NotesReading, NotesWriting, @unchecked Sendable {
        let notes: InMemoryNotes
        let outcome: WriteOutcome
        let transform: (String) -> String
        var onWriteCheck: (() throws -> Void)?
        var onReplace: (() throws -> Void)?
        private(set) var replacements = 0
        init(_ notes: InMemoryNotes, outcome: WriteOutcome, transform: @escaping (String) -> String = { $0 }) {
            self.notes = notes
            self.outcome = outcome
            self.transform = transform
        }
        func accounts() throws -> [Account] { try notes.accounts() }
        func folders(account: String?) throws -> [Folder] { try notes.folders(account: account) }
        func notes(_ query: NoteQuery) throws -> [NoteSummary] { try notes.notes(query) }
        func tags() throws -> [String: Int] { try notes.tags() }
        func note(_ ref: String) throws -> Note { try notes.note(ref) }
        func noteForWriteCheck(id: String) throws -> Note {
            try onWriteCheck?()
            return try notes.noteForWriteCheck(id: id)
        }
        func createNote(title: String, markdown: String, folder: String?) throws -> WriteResult { try notes.createNote(title: title, markdown: markdown, folder: folder) }
        func replaceBody(_ ref: String, markdown: String) throws -> WriteResult {
            replacements += 1
            let result = try notes.replaceBody(ref, markdown: transform(markdown))
            try onReplace?()
            return WriteResult(outcome: outcome, noteID: result.noteID)
        }
        func appendToNote(_ ref: String, markdown: String) throws -> WriteResult { try notes.appendToNote(ref, markdown: markdown) }
        func renameNote(_ ref: String, title: String) throws -> WriteResult { try notes.renameNote(ref, title: title) }
        func moveNote(_ ref: String, toFolder: String) throws -> WriteResult { try notes.moveNote(ref, toFolder: toFolder) }
        func deleteNote(_ ref: String) throws -> WriteResult { try notes.deleteNote(ref) }
        func createFolder(name: String, parent: String?, account: String?) throws -> WriteResult { try notes.createFolder(name: name, parent: parent, account: account) }
        func renameFolder(_ ref: String, name: String) throws -> WriteResult { try notes.renameFolder(ref, name: name) }
        func deleteFolder(_ ref: String) throws -> WriteResult { try notes.deleteFolder(ref) }
    }

    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("notescli-file-sync-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testPullDoesNotOverwriteAnUntrackedFileOrOneWhoseIDWasRemoved() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        let sync = SingleFileSync(reader: notes, writer: nil)
        let sidecar = root.appendingPathComponent(".notescli/note.md.json")
        for draft in ["Unrelated draft", MarkdownFile(noteID: "welcome", title: "Draft", modified: nil, body: "New local edit").rendered()] {
            try Data(draft.utf8).write(to: path)
            for dryRun in [true, false] {
                XCTAssertThrowsError(try sync.pull(note: "welcome", to: path, dryRun: dryRun))
                XCTAssertEqual(try Data(contentsOf: path), Data(draft.utf8))
                XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
            }
        }
        try FileManager.default.removeItem(at: path)
        _ = try sync.pull(note: "welcome", to: path)
        let before = try Data(contentsOf: sidecar)
        let replacement = Data("Another file".utf8)
        try replacement.write(to: path)
        _ = try notes.replaceBody("welcome", markdown: "A change in Notes")
        XCTAssertThrowsError(try sync.pull(note: "welcome", to: path))
        XCTAssertEqual(try Data(contentsOf: path), replacement)
        XCTAssertEqual(try Data(contentsOf: sidecar), before)
    }

    func testPullLeavesLinksAndTheirTargetsAlone() throws {
        let root = try root(), link = root.appendingPathComponent("link.md"), target = root.appendingPathComponent("file.md")
        let sync = SingleFileSync(reader: InMemoryNotes.sample(), writer: nil)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        for exists in [false, true] {
            if exists { try Data("Unrelated draft".utf8).write(to: target) }
            XCTAssertThrowsError(try sync.pull(note: "welcome", to: link))
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
            XCTAssertEqual(FileManager.default.fileExists(atPath: target.path), exists)
            if exists { XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "Unrelated draft") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".notescli").path))
    }

    func testPushAndDiffCannotUseAnAliasWithoutTheRealHistory() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        let link = root.appendingPathComponent("alias.md"), sync = SingleFileSync(reader: notes, writer: notes)
        _ = try sync.pull(note: "welcome", to: path)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: path)
        _ = try notes.replaceBody("welcome", markdown: "Newer edit in Notes")
        XCTAssertThrowsError(try sync.diff(link))
        XCTAssertThrowsError(try sync.push(from: link, dryRun: true))
        XCTAssertThrowsError(try sync.push(from: link))
        XCTAssertEqual(try notes.note("welcome").document?.text, "Newer edit in Notes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".notescli/alias.md.json").path))
    }

    func testNestedHeaderFieldsNeverSelectAnotherNoteAndDuplicateIDsAreRefused() throws {
        let notes = InMemoryNotes.sample(), path = try root().appendingPathComponent("note.md")
        let sync = SingleFileSync(reader: notes, writer: notes)
        let other = try notes.note("shopping").document?.text
        _ = try sync.pull(note: "welcome", to: path)
        let nested = "editor:\n  notes-id: shopping\n  title: Rowan\n  modified: yesterday\n# keep this comment\n"
        let text = try String(contentsOf: path, encoding: .utf8).replacingOccurrences(of: "modified:", with: nested + "modified:")
        try Data(text.utf8).write(to: path)
        _ = try notes.replaceBody("welcome", markdown: "New remote text")
        XCTAssertEqual(try sync.push(from: path).action, .updateLocal)
        let result = try String(contentsOf: path, encoding: .utf8)
        XCTAssertTrue(result.contains(nested))
        XCTAssertEqual(MarkdownFile.parse(result, fallbackTitle: "note").noteID, "welcome")
        let duplicate = text.replacingOccurrences(of: "editor:", with: "notes-id: shopping\neditor:")
        try Data(duplicate.utf8).write(to: path)
        XCTAssertThrowsError(try sync.push(from: path))
        XCTAssertThrowsError(try sync.pull(note: "welcome", to: path))
        XCTAssertEqual(try Data(contentsOf: path), Data(duplicate.utf8))
        XCTAssertEqual(try notes.note("shopping").document?.text, other)
        XCTAssertEqual(try notes.note("welcome").document?.text, "New remote text")
    }

    func testPullCanRebuildMissingHistoryForAnIdenticalCopyWithoutRewritingIt() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        let sync = SingleFileSync(reader: notes, writer: nil)
        let sidecar = root.appendingPathComponent(".notescli/note.md.json")
        _ = try sync.pull(note: "welcome", to: path)
        let contents = try String(contentsOf: path, encoding: .utf8)
            .replacingOccurrences(of: "modified:", with: "editor: Rowan\nmodified:")
        try Data(contents.utf8).write(to: path)
        try FileManager.default.removeItem(at: sidecar)
        XCTAssertEqual(try sync.pull(note: "welcome", to: path, dryRun: true).action, .unchanged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertEqual(try sync.pull(note: "welcome", to: path).action, .unchanged)
        XCTAssertEqual(try Data(contentsOf: path), Data(contents.utf8))
        XCTAssertEqual(try sync.diff(path).action, .unchanged)
    }

    func testPullStoresSidecarAndMergesNonOverlappingChanges() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        let sync = SingleFileSync(reader: notes, writer: notes)
        XCTAssertEqual(try sync.pull(note: "welcome", to: path).action, .pull)
        XCTAssertTrue(try String(contentsOf: path).contains("notes-id: \"welcome\""))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".notescli/note.md.json").path))
        var local = MarkdownFile.parse(try String(contentsOf: path), fallbackTitle: "note")
        local.body = "LOCAL\n" + local.body; try local.rendered().write(to: path, atomically: true, encoding: .utf8)
        _ = try notes.replaceBody("welcome", markdown: (try notes.note("welcome").document?.text ?? "") + "\nREMOTE")
        XCTAssertEqual(try sync.pull(note: "welcome", to: path).conflicts, 0)
        let merged = try String(contentsOf: path)
        XCTAssertTrue(merged.contains("LOCAL")); XCTAssertTrue(merged.contains("REMOTE"))
    }

    func testDiffAndPushUseTheIDSelectedByPull() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        _ = try notes.renameNote("shopping", title: "welcome")
        let other = try notes.note("id:shopping")
        let sync = SingleFileSync(reader: notes, writer: notes)
        XCTAssertEqual(try sync.pull(note: "title:welcome", to: path, dryRun: true).noteID, "shopping")
        XCTAssertEqual(try sync.pull(note: "id:welcome", to: path).noteID, "welcome")
        var local = MarkdownFile.parse(try String(contentsOf: path, encoding: .utf8), fallbackTitle: "note")
        XCTAssertEqual(local.noteID, "welcome")
        local.body = "Edited draft"
        try local.rendered().write(to: path, atomically: true, encoding: .utf8)

        XCTAssertEqual(try sync.diff(path).action, .push)
        XCTAssertEqual(try sync.push(from: path).action, .push)
        XCTAssertEqual(try notes.note("id:welcome").document?.text, local.body)
        XCTAssertEqual(try notes.note("id:shopping").document?.text, other.document?.text)
    }

    func testPushBindsTheReviewedFileAndNoteAcrossBackup() throws {
        let notes = InMemoryNotes.sample(), path = try root().appendingPathComponent("note.md")
        let approved = try notes.note("welcome"), other = try notes.note("shopping")
        let file = MarkdownFile(noteID: "welcome", title: "Draft", modified: nil, body: "Approved")
        let sync = SingleFileSync(reader: notes, writer: notes)
        var changed = file
        changed.noteID = "shopping"
        try changed.rendered().write(to: path, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try sync.push(from: path, reviewed: (file.rendered(), approved))) {
            XCTAssertEqual(($0 as? NotesError)?.code, "stale_file")
        }
        XCTAssertEqual(try notes.note("shopping").document?.text, other.document?.text)
        let withExtraField = file.rendered().replacingOccurrences(of: "modified:", with: "editor: Rowan\nmodified:")
        try withExtraField.write(to: path, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try sync.push(from: path, reviewed: (file.rendered(), approved))) {
            XCTAssertEqual(($0 as? NotesError)?.code, "stale_file")
        }
        try file.rendered().write(to: path, atomically: true, encoding: .utf8)
        _ = try notes.replaceBody("welcome", markdown: "Edited during backup")
        XCTAssertThrowsError(try sync.push(from: path, reviewed: (file.rendered(), approved))) {
            XCTAssertEqual(($0 as? NotesError)?.code, "stale_note")
        }
        XCTAssertEqual(try notes.note("welcome").document?.text, "Edited during backup")
        XCTAssertEqual(try sync.push(from: path, reviewed: (file.rendered(), notes.note("welcome"))).action, .push)
        XCTAssertEqual(try notes.note("welcome").document?.text, file.body)
    }

    func testPushChecksTheFileAgainAfterReadingNotes() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        let backend = PushBackend(notes, outcome: .verified)
        let sync = SingleFileSync(reader: backend, writer: backend)
        let note = try notes.note("welcome")
        let file = MarkdownFile(noteID: "welcome", title: "Draft", modified: nil, body: "First edit")
        try file.rendered().write(to: path, atomically: true, encoding: .utf8)
        // An editor can change a field that MarkdownFile.parse doesn't retain.
        let later = file.rendered().replacingOccurrences(of: "modified:", with: "editor: Rowan\nmodified:")
        backend.onWriteCheck = { try later.write(to: path, atomically: true, encoding: .utf8) }

        XCTAssertThrowsError(try sync.push(from: path, reviewed: (file.rendered(), note))) {
            XCTAssertEqual(($0 as? NotesError)?.code, "stale_file")
        }
        XCTAssertEqual(backend.replacements, 0)
        XCTAssertEqual(try notes.note("welcome").document?.text, note.document?.text)
        XCTAssertEqual(try Data(contentsOf: path), Data(later.utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".notescli/note.md.json").path))
    }

    func testPushKeepsConcurrentEditsWhenUpdatingTheFileOrWritingConflictMarkers() throws {
        for conflict in [false, true] {
            let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
            let backend = PushBackend(notes, outcome: .verified)
            let sync = SingleFileSync(reader: backend, writer: backend)
            _ = try sync.pull(note: "welcome", to: path)
            let sidecar = root.appendingPathComponent(".notescli/note.md.json")
            let before = try Data(contentsOf: sidecar)
            var file = MarkdownFile.parse(try String(contentsOf: path, encoding: .utf8), fallbackTitle: "note")
            if conflict {
                file.body = "Earlier file edit"
                try file.rendered().write(to: path, atomically: true, encoding: .utf8)
            }
            _ = try notes.replaceBody("welcome", markdown: "Remote edit")
            file.body = "Later file edit"
            let later = file.rendered()
            backend.onWriteCheck = { try later.write(to: path, atomically: true, encoding: .utf8) }
            XCTAssertThrowsError(try sync.push(from: path)) {
                XCTAssertEqual(($0 as? NotesError)?.code, "stale_file")
            }
            XCTAssertEqual(try Data(contentsOf: path), Data(later.utf8))
            XCTAssertEqual(try Data(contentsOf: sidecar), before)
            XCTAssertEqual(try notes.note("welcome").document?.text, "Remote edit")
            XCTAssertEqual(backend.replacements, 0)
        }
    }

    func testDiffRejectsSidecarFromAnotherNote() throws {
        let notes = InMemoryNotes.sample(), path = try root().appendingPathComponent("note.md")
        let sync = SingleFileSync(reader: notes, writer: notes)
        _ = try sync.pull(note: "welcome", to: path)
        let file = MarkdownFile(noteID: "shopping", title: "Other note", modified: nil, body: "A different draft")
        try file.rendered().write(to: path, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try sync.diff(path)) { error in
            guard case NotesSyncError.invalidState = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: path), Data(file.rendered().utf8))
    }

    func testVerifiedMergeKeepsEditsMadeWhileNotesWasSavingUntilPull() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        let sidecar = root.appendingPathComponent(".notescli/note.md.json")
        let writer = PushBackend(notes, outcome: .verified) { $0.replacingOccurrences(of: "\n\n", with: "\n") }
        let sync = SingleFileSync(reader: notes, writer: writer)
        _ = try notes.replaceBody("welcome", markdown: "start\nmiddle\nend")
        _ = try sync.pull(note: "welcome", to: path)
        let file = MarkdownFile(noteID: "welcome", title: "Draft", modified: nil, body: "LOCAL\n\nmiddle\n\nend")
        try file.rendered().write(to: path, atomically: true, encoding: .utf8)
        _ = try notes.replaceBody("welcome", markdown: "start\nmiddle\nREMOTE")
        let later = file.rendered().replacingOccurrences(of: "LOCAL", with: "LATER")
        writer.onReplace = { try later.write(to: path, atomically: true, encoding: .utf8) }

        let report = try sync.push(from: path, reviewed: (file.rendered(), notes.note("welcome")))
        XCTAssertEqual(report.action, .pending)
        XCTAssertTrue(report.changed)
        XCTAssertEqual(try Data(contentsOf: path), Data(later.utf8))
        XCTAssertEqual(try notes.note("welcome").document?.text, "LOCAL\nmiddle\nREMOTE")

        writer.onReplace = nil
        let pending = try Data(contentsOf: sidecar)
        let retry = SingleFileSync(reader: notes, writer: writer)
        XCTAssertEqual(try retry.diff(path).action, .pending)
        XCTAssertEqual(try retry.push(from: path, dryRun: true).action, .pending)
        XCTAssertEqual(try retry.push(from: path).action, .pending)
        _ = try notes.appendToNote("welcome", markdown: "MORE")
        XCTAssertEqual(try retry.push(from: path).action, .pending)
        XCTAssertEqual(try Data(contentsOf: path), Data(later.utf8))
        XCTAssertEqual(try Data(contentsOf: sidecar), pending)
        XCTAssertEqual(writer.replacements, 1)
        XCTAssertEqual(try retry.pull(note: "welcome", to: path).action, .pull)
        XCTAssertEqual(MarkdownFile.parse(try String(contentsOf: path, encoding: .utf8), fallbackTitle: "note").body,
                       "LATER\n\nmiddle\n\nREMOTE\n\nMORE")
        XCTAssertEqual(try retry.push(from: path).action, .push)
        XCTAssertEqual(try notes.note("welcome").document?.text, "LATER\nmiddle\nREMOTE\nMORE")
        XCTAssertEqual(writer.replacements, 2)
    }

    func testMissingFileIDCannotTargetANoteByTitle() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        _ = try notes.renameNote("shopping", title: "missing-id")
        let original = try notes.note("id:shopping").document?.text
        let file = MarkdownFile(noteID: "missing-id", title: "Draft", modified: nil, body: "Private draft")
        try file.rendered().write(to: path, atomically: true, encoding: .utf8)
        let sync = SingleFileSync(reader: notes, writer: notes)

        XCTAssertThrowsError(try sync.diff(path)) { XCTAssertEqual(($0 as? NotesError)?.code, "note_not_found") }
        for dryRun in [true, false] {
            XCTAssertThrowsError(try sync.push(from: path, dryRun: dryRun)) {
                XCTAssertEqual(($0 as? NotesError)?.code, "note_not_found")
            }
        }
        XCTAssertEqual(try notes.note("id:shopping").document?.text, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".notescli/note.md.json").path))
    }

    func testPushWritesConflictMarkersAndDryRunDoesNotWriteNotes() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        let sync = SingleFileSync(reader: notes, writer: notes)
        _ = try sync.pull(note: "welcome", to: path)
        var local = MarkdownFile.parse(try String(contentsOf: path), fallbackTitle: "note")
        local.body = "LOCAL"; try local.rendered().write(to: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(try sync.push(from: path, dryRun: true).action, .push)
        XCTAssertNotEqual(try notes.note("welcome").document?.text, "LOCAL")
        _ = try notes.replaceBody("welcome", markdown: "REMOTE")
        let report = try sync.push(from: path)
        XCTAssertEqual(report.action, .conflict); XCTAssertEqual(report.conflicts, 1)
        XCTAssertTrue(try String(contentsOf: path).contains("<<<<<<< LOCAL"))
        XCTAssertEqual(try notes.note("welcome").document?.text, "REMOTE")
        XCTAssertEqual(try sync.push(from: path).action, .conflict)
        XCTAssertEqual(try notes.note("welcome").document?.text, "REMOTE")
        local = MarkdownFile.parse(try String(contentsOf: path), fallbackTitle: "note")
        local.body = "LOCAL\n||||||| BASE\nprevious"
        try local.rendered().write(to: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(try sync.diff(path).action, .conflict)
        XCTAssertEqual(try sync.pull(note: "welcome", to: path).action, .conflict)
        XCTAssertEqual(try sync.push(from: path).action, .conflict)
        XCTAssertEqual(try notes.note("welcome").document?.text, "REMOTE")
        local.body = "RESOLVED"; try local.rendered().write(to: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(try sync.push(from: path).action, .push)
        XCTAssertEqual(try notes.note("welcome").document?.text, "RESOLVED")
    }

    func testPushRefusesAttachmentLoss() throws {
        let sample = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        var note = try sample.note("welcome")
        note.attachments = [Attachment(id: "asset", typeUTI: "public.png")]; note.summary.attachmentCount = 1
        let notes = InMemoryNotes(accounts: try sample.accounts(), folders: try sample.folders(account: nil), notes: [note])
        let sync = SingleFileSync(reader: notes, writer: notes)
        _ = try sync.pull(note: "welcome", to: path)
        var local = MarkdownFile.parse(try String(contentsOf: path), fallbackTitle: "note")
        local.body += "changed"; try local.rendered().write(to: path, atomically: true, encoding: .utf8)
        let report = try sync.push(from: path)
        XCTAssertEqual(report.action, .refused); XCTAssertTrue(report.refusedAttachments)
    }

    func testUnknownPushIsPersistedAndNotRetried() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        _ = try SingleFileSync(reader: notes, writer: notes).pull(note: "welcome", to: path)
        var local = MarkdownFile.parse(try String(contentsOf: path), fallbackTitle: "note")
        local.body = "changed"; try local.rendered().write(to: path, atomically: true, encoding: .utf8)
        let writer = PushBackend(notes, outcome: .unknown), sync = SingleFileSync(reader: notes, writer: writer)
        XCTAssertThrowsError(try sync.push(from: path)) { error in
            guard case NotesSyncError.writeUnknown = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(try sync.push(from: path).action, .unchanged)
        XCTAssertEqual(writer.replacements, 1)
    }

    func testUnverifiedPushDoesNotRepeatWhenTheNoteCannotConfirmIt() throws {
        let notes = InMemoryNotes.sample(), path = try root().appendingPathComponent("note.md")
        let writer = PushBackend(notes, outcome: .unverified, transform: { _ in "other" })
        let sync = SingleFileSync(reader: notes, writer: writer)
        let file = MarkdownFile(noteID: "welcome", title: "Welcome", modified: nil, body: "draft")
        try Data(file.rendered().utf8).write(to: path)
        for _ in 0..<2 {
            XCTAssertThrowsError(try sync.push(from: path)) { error in
                guard case NotesSyncError.writeUnknown = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
        XCTAssertEqual(writer.replacements, 1)
        XCTAssertEqual(try Data(contentsOf: path), Data(file.rendered().utf8))
    }

    func testConfirmedPushKeepsLaterEditsUntilAnotherExplicitPush() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        let sidecar = root.appendingPathComponent(".notescli/note.md.json")
        let writer = PushBackend(notes, outcome: .unknown), sync = SingleFileSync(reader: notes, writer: writer)
        var file = MarkdownFile(noteID: "welcome", title: "Draft", modified: nil, body: "First edit")
        try file.rendered().write(to: path, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try sync.push(from: path))
        let pending = try Data(contentsOf: sidecar)

        file.body = "<<<<<<< LOCAL\nlater\n=======\nother\n>>>>>>> NOTES"
        try file.rendered().write(to: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(try sync.push(from: path).action, .conflict)
        XCTAssertEqual(try Data(contentsOf: path), Data(file.rendered().utf8))
        XCTAssertEqual(try Data(contentsOf: sidecar), pending)

        file.body = "Later edit"
        try file.rendered().write(to: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(try sync.push(from: path, dryRun: true).action, .pending)
        XCTAssertEqual(try Data(contentsOf: sidecar), pending)
        XCTAssertEqual(try sync.push(from: path).action, .pending)
        XCTAssertEqual(try Data(contentsOf: path), Data(file.rendered().utf8))
        XCTAssertEqual(try notes.note("welcome").document?.text, "First edit")
        XCTAssertEqual(writer.replacements, 1)
        XCTAssertEqual(try sync.diff(path).action, .push)
        XCTAssertEqual(try SingleFileSync(reader: notes, writer: notes).push(from: path).action, .push)
        XCTAssertEqual(try notes.note("welcome").document?.text, file.body)
    }

    func testConfirmedMergeKeepsNotesChangesWhenFileWasEditedAgain() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        let writer = PushBackend(notes, outcome: .unknown) { $0.replacingOccurrences(of: "\n\n", with: "\n") }
        let sync = SingleFileSync(reader: notes, writer: writer)
        _ = try notes.replaceBody("welcome", markdown: "start\nmiddle\nend")
        _ = try sync.pull(note: "welcome", to: path)
        var file = MarkdownFile(noteID: "welcome", title: "Draft", modified: nil, body: "LOCAL\n\nmiddle\n\nend")
        try file.rendered().write(to: path, atomically: true, encoding: .utf8)
        _ = try notes.replaceBody("welcome", markdown: "start\nmiddle\nREMOTE")
        XCTAssertThrowsError(try sync.push(from: path))
        XCTAssertEqual(try sync.push(from: path, dryRun: true).action, .updateLocal)
        XCTAssertEqual(try Data(contentsOf: path), Data(file.rendered().utf8))

        file.body = "LOCAL\n\nLATER\n\nend"
        try file.rendered().write(to: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(try sync.push(from: path).action, .pending)
        XCTAssertEqual(try sync.push(from: path).action, .pending)
        XCTAssertEqual(try Data(contentsOf: path), Data(file.rendered().utf8))
        XCTAssertEqual(try notes.note("welcome").document?.text, "LOCAL\nmiddle\nREMOTE")
        XCTAssertEqual(writer.replacements, 1)
        XCTAssertEqual(try sync.pull(note: "welcome", to: path).action, .pull)
        XCTAssertEqual(MarkdownFile.parse(try String(contentsOf: path), fallbackTitle: "note").body, "LOCAL\n\nLATER\n\nREMOTE")
    }

    func testRecoveringUnknownMergePreservesUndoAndHeaderWithOrWithoutRetry() throws {
        for retry in [false, true] {
            let notes = InMemoryNotes.sample(), path = try root().appendingPathComponent("note.md")
            let writer = PushBackend(notes, outcome: .unknown) { $0.replacingOccurrences(of: "\n\n", with: "\n") }
            let sync = SingleFileSync(reader: notes, writer: writer)
            _ = try notes.replaceBody("welcome", markdown: "start\nmiddle\nend")
            _ = try sync.pull(note: "welcome", to: path)
            let undo = try String(contentsOf: path, encoding: .utf8)
                .replacingOccurrences(of: "modified:", with: "editor: Rowan\nlabels:\n  - draft\nmodified:")
            try Data(undo.replacingOccurrences(of: "start", with: "LOCAL").utf8).write(to: path)
            _ = try notes.replaceBody("welcome", markdown: "start\nmiddle\nREMOTE")
            XCTAssertThrowsError(try sync.push(from: path))
            try Data(undo.utf8).write(to: path)
            if retry {
                XCTAssertEqual(try sync.push(from: path).action, .pending)
                _ = try notes.appendToNote("welcome", markdown: "MORE")
            }
            XCTAssertEqual(try sync.pull(note: "welcome", to: path, dryRun: true).action, .pull)
            XCTAssertEqual(try Data(contentsOf: path), Data(undo.utf8))
            XCTAssertEqual(try sync.pull(note: "welcome", to: path).action, .pull)
            let text = try String(contentsOf: path, encoding: .utf8)
            XCTAssertTrue(text.contains("editor: Rowan\nlabels:\n  - draft\n"))
            XCTAssertEqual(MarkdownFile.parse(text, fallbackTitle: "note").body, "start\n\nmiddle\n\nREMOTE" + (retry ? "\n\nMORE" : ""))
            XCTAssertEqual(try sync.diff(path).action, .push)
            XCTAssertEqual(writer.replacements, 1)
        }
    }

    func testConfirmedMergeKeepsExtraHeaderFieldsAddedAfterDispatch() throws {
        let notes = InMemoryNotes.sample(), path = try root().appendingPathComponent("note.md")
        let writer = PushBackend(notes, outcome: .unknown) { $0.replacingOccurrences(of: "\n\n", with: "\n") }
        let sync = SingleFileSync(reader: notes, writer: writer)
        _ = try notes.replaceBody("welcome", markdown: "start\nmiddle\nend")
        _ = try sync.pull(note: "welcome", to: path)
        let local = try String(contentsOf: path, encoding: .utf8).replacingOccurrences(of: "start", with: "LOCAL")
        try Data(local.utf8).write(to: path)
        _ = try notes.replaceBody("welcome", markdown: "start\nmiddle\nREMOTE")
        XCTAssertThrowsError(try sync.push(from: path))
        let edited = local.replacingOccurrences(of: "modified:", with: "editor: Rowan\nmodified:")
        try Data(edited.utf8).write(to: path)
        XCTAssertEqual(try sync.push(from: path).action, .updateLocal)
        let text = try String(contentsOf: path, encoding: .utf8)
        XCTAssertTrue(text.contains("editor: Rowan\n"))
        XCTAssertEqual(MarkdownFile.parse(text, fallbackTitle: "note").body, "LOCAL\n\nmiddle\n\nREMOTE")
        XCTAssertEqual(writer.replacements, 1)
    }

    func testRecoveryRefusesAnEditedMergeWhenHistoryHasOnlyTheOriginalHash() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        let sidecar = root.appendingPathComponent(".notescli/note.md.json")
        let writer = PushBackend(notes, outcome: .unknown) { $0.replacingOccurrences(of: "\n\n", with: "\n") }
        let sync = SingleFileSync(reader: notes, writer: writer)
        _ = try notes.replaceBody("welcome", markdown: "start\nmiddle\nend")
        _ = try sync.pull(note: "welcome", to: path)
        let undo = try String(contentsOf: path, encoding: .utf8)
        try Data(undo.replacingOccurrences(of: "start", with: "LOCAL").utf8).write(to: path)
        _ = try notes.replaceBody("welcome", markdown: "start\nmiddle\nREMOTE")
        XCTAssertThrowsError(try sync.push(from: path))
        var state = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        XCTAssertEqual(state.removeValue(forKey: "pendingLocalBody") as? String, "LOCAL\n\nmiddle\n\nend")
        let legacy = try JSONSerialization.data(withJSONObject: state)
        try legacy.write(to: sidecar)
        try Data(undo.utf8).write(to: path)
        XCTAssertEqual(try sync.diff(path).action, .pending)
        XCTAssertEqual(try sync.push(from: path).action, .pending)
        XCTAssertEqual(try sync.pull(note: "welcome", to: path).action, .pending)
        XCTAssertEqual(try Data(contentsOf: path), Data(undo.utf8))
        XCTAssertEqual(try Data(contentsOf: sidecar), legacy)
        XCTAssertEqual(writer.replacements, 1)
    }

    func testLegacyPendingPushDoesNotAssumeTheFileIsUnedited() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        let sidecar = root.appendingPathComponent(".notescli/note.md.json")
        let writer = PushBackend(notes, outcome: .unknown), sync = SingleFileSync(reader: notes, writer: writer)
        var file = MarkdownFile(noteID: "welcome", title: "Draft", modified: nil, body: "First edit")
        try file.rendered().write(to: path, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try sync.push(from: path))
        var state = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        XCTAssertEqual(state.removeValue(forKey: "pendingLocalHash") as? String, StableHash.hex(file.body))
        let legacy = try JSONSerialization.data(withJSONObject: state)
        try legacy.write(to: sidecar)
        file.body = "New draft"
        try file.rendered().write(to: path, atomically: true, encoding: .utf8)

        XCTAssertEqual(try sync.push(from: path).action, .pending)
        XCTAssertEqual(try sync.pull(note: "welcome", to: path).action, .pending)
        XCTAssertEqual(try Data(contentsOf: path), Data(file.rendered().utf8))
        XCTAssertEqual(try Data(contentsOf: sidecar), legacy)
        XCTAssertEqual(writer.replacements, 1)
    }

    func testPullConflictCannotPushMarkersIntoNotes() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        let sync = SingleFileSync(reader: notes, writer: notes)
        _ = try sync.pull(note: "welcome", to: path)
        var local = MarkdownFile.parse(try String(contentsOf: path), fallbackTitle: "note")
        local.body = "LOCAL"; try local.rendered().write(to: path, atomically: true, encoding: .utf8)
        _ = try notes.replaceBody("welcome", markdown: "REMOTE")

        XCTAssertEqual(try sync.pull(note: "welcome", to: path).action, .conflict)
        let state = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(".notescli/note.md.json"))) as? [String: Any])
        XCTAssertEqual(state["conflicted"] as? Bool, true)
        XCTAssertEqual(try sync.push(from: path).action, .conflict)
        XCTAssertEqual(try notes.note("welcome").document?.text, "REMOTE")
    }

    func testPushRejectsConflictMarkersWithoutSidecarState() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        let body = "<<<<<<< OURS\nlocal\n=======\nremote\n>>>>>>> THEIRS"
        let file = MarkdownFile(noteID: "welcome", title: "Welcome", modified: nil, body: body)
        try file.rendered().write(to: path, atomically: true, encoding: .utf8)

        XCTAssertEqual(try SingleFileSync(reader: notes, writer: notes).push(from: path).action, .conflict)
        XCTAssertEqual(try notes.note("welcome").document?.text, "Welcome to notescli. Browse your shopping notes. #demo")
    }

    func testUnknownMergeDoesNotConfirmChangedParagraphStructure() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        _ = try SingleFileSync(reader: notes, writer: notes).pull(note: "welcome", to: path)
        var local = MarkdownFile.parse(try String(contentsOf: path), fallbackTitle: "note")
        local.body = "LOCAL\n" + local.body; try local.rendered().write(to: path, atomically: true, encoding: .utf8)
        _ = try notes.replaceBody("welcome", markdown: (try notes.note("welcome").document?.text ?? "") + "\nREMOTE")
        let writer = PushBackend(notes, outcome: .unknown), sync = SingleFileSync(reader: notes, writer: writer)

        XCTAssertThrowsError(try sync.push(from: path))
        XCTAssertThrowsError(try sync.push(from: path)) { error in
            guard case NotesSyncError.writeUnknown = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(try sync.pull(note: "welcome", to: path).action, .pending)
        XCTAssertEqual(MarkdownFile.parse(try String(contentsOf: path), fallbackTitle: "note").body,
                       "LOCAL\nWelcome to notescli. Browse your shopping notes. #demo")
        XCTAssertEqual(writer.replacements, 1)
    }

    func testUnknownWriteDoesNotConfirmCollapsedParagraphs() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        _ = try SingleFileSync(reader: notes, writer: notes).pull(note: "welcome", to: path)
        var local = MarkdownFile.parse(try String(contentsOf: path), fallbackTitle: "note")
        local.body = "first\n\nsecond"
        try local.rendered().write(to: path, atomically: true, encoding: .utf8)
        let writer = PushBackend(notes, outcome: .unknown) { $0.replacingOccurrences(of: "\n", with: " ") }
        let sync = SingleFileSync(reader: notes, writer: writer)

        XCTAssertThrowsError(try sync.push(from: path))
        XCTAssertThrowsError(try sync.push(from: path)) { error in
            guard case NotesSyncError.writeUnknown = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(writer.replacements, 1)
    }

    func testUnknownWriteDoesNotConfirmStructurallyDifferentMarkdown() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        _ = try SingleFileSync(reader: notes, writer: notes).pull(note: "welcome", to: path)
        var local = MarkdownFile.parse(try String(contentsOf: path), fallbackTitle: "note")
        local.body = "- first\n- second"
        try local.rendered().write(to: path, atomically: true, encoding: .utf8)
        let writer = PushBackend(notes, outcome: .unknown) { $0.replacingOccurrences(of: "\n", with: " ") }
        let sync = SingleFileSync(reader: notes, writer: writer)

        XCTAssertThrowsError(try sync.push(from: path))
        XCTAssertThrowsError(try sync.push(from: path)) { error in
            guard case NotesSyncError.writeUnknown = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertEqual(writer.replacements, 1)
    }

    func testPushRejectsSymlinkedSidecarDirectory() throws {
        let notes = InMemoryNotes.sample(), root = try root(), path = root.appendingPathComponent("note.md")
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("notescli-sidecar-outside-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: outside) }
        let file = MarkdownFile(noteID: "welcome", title: "Welcome", modified: nil, body: "changed")
        try file.rendered().write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".notescli"),
                                                   withDestinationURL: outside.appendingPathComponent("missing"))

        XCTAssertThrowsError(try SingleFileSync(reader: notes, writer: notes).push(from: path)) {
            XCTAssertEqual($0 as? NotesSyncError, .invalidPath(".notescli/note.md.json"))
        }
    }
}
