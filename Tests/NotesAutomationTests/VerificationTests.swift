import XCTest
import NotesCore
@testable import NotesAutomation

final class VerificationTests: XCTestCase {
    func testVerificationNeverAcceptsAnotherNotesTitleAsTheReturnedID() throws {
        let sample = InMemoryNotes.sample()
        let original = try sample.note("welcome")
        var other = try sample.note("shopping")
        other.summary.title = original.summary.id.uuid
        let missing = InMemoryNotes(notes: [other]), collision = InMemoryNotes(notes: [original, other])
        let result = WriteResult(outcome: .unverified, noteID: original.summary.id)
        let missingRequest = WriteVerificationRequest(operation: .renameNote, title: other.summary.title, result: result)
        XCTAssertEqual(FreshWriteVerifier(attempts: 1, freshReader: { missing }).verify(missingRequest).outcome, .unverified)
        let request = WriteVerificationRequest(operation: .renameNote, title: original.summary.title, result: result)
        XCTAssertEqual(FreshWriteVerifier(attempts: 1, freshReader: { collision }).verify(request).outcome, .verified)
    }

    func testRenameDoesNotVerifyOnlyBecauseModifiedDateIsRecent() throws {
        let reader = InMemoryNotes.sample()
        let note = try reader.note("welcome")
        let request = WriteVerificationRequest(operation: .renameNote, ref: "welcome", title: "Expected", result: WriteResult(
            outcome: .unverified, noteID: note.summary.id))
        let verifier = FreshWriteVerifier(attempts: 1, interval: 0, freshReader: { reader })
        let result = verifier.verify(request)
        XCTAssertEqual(result.outcome, .unverified)
        XCTAssertEqual(result.noteID?.uuid, "welcome")
        XCTAssertTrue(result.mismatch?.contains("title") == true)
    }

    func testCreateVerificationReturnsStableIdentifier() throws {
        let reader = InMemoryNotes.sample()
        let created = try reader.createNote(title: "Draft", markdown: "Body", folder: "Notes")
        let request = WriteVerificationRequest(operation: .createNote, title: "Draft", markdown: "Body", expectedBody: "Body",
            expectedFolderPath: ["Notes"],
            result: WriteResult(outcome: .unverified, noteID: created.noteID))
        let result = FreshWriteVerifier(attempts: 1, interval: 0, freshReader: { reader }).verify(request)
        XCTAssertEqual(result.outcome, .verified)
        XCTAssertFalse(result.noteID?.uuid.isEmpty == true)
    }

    func testFolderVerificationUsesScriptingIdentity() throws {
        let reader = InMemoryNotes.sample()
        let folderID = "x-coredata://active-folder"
        let created = WriteVerificationRequest(operation: .createFolder, expectedFolderPath: ["Notes"],
            result: WriteResult(outcome: .unverified, folderID: folderID))
        let createResult = FreshWriteVerifier(attempts: 1, interval: 0, freshReader: { reader }, activeFolders: {
            [ScriptingFolder(id: folderID, path: ["Notes"], accountID: "account")]
        }).verify(created)
        XCTAssertEqual(createResult.outcome, .verified)
        XCTAssertEqual(createResult.folderID, folderID)

        let deleted = WriteVerificationRequest(operation: .deleteFolder, expectedFolderPath: ["Notes"],
            result: WriteResult(outcome: .unverified, folderID: folderID))
        let deleteResult = FreshWriteVerifier(attempts: 1, interval: 0, freshReader: { reader }, activeFolders: {
            [ScriptingFolder(id: "x-coredata://stale-path", path: ["Notes"], accountID: "account")]
        }).verify(deleted)
        XCTAssertEqual(deleteResult.outcome, .verified)
        XCTAssertEqual(deleteResult.folderID, folderID)
    }

    private let personal = ScriptingFolder(id: "x-coredata://library/ICFolder/p1", path: ["Archive"], accountID: "script-personal")
    private let work = ScriptingFolder(id: "x-coredata://library/ICFolder/p2", path: ["Archive"], accountID: "script-work")

