import Foundation
import Testing
@testable import YourPodsAgentKit

@Test func referencesAreOpaqueTypedAndUniqueToOneAuthorizationSession() throws {
    var alice = AgentReferences()
    var bob = AgentReferences()
    let show = "https://show.example/fixture-secret"
    let targets: [AgentReference] = [.podcast(show), .episode(feed: show, guid: "fixture-secret"),
        .episode(feed: "another-feed", guid: "fixture-secret"), .queueRow(feed: show, guid: "fixture-secret", audio: "first-enclosure"),
        .cursor(collection: "queue", after: "fixture-secret", revision: 0)]
    let handles = targets.map { alice.handle(for: $0) }
    #expect(handles.count == Set(handles).count)
    for (target, handle) in zip(targets, handles) {
        #expect(UUID(uuidString: handle) != nil)
        #expect(!handle.contains("fixture-secret"))
        #expect(try alice.resolve(handle) == target)
        #expect(alice.handle(for: target) == handle)
        #expect(bob.handle(for: target) != handle)
        #expect(throws: AgentToolError.unavailable) { try bob.resolve(handle) }
    }
}
