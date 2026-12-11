// YourPodsTests/ImportLibraryTests.swift
import XCTest
import SwiftData
@testable import YourPods

/// One imported show, through `PodcastManager`'s real conformance on an in-memory store.
@MainActor
final class ImportLibraryTests: XCTestCase {

    /// Counts the server calls an import must NOT make per show.
    actor CountingClient: SyncClient {
        var supportsQueueSync: Bool { false }
        var supportsSettingsSync: Bool { false }
        private(set) var pushes = 0
        private(set) var hides = 0
        func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { pushes += 1; return [] }
        func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
            SubscriptionDelta(add: [], remove: [], timestamp: 0)
        }
        func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
        func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
        func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: items, droppedItems: []) }
        func getQueue() async throws -> [QueueSyncItem] { [] }
        func hideEpisodes(_ episodes: [ProHideEpisodeRequest]) async throws { hides += 1 }
    }

    private let profileId = "ImportLibraryTests"
    private var container: ModelContainer!
    private var manager: PodcastManager!
    /// The global auto-hide setting as the test host had it, put back in `tearDown`.
    private var priorAutoHide: Any?

    override func setUp() async throws {
        try await super.setUp()
        priorAutoHide = UserDefaults.standard.object(forKey: "autoHideOldEpisodes")
        clearDefaults()
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        manager = PodcastManager(modelContext: container.mainContext)
    }

    override func tearDown() async throws {
        clearDefaults()
        if let priorAutoHide {
            UserDefaults.standard.set(priorAutoHide, forKey: "autoHideOldEpisodes")
        } else {
            UserDefaults.standard.removeObject(forKey: "autoHideOldEpisodes")
        }
        manager = nil
        container = nil
        try await super.tearDown()
    }

    private func clearDefaults() {
        for key in ["activeProfileId", "subscriptionUrls_\(profileId)", "pendingSubscriptionAdds_\(profileId)",
                    "pendingSubscriptionFetches_\(profileId)", "podcastGroups_\(profileId)", "automaticGroupAssignments_\(profileId)",
                    "pendingHiddenPushes_\(profileId)", "hiddenEpisodeGuids",
                    "serverProfiles", "episodeActionMap", "favoriteEpisodeGuids", "favoriteEpisodeSnapshots"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func payload(_ url: String, episodes: Int = 1) -> NewPodcastPayload {
        NewPodcastPayload(
            url: url, parsed: ParsedPodcast(title: "Show \(url)"),
            episodes: (0..<episodes).map {
                ParsedEpisode(guid: "\(url)#\($0)", title: "E\($0)", audioUrl: "\(url)/\($0).mp3",
                              pubDate: Date(timeIntervalSince1970: TimeInterval(1_000_000 + $0)))
            },
            sortOrder: manager.subscriptions.count)
    }

    private func add(_ url: String, credentials: FeedCredentials? = nil, settings: PodcastSettings? = nil,
                     group: String? = nil, episodes: Int = 1) async -> Bool {
        await manager.addImportedPodcast(payload(url, episodes: episodes), credentials: credentials,
                                         settings: settings, groupName: group)
    }

    private func podcast(_ url: String) -> Podcast? {
        manager.subscriptions.first { $0.url == url }
    }

    /// Makes `type` the active profile (a remote server unless `isVault`), with auto-hide on, the way
    /// `refreshAndSync` reads it through `SettingsManager.activeProfile`.
    private func useProfile(_ type: ProfileType, isVault: Bool = false) throws {
        let profile = ServerProfile(id: profileId, name: "Import test",
                                    baseUrl: isVault ? nil : "https://sync.example.com", username: "u",
                                    deviceId: "test-device", profileType: type)
        UserDefaults.standard.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        let settings = SettingsManager.withTestAccounts()
        settings.autoHideOldEpisodes = true
        manager.settingsManager = settings
    }

    /// The imported show's episodes that the first-subscribe sweep hid.
    private func hiddenGuids(of url: String) -> Set<String> {
        Set((podcast(url)?.episodes ?? []).map(\.guid).filter { manager.episodeActionSync.isHidden(guid: $0) })
    }

    // MARK: - What an import costs per show

    @MainActor private final class Counter { var value = 0 }

    /// Each imported show reloaded the whole library on the main thread (`reconcileAfterBackgroundWrites`: every object
    /// refaulted, every podcast fetched), so an import of N shows did N whole-library reloads. A show the persist inserted
    /// joins the library on its own, and the library still lists every show, in the order they were added.
    func test_import_doesNotReloadTheLibraryPerShow() async {
        let urls = (0..<30).map { "https://show\($0).example.com/feed" }
        let before = manager.libraryReloadCount

        for url in urls { _ = await add(url) }

        XCTAssertEqual(manager.libraryReloadCount - before, 0, "no whole-library reload per show")
        XCTAssertEqual(manager.subscriptions.map(\.url), urls)
    }

    /// The first-subscribe sweep wrote the whole hidden set to UserDefaults once per show, on every profile type, and fired
    /// `onHiddenChanged`, whose watch push scans every episode in the library. An import holds both, writing and firing
    /// every 25 shows and at the end.
    func test_import_writesHiddenSetOnce() async throws {
        try useProfile(.gpodder, isVault: true)
        let hook = Counter()
        manager.episodeActionSync.onHiddenChanged = { hook.value += 1 }
        let writes = DefaultsWriteCounter(key: "hiddenEpisodeGuids")
        let urls = (0..<30).map { "https://show\($0).example.com/feed" }

        for url in urls { _ = await add(url, episodes: 5) }
        let duringImport = (writes: writes.count, hook: hook.value)
        await manager.syncAfterImport()
        writes.stop()

        XCTAssertEqual(duringImport.writes, 1, "one write at 25 shows, not one per show")
        XCTAssertEqual(duringImport.hook, 1)
        XCTAssertEqual(writes.count, 2, "and one at the end")
        XCTAssertEqual(hook.value, 2)
        let stored = try XCTUnwrap(UserDefaults.standard.data(forKey: "hiddenEpisodeGuids"))
        XCTAssertEqual(try JSONDecoder().decode(Set<String>.self, from: stored).count, 30 * 2,
                       "every show's two oldest, keeping the newest three")
    }

    /// A profile switch while the persist was suspended left the old profile's pending add, which its next sync pushed as a
    /// show the user never saw land, and a password for a row no profile has.
    func test_addImportedPodcast_leavesNoPendingAdd_whenProfileSwitchesDuringPersist() async {
        let url = "https://private.example.com/feed"
        defer { KeychainHelper.shared.deleteFeedCredentials(forPodcastUrl: url) }
        manager.importPersistHook = { UserDefaults.standard.set("ImportLibraryTests-other", forKey: "activeProfileId") }

        let added = await add(url, credentials: FeedCredentials(username: "alice", password: "pw"))

        XCTAssertFalse(added)
        XCTAssertFalse((UserDefaults.standard.stringArray(forKey: "pendingSubscriptionAdds_\(profileId)") ?? []).contains(url),
                       "the old profile has no add to send")
        XCTAssertNil(KeychainHelper.shared.feedCredentials(forPodcastUrl: url), "no password for a row no profile has")
    }

    /// The same switch with a declined save: the persist reports nothing inserted and no row exists, so the password written
    /// before the persist belongs to nothing here too (a row that already existed would keep its credential).
    func test_addImportedPodcast_leavesNoPassword_whenTheSaveIsDeclinedAndTheProfileSwitches() async {
        let url = "https://declined-switch.example.com/feed"
        defer { KeychainHelper.shared.deleteFeedCredentials(forPodcastUrl: url) }
        let savedGuard = SuspensionGuard.shared
        SuspensionGuard.shared = SuspensionGuard(acquire: { @Sendable _ in nil })    // no background time: saves are skipped
        defer { SuspensionGuard.shared = savedGuard }
        manager.importPersistHook = { UserDefaults.standard.set("ImportLibraryTests-other", forKey: "activeProfileId") }

        let added = await add(url, credentials: FeedCredentials(username: "alice", password: "pw"))

        XCTAssertFalse(added)
        XCTAssertFalse((UserDefaults.standard.stringArray(forKey: "pendingSubscriptionAdds_\(profileId)") ?? []).contains(url),
                       "the old profile has no add to send")
        XCTAssertNil(KeychainHelper.shared.feedCredentials(forPodcastUrl: url), "no password for a show that was never stored")
    }

    func test_addsTheShow_toTheActiveProfile_withItsPendingAdd() async {
        let added = await add("https://a.example.com/feed")
        XCTAssertTrue(added)
        XCTAssertNotNil(podcast("https://a.example.com/feed"))
        XCTAssertNotNil(podcast("https://a.example.com/feed")?.effectiveSettings.markedPlayedBefore, "no back-catalogue flood")
        XCTAssertEqual(manager.pendingSubscriptionAdds(), ["https://a.example.com/feed"])
    }

    /// A main-actor box, so the hook can record without capturing a mutable local in a `@Sendable` closure.
    @MainActor private final class Recorder { var pending: Set<String> = [] }

    func test_thePendingAdd_isMarkedBeforeThePersist() async {
        let recorder = Recorder()
        let manager = self.manager!
        manager.importPersistHook = { recorder.pending = manager.pendingSubscriptionAdds() }
        _ = await add("https://a.example.com/feed")
        XCTAssertEqual(recorder.pending, ["https://a.example.com/feed"])
    }

    /// Audit 04.1: importing a show the listener had unsubscribed withdraws the removal still owed, once the row is stored.
    func test_import_withdrawsAPendingRemoval_onceTheShowIsStored() async {
        let url = "https://example.com/import-after-unsubscribe"
        defer { UserDefaults.standard.removeObject(forKey: "pendingSubscriptionRemovals_\(profileId)") }
        manager.addPendingSubscriptionRemoval(url)

        let added = await add(url)

        XCTAssertTrue(added, "precondition: the import stored the show")
        XCTAssertFalse(manager.pendingSubscriptionRemovals().contains(url),
                       "the next sync must not remove from the server a show the import just added")
    }

    func test_credentials_markTheRowProtected_andGoToTheKeychain() async {
        let url = "https://private.example.com/feed"
        defer { KeychainHelper.shared.deleteFeedCredentials(forPodcastUrl: url) }
        _ = await add(url, credentials: FeedCredentials(username: "alice", password: "pw"))
        XCTAssertEqual(podcast(url)?.requiresAuth, true)
        XCTAssertEqual(podcast(url)?.feedUsername, "alice")
        XCTAssertEqual(KeychainHelper.shared.feedCredentials(forPodcastUrl: url)?.password, "pw")
    }

    /// The row already exists (another profile has it). It is associated, not dropped. Its pending add is
    /// still recorded, and the import's settings and folder are deliberately not applied to a row it did not insert.
    func test_aRowAnotherProfileHas_isAssociated() async {
        let mine = "https://mine.example.com/feed"
        _ = await add(mine)                                          // this profile's URL set is not empty
        let theirs = "https://theirs.example.com/feed"
        _ = await manager.syncStore.persistNewPodcasts([payload(theirs)])
        manager.reconcileAfterBackgroundWrites()
        XCTAssertNil(podcast(theirs), "precondition: in the store, not in this profile")

        var settings = PodcastSettings()
        settings.playbackSpeed = 1.5
        let added = await add(theirs, settings: settings, group: "News")
        XCTAssertTrue(added)
        XCTAssertNotNil(podcast(theirs))
        XCTAssertEqual(manager.pendingSubscriptionAdds(), [mine, theirs], "the other profile's show is still a local add here")
        XCTAssertNil(podcast(theirs)?.settings?.playbackSpeed, "settings are applied to a row the import inserted only")
        XCTAssertNil(podcast(theirs)?.groupId)
        XCTAssertEqual(PodcastGroup.loadGroupsChecked(forProfileId: profileId), .notFound, "no folder is created for it")
    }

    /// Imported settings keep the import's played cut-off, never the input's own, and a file with no override
    /// at all leaves the row's settings alone.
    func test_importedSettings_keepThePlayedCutOff() async {
        let oldCutOff = Date(timeIntervalSince1970: 946_684_800)                  // 2000-01-01
        var speedAndOldCutOff = PodcastSettings()
        speedAndOldCutOff.playbackSpeed = 1.5
        speedAndOldCutOff.markedPlayedBefore = oldCutOff
        var speedOnly = PodcastSettings()
        speedOnly.playbackSpeed = 1.5
        var oldCutOffOnly = PodcastSettings()
        oldCutOffOnly.markedPlayedBefore = oldCutOff

        let cases: [(name: String, settings: PodcastSettings, speed: Double?)] = [
            ("an override and an old cut-off", speedAndOldCutOff, 1.5),
            ("an override and no cut-off", speedOnly, 1.5),
            ("only an old cut-off", oldCutOffOnly, nil),
            ("no override at all", PodcastSettings(), nil),
        ]
        for (index, c) in cases.enumerated() {
            let url = "https://case\(index).example.com/feed"
            let start = Date()
            _ = await add(url, settings: c.settings)
            let stored = podcast(url)?.settings
            XCTAssertEqual(stored?.playbackSpeed, c.speed, c.name)
            guard let cutOff = stored?.markedPlayedBefore else { XCTFail("no cut-off: \(c.name)"); continue }
            XCTAssertGreaterThanOrEqual(cutOff, start, "the import's own cut-off, not the input's: \(c.name)")
        }
    }

    func test_aFolder_becomesOneGroup_thatLaterShowsJoin() async {
        _ = await add("https://a.example.com/feed", group: "News")
        _ = await add("https://b.example.com/feed", group: "News")
        guard case .loaded(let groups) = PodcastGroup.loadGroupsChecked(forProfileId: profileId) else {
            return XCTFail("groups were saved")
        }
        XCTAssertEqual(groups.map(\.name), ["News"])
        XCTAssertEqual(podcast("https://a.example.com/feed")?.groupId, groups.first?.id)
        XCTAssertEqual(podcast("https://b.example.com/feed")?.groupId, groups.first?.id)
    }

    func test_importUsesGenreOnlyWithoutAnExplicitFolder() async {
        let genre = ParsedPodcast(title: "Show", categories: ["Science"])
        let loose = "https://loose.example.com/feed"
        let filed = "https://filed.example.com/feed"
        for (url, groupName) in [(loose, nil), (filed, "OPML Folder")] {
            let item = NewPodcastPayload(url: url, parsed: genre, episodes: [], sortOrder: manager.subscriptions.count)
            let added = await manager.addImportedPodcast(item, credentials: nil, settings: nil, groupName: groupName)
            XCTAssertTrue(added)
        }

        let groups = PodcastGroup.loadGroups(forProfileId: profileId)
        XCTAssertEqual(groups.map(\.name), ["Science", "OPML Folder"])
        XCTAssertEqual(podcast(loose)?.groupId, groups.first { $0.name == "Science" }?.id)
        XCTAssertEqual(podcast(filed)?.groupId, groups.first { $0.name == "OPML Folder" }?.id)
    }

    /// A corrupt groups blob is never overwritten (Pro's groups step would push the overwrite as the truth).
    func test_aCorruptGroupsBlob_isLeftAlone_andTheShowJoinsNoGroup() async {
        let corrupt = Data("not json".utf8)
        UserDefaults.standard.set(corrupt, forKey: "podcastGroups_\(profileId)")
        _ = await add("https://a.example.com/feed", group: "News")
        XCTAssertNil(podcast("https://a.example.com/feed")?.groupId)
        XCTAssertEqual(UserDefaults.standard.data(forKey: "podcastGroups_\(profileId)"), corrupt)
    }

    /// No server call is made per show, including for the first-subscribe auto-hide.
    func test_noServerCallPerShow_evenWithAutoHideOn() async {
        let client = CountingClient()
        manager.setSyncClient(client, deviceId: "test-device")
        let settings = SettingsManager.withTestAccounts()
        manager.settingsManager = settings
        let wasOn = settings.autoHideOldEpisodes
        settings.autoHideOldEpisodes = true
        defer { settings.autoHideOldEpisodes = wasOn }

        _ = await add("https://a.example.com/feed", episodes: 6)
        for _ in 0..<200 { await Task.yield() }      // a stray push Task would have run by now

        let pushes = await client.pushes
        let hides = await client.hides
        XCTAssertEqual(pushes, 0)
        XCTAssertEqual(hides, 0)
    }

    // MARK: - The back-catalogue hide spares what the listener touched

    private func importedGuid(_ url: String, _ index: Int) -> String { "\(url)#\(index)" }

    /// Files a `play` row in the action map before the show exists, the way an earlier pull from the user's server leaves it.
    private func seedPlay(url: String, index: Int, position: Int, total: Int = 3600, guid: Bool = true) {
        let audioUrl = "\(url)/\(index).mp3"
        manager.episodeActionSync.sendActionLocally(EpisodeAction(
            podcast: url, episode: audioUrl, guid: guid ? importedGuid(url, index) : nil, action: "play",
            timestamp: 1_700_000_000, position: position, started: 0, total: total, device: "other"))
    }

    /// An 8-episode show new to the store, so `addImportedPodcast` inserts it and runs the sweep. Every `Episode` row it
    /// creates is unlistened and unplayed: what this device knows of the listener's history is the action map and the stars.
    /// Keep 3, so index 4...0 are the older slice.
    func test_addImportedPodcast_backCatalogueHide_sparesWhatTheListenerTouched() async throws {
        try useProfile(.gpodder, isVault: true)
        let url = "https://spare.example.com/feed"
        seedPlay(url: url, index: 4, position: 600)                       // started
        seedPlay(url: url, index: 3, position: 3600, total: 3600)         // finished
        manager.episodeActionSync.applyFavoriteChanges(
            [FavoriteStateChange(guid: importedGuid(url, 2), favorited: true, snapshot: nil)], origin: .localUserAction)

        let added = await add(url, episodes: 8)

        XCTAssertTrue(added)
        XCTAssertEqual(podcast(url)?.episodes.count, 8, "precondition: the show was inserted, so the sweep ran")
        XCTAssertEqual(hiddenGuids(of: url), [importedGuid(url, 1), importedGuid(url, 0)],
                       "the started, finished and starred older episodes stay visible; every other older one is hidden")
    }

    /// A row a pull filed under the audio URL, because the show was not in the library to resolve a GUID against.
    func test_addImportedPodcast_backCatalogueHide_sparesAnEpisodeWhoseActionIsKeyedByItsAudioUrl() async throws {
        try useProfile(.gpodder, isVault: true)
        let url = "https://spare-url.example.com/feed"
        seedPlay(url: url, index: 3, position: 600, guid: false)

        _ = await add(url, episodes: 8)

        XCTAssertEqual(hiddenGuids(of: url), [importedGuid(url, 4), importedGuid(url, 2), importedGuid(url, 1), importedGuid(url, 0)])
    }

    /// An import inserts the show at this moment, so a star a pull filed earlier for one of its
    /// episodes is keyed by the audio URL (the show was not in the library to resolve a GUID against), and the re-key has not
    /// run yet. The spare must see it, or a starred back-catalogue episode is hidden and the hide is recorded pending.
    func test_addImportedPodcast_backCatalogueHide_sparesAStarKeyedByItsAudioUrl() async throws {
        try useProfile(.gpodder, isVault: true)
        let url = "https://spare-star-url.example.com/feed"
        manager.episodeActionSync.applyFavoriteChanges(
            [FavoriteStateChange(guid: "\(url)/2.mp3", favorited: true, snapshot: nil)], origin: .localUserAction)

        _ = await add(url, episodes: 8)

        XCTAssertEqual(hiddenGuids(of: url), [importedGuid(url, 4), importedGuid(url, 3), importedGuid(url, 1), importedGuid(url, 0)],
                       "the starred older episode (index 2) stays visible; every other older one is hidden")
    }

    func test_aCancelledPersist_addsNothing_andClearsThePendingAdd() async {
        manager.importPersistHook = { withUnsafeCurrentTask { $0?.cancel() } }    // cancels the task doing the add
        let manager = self.manager!
        let item = self.payload("https://a.example.com/feed")
        let added = await Task { await manager.addImportedPodcast(item, credentials: nil, settings: nil, groupName: nil) }.value
        XCTAssertFalse(added)
        XCTAssertTrue(manager.subscriptions.isEmpty)
        XCTAssertEqual(manager.pendingSubscriptionAdds(), [])
    }

    /// A password is written before the persist (a refresh must never see a protected row without it), so an
    /// import that stores nothing takes it back out.
    func test_aCancelledImport_leavesNoCredentialInTheKeychain() async {
        let url = "https://private.example.com/feed"
        defer { KeychainHelper.shared.deleteFeedCredentials(forPodcastUrl: url) }
        manager.importPersistHook = { withUnsafeCurrentTask { $0?.cancel() } }
        let manager = self.manager!
        let item = self.payload(url)
        let credentials = FeedCredentials(username: "alice", password: "pw")
        let added = await Task { await manager.addImportedPodcast(item, credentials: credentials, settings: nil, groupName: nil) }.value
        XCTAssertFalse(added)
        XCTAssertNil(KeychainHelper.shared.feedCredentials(forPodcastUrl: url))
    }

    /// A declined store save used to leave the insert pending on the persist actor's context, where the
    /// next lookup found it, so the import counted a show it had not stored (and kept the password it wrote).
    func test_addImportedPodcast_reportsNotStored_whenTheSaveIsDeclined() async {
        let url = "https://declined.example.com/feed"
        defer { KeychainHelper.shared.deleteFeedCredentials(forPodcastUrl: url) }
        let savedGuard = SuspensionGuard.shared
        SuspensionGuard.shared = SuspensionGuard(acquire: { @Sendable _ in nil })    // no background time: saves are skipped
        defer { SuspensionGuard.shared = savedGuard }

        let added = await add(url, credentials: FeedCredentials(username: "alice", password: "pw"))

        XCTAssertFalse(added, "nothing was stored")
        XCTAssertTrue(manager.subscriptions.isEmpty)
        XCTAssertEqual(manager.pendingSubscriptionAdds(), [], "there is no add to send")
        XCTAssertNil(KeychainHelper.shared.feedCredentials(forPodcastUrl: url), "and no password for a show that is not there")
    }

    // MARK: - First-subscribe auto-hide

    /// Only a YourPods Pro profile drains pending hides (`ProSyncOrchestrator`). A gPodder or Vault profile that
    /// recorded them would keep them forever, so the sweep still hides locally and records nothing.
    func test_autoHide_hidesLocally_butOnlyAProProfileRecordsPendingPushes() async throws {
        let cases: [(name: String, type: ProfileType, isVault: Bool, pending: Int)] = [
            ("gPodder", .gpodder, false, 0),
            ("gpodder.net", .gpodderNet, false, 0),
            ("Vault", .gpodder, true, 0),
            ("YourPods Pro", .yourpodsPro, false, 3),
        ]
        for (index, c) in cases.enumerated() {
            try useProfile(c.type, isVault: c.isVault)
            let url = "https://case\(index).example.com/feed"
            _ = await add(url, episodes: 6)
            await manager.syncAfterImport()    // the end of the import writes the hides the sweeps hold
            XCTAssertEqual(hiddenGuids(of: url).count, 3, "the sweep hides 3 of 6 locally: \(c.name)")
            XCTAssertEqual(manager.episodeActionSync.pendingHiddenPushes().count, c.pending, c.name)
            manager.episodeActionSync.clearPendingHiddenPushes(guids: Array(manager.episodeActionSync.pendingHiddenPushes().keys))
        }
    }

    /// A multi-show import leaves exactly the hides the sweeps made pending, for the end-of-import drain to send.
    func test_autoHide_proImport_leavesExactlyTheHidesPending_andMakesNoServerCall() async throws {
        let client = CountingClient()
        manager.setSyncClient(client, deviceId: "test-device")
        try useProfile(.yourpodsPro)
        let urls = ["a", "b", "c"].map { "https://\($0).example.com/feed" }
        for url in urls { _ = await add(url, episodes: 6) }
        await manager.syncAfterImport()    // the end of the import writes the hides the sweeps hold
        for _ in 0..<50 { await Task.yield() }

        let hidden = urls.flatMap { hiddenGuids(of: $0) }
        XCTAssertEqual(hidden.count, 9)
        let pending = manager.episodeActionSync.pendingHiddenPushes()
        XCTAssertEqual(Set(pending.keys), Set(hidden))
        XCTAssertTrue(pending.values.allSatisfy { $0.hidden && $0.podcastUrl != nil })
        let hides = await client.hides
        XCTAssertEqual(hides, 0)
    }

    /// The server answers a hide chunk whose items all have a blank `episodeUrl` with a permanent 400, which the
    /// drain would resend forever, so a blank audio address is never recorded as a pending hide.
    func test_autoHide_leavesBlankAudioAddressesOutOfThePendingList() async throws {
        try useProfile(.yourpodsPro)
        let url = "https://a.example.com/feed"
        let audioUrls: [String] = ["", "  \n", "\(url)/2.mp3", "\(url)/3.mp3", "\(url)/4.mp3", "\(url)/5.mp3"]
        let episodes = audioUrls.enumerated().map { index, audioUrl in
            ParsedEpisode(guid: "\(url)#\(index)", title: "E\(index)", audioUrl: audioUrl,
                          pubDate: Date(timeIntervalSince1970: TimeInterval(1_000_000 + index)))
        }
        let item = NewPodcastPayload(url: url, parsed: ParsedPodcast(title: "Show"), episodes: episodes, sortOrder: 0)
        _ = await manager.addImportedPodcast(item, credentials: nil, settings: nil, groupName: nil)
        await manager.syncAfterImport()    // the end of the import writes the hides the sweeps hold

        let hidden = hiddenGuids(of: url)
        let blank = Set(["\(url)#0", "\(url)#1"])
        XCTAssertFalse(hidden.isDisjoint(with: blank), "precondition: the sweep hid a blank-address episode")
        XCTAssertFalse(hidden.subtracting(blank).isEmpty, "precondition: and one with an address")
        XCTAssertEqual(Set(manager.episodeActionSync.pendingHiddenPushes().keys), hidden.subtracting(blank))
    }

    // MARK: - The sweeps' hides are written every 25 shows

    /// A Pro import used to decode and re-encode the whole pending map once per show, and the map grows by each show's
    /// hides: on a 200-show import, 6.1 s of CPU (this Mac) and a 4.9 MB blob written 200 times. The sweeps' hides are
    /// held and written every 25 shows, and at the end of the import.
    func test_autoHide_proImport_writesThePendingMapEvery25Shows_andAtTheEnd() async throws {
        try useProfile(.yourpodsPro)
        let writes = DefaultsWriteCounter(key: "pendingHiddenPushes_\(profileId)")
        defer { writes.stop() }
        for index in 0..<30 { _ = await add("https://show\(index).example.com/feed", episodes: 4) }   // 1 hide each
        let writesDuringAdds = writes.count
        let pendingDuringAdds = manager.episodeActionSync.pendingHiddenPushes().count

        await manager.syncAfterImport()

        XCTAssertEqual(writesDuringAdds, 1, "one write for the first 25 shows, none per show")
        XCTAssertEqual(pendingDuringAdds, 25)
        XCTAssertEqual(writes.count, 2, "the end of the import writes the other 5")
        XCTAssertEqual(manager.episodeActionSync.pendingHiddenPushes().count, 30)
    }

    /// Held hides belong to the profile whose shows they hid: a switch writes them there before it changes profile.
    func test_autoHide_heldHides_areWrittenToTheirOwnProfile_beforeASwitch() async throws {
        try useProfile(.yourpodsPro)
        _ = await add("https://a.example.com/feed", episodes: 5)    // 2 hides
        XCTAssertNil(UserDefaults.standard.data(forKey: "pendingHiddenPushes_\(profileId)"), "held, not yet written")

        manager.switchActiveProfile(to: "ImportLibraryTests-other")

        let data = try XCTUnwrap(UserDefaults.standard.data(forKey: "pendingHiddenPushes_\(profileId)"))
        let written = try JSONDecoder().decode([String: EpisodeActionSyncService.PendingHiddenPush].self, from: data)
        XCTAssertEqual(written.count, 2)
    }

    /// A held hide is still pending to a server delta, and the user's own change to that episode during the import is
    /// the one that stays pending, not the older held hide written after it.
    func test_autoHide_heldHides_withstandAServerDelta_andYieldToTheUsersLaterChange() async throws {
        try useProfile(.yourpodsPro)
        let url = "https://a.example.com/feed"
        _ = await add(url, episodes: 5)    // 2 hides, held
        let held = hiddenGuids(of: url).sorted()
        XCTAssertEqual(held.count, 2, "precondition")
        let sync: EpisodeActionSyncService = manager.episodeActionSync

        _ = sync.applyHiddenChanges([HiddenStateChange(guid: held[0], hidden: false)], origin: .serverDelta)
        _ = await manager.toggleHidden(episode: try XCTUnwrap(podcast(url)?.episodes.first { $0.guid == held[1] })).value
        await manager.syncAfterImport()

        XCTAssertTrue(sync.isHidden(guid: held[0]), "the delta skipped the held hide")
        XCTAssertEqual(sync.pendingHiddenPushes()[held[0]]?.hidden, true)
        XCTAssertEqual(sync.pendingHiddenPushes()[held[1]]?.hidden, false, "the user's unhide")
    }

    /// Regression guard: a sync that runs mid-import sends the hides held so far, because its drain writes them first.
    func test_autoHide_heldHides_areSentByADrainThatRunsMidImport() async throws {
        let client = CountingClient()
        manager.setSyncClient(client, deviceId: "test-device")
        try useProfile(.yourpodsPro)
        _ = await add("https://a.example.com/feed", episodes: 5)

        await manager.drainPendingHiddenAndFavoritePushes(using: client)

        let hides = await client.hides
        XCTAssertEqual(hides, 1, "one hide request for the held hides")
        XCTAssertTrue(manager.episodeActionSync.pendingHiddenPushes().isEmpty)
    }

    /// Regression guard: a deleted profile's held hides go with it, rather than being written back by the switch away.
    func test_autoHide_heldHides_ofADeletedProfile_areDropped() async throws {
        try useProfile(.yourpodsPro)
        _ = await add("https://a.example.com/feed", episodes: 5)

        manager.clearProfileData(profileId: profileId)
        manager.switchActiveProfile(to: "ImportLibraryTests-other")

        XCTAssertNil(UserDefaults.standard.data(forKey: "pendingHiddenPushes_\(profileId)"))
    }

    func test_subscribedFeedURLsAndGuids() async {
        _ = await add("https://a.example.com/feed")
        XCTAssertEqual(manager.subscribedFeedURLs(), ["https://a.example.com/feed"])
        XCTAssertEqual(manager.subscribedPodcastGuids(), [])
    }
}
