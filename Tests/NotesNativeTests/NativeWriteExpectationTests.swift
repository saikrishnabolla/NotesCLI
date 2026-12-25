import CoreData
import NotesCore
@testable import NotesNative
import XCTest

final class NativeWriteExpectationTests: XCTestCase {
    // A synthetic native object and a separate reader let the persisted note change
    // while the writer still has the original object in its context.
    private func context(for approved: Note) throws -> NSManagedObjectContext {
        func attribute(_ name: String, _ type: NSAttributeType = .stringAttributeType) -> NSAttributeDescription {
            let property = NSAttributeDescription()
            property.name = name
            property.attributeType = type
            property.isOptional = true
            return property
        }
        let folder = NSEntityDescription()
        folder.name = "ICFolder"
        folder.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        let container = NSRelationshipDescription()
        container.name = "parent"
        container.destinationEntity = folder
        container.maxCount = 1
        folder.properties = [attribute("identifier"), attribute("title"), attribute("folderType", .integer16AttributeType),
                             attribute("serverShareData"), attribute("zoneOwnerName"), container, attribute("account")]
        let location = NSRelationshipDescription()
        location.name = "folder"
        location.destinationEntity = folder
        location.maxCount = 1
        let note = NSEntityDescription()
        note.name = "ICNote"
        note.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        note.properties = [attribute("identifier"), attribute("title"), attribute("modificationDate", .dateAttributeType),
                           attribute("isPasswordProtected", .booleanAttributeType), attribute("markedForDeletion", .booleanAttributeType),
                           attribute("serverShareData"), attribute("zoneOwnerName"), attribute("isSharedReadOnly", .booleanAttributeType),
                           attribute("noteData"), location]
        let model = NSManagedObjectModel()
        model.entities = [note, folder]
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        _ = try coordinator.addPersistentStore(type: .inMemory, at: URL(fileURLWithPath: "/dev/null"))
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            context.mergePolicy = NSMergePolicy(merge: .mergeByPropertyObjectTrumpMergePolicyType)
            let parent = NSEntityDescription.insertNewObject(forEntityName: "ICFolder", into: context)
            parent.setValue(approved.summary.folderID, forKey: "identifier")
            parent.setValue(approved.summary.folderPath.last, forKey: "title")
            if approved.summary.folderPath.count == 2 {
                let root = NSEntityDescription.insertNewObject(forEntityName: "ICFolder", into: context)
                root.setValue("root", forKey: "identifier")
                root.setValue(approved.summary.folderPath.first, forKey: "title")
                parent.setValue(root, forKey: "parent")
            }
            let object = NSEntityDescription.insertNewObject(forEntityName: "ICNote", into: context)
            object.setValue(approved.summary.id.uuid, forKey: "identifier")
            object.setValue(approved.summary.title, forKey: "title")
            object.setValue(approved.summary.modified, forKey: "modificationDate")
            object.setValue(parent, forKey: "folder")
            try context.save()
        }
        return context
    }

    private func writer(_ context: NSManagedObjectContext, reader: InMemoryNotes) -> NativeNotesWriter {
        NativeNotesWriter(operationID: { "guard-test" }, contextProvider: { context },
                          contractProvider: { .fixture() }, reviewReader: { reader })
    }

    private func assertStale<T>(_ work: @autoclosure () throws -> T, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try work(), file: file, line: line) { error in
            XCTAssertEqual((error as? NotesError)?.code, "stale_note", "\(error)", file: file, line: line)
        }
    }

    func testAllReviewedEntryPointsRejectChangedTextEvenWithSameModificationDate() throws {
        let approved = try InMemoryNotes.sample().note("welcome")
        let expected = NativeWriteExpectation(note: approved)
        var changed = approved
        changed.document?.text = "Edited elsewhere"
        let context = try context(for: approved)
        let writer = writer(context, reader: InMemoryNotes(notes: [changed]))
        let file = try FrozenAttachmentInput(data: Data([1]), suggestedName: "test.bin")
        let ref = "id:welcome"
        assertStale(try writer.writeMarkdown(ref, markdown: "Replace", dryRun: false, backup: false,
                                             allowShared: false, expected: expected))
        assertStale(try writer.appendMarkdown(ref, markdown: "Append", allowShared: false, expected: expected))
        assertStale(try writer.prependMarkdown(ref, markdown: "Prepend", allowShared: false, expected: expected))
        assertStale(try writer.insertMarkdown(ref, underHeading: "Title", markdown: "Insert", allowShared: false, expected: expected))
        assertStale(try writer.replaceSection(ref, heading: "Title", markdown: "Revised", allowShared: false, expected: expected))
        assertStale(try writer.replaceText(ref, find: "Welcome", replacement: "Hello", allowShared: false, expected: expected))
        assertStale(try writer.insertFrozenFile(ref, frozen: file, position: nil, imageView: nil,
                                                allowShared: false, expected: expected))
        let input = NativeMarkdownInput(source: "Content from a file")
        assertStale(try writer.writeMarkdown(ref, input: input, dryRun: false, backup: false, allowShared: false, expected: expected))
        assertStale(try writer.appendMarkdown(ref, input: input, allowShared: false, expected: expected))
        assertStale(try writer.prependMarkdown(ref, input: input, allowShared: false, expected: expected))
        assertStale(try writer.insertMarkdown(ref, underHeading: "Title", input: input, allowShared: false, expected: expected))
        assertStale(try writer.replaceSection(ref, heading: "Title", input: input, allowShared: false, expected: expected))
        context.performAndWait { XCTAssertFalse(context.hasChanges) }
    }

    func testChecksNativeIdentityAndPersistedFolderIncludingAncestors() throws {
        let note = try InMemoryNotes.sample().note("welcome")
        let expected = NativeWriteExpectation(note: note)
        try expected.requireTarget(noteID: "welcome", folderID: "fake-folder")
        try expected.requireRevision(note)
        assertStale(try expected.requireTarget(noteID: "shopping", folderID: "fake-folder"))
        assertStale(try expected.requireTarget(noteID: "welcome", folderID: nil))
        assertStale(try expected.requireTarget(noteID: "welcome", folderID: "another-folder"))
        var moved = note
        moved.summary.folderID = "same-name-different-folder"
        assertStale(try expected.requireRevision(moved))
        var reparented = note
        reparented.summary.folderPath = ["Private", "Notes"]
        assertStale(try expected.requireRevision(reparented))
        assertStale(try expected.requireLocation(reparented.summary))
        var shared = note
        shared.summary.isShared = true
        assertStale(try expected.requireLocation(shared.summary))
    }

    func testMissingNoteCannotResolveToAnUnrelatedTitle() throws {
        let approved = try InMemoryNotes.sample().note("welcome")
        var replacement = try InMemoryNotes.sample().note("shopping")
        replacement.summary.title = approved.summary.id.uuid
        let context = try context(for: approved)
        let writer = writer(context, reader: InMemoryNotes(notes: [replacement]))
        XCTAssertThrowsError(try writer.writeMarkdown("welcome", markdown: "Edit", dryRun: true, backup: false,
                                                       allowShared: false, expected: NativeWriteExpectation(note: approved))) {
            XCTAssertEqual(($0 as? NotesError)?.code, "note_not_found")
        }
        XCTAssertNil(writer.operation)
        context.performAndWait { XCTAssertFalse(context.hasChanges) }
    }

    func testNativeReadbackIgnoresACollidingTitleEvenAfterTheNoteDisappears() throws {
        let reader = InMemoryNotes.sample()
        let approved = try reader.note("welcome")
        let context = try context(for: approved)
        let writer = writer(context, reader: reader)
        let noteID = approved.summary.id.uuid
        try context.performAndWait {
            let other = NSEntityDescription.insertNewObject(forEntityName: "ICNote", into: context)
            other.setValue("other", forKey: "identifier")
            other.setValue(noteID, forKey: "title")
            other.setValue(false, forKey: "markedForDeletion")
            try context.save()
        }
        XCTAssertThrowsError(try writer.checklistItems(noteID)) {
            XCTAssertEqual(($0 as? NotesError)?.code, "ambiguous_reference")
        }
        let result = try writer.performWriteWithFreshReadback(features: [.core], transaction: { context in
            let original = try writer.noteByID(noteID, in: context)
            XCTAssertEqual(original.value(forKey: "identifier") as? String, noteID)
            original.setValue("Edited", forKey: "title")
            try writer.commitChanges(context, notes: [original])
            let receipt = try XCTUnwrap(writer.operation?.noteID)
            context.delete(original)
            try context.save()
            return receipt
        }, readback: { context, receipt in
            _ = try writer.noteByID(receipt, in: context)
            throw NotesError("unexpected_readback", "Readback matched another note by title.")
        })
        XCTAssertEqual(result.writeResult.outcome, .unknown)
        XCTAssertEqual(result.writeResult.noteID?.uuid, noteID)
        XCTAssertTrue(result.writeResult.message?.contains("note_not_found") == true)
    }

    func testNativeReadbackAcceptsCoreDataIDWhenTheNoteHasNoIdentifier() throws {
        let reader = InMemoryNotes.sample()
        let context = try context(for: reader.note("welcome"))
        let writer = writer(context, reader: reader)
        let result = try writer.performWriteWithFreshReadback(features: [.core], transaction: { context in
            let original = try XCTUnwrap(context.fetch(NSFetchRequest<NSManagedObject>(entityName: "ICNote")).first)
            original.setValue(nil, forKey: "identifier")
            try writer.commitChanges(context, notes: [original])
            let receipt = try XCTUnwrap(writer.operation?.noteID)
            XCTAssertEqual(receipt, original.objectID.uriRepresentation().absoluteString)
            return receipt
        }, readback: { context, receipt in
            let readback = try writer.noteByID(receipt, in: context)
            XCTAssertEqual(readback.objectID.uriRepresentation().absoluteString, receipt)
            return NativeWriteResult(writeResult: WriteResult(outcome: .verified),
                                     verification: NativeVerification(nativeReadback: ["id": receipt], sqliteReadback: nil))
        })
        XCTAssertEqual(result.writeResult.outcome, .verified)
    }

    func testNativeObjectInDifferentFolderStopsEvenIfReaderStillMatches() throws {
        let reader = InMemoryNotes.sample()
        let approved = try reader.note("welcome")
        var moved = approved
        moved.summary.folderID = "other-folder"
        let context = try context(for: moved)
        let writer = writer(context, reader: reader)
        assertStale(try writer.writeMarkdown("welcome", markdown: "Edit", dryRun: true, backup: false,
                                             allowShared: false, expected: NativeWriteExpectation(note: approved)))
    }

    func testLateChangeRollsBackPendingEditAndRestoresMergePolicy() throws {
        let reader = InMemoryNotes.sample()
        let approved = try reader.note("welcome")
        let context = try context(for: approved)
        let writer = writer(context, reader: reader)
        let expected = NativeWriteExpectation(note: approved)
        let preview = try writer.writeMarkdown("id:welcome", markdown: "Edit", dryRun: true, backup: false,
                                               allowShared: false, expected: expected)
        XCTAssertEqual(preview.writeResult.outcome, .verified)
        assertStale(try writer.performWrite(features: [.core], expected: expected) { context in
            let note = try XCTUnwrap(context.fetch(NSFetchRequest<NSManagedObject>(entityName: "ICNote")).first)
            XCTAssertEqual((context.mergePolicy as? NSMergePolicy)?.mergeType, .errorMergePolicyType)
            _ = try writer.addAttachment(to: note) { "pending" }
            note.setValue("Pending", forKey: "title")
            _ = try reader.appendToNote("welcome", markdown: "Another edit")
            try writer.commitChanges(context, notes: [note])
            XCTFail("The second validation should have stopped the save.")
            return preview
        })
        XCTAssertNil(writer.operation)
        context.performAndWait {
            XCTAssertFalse(context.hasChanges)
            XCTAssertEqual((context.mergePolicy as? NSMergePolicy)?.mergeType, .mergeByPropertyObjectTrumpMergePolicyType)
        }
    }

    func testChangeWhileRenderingStopsBeforeCreatingMedia() throws {
        let reader = InMemoryNotes.sample()
        let approved = try reader.note("welcome")
        let context = try context(for: approved)
        let writer = writer(context, reader: reader)
        assertStale(try writer.performWrite(features: [.core], expected: NativeWriteExpectation(note: approved)) { context in
            let note = try XCTUnwrap(context.fetch(NSFetchRequest<NSManagedObject>(entityName: "ICNote")).first)
            _ = try writer.addAttachment(to: note) { "first" }
            _ = try reader.renameFolder("fake-folder", name: "Private")
            _ = try writer.addAttachment(to: note) {
                XCTFail("The second attachment should never be created.")
                return "second"
            }
            throw NotesError("unexpected_save", "The check passed.")
        })
    }

    func testImplicitSaveMakesALaterConflictUncertain() throws {
        let reader = InMemoryNotes.sample()
        let approved = try reader.note("welcome")
        let context = try context(for: approved)
        let writer = writer(context, reader: reader)
        let result = try writer.performWrite(features: [.core], expected: NativeWriteExpectation(note: approved)) { context in
            let note = try XCTUnwrap(context.fetch(NSFetchRequest<NSManagedObject>(entityName: "ICNote")).first)
            _ = try writer.addAttachment(to: note) {
                note.setValue("Staged media", forKey: "noteData")
                try context.save()
                return "new"
            }
            _ = try reader.renameFolder("fake-folder", name: "Private")
            try writer.commitChanges(context, notes: [note])
            XCTFail("A folder rename must stop the write even after an implicit save.")
            throw NotesError("unexpected_save", "The check passed.")
        }
        XCTAssertEqual(result.writeResult.outcome, .unknown)
        XCTAssertEqual(result.writeResult.noteID?.uuid, "welcome")
        XCTAssertEqual(result.operationID, "guard-test")
    }

    func testAncestorRenameAfterLastReadConflictsAtCoreDataSave() throws {
        var approved = try InMemoryNotes.sample().note("welcome")
        approved.summary.folderPath = ["Work", "Notes"]
        let context = try context(for: approved)
        let writer = writer(context, reader: InMemoryNotes(notes: [approved]))
        let other = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        other.persistentStoreCoordinator = context.persistentStoreCoordinator
        assertStale(try writer.performWrite(features: [.core], expected: NativeWriteExpectation(note: approved)) { context in
            let note = try XCTUnwrap(context.fetch(NSFetchRequest<NSManagedObject>(entityName: "ICNote")).first)
            note.setValue("Pending", forKey: "title")
            // WillSave runs after the writer's final revision check and before Core Data commits.
            let observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextWillSave,
                                                                   object: context, queue: nil) { _ in
                do {
                    try other.performAndWait {
                        let request = NSFetchRequest<NSManagedObject>(entityName: "ICFolder")
                        request.predicate = NSPredicate(format: "identifier == %@", "root")
                        let root = try XCTUnwrap(other.fetch(request).first)
                        root.setValue("Private", forKey: "title")
                        try other.save()
                    }
                } catch { XCTFail("Could not rename the ancestor: \(error)") }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            try writer.commitChanges(context, notes: [note])
            XCTFail("The rename should conflict even though only the note was edited.")
            throw NotesError("unexpected_save", "The save succeeded.")
        })
        try other.performAndWait {
            let note = try XCTUnwrap(other.fetch(NSFetchRequest<NSManagedObject>(entityName: "ICNote")).first)
            XCTAssertEqual(note.value(forKey: "title") as? String, "Welcome")
        }
    }

    func testImplicitSaveOnlyExcludesTheWritersOwnMedia() throws {
        var current = try InMemoryNotes.sample().note("welcome")
        let expected = NativeWriteExpectation(note: current)
        current.attachments.append(Attachment(id: "new", typeUTI: "public.data"))
        current.summary.attachmentCount += 1
        current.summary.modified = Date()
        current.summary.syncState = NoteSyncState(hasChanges: true)
        assertStale(try expected.requireRevision(current))
        assertStale(try expected.requireRevision(current, savedMediaIDs: ["other"]))
        try expected.requireRevision(current, savedMediaIDs: ["new"])
        var unrelated = current
        unrelated.attachments.append(Attachment(id: "other", typeUTI: "public.data"))
        unrelated.summary.attachmentCount += 1
        assertStale(try expected.requireRevision(unrelated, savedMediaIDs: ["new"]))
        current.document?.text = "Concurrent edit"
        assertStale(try expected.requireRevision(current, savedMediaIDs: ["new"]))
    }

    func testEarlyMediaSaveIncludesNewTablesAndTagsButKeepsReviewedContent() throws {
        var current = try InMemoryNotes.sample().note("welcome")
        current.document?.tables = ["existing": [["Reviewed"]]]
        current.attachments = [Attachment(id: "existing", typeUTI: "com.apple.notes.table")]
        current.summary.attachmentCount = 1
        let expected = NativeWriteExpectation(note: current)
        current.attachments.append(Attachment(id: "new", typeUTI: "com.apple.notes.table"))
        current.attachments.append(Attachment(id: "tag", typeUTI: "com.apple.notes.inlinetextattachment.hashtag", displayText: "#tag"))
        current.summary.attachmentCount += 1
        current.summary.tags.append("tag")
        current.document?.tables?["new"] = [["Added"]]
        current.document?.tableCells = ["new": []]
        try expected.requireRevision(current, savedMediaIDs: ["new", "tag"])
        current.document?.tables?["existing"] = [["Changed elsewhere"]]
        assertStale(try expected.requireRevision(current, savedMediaIDs: ["new", "tag"]))
    }

    func testUnguardedWriteUsesOriginalPolicyAndSkipsTheReviewReader() throws {
        let context = try context(for: InMemoryNotes.sample().note("welcome"))
        let writer = NativeNotesWriter(operationID: { "ordinary" }, contextProvider: { context },
                                       contractProvider: { .fixture() }, reviewReader: {
            XCTFail("An ordinary write should not open a review reader.")
            return InMemoryNotes()
        })
        XCTAssertThrowsError(try writer.performWrite(features: [.core]) { context in
            XCTAssertEqual((context.mergePolicy as? NSMergePolicy)?.mergeType, .mergeByPropertyObjectTrumpMergePolicyType)
            let note = try XCTUnwrap(context.fetch(NSFetchRequest<NSManagedObject>(entityName: "ICNote")).first)
            _ = try writer.addAttachment(to: note) { "ordinary" }
            throw NotesError("stop", "No save needed.")
        }) { XCTAssertEqual(($0 as? NotesError)?.code, "stop") }
    }
}
