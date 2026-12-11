// YourPods/YourPods/Services/Import/ImportLibrary.swift
import Foundation

/// Everything the importer needs from the library. `PodcastManager` conforms; tests use a fake.
@MainActor
protocol ImportLibrary: AnyObject {
    var activeProfileId: String? { get }
    var hasSyncClient: Bool { get }
    func subscribedFeedURLs() -> Set<String>
    func subscribedPodcastGuids() -> Set<String>
    /// Adds one imported show. True if the show is now in the active profile's library.
    func addImportedPodcast(_ payload: NewPodcastPayload, credentials: FeedCredentials?,
                            settings: PodcastSettings?, groupName: String?) async -> Bool
    func pendingSubscriptionAdds() -> Set<String>
    /// The same `refreshAndSync(...)` pull-to-refresh makes, with the app's managers.
    func syncAfterImport() async
}
