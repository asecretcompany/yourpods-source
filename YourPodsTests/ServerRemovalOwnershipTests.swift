import XCTest
import SwiftData
@testable import YourPods

/// Shared-row ownership. A server removal deletes a show only when nothing else on this device
/// holds it, and subscribing reuses a row the store already holds.
///
/// Every profile's library is a filter (`subscriptionUrls_<profile>`) over ONE shared store of `Podcast` rows, so
/// deleting a row for `delta.remove` erased the show, its episodes and the listening history for every profile that
/// still follows it, and for a re-add the user made on this device that the sync had not yet pushed. `syncSubscriptionsBody`
/// Step 3 now splits `delta.remove` three ways:
/// - a **pending local re-add** is skipped entirely (Step 5a pushes it),
/// - a show **another saved profile holds** leaves this profile's library but keeps its row,
/// - the rest is deleted, as before.
@MainActor
final class ServerRemovalOwnershipTests: XCTestCase {

    private let profileId = "test-removal-owner-p1"
    private let otherProfileId = "test-removal-owner-p2"
    private let keptUrl = "https://kept.example.com/feed.xml"

    private var container: ModelContainer!
    private var context: ModelContext!
    private var feeds: ScriptedFeedFetcher!
    private var manager: PodcastManager!
    /// What `serverProfiles` and `activeProfileId` held before the test, put back by `tearDown`.
    private var savedDefaults: [String: Any] = [:]

    override func setUp() async throws {
        try await super.setUp()
        for key in Self.sharedKeys {
            if let value = UserDefaults.standard.object(forKey: key) { savedDefaults[key] = value }
        }
        clearTestDefaults()
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        // Incremental, so Step 5b (a full list's remote deletion) never runs: only `delta.remove` can take a show away.
        UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(profileId)")
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        feeds = ScriptedFeedFetcher()
        manager = PodcastManager(modelContext: context, feedFetcher: feeds)
        try saveProfiles(holding: [])
        // A second show of this profile's own, so removing one never empties its library (an emptied profile re-adopts the store).
        try insertShow(keptUrl)
        manager.associateWithCurrentProfile(url: keptUrl)
    }

