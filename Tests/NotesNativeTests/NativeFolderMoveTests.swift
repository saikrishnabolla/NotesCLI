import CoreData
import NotesCore
@testable import NotesNative
import XCTest

final class NativeFolderMoveTests: XCTestCase {
    func testMoveRejectsChangedAccountAndTitlesMatchingMissingIDs() throws {
        func attribute(_ name: String, _ type: NSAttributeType = .stringAttributeType) -> NSAttributeDescription {
            let property = NSAttributeDescription()
            property.name = name
            property.attributeType = type
            return property
        }
        let account = NSEntityDescription(), folder = NSEntityDescription()
        account.name = "ICAccount"
        account.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        account.properties = [attribute("identifier")]
        let owner = NSRelationshipDescription()
        owner.name = "account"
        owner.destinationEntity = account
        owner.maxCount = 1
        folder.name = "ICFolder"
        folder.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        folder.properties = [attribute("identifier"), attribute("title"), attribute("markedForDeletion", .booleanAttributeType), owner]
        let model = NSManagedObjectModel()
        model.entities = [account, folder]
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        _ = try coordinator.addPersistentStore(type: .inMemory, at: URL(fileURLWithPath: "/dev/null"))
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            for accountID in ["home", "work"] {
                let account = NSEntityDescription.insertNewObject(forEntityName: "ICAccount", into: context)
                account.setValue(accountID, forKey: "identifier")
                let item = NSEntityDescription.insertNewObject(forEntityName: "ICFolder", into: context)
                item.setValue(account, forKey: "account")
                item.setValue("\(accountID)-folder", forKey: "identifier")
                item.setValue("\(accountID)-missing", forKey: "title")
                item.setValue(false, forKey: "markedForDeletion")
            }
            try context.save()
        }
        let writer = NativeNotesWriter(operationID: { "folder-test" }, contextProvider: { context },
                                       contractProvider: { .fixture() })
        // A valid source must pass the account check and reach the missing parent lookup.
        XCTAssertThrowsError(try writer.moveFolder("home-folder", parent: "absent", expectedAccountID: "home", allowShared: false)) {
            XCTAssertEqual(($0 as? NotesError)?.code, "folder_not_found", "\($0)")
        }
        let moves: [(String, String?)] = [
            ("work-folder", nil), ("home-folder", "work-folder"),
            ("home-missing", nil), ("home-folder", "home-missing")
        ]
        for (source, parent) in moves {
            XCTAssertThrowsError(try writer.moveFolder(source, parent: parent, expectedAccountID: "home", allowShared: false)) {
                XCTAssertEqual(($0 as? NotesError)?.code, "stale_folder", "\($0)")
            }
        }
    }
}
