import NotesCore
import XCTest
@testable import notescli

final class FolderMoveTests: XCTestCase {
    private let home = Account(id: "id-a", name: "Home", kind: "local")
    private let work = Account(id: "id-b", name: "Work", kind: "icloud")

    private func folder(_ id: String, _ name: String, _ account: Account, parent: Folder? = nil) -> Folder {
        Folder(id: id, name: name, accountID: account.id, parentID: parent?.id,
               path: (parent?.path ?? []) + [name], isSmartFolder: false, isRecentlyDeleted: false,
               noteCount: 0, coreDataID: "x-coredata://Test/ICFolder/\(id)")
    }

    private func assertError<T>(_ code: String, _ work: @autoclosure () throws -> T,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try work(), file: file, line: line) { error in
            XCTAssertEqual((error as? NotesError)?.code, code, "\(error)", file: file, line: line)
        }
    }

    func testCommandChecksAccountEvenForRootDryRun() throws {
        let command = try XCTUnwrap(NotesCLI.parseAsRoot([
            "folder", "move", "Notes", "--backend", "fake", "--dry-run", "--account", "Absent"
        ]) as? MoveFolder)
        guard command.options.backend == "fake" else { return XCTFail("Expected the fake backend") }
        assertError("account_not_found", try command.run())
    }

    func testAccountScopesBothFoldersAndPreviewUsesResolvedIDs() throws {
        let a = folder("a", "Projects", home), b = folder("b", "Projects", work)
        let reader = InMemoryNotes(accounts: [home, work], folders: [
            a, b, folder("a1", "Drafts", home, parent: a), folder("b1", "Drafts", work, parent: b),
            folder("a2", "Archive", home), folder("b2", "Archive", work)
        ])
        for account in [work.name, work.id.uppercased()] {
            let move = try FolderMovePlan(reader: reader, ref: "Projects > Drafts", parent: "Archive", account: account)
            XCTAssertEqual(move.source.id, "b1")
            XCTAssertEqual(move.destination?.id, "b2")
            XCTAssertEqual(move.preview.target, "b1")
            XCTAssertEqual(move.preview.arguments["ref"], "b1")
            XCTAssertEqual(move.preview.arguments["parent"], "b2")
            XCTAssertEqual(move.preview.arguments["account_id"], work.id)
            XCTAssertEqual(move.preview.arguments["stable_id"], "b1")
            XCTAssertEqual(move.preview.arguments["stable_parent_id"], "b2")
        }
        let root = try FolderMovePlan(reader: reader, ref: "Drafts", parent: nil, account: home.name)
        XCTAssertEqual(root.source.id, "a1")
        XCTAssertNil(root.destination)
        XCTAssertEqual(root.preview.arguments["account_id"], home.id)
        XCTAssertEqual(root.preview.arguments["stable_parent_id"], "")
    }

    func testAmbiguousAccountsAndFoldersFailBeforeChoosingEitherSide() {
        let namesake = Account(id: "id-c", name: work.name, kind: "local")
        let reader = InMemoryNotes(accounts: [home, work, namesake], folders: [
            folder("a", "Notes", home), folder("b", "Notes", work), folder("b1", "Archive", work),
            folder("b2", "Archive", work)
        ])
        assertError("ambiguous_account", try FolderMovePlan(reader: reader, ref: "b", parent: nil, account: work.name))
        assertError("ambiguous_folder", try FolderMovePlan(reader: reader, ref: "Notes", parent: nil, account: nil))
        assertError("ambiguous_folder", try FolderMovePlan(reader: reader, ref: "b1", parent: "Notes", account: nil))
        assertError("ambiguous_folder", try FolderMovePlan(reader: reader, ref: "Archive", parent: nil, account: work.id))
        assertError("ambiguous_folder", try FolderMovePlan(reader: reader, ref: "Notes", parent: "Archive", account: work.id))
    }

    func testUnscopedMoveAndRefusalOfOutOfScopeIDsAndCycles() throws {
        let source = folder("a", "Projects", home), child = folder("a1", "Drafts", home, parent: source)
        let other = folder("b", "Work files", work)
        let reader = InMemoryNotes(accounts: [home, work], folders: [source, child, other])
        let move = try FolderMovePlan(reader: reader, ref: "Drafts", parent: "Projects", account: nil)
        XCTAssertEqual(move.source.id, child.id)
        XCTAssertEqual(move.destination?.id, source.id)
        assertError("folder_not_found", try FolderMovePlan(reader: reader, ref: other.id, parent: nil, account: home.id))
        assertError("folder_not_found", try FolderMovePlan(reader: reader, ref: source.id, parent: other.coreDataID, account: home.id))
        assertError("invalid_folder_move", try FolderMovePlan(reader: reader, ref: source.id, parent: other.id, account: nil))
        assertError("invalid_folder_move", try FolderMovePlan(reader: reader, ref: source.id, parent: child.id, account: home.id))
    }

    func testBackupUsesParentLinksEvenWhenPathsAreIdentical() throws {
        let source = folder("a", "Notes", home), sibling = folder("a2", "Notes", home)
        let folders = [source, sibling, folder("b", "Notes", work), folder("child", "Drafts", home, parent: source),
                       folder("other-child", "Drafts", home, parent: sibling)]
        let reader = InMemoryNotes(accounts: [home, work], folders: folders)
        for item in folders { _ = try reader.createNote(title: item.id, markdown: "Body", folder: item.id) }
        let move = try FolderMovePlan(reader: reader, ref: XCTUnwrap(source.coreDataID), parent: nil, account: home.name)
        XCTAssertEqual(move.source.id, source.id)
        XCTAssertEqual(try move.notesForBackup(reader: reader).map(\.summary.title).sorted(), ["a", "child"])
    }

    func testMoveRechecksSourceAndDestinationAfterBackup() throws {
        for changed in ["a", "b"] {
            let reader = InMemoryNotes(accounts: [home], folders: [folder("a", "Projects", home), folder("b", "Work", home)])
            let move = try FolderMovePlan(reader: reader, ref: "a", parent: "b", account: nil)
            try move.checkFolders(reader: reader)
            _ = try reader.renameFolder(changed, name: "Changed")
            assertError("stale_folder", try move.checkFolders(reader: reader))
        }
    }
}