    override func tearDown() async throws {
        clearTestDefaults()
        for key in Self.sharedKeys {
            if let value = savedDefaults[key] { UserDefaults.standard.set(value, forKey: key) }
        }
        savedDefaults = [:]
        manager = nil
        feeds = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private static let sharedKeys = ["serverProfiles", "activeProfileId"]

    private func clearTestDefaults() {
        for id in [profileId, otherProfileId, "test-removal-owner-ghost"] {
            for prefix in ["subscriptionUrls_", "lastSubscriptionSync_", "pendingSubscriptionAdds_",
                           "pendingSubscriptionRemovals_", "pendingSubscriptionFetches_"] {
                UserDefaults.standard.removeObject(forKey: prefix + id)
            }
        }
        for key in Self.sharedKeys { UserDefaults.standard.removeObject(forKey: key) }
    }

    // MARK: - Fixtures

    /// Saves this profile and, when `type` is given, a second one, as `serverProfiles`.
    private func saveProfiles(holding others: [(id: String, type: ProfileType?)]) throws {
        var profiles = [ServerProfile(id: profileId, name: "P1", baseUrl: "https://one.example.com", username: "u",
                                      deviceId: "test-device", profileType: .gpodder)]
        for other in others {
            // A Vault profile has no server: `isLocal` is `baseUrl == nil`.
            profiles.append(other.type.map {
                ServerProfile(id: other.id, name: "Other", baseUrl: "https://other.example.com", username: "u",
                              deviceId: "test-device", profileType: $0, proProfileName: "testpro")
            } ?? ServerProfile(id: other.id, name: "Vault Mode"))
        }
        UserDefaults.standard.set(try JSONEncoder().encode(profiles), forKey: "serverProfiles")
    }

    /// Writes a profile's library filter the way `PodcastManager` stores it: a JSON-encoded set, not a string array.
    private func hold(_ urls: [String], as id: String) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(Set(urls)), forKey: "subscriptionUrls_\(id)")
    }

    private func heldUrls(of id: String) -> Set<String> {
        guard let data = UserDefaults.standard.data(forKey: "subscriptionUrls_\(id)"),
              let urls = try? JSONDecoder().decode(Set<String>.self, from: data) else { return [] }
        return urls
    }

    @discardableResult
    private func insertShow(_ url: String, listened: Int = 0) throws -> Episode {
        let podcast = Podcast(url: url, title: "Show \(url)")
        let episode = Episode(guid: "\(url)#1", title: "E1", audioUrl: "\(url)/1.mp3", podcast: podcast)
        episode.listenedSeconds = listened
        context.insert(podcast)
        context.insert(episode)
        try context.save()
        return episode
    }

    /// Wires a spy whose delta removes `urls`, and runs the subscription step both delta orchestrators share.
    /// - Returns: the spy, so a test can see what the step pushed.
    @discardableResult
    private func sync(removing urls: [String]) async throws -> GPodderOrchestratorSpy {
        let spy = GPodderOrchestratorSpy()
        await spy.setSubscriptionDelta(add: [], remove: urls)
        manager.setSyncClient(spy, deviceId: "test-device")
        _ = try await manager.syncSubscriptions()
        let pulled = await spy.pullSubscriptionsCalled
        XCTAssertTrue(pulled, "precondition: the subscription step ran")
        return spy
    }

    private func storedUrls() throws -> Set<String> {
        context.refreshAllFromStore()
        return Set(try context.fetch(FetchDescriptor<Podcast>()).map(\.url))
    }

    private func listenedSeconds(ofGuid guid: String) throws -> Int? {
        context.refreshAllFromStore()
        return try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first?.listenedSeconds
    }

    /// Gives the fixture's episode a listening position, so a deleted row shows up as lost history.
    private func markListened(_ removed: RemovedShowDownloadFixture, seconds: Int) throws {
        let guid = removed.guid
        let episode = try XCTUnwrap(context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).first)
        episode.listenedSeconds = seconds
        try context.save()
    }

    // MARK: - Another profile holds the show

    func test_serverRemoval_keepsPodcastRow_whenAnotherProfileIsSubscribed() async throws {
        let removed = try await RemovedShowDownloadFixture.make(context: context, manager: manager, tag: "held")
        try markListened(removed, seconds: 321)
        try saveProfiles(holding: [(otherProfileId, .gpodder)])
        try hold([removed.podcastUrl], as: otherProfileId)

        try await sync(removing: [removed.podcastUrl])

        XCTAssertFalse(manager.subscriptions.contains { $0.url == removed.podcastUrl }, "the show left this profile's library")
        XCTAssertFalse(heldUrls(of: profileId).contains(removed.podcastUrl), "and this profile's filter")
        XCTAssertEqual(heldUrls(of: otherProfileId), [removed.podcastUrl], "the other profile keeps it")
        XCTAssertTrue(try storedUrls().contains(removed.podcastUrl), "the Podcast row stays for the profile that follows it")
        XCTAssertEqual(try listenedSeconds(ofGuid: removed.guid), 321, "and its episode keeps the listening history")
        XCTAssertFalse(feeds.invalidated.contains(removed.podcastUrl), "the episodes the validators vouch for were not deleted")
        try await removed.assertKept("held elsewhere")
        await removed.remove()
    }

    // MARK: - A pending local re-add

    /// The user re-added the show on this device and the server's delta still carries the removal that predates the add.
    /// Step 5a pushes the add, so the show must survive to be pushed. Held elsewhere too changes nothing: the re-add wins.
    func test_serverRemoval_isIgnored_forAPendingLocalReAdd() async throws {
        let rows: [(name: String, otherProfileHoldsIt: Bool)] = [
            ("no other profile holds it", false),
            ("another profile holds it too", true),
        ]
        for row in rows {
            let removed = try await RemovedShowDownloadFixture.make(context: context, manager: manager, tag: "readd")
            try markListened(removed, seconds: 77)
            if row.otherProfileHoldsIt {
                try saveProfiles(holding: [(otherProfileId, .gpodder)])
                try hold([removed.podcastUrl], as: otherProfileId)
            }
            manager.addPendingSubscriptionAdd(removed.podcastUrl)

            let spy = try await sync(removing: [removed.podcastUrl])

            XCTAssertTrue(manager.subscriptions.contains { $0.url == removed.podcastUrl }, "[\(row.name)] the show stays in the library")
            XCTAssertTrue(heldUrls(of: profileId).contains(removed.podcastUrl), "[\(row.name)] and in this profile's filter")
            XCTAssertTrue(try storedUrls().contains(removed.podcastUrl), "[\(row.name)] the row is not deleted")
            XCTAssertEqual(try listenedSeconds(ofGuid: removed.guid), 77, "[\(row.name)] nor its history")
            XCTAssertNil(removed.downloads.record(for: removed.guid), "[\(row.name)] its downloads were not settled as Not Subscribed")
            XCTAssertTrue(removed.downloads.isDownloaded(removed.guid), "[\(row.name)] and the file stays a download of a followed show")
            XCTAssertFalse(feeds.invalidated.contains(removed.podcastUrl), "[\(row.name)] its validators still describe stored episodes")
            let pushed = await spy.pushedAdds
            XCTAssertEqual(pushed, [[removed.podcastUrl]], "[\(row.name)] Step 5a pushes the re-add")
            XCTAssertFalse(manager.pendingSubscriptionAdds().contains(removed.podcastUrl), "[\(row.name)] and the confirmed push clears it")
            await removed.remove()
        }
    }

    // MARK: - Nothing else holds the show

    /// Today's behaviour, pinned so the split does not stop deleting: the other profile follows a different show.
    func test_serverRemoval_deletesTheRow_whenNoProfileHoldsIt() async throws {
        let removed = try await RemovedShowDownloadFixture.make(context: context, manager: manager, tag: "free")
        let otherShow = "https://other-show.example.com/feed.xml"
        try insertShow(otherShow)
        try saveProfiles(holding: [(otherProfileId, .gpodder)])
        try hold([otherShow], as: otherProfileId)

        try await sync(removing: [removed.podcastUrl])

        XCTAssertFalse(try storedUrls().contains(removed.podcastUrl), "no profile follows it, so the row goes")
        XCTAssertNil(try listenedSeconds(ofGuid: removed.guid), "with its episodes")
        XCTAssertEqual(feeds.invalidated.filter { $0 == removed.podcastUrl }.count, 1, "and its validators are dropped, once")
        XCTAssertTrue(try storedUrls().contains(otherShow), "the other profile's show is untouched")
        XCTAssertEqual(heldUrls(of: otherProfileId), [otherShow])
        try await removed.assertKept("deleted, downloads kept")
        await removed.remove()
    }

    /// Which profiles count as holders: every SAVED profile, the Vault one included, and no key a removed profile left
    /// behind (Change Password's completion removes the profile without `clearProfileData`).
    func test_serverRemoval_countsEverySavedProfile_butNotAKeyAProfileLeftBehind() async throws {
        let rows: [(name: String, savedAs: ProfileType?, isSaved: Bool, keepsRow: Bool)] = [
            ("a gPodder profile", .gpodder, true, true),
            ("a YourPods profile", .yourpodsPro, true, true),
            ("a Vault profile", nil, true, true),
            ("a key no saved profile owns", nil, false, false),
        ]
        for (index, row) in rows.enumerated() {
            let url = "https://owner-\(index).example.com/feed.xml"
            try insertShow(url)
            manager.associateWithCurrentProfile(url: url)
            try saveProfiles(holding: row.isSaved ? [(otherProfileId, row.savedAs)] : [])
            try hold([url], as: otherProfileId)

            try await sync(removing: [url])

            XCTAssertEqual(try storedUrls().contains(url), row.keepsRow, "[\(row.name)] the row stays only if a saved profile holds it")
            XCTAssertFalse(heldUrls(of: profileId).contains(url), "[\(row.name)] either way it leaves this profile")
            XCTAssertEqual(feeds.invalidated.contains(url), !row.keepsRow, "[\(row.name)] validators are dropped for a deleted row only")
        }
    }

    // MARK: - One delta, three outcomes

    func test_serverRemoval_splitsEachUrlOnItsOwn() async throws {
        let held = "https://split-held.example.com/feed.xml"
        let reAdded = "https://split-readd.example.com/feed.xml"
        let free = "https://split-free.example.com/feed.xml"
        for url in [held, reAdded, free] {
            try insertShow(url, listened: 9)
            manager.associateWithCurrentProfile(url: url)
        }
        try saveProfiles(holding: [(otherProfileId, .gpodder)])
        try hold([held], as: otherProfileId)
        manager.addPendingSubscriptionAdd(reAdded)
        // The server removed all three, so none of them is retried, whichever way it is handled below.
        UserDefaults.standard.set([held, reAdded, free].sorted(), forKey: "pendingSubscriptionFetches_\(profileId)")

        let spy = try await sync(removing: [held, reAdded, free])

        XCTAssertEqual(try storedUrls(), [keptUrl, held, reAdded], "only the show nobody holds is deleted")
        XCTAssertEqual(heldUrls(of: profileId), [keptUrl, reAdded], "held elsewhere leaves this profile; the re-add and the kept show stay")
        XCTAssertEqual(feeds.invalidated, [free], "validators are dropped for the deleted show alone")
        XCTAssertEqual(manager.pendingSubscriptionFetches(), [], "the server's removals drop every pending fetch, deleted or not")
        let pushed = await spy.pushedAdds
        XCTAssertEqual(pushed, [[reAdded]])
    }

    // MARK: - Subscribing to a show the store already holds

    func test_subscribe_reusesAStoredRow_withoutDuplicatingItsEpisodes() async throws {
        let url = "https://stored.example.com/feed.xml"
        let podcast = Podcast(url: url, title: "Stored")
        podcast.groupId = "group-kept"
        context.insert(podcast)
        for suffix in ["a", "b", "c"] {
            context.insert(Episode(guid: "\(url)#\(suffix)", title: suffix, audioUrl: "\(url)/\(suffix).mp3", podcast: podcast))
        }
        try context.save()                  // the row belongs to no filter of P1 (another profile's, or a 5b orphan)

        try await manager.addSubscription(url: url)

        let rows = try context.fetch(FetchDescriptor<Podcast>(predicate: #Predicate { $0.url == url }))
        let episodes = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.podcast?.url == url }))
        XCTAssertEqual(episodes.count, 3, "the stored episodes and their history are reused, not duplicated")
        XCTAssertEqual(rows.count, 1, "one row per feed URL")
        XCTAssertEqual(rows.first?.groupId, "group-kept", "the stored row's folder survives")
        XCTAssertTrue(heldUrls(of: profileId).contains(url), "the show joins this profile's library")
        XCTAssertTrue(manager.pendingSubscriptionAdds().contains(url), "and is pushed as a local add")
    }

    func test_subscribe_whenTheStoreDeclinesTheWrite_throwsAndRecordsNothing() async throws {
        let url = "https://declined.example.com/feed.xml"
        let savedGuard = SuspensionGuard.shared
        SuspensionGuard.shared = SuspensionGuard(acquire: { @Sendable _ in nil })   // no background time: saves are skipped
        defer { SuspensionGuard.shared = savedGuard }

        do {
            try await manager.addSubscription(url: url)
            XCTFail("a subscribe whose rows were not stored must throw")
        } catch {}

        XCTAssertFalse(heldUrls(of: profileId).contains(url), "nothing stored, so nothing joins the library")
        XCTAssertFalse(manager.pendingSubscriptionAdds().contains(url), "and no add is queued for the server")
        XCTAssertFalse(try storedUrls().contains(url), "and no insert is left staged to commit with a later save")
    }

    /// A stored row kept its old back-catalogue cut-off and got no first-add sweep, so the next
    /// refresh auto-queued and downloaded everything published since the row was first stored.
    func test_subscribe_toAStoredRow_resetsTheBackCatalogueCutoff_andRunsTheFirstAddSweep() async throws {
        let url = "https://stored-cutoff.example.com/feed.xml"
        let hiddenKeys = ["hiddenEpisodeGuids", "autoHideOldEpisodes", "autoHideKeepRecentCount"]
        for key in hiddenKeys { UserDefaults.standard.removeObject(forKey: key) }
        defer { for key in hiddenKeys { UserDefaults.standard.removeObject(forKey: key) } }
        let podcast = Podcast(url: url, title: "Stored long ago")
        podcast.effectiveSettings.markedPlayedBefore = Date(timeIntervalSinceNow: -90 * 86_400)
        context.insert(podcast)
        for index in 0..<5 {
            context.insert(Episode(guid: "cutoff-\(index)", title: "E\(index)", audioUrl: "\(url)/\(index).mp3",
                                   pubDate: Date(timeIntervalSinceNow: -Double(index + 1) * 86_400), podcast: podcast))
        }
        try context.save()
        let settings = SettingsManager()
        settings.autoHideOldEpisodes = true
        settings.autoHideKeepRecentCount = 3
        manager = PodcastManager(modelContext: context, feedFetcher: feeds)
        manager.settingsManager = settings
        let before = Date()

        try await manager.addSubscription(url: url)

        let row = try XCTUnwrap(manager.subscriptions.first { $0.url == url })
        let cutoff = try XCTUnwrap(row.effectiveSettings.markedPlayedBefore)
        XCTAssertGreaterThanOrEqual(cutoff, before, "the cut-off is reset to the subscribe, as for a new show")
        let hidden = Set((0..<5).map { "cutoff-\($0)" }.filter { manager.episodeActionSync.isHidden(guid: $0) })
        XCTAssertEqual(hidden, ["cutoff-3", "cutoff-4"], "and the first-add sweep hides all but the newest 3")
        context.refreshAllFromStore()
        let urlCopy = url
        let stored = try XCTUnwrap(context.fetch(FetchDescriptor<Podcast>(predicate: #Predicate { $0.url == urlCopy })).first)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(stored.effectiveSettings.markedPlayedBefore), before, "and it is saved")
    }

    /// The stored-row branch dropped the username and password the listener typed.
    func test_subscribe_toAStoredRow_savesTheCredentialsTheListenerGave() async throws {
        let url = "https://stored-protected.example.com/feed.xml"
        defer { KeychainHelper.shared.deleteFeedCredentials(forPodcastUrl: url) }
        try insertShow(url)

        try await manager.addSubscription(url: url, username: "alice", password: "pw")

        let saved = KeychainHelper.shared.feedCredentials(forPodcastUrl: url)
        XCTAssertEqual(saved?.username, "alice", "the password goes to the Keychain, as for a new show")
        XCTAssertEqual(saved?.password, "pw")
        let row = try XCTUnwrap(manager.subscriptions.first { $0.url == url })
        XCTAssertTrue(row.requiresAuth, "and the row is marked protected")
        XCTAssertEqual(row.feedUsername, "alice")
    }

    /// A cancelled persist also stores nothing, and was reported as an unhealthy store.
    func test_subscribe_cancelledBeforeThePersist_throwsCancellation_notAStoreError() async throws {
        let url = "https://cancelled.example.com/feed.xml"
        // The probe runs inside the subscribing task, during its feed fetch: the cancel lands before the persist.
        feeds.setProbe { withUnsafeCurrentTask { $0?.cancel() }; return false }

        do {
            try await manager.addSubscription(url: url)
            XCTFail("a cancelled subscribe stored nothing, so it must not report success")
        } catch {
            XCTAssertTrue(error is CancellationError, "a cancel is not a store failure, got \(error)")
        }

        XCTAssertEqual(feeds.fetchCount(of: url), 1, "precondition: the cancel landed during the fetch")
        XCTAssertFalse(heldUrls(of: profileId).contains(url), "nothing stored, so nothing joins the library")
        XCTAssertFalse(manager.pendingSubscriptionAdds().contains(url), "and no add is queued for the server")
        XCTAssertFalse(try storedUrls().contains(url))
    }
}