    private func folderStore(_ folders: [ScriptingFolder]) -> InMemoryNotes {
        let accounts = [Account(id: "store-personal", name: "Personal", kind: "local"),
                        Account(id: "store-work", name: "Work", kind: "icloud")]
        return InMemoryNotes(accounts: accounts, folders: folders.map { folder in
            let account = folder.accountID == work.accountID ? accounts[1] : accounts[0]
            return Folder(id: "folder-" + account.id, name: folder.path.last ?? "", accountID: account.id, parentID: nil,
                          path: folder.path, isSmartFolder: false, isRecentlyDeleted: false, noteCount: 0, coreDataID: folder.id)
        })
    }

    private func verifyFolder(_ id: String?, account: String? = nil, active: [ScriptingFolder],
                              store: InMemoryNotes) -> WriteVerificationResult {
        let request = WriteVerificationRequest(operation: .createFolder, account: account, expectedFolderPath: ["Archive"],
            result: WriteResult(outcome: .unverified, folderID: id))
        return FreshWriteVerifier(attempts: 1, freshReader: { store }, activeFolders: { active }).verify(request)
    }

    func testDuplicateFolderPathsRequireTheReturnedIDAtTheExpectedPath() {
        let active = [personal, work], store = folderStore(active)
        let result = verifyFolder(work.id, active: active, store: store)
        XCTAssertEqual(result.outcome, .verified)
        XCTAssertEqual(result.folderID, work.id)
        XCTAssertEqual(verifyFolder(nil, active: active, store: store).outcome, .unverified)
        XCTAssertEqual(verifyFolder("missing", active: active, store: store).outcome, .unverified)

        var old = work
        old.path = ["Old"]
        XCTAssertEqual(verifyFolder(work.id, active: [old, personal], store: store).outcome, .unverified)
        XCTAssertEqual(verifyFolder(work.id, active: active, store: folderStore([personal, old])).outcome, .unverified)
    }

    func testFolderVerificationLinksDifferentAccountIDsThroughTheStoreFolder() {
        let active = [personal, work], store = folderStore(active)
        for account in ["Work", "store-work", work.accountID] {
            let result = verifyFolder(work.id, account: account, active: active, store: store)
            XCTAssertEqual(result.outcome, .verified, account)
            XCTAssertEqual(result.folderID, work.id, account)
            XCTAssertEqual(verifyFolder(personal.id, account: account, active: active, store: store).outcome, .unverified, account)
        }
        XCTAssertEqual(verifyFolder(nil, account: "Work", active: active, store: store).folderID, work.id)
        XCTAssertEqual(verifyFolder(work.id, active: active, store: folderStore([personal])).outcome, .unverified)
    }

    func testDuplicateFolderPathsWithoutCoreDataIDsNeedMatchingAccounts() throws {
        let store = folderStore([personal, work])
        let folders = try store.folders(account: nil).map { folder in
            var folder = folder
            folder.coreDataID = nil
            return folder
        }
        let reader = InMemoryNotes(accounts: try store.accounts(), folders: folders)
        XCTAssertEqual(verifyFolder(work.id, account: "Work", active: [personal, work], store: reader).outcome, .unverified)
        var sameAccount = work
        sameAccount.accountID = "store-work"
        XCTAssertEqual(verifyFolder(work.id, account: "Work", active: [personal, sameAccount], store: reader).outcome, .verified)
        XCTAssertEqual(verifyFolder(work.id, account: "Personal", active: [personal, sameAccount], store: reader).outcome, .unverified)

        sameAccount.id = "x-coredata://library/ICFolder/p3"
        XCTAssertEqual(verifyFolder(sameAccount.id, account: "Work", active: [personal, sameAccount], store: store).outcome, .unverified)
    }

