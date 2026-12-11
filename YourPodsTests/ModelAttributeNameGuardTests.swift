import XCTest
import CoreData
import SwiftData
@testable import YourPods

/// SwiftData stores every `@Model` through a Core Data `NSManagedObject`, and Core Data
/// forbids a property that shares a name with an accessor `NSManagedObject` or `NSObject`
/// already has. Such a property compiles, saves on insert, and then misreads: on iOS 26,
/// `Annotation.deleted` read `NSManagedObject.isDeleted` (always `false` for a live row)
/// after every save, and the next save of the note wrote that `false` back — a deleted
/// note came back, and its push told the server it was never deleted. iOS 27 only
/// narrowed it (the instance just saved still misread), so a green run there hid it.
final class ModelAttributeNameGuardTests: XCTestCase {

    func test_noStoredModelPropertySharesANameWithAnNSManagedObjectAccessor() {
        let schema = Schema(YourPodsApp.persistentModelTypes)
        XCTAssertFalse(schema.entities.isEmpty, "precondition: the schema the app opens")
        var collisions: [String] = []
        for entity in schema.entities {
            for property in entity.properties {
                let name = property.name
                let capitalized = name.prefix(1).uppercased() + name.dropFirst()
                // The key-value-coding getter search order: get<Key>, <key>, is<Key>, _<key>.
                let accessors = [name, "is\(capitalized)", "get\(capitalized)", "_\(name)"]
                let clashes = accessors.filter {
                    NSManagedObject.instancesRespond(to: NSSelectorFromString($0))
                        || class_getProperty(NSManagedObject.self, $0) != nil
                }
                if !clashes.isEmpty {
                    collisions.append("\(entity.name).\(name) → NSManagedObject.\(clashes.joined(separator: ", "))")
                }
            }
        }
        XCTAssertEqual(collisions, [], "Rename these — keep the stored value with @Attribute(originalName:)")
    }
}
