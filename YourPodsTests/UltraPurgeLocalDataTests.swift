import XCTest
import SwiftData
@testable import YourPods

/// The HARD LIMIT of the Ultra history purge: what the device clears after a purge
/// (`UltraDeviceState.clearAfterPurge`) never touches the listener's own data. The real clearing routine runs over really seeded
/// state: a SwiftData library with positions and played flags, an Up Next of episode rows and clip rows on a real `PlayerManager`,
/// saved lists, translations, the gPodder profile's library keys and Ultra's own settings keys. Only Ultra's account-keyed caches,
/// the clip rows and the Ultra parts of device-only lists and translations go.
///
/// iOS-only: this file names `PlayerManager` and the store, writer tokens of `MacHostedTestsReadOnlyGuardTests`.
@MainActor
final class UltraPurgeLocalDataTests: XCTestCase {

    private static let account = StoreRig.account
    private static let feedUrl = StoreRig.feedUrl
    private static let purgedAt = Date(timeIntervalSince1970: 1_795_000_000)
    private static let gPodderProfileID = "gpodder-profile"

    private var cleanups: [() -> Void] = []

    override func tearDown() async throws {
        cleanups.forEach { $0() }
        cleanups = []
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] { UserDefaults.standard.removeObject(forKey: key) }
        try await super.tearDown()
    }

    private func tempDirectory(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func audio(_ guid: String) -> String { "https://cdn.example.com/\(guid).mp3" }

    private func episodeRow(_ guid: String) -> QueueItem {
        QueueItem(id: guid, title: "Episode \(guid)", podcastTitle: "Show", audioUrl: audio(guid), artworkUrl: nil,
                  durationSeconds: 3600, positionSeconds: 0, podcastUrl: Self.feedUrl, pubDate: nil)
    }

    private func clipRow(_ id: String, of guid: String) throws -> QueueItem {
        let clip = try XCTUnwrap(QueueClip(id: id, title: "Clip", startSec: 110, endSec: 420, parts: nil, episodeGuid: guid))
        return QueueItem(id: clip.id, title: "Episode \(guid)", podcastTitle: "Show", audioUrl: audio(guid), artworkUrl: nil,
                         durationSeconds: 3600, positionSeconds: 0, podcastUrl: Self.feedUrl, pubDate: nil, queueClip: clip)
    }

    private func listItem(_ id: String, kind: String, clip: SavedListClip? = nil) -> SavedListItem {
        SavedListItem(id: id, kind: kind, podcastUrl: Self.feedUrl, episodeUrl: audio("e1"), episodeGuid: "e1", title: "Episode e1",
                      podcastTitle: "Show", artUrl: "", clip: clip, locked: false, refused: false)
    }

    private func list(_ id: String, items: [SavedListItem], synced: Bool) -> SavedList {
        let bases = synced ? ["sync.yourpods.app|uid": SavedListBase(version: 3, name: id, itemIds: items.map(\.id), appliedAt: .distantPast)] : [:]
        return SavedList(id: id, name: id, namedAt: .distantPast, createdAt: .distantPast, items: items, bases: bases,
                         deletedLocally: false, needsReread: false, uploadBlocked: false)
    }

    private func translation(_ kind: TranslationKind, lang: String, guid: String, title: String?, ultra: TranslatedUltraText?,
                              origin: String? = nil, updatedAt: String = "2026-11-01T10:00:00.000Z") -> TranslationRecord {
        TranslationRecord(feedUrl: Self.feedUrl, guid: guid, kind: kind, lang: lang, origin: origin,
                          updatedAt: updatedAt,
                          text: kind == .translation ? TranslationText(title: title, ultra: ultra) : nil,
                          durationSec: kind == .transcript ? 60 : nil, cueCount: kind == .transcript ? 1 : nil,
                          cues: kind == .transcript ? [TranslationCue(start: 0, duration: 60, text: "Hallo")] : nil)
    }

    /// The keys a purge may remove from `UserDefaults`: Ultra's account-keyed caches and outboxes for `account`, nothing else.
    private static func ultraAccountKeys(_ account: String) -> Set<String> {
        ["ultraSeen_\(account)", "ultraPlayedOutbox_\(account)", "ultraVotes_\(account)", "ultraUnfollowOutbox_\(account)",
         "ultraChosenFeeds_\(account)", UltraHistoryPurger.storageKey(account: account)]
    }

    func test_aPurgeClear_touchesNoneOfTheListenersOwnData() async throws {
        // The Ultra store, its outboxes and its vote book, over one defaults suite, as the app wires them.
        let world = UltraOnlyWireWorld.ultraOnly(active: UltraOnlyWireWorld.gPodder)
        let resolver = world.resolver()
        let storeRig = try StoreRig(api: { resolver.ultraAPI() })
        cleanups.append { storeRig.removeSuite() }
        let defaults = storeRig.defaults
        let store = storeRig.store
        let played = UltraPlayedOutbox(defaults: defaults, account: { [weak store] in store?.account }, now: { Self.purgedAt.addingTimeInterval(-60) },
                                       isEnabled: { [weak store] in store?.isEnabled ?? false })
        let votes = UltraVoteBook(defaults: defaults, account: { [weak store] in store?.account }, now: { Self.purgedAt.addingTimeInterval(-60) })
        store.voteBook = votes
        let unfollows = UltraUnfollowOutbox(defaults: defaults, account: { [weak store] in store?.account },
                                            now: { Self.purgedAt.addingTimeInterval(-60) }, isEnabled: { [weak store] in store?.isEnabled ?? false })
        store.accountDidChange(to: Self.account)
        store.advisoryDidChange(isUltra: true, account: Self.account)

        // The listener's library in SwiftData: positions, a played flag, a download path's stand-in (the audio URL).
        let container = try ModelContainer(for: Podcast.self, Episode.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let podcast = Podcast(url: Self.feedUrl, title: "Show")
        context.insert(podcast)
        let e1 = Episode(guid: "e1", title: "Episode e1", audioUrl: audio("e1"), pubDate: Date(timeIntervalSince1970: 1), durationSeconds: 3600, podcast: podcast)
        let e2 = Episode(guid: "e2", title: "Episode e2", audioUrl: audio("e2"), pubDate: Date(timeIntervalSince1970: 2), durationSeconds: 3600, podcast: podcast)
        e1.listenedSeconds = 120
        e2.listenedSeconds = 3590
        e2.isPlayed = true
        context.insert(e1)
        context.insert(e2)
        try context.save()

        // Up Next on a real player: two episode rows around a clip row.
        let audioManager = AudioManager()
        try await audioManager.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audioManager)
        audioManager.replaceQueue([episodeRow("e1"), try clipRow("ultra-moment:3f1c0a52-0000-4000-8000-00000000000a", of: "e1"), episodeRow("e2")])

        // Saved lists: one only on this device, one synced with a Pro account.
        let lists = SavedListLibrary(store: SavedListFileStore(directory: try tempDirectory("lists")))
        await lists.load()
        let moment = SavedListClip(id: "ultra-moment:3f1c0a52-0000-4000-8000-00000000000b", title: "A moment", startSec: 10, endSec: 40, parts: nil)
        lists.apply(list("device-only", items: [listItem("i-episode", kind: "episode"), listItem("i-moment", kind: "moment", clip: moment)], synced: false))
        let syncedItems = [listItem("s-episode", kind: "episode"), listItem("s-moment", kind: "moment", clip: moment)]
        lists.apply(list("synced", items: syncedItems, synced: true))

        // Translations: unbound (this device only) and bound to a Pro profile (the server's delta brings its purge).
        let translations = TranslationLibrary(store: TranslationRecordStore(directory: try tempDirectory("translations")), activeBinding: { nil })
        await translations.save(translation(.translation, lang: "de", guid: "e1", title: "Titel", ultra: TranslatedUltraText(summary: "Zusammenfassung")))
        await translations.save(translation(.translation, lang: "fr", guid: "e1", title: nil, ultra: TranslatedUltraText(summary: "Résumé")))
        await translations.save(translation(.translation, lang: "it", guid: "e2", title: "Titolo", ultra: nil))
        await translations.save(translation(.transcript, lang: "de", guid: "e1", title: nil, ultra: nil, origin: "ultra"))
        await translations.save(translation(.transcript, lang: "es", guid: "e1", title: nil, ultra: nil, origin: "device"))
        // Made after the purge (Self.purgedAt is 2026-11-18): new activity, as the server's `stale` rule reads it.
        await translations.save(translation(.translation, lang: "nl", guid: "e1", title: "Titel", ultra: TranslatedUltraText(summary: "Samenvatting"),
                                            updatedAt: "2026-12-01T10:00:00.000Z"))
        await translations.save(translation(.transcript, lang: "it", guid: "e1", title: nil, ultra: nil, origin: "ultra",
                                            updatedAt: "2026-12-01T10:00:00.000Z"))

        // The gPodder profile's library and Ultra's own settings keys, which are not history.
        defaults.set([Self.feedUrl], forKey: "subscriptionUrls_\(Self.gPodderProfileID)")
        defaults.set(Data("gpodder state".utf8), forKey: "gpodderSyncState_\(Self.gPodderProfileID)")
        defaults.set(true, forKey: "ultraSponsorsCollapsed")
        defaults.set(3, forKey: "ultraFetchLimitForTests")
        // Ultra's history on this device.
        played.record(clipId: "ultra-moment:old")
        votes.cast(.up, comment: nil, on: UltraVoteTarget(feedUrl: Self.feedUrl, guid: "e1", enclosureUrl: nil, generation: 1, kind: .summary),
                   shownLanguage: nil)
        unfollows.record(feedUrl: Self.feedUrl, account: Self.account)

        let before = defaults.dictionaryRepresentation()
        let episodesBefore = try context.fetch(FetchDescriptor<Episode>()).map { ($0.guid, $0.listenedSeconds, $0.isPlayed, $0.audioUrl) }

        var log: [String] = []
        let state = UltraDeviceState(parts: UltraDeviceState.Parts(
            accounts: resolver, store: store, playedOutbox: { played }, voteBook: votes, unfollowOutbox: unfollows,
            stopRun: { log.append("stopRun") },
            dropClipRows: { player.dropClipRowsLocally() },
            dropCachedFiles: { log.append("dropCachedFiles") },
            dropLocalUltraCopies: { purgedAt in
                lists.removeUltraClipsFromDeviceOnlyLists()
                await translations.dropUnboundUltraText(stampedAtOrBefore: purgedAt)
            }))

        await state.clearAfterPurge(account: Self.account, purgedAt: Self.purgedAt)

        // Up Next: the clip row went, the episode rows stay in their order.
        XCTAssertEqual(audioManager.queue.map(\.id), ["e1", "e2"])
        // The library: nothing changed.
        let episodesAfter = try context.fetch(FetchDescriptor<Episode>()).map { ($0.guid, $0.listenedSeconds, $0.isPlayed, $0.audioUrl) }
        XCTAssertEqual(episodesAfter.map(\.0).sorted(), episodesBefore.map(\.0).sorted())
        for (guid, seconds, isPlayed, url) in episodesBefore {
            let after = try XCTUnwrap(episodesAfter.first { $0.0 == guid })
            XCTAssertEqual(after.1, seconds, guid)
            XCTAssertEqual(after.2, isPlayed, guid)
            XCTAssertEqual(after.3, url, guid)
        }
        XCTAssertEqual(try context.fetch(FetchDescriptor<Podcast>()).count, 1)
        // Defaults: every key but Ultra's account-keyed caches is byte-identical; those are gone.
        let after = defaults.dictionaryRepresentation()
        let removable = Self.ultraAccountKeys(Self.account)
        for (key, value) in before where !removable.contains(key) {
            XCTAssertEqual(after[key].map { "\($0)" }, "\(value)", "\(key) changed")
        }
        XCTAssertNil(after["ultraPlayedOutbox_\(Self.account)"])
        XCTAssertNil(after["ultraUnfollowOutbox_\(Self.account)"])
        XCTAssertTrue(votes.entries.isEmpty)
        // Lists: the device-only list loses its moment and keeps its episode; the synced one is left to the server's re-read.
        XCTAssertEqual(lists.list("device-only")?.items.map(\.id), ["i-episode"])
        XCTAssertEqual(lists.list("synced")?.items, syncedItems)
        // Translations: Ultra text goes from this device's own records; the rest of each record stays.
        let ref = try XCTUnwrap(TranslationEpisodeRef(feedUrl: Self.feedUrl, guid: "e1", audioUrl: audio("e1")))
        let german = await translations.record(for: ref, kind: .translation, lang: "de")
        XCTAssertEqual(german?.record.text?.title, "Titel")
        XCTAssertNil(german?.record.text?.ultra)
        let frenchLeftEmpty = await translations.record(for: ref, kind: .translation, lang: "fr")
        XCTAssertNil(frenchLeftEmpty, "a record with nothing but Ultra text goes")
        let ultraTranscript = await translations.record(for: ref, kind: .transcript, lang: "de")
        XCTAssertNil(ultraTranscript, "a transcript of Ultra's transcript goes")
        let deviceTranscript = await translations.record(for: ref, kind: .transcript, lang: "es")
        XCTAssertNotNil(deviceTranscript, "a transcript of the device's own transcript stays")
        let dutch = await translations.record(for: ref, kind: .translation, lang: "nl")
        XCTAssertEqual(dutch?.record.text?.ultra?.summary, "Samenvatting", "Ultra text translated after the purge stays")
        let laterUltraTranscript = await translations.record(for: ref, kind: .transcript, lang: "it")
        XCTAssertNotNil(laterUltraTranscript, "an Ultra transcript translated after the purge stays")
        let refE2 = try XCTUnwrap(TranslationEpisodeRef(feedUrl: Self.feedUrl, guid: "e2", audioUrl: audio("e2")))
        let italian = await translations.record(for: refE2,
                                                kind: .translation, lang: "it")
        XCTAssertEqual(italian?.record.text?.title, "Titolo")
    }
}