    func testFakeFolderLookupUsesCoreDataIDAcrossDuplicatePaths() throws {
        let store = folderStore([personal, work])
        _ = try store.createNote(title: "Draft", markdown: "Body", folder: work.id)
        XCTAssertEqual(try store.note("Draft").summary.accountID, "store-work")
        XCTAssertTrue(try store.notes(NoteQuery(folder: personal.id)).isEmpty)
    }

    func testDeleteVerificationUsesScriptingIdentityWhenStoreLags() throws {
        let reader = InMemoryNotes.sample()
        let note = try reader.note("welcome")
        let coreDataID = "x-coredata://synthetic/ICNote/p1"
        let request = WriteVerificationRequest(operation: .deleteNote,
            result: WriteResult(outcome: .unverified, noteID: NoteID(uuid: note.summary.id.uuid, coreDataID: coreDataID)))
        let result = FreshWriteVerifier(attempts: 1, interval: 0, freshReader: { reader }, deletionReader: { ref in
            XCTAssertEqual(ref, coreDataID)
            return true
        }).verify(request)
        XCTAssertEqual(result.outcome, .verified)
    }

    func testAppendAndReplaceRequireExactExpectedBodyIncludingWhitespace() throws {
        let sample = InMemoryNotes.sample()
        var note = try sample.note("welcome")
        note.document = NoteDocument(text: note.summary.title + "\nbefore  \nappend\n", runs: [])
        let reader = InMemoryNotes(accounts: try sample.accounts(), folders: try sample.folders(account: nil), notes: [note])
        let id = note.summary.id
        let exact = note.summary.title + "\nbefore  \nappend\n"
        let append = WriteVerificationRequest(operation: .appendToNote, ref: id.uuid, markdown: "append",
            bodyBefore: note.summary.title + "\nbefore  \n", expectedBody: exact, expectedBodyIncludesTitle: true,
            result: WriteResult(outcome: .unverified, noteID: id))
        XCTAssertEqual(FreshWriteVerifier(attempts: 1, interval: 0, freshReader: { reader }).verify(append).outcome, .verified)

        let wrongAppend = WriteVerificationRequest(operation: .appendToNote, ref: id.uuid, markdown: "append",
            bodyBefore: note.summary.title + "\nbefore \n", expectedBody: note.summary.title + "\nbefore \nappend\n",
            expectedBodyIncludesTitle: true, result: WriteResult(outcome: .unverified, noteID: id))
        XCTAssertEqual(FreshWriteVerifier(attempts: 1, interval: 0, freshReader: { reader }).verify(wrongAppend).outcome, .unverified)

        let replace = WriteVerificationRequest(operation: .replaceBody, ref: id.uuid, markdown: "before  \nappend",
            bodyBefore: "ignored", expectedBody: "before  \nappend\n",
            result: WriteResult(outcome: .unverified, noteID: id))
        XCTAssertEqual(FreshWriteVerifier(attempts: 1, interval: 0, freshReader: { reader }).verify(replace).outcome, .verified)
    }

    func testBodyRewriteCannotVerifyAfterNativeFeaturesDisappear() throws {
        let sample = InMemoryNotes.sample()
        var note = try sample.note("welcome")
        note.document = NoteDocument(text: "Welcome\nbody", runs: [])
        let reader = InMemoryNotes(accounts: try sample.accounts(), folders: try sample.folders(account: nil), notes: [note])
        let request = WriteVerificationRequest(operation: .appendToNote, ref: note.summary.id.uuid,
            bodyBefore: "Welcome\n", expectedBody: "Welcome\nbody", expectedBodyIncludesTitle: true,
            nativeFeaturesBefore: ["checklists", "highlights"],
            result: WriteResult(outcome: .unverified, noteID: note.summary.id))

        let result = FreshWriteVerifier(attempts: 1, interval: 0, freshReader: { reader }).verify(request)
        XCTAssertEqual(result.outcome, .unverified)
        XCTAssertEqual(result.mismatch, "native-only features changed: before checklists, highlights; after none")
    }
}
