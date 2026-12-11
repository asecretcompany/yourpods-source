import XCTest
import SwiftData
import os
@testable import YourPods

/// What the note editor links to: the note's episode, and the clip its transcript range plays.
final class NoteEpisodeLinkTests: XCTestCase {

    // MARK: - Clip

    private func hasTrappingIntConversionInClip(_ source: String) -> Bool {
        let chars = SourceScanning.prepared(source)
        let declaration = "static func clip("
        guard let start = SourceScanning.indices(of: declaration, in: chars).first,
              let open = chars[(start + declaration.count)...].firstIndex(of: "{"),
              let close = SourceScanning.matching(chars, open: open) else { return true }
        let body = String(chars[(open + 1)..<close])
        return body.range(of: #"\bInt\s*\((?!\s*exactly\s*:)"#, options: .regularExpression) != nil
    }

    func test_clipSource_doesNotUseTrappingIntConversions() throws {
        let root = SourceScanning.repoRoot(from: #filePath)
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/Components/NoteEpisodeLink.swift"), encoding: .utf8)
        XCTAssertFalse(hasTrappingIntConversionInClip(source),
                       "stored note bounds must not reach a trapping Int conversion")
    }

    func test_clipSourceGuard_catchesATrappingConversionMutation() {
        let safe = "static func clip() { let start = Int(exactly: roundedStart) }"
        let mutated = safe.replacingOccurrences(of: "Int(exactly: roundedStart)", with: "Int(roundedStart)")
        XCTAssertFalse(hasTrappingIntConversionInClip(safe))
        XCTAssertTrue(hasTrappingIntConversionInClip(mutated))
    }

    func test_clip_fromTranscriptRange() {
        let cases: [(start: Double?, end: Double?, expected: PlaybackClipRange?, why: String)] = [
            (nil, nil, nil, "no range"),
            (12, nil, nil, "no end"),
            (nil, 15, nil, "no start"),
            (12.4, 15.8, PlaybackClipRange(startSec: 12, endSec: 16), "widens to whole seconds so the quote isn't cut off"),
            (12.0, 12.2, PlaybackClipRange(startSec: 12, endSec: 13), "a sub-second cue still plays a second"),
            (10, 10, nil, "EDGE: empty range"),
            (15, 12, nil, "EDGE: reversed range"),
            (-3, 5, PlaybackClipRange(startSec: 0, endSec: 5), "EDGE: negative start clamps to 0"),
            (-1e20, 5, PlaybackClipRange(startSec: 0, endSec: 5), "EDGE: huge negative start clamps before conversion"),
            (Double(Int.min), 5, PlaybackClipRange(startSec: 0, endSec: 5), "EDGE: representable minimum start clamps to 0"),
            (2, 1e20, nil, "EDGE: huge positive end is unrepresentable"),
            (1e20, 1e21, nil, "EDGE: huge positive start is unrepresentable"),
            (2, Double(Int.max), nil, "EDGE: rounded Int maximum end is unrepresentable"),
            (2, -.greatestFiniteMagnitude, nil, "EDGE: huge negative end is unrepresentable"),
            (.nan, 5, nil, "EDGE: NaN start"),
            (.infinity, 5, nil, "EDGE: infinite start"),
            (2, .infinity, nil, "EDGE: infinite end"),
        ]
        for c in cases {
            XCTAssertEqual(NoteEpisodeLink.clip(transcriptStartSec: c.start, transcriptEndSec: c.end),
                           c.expected, c.why)
        }
    }

    // MARK: - Episode

    func test_episode_nilOrEmptyGuid_isUnlinked_withoutALookup() {
        for guid in [nil, ""] as [String?] {
            var looked = false
            XCTAssertNil(NoteEpisodeLink.episode(guid: guid) { _ in looked = true; return nil })
            XCTAssertFalse(looked, "a note with no guid must not query the store")
        }
    }

    func test_episode_notInLibrary_isUnlinked() {
        XCTAssertNil(NoteEpisodeLink.episode(guid: "gone") { _ in nil })
    }

    func test_episode_inLibrary_isTheLookedUpEpisode() {
        let episode = Episode(guid: "ep-1", title: "My Episode")
        var asked: String?
        let found = NoteEpisodeLink.episode(guid: "ep-1") { asked = $0; return episode }
        XCTAssertTrue(found === episode)
        XCTAssertEqual(asked, "ep-1")
    }
}


@MainActor
final class NoteEpisodeIsolationTests: XCTestCase {
    private func container() throws -> ModelContainer {
        try ModelContainer(for: Podcast.self, Episode.self,
                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    func test_lookupRunsOffMainAndRanksOnlySubscribedPersistedCandidates() async throws {
        let store = try container()
        let context = store.mainContext
        let first = Podcast(url: "https://note.example/first", title: "First", requiresAuth: true)
        var settings = PodcastSettings()
        settings.privacyMode = true
        settings.playbackSpeed = 1.7
        settings.skipIntroSeconds = 31
        first.settings = settings
        let second = Podcast(url: "https://note.example/second", title: "Second")
        let other = Podcast(url: "https://note.example/other", title: "Unsubscribed")
        for podcast in [first, second, other] {
            context.insert(podcast)
            context.insert(Episode(guid: "duplicate", title: podcast.title, podcast: podcast))
        }
        XCTAssertTrue(context.safeSave())
        let calls = OSAllocatedUnfairLock(initialState: [Bool]())
        let lookup = NoteEpisodeLookup(container: store, onFetch: { main in calls.withLock { $0.append(main) } })
        for (ids, title) in [([second.persistentModelID, first.persistentModelID], "Second"),
                             ([first.persistentModelID, second.persistentModelID], "First")] {
            let value = try await lookup.resolve(guid: "duplicate", subscriptionIDs: ids)
            XCTAssertEqual(value?.title, title)
            XCTAssertEqual(value?.podcastID, ids[0])
        }
        let firstValue = try await lookup.resolve(guid: "duplicate", subscriptionIDs: [first.persistentModelID])
        XCTAssertEqual(firstValue?.settings, settings)
        XCTAssertEqual(firstValue?.requiresAuth, true)
        XCTAssertEqual(calls.withLock { $0 }, [false, false, false], "the actual fetch boundary must run off-main")
    }

    func test_displayEpisode_carriesPersons() throws {
        let podcast = Podcast(url: "https://note.example/persons", title: "Podcast")
        let episode = Episode(guid: "persons", title: "Episode", podcast: podcast)
        let ada = try XCTUnwrap(FeedPerson(name: "Ada", role: "host", group: "cast", img: nil, href: nil))
        episode.personsJSON = FeedPerson.encode([ada])

        let display = NoteEpisodeSnapshot(episode: episode, podcast: podcast).displayEpisode()

        XCTAssertEqual(display.personsJSON, episode.personsJSON)
        XCTAssertEqual(FeedPerson.decode(display.personsJSON), [ada])
        XCTAssertNil(NoteEpisodeSnapshot(episode: Episode(guid: "none", title: "E", podcast: podcast),
                                         podcast: podcast).displayEpisode().personsJSON,
                     "an episode with no credits stays without")
    }

    func test_snapshotPreservesPrivateFeedEvidenceAndEpisodeDisplayMetadata() async throws {
        let store = try container()
        let context = store.mainContext
        let podcast = Podcast(url: "https://note.example/private", title: "Podcast", logoUrl: "logo",
                              website: "website", author: "Author", requiresAuth: false)
        podcast.feedUsername = "saved-user"
        var settings = PodcastSettings()
        settings.trimSilence = true
        settings.voiceBoost = true
        settings.normalizeLoudness = true
        settings.volumeBoost = true
        settings.privacyMode = false
        podcast.settings = settings
        let episode = Episode(guid: "metadata", title: "Episode", episodeDescription: "description",
                              audioUrl: "https://note.example/audio", pubDate: Date(timeIntervalSince1970: 12),
                              imageUrl: "art", durationSeconds: 600, link: "web",
                              chaptersUrl: "chapters", transcriptUrl: "transcript",
                              transcriptType: "application/srt", podcast: podcast)
        episode.chaptersJSON = "[]"
        episode.seasonNumber = 2
        episode.seasonName = "Season"
        episode.episodeNumber = 3.5
        episode.episodeDisplay = "Bonus 3"
        episode.episodeType = "bonus"
        episode.explicit = true
        episode.listenedSeconds = 41
        episode.isPlayed = true
        context.insert(podcast); context.insert(episode)
        XCTAssertTrue(context.safeSave())
        let lookup = NoteEpisodeLookup(container: store)
        let result = try await lookup.resolve(guid: "metadata", subscriptionIDs: [podcast.persistentModelID])
        let snapshot = try XCTUnwrap(result)
        let display = snapshot.displayEpisode()
        XCTAssertNil(display.modelContext)
        XCTAssertNil(display.podcast?.modelContext)
        XCTAssertFalse(display === episode)
        XCTAssertEqual(display.podcast?.feedUsername, "saved-user", "saved username is independent private-feed evidence")
        XCTAssertEqual(snapshot.settings, settings)
        XCTAssertEqual(display.audioUrl, episode.audioUrl)
        XCTAssertEqual(display.podcastUrl, podcast.url)
        XCTAssertEqual(display.transcriptType, "application/srt")
        XCTAssertEqual(display.chaptersJSON, "[]")
        XCTAssertEqual(display.seasonNumber, 2)
        XCTAssertEqual(display.episodeNumber, 3.5)
        XCTAssertEqual(display.listenedSeconds, 41)
        XCTAssertTrue(display.isPlayed)
        XCTAssertTrue(NoteEpisodeLink.isCurrent(snapshot, expected: [podcast.persistentModelID],
                                                current: [podcast.persistentModelID], deleted: []))
        XCTAssertFalse(NoteEpisodeLink.isCurrent(snapshot, expected: [podcast.persistentModelID], current: [], deleted: []))
        for deleted in [snapshot.episodeID, snapshot.podcastID] {
            XCTAssertFalse(NoteEpisodeLink.isCurrent(snapshot, expected: [podcast.persistentModelID],
                                                     current: [podcast.persistentModelID], deleted: [deleted]))
        }
        XCTAssertFalse(context.hasChanges, "building display values must not mutate the real relationship or store")
    }

    private actor ResultGate {
        private var arrived = false
        private var arrival: CheckedContinuation<Void, Never>?
        private var release: CheckedContinuation<Void, Never>?
        func hold() async {
            await withCheckedContinuation { continuation in
                release = continuation
                arrived = true
                arrival?.resume(); arrival = nil
            }
        }
        func waitForArrival() async {
            if arrived { return }
            await withCheckedContinuation { arrival = $0 }
        }
        func open() { release?.resume(); release = nil }
    }

    func test_managerRejectsCancelledUnsubscribedAndDeletedHeldResults() async throws {
        for action in ["cancel", "unsubscribe", "delete-episode", "delete-podcast", "delete-episode-saved", "current"] {
            let store = try container()
            let context = store.mainContext
            let podcast = Podcast(url: "https://note.example/\(action)", title: "Podcast")
            let episode = Episode(guid: "held", title: "Episode", podcast: podcast)
            context.insert(podcast); context.insert(episode)
            XCTAssertTrue(context.safeSave())
            let manager = PodcastManager(modelContext: context)
            manager.subscriptions = [podcast]
            let gate = ResultGate()
            let lookup = NoteEpisodeLookup(container: store, beforeReturn: { await gate.hold() })
            let task = Task { await manager.noteEpisodeSnapshot(guid: "held", using: lookup) }
            await gate.waitForArrival()
            switch action {
            case "cancel": task.cancel()
            case "unsubscribe": manager.subscriptions = []
            case "delete-episode": context.delete(episode)
            case "delete-podcast": context.delete(podcast)
            case "delete-episode-saved":
                context.delete(episode)
                XCTAssertTrue(context.safeSave())
            default: break
            }
            await gate.open()
            let result = await task.value
            if action == "current" { XCTAssertEqual(result?.guid, "held") }
            else { XCTAssertNil(result, action) }
        }
    }

    func test_missingDeletedUnsubscribedAndInvalidGuidsDoNotLink() async throws {
        let store = try container()
        let context = store.mainContext
        let podcast = Podcast(url: "https://note.example/feed", title: "Podcast")
        let episode = Episode(guid: "deleted", title: "Deleted", podcast: podcast)
        context.insert(podcast); context.insert(episode)
        XCTAssertTrue(context.safeSave())
        let lookup = NoteEpisodeLookup(container: store)
        let before = try await lookup.resolve(guid: episode.guid, subscriptionIDs: [podcast.persistentModelID])
        XCTAssertNotNil(before)
        context.delete(episode)
        XCTAssertTrue(context.safeSave())
        for guid in [nil, "", "missing", "deleted"] as [String?] {
            let value = try await lookup.resolve(guid: guid, subscriptionIDs: [podcast.persistentModelID])
            XCTAssertNil(value, "\(guid ?? "nil")")
        }
        let excluded = try await lookup.resolve(guid: "deleted", subscriptionIDs: [])
        XCTAssertNil(excluded)
    }

    func test_noteAppearanceHasNoMainContextLookupAndDoesNotReinitializeDraft() throws {
        let root = SourceScanning.repoRoot(from: #filePath)
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/Components/AddEditNoteSheet.swift"), encoding: .utf8)
        let code = String(SourceScanning.prepared(source))
        XCTAssertFalse(code.contains("subscribedEpisode("))
        XCTAssertFalse(code.contains("modelContext.fetch("))
        XCTAssertFalse(code.contains("modelContext.model(for:"))
        XCTAssertTrue(code.contains("hasInitializedDraft"), "returning from episode details must retain unsaved text")
        XCTAssertTrue(code.contains("noteEpisodeSnapshot("), "the editor must use the isolated value boundary")
    }

    func test_snapshotActionsRevalidateCanonicalPlayedProgressSettingsAndAuth() async throws {
        for nowPlayed in [false, true] {
            let store = try container()
            let context = store.mainContext
            let podcast = Podcast(url: "https://note-action-\(UUID().uuidString).invalid/feed", title: "Podcast")
            let episode = Episode(guid: "changing", title: "Before", audioUrl: "https://note.invalid/audio.mp3", podcast: podcast)
            episode.isPlayed = !nowPlayed
            context.insert(podcast); context.insert(episode)
            XCTAssertTrue(context.safeSave())
            let manager = PodcastManager(modelContext: context)
            manager.subscriptions = [podcast]
            let before = await manager.noteEpisodeSnapshot(guid: episode.guid)
            let original = try XCTUnwrap(before)
            let display = original.displayEpisode()
            episode.isPlayed = nowPlayed
            episode.listenedSeconds = nowPlayed ? 600 : 133
            episode.title = "After"
            var currentSettings = PodcastSettings()
            currentSettings.privacyMode = true
            currentSettings.playbackSpeed = 1.75
            currentSettings.trimSilence = true
            podcast.settings = currentSettings
            podcast.requiresAuth = true
            podcast.feedUsername = "saved-private-user"
            XCTAssertTrue(context.safeSave())

            let name = "NoteAction-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: name)!
            let audio = AudioManager(sessionActivator: NoSession(), queueDefaults: defaults)
            let player = PlayerManager(audioManager: audio)
            player.podcastManager = manager // Vault: local store + in-memory relisten only.
            defer { audio.stop(); defaults.removePersistentDomain(forName: name) }
            // The asserts below read the queue synchronously, so the queue must be restored first: while it loads,
            // `addToQueue` is deferred until restoration ends, and the action's lookup could win that race.
            try await audio.awaitQueueRestoration()
            var actions = 0
            await EpisodeDetailSheet.performSnapshotAction(episode: display, settings: original.settings, podcast: manager) { fresh, settings in
                actions += 1
                XCTAssertEqual(fresh.isPlayed, nowPlayed)
                XCTAssertEqual(fresh.title, "After")
                XCTAssertEqual(settings, currentSettings)
                XCTAssertEqual(fresh.podcast?.requiresAuth, true)
                XCTAssertEqual(fresh.podcast?.feedUsername, "saved-private-user")
                player.addToQueue(fresh, settingsOverride: settings)
            }
            XCTAssertEqual(actions, 1)
            XCTAssertFalse(episode.isPlayed, "the real queue action clears a genuine relisten")
            XCTAssertEqual(episode.listenedSeconds, nowPlayed ? 0 : 133, "unfinished progress must not be unconditionally zeroed")
            XCTAssertEqual(audio.queue.first?.positionSeconds, nowPlayed ? 0 : 133)
            XCTAssertEqual(audio.queue.first?.privacyMode, true)
            XCTAssertEqual(audio.queue.first?.playbackSpeed, 1.75)
            XCTAssertEqual(audio.queue.first?.isPrivateFeed, true)
        }
    }

    func test_snapshotActionsRejectWrongFeedDeletedUnsubscribedAndCancelledRequests() async throws {
        for change in ["wrong-feed", "deleted", "unsubscribed", "cancelled"] {
            let store = try container()
            let context = store.mainContext
            let podcast = Podcast(url: "https://original.invalid/feed", title: "Original")
            let episode = Episode(guid: "shared-guid", title: "Original", podcast: podcast)
            context.insert(podcast); context.insert(episode)
            XCTAssertTrue(context.safeSave())
            let manager = PodcastManager(modelContext: context)
            manager.subscriptions = [podcast]
            let before = await manager.noteEpisodeSnapshot(guid: episode.guid)
            let snapshot = try XCTUnwrap(before)
            let display = snapshot.displayEpisode()
            if change == "wrong-feed" {
                let wrong = Podcast(url: "https://other.invalid/feed", title: "Other")
                context.insert(wrong)
                context.insert(Episode(guid: episode.guid, title: "Duplicate", podcast: wrong))
                manager.subscriptions = [wrong]
            } else if change == "deleted" { context.delete(episode) }
            else if change == "unsubscribed" { manager.subscriptions = [] }
            XCTAssertTrue(context.safeSave())
            var actions = 0
            let task = Task { await EpisodeDetailSheet.performSnapshotAction(episode: display, settings: snapshot.settings, podcast: manager) { _, _ in actions += 1 } }
            if change == "cancelled" { task.cancel() }
            _ = await task.value
            XCTAssertEqual(actions, 0, change)
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/EpisodeDetailSheet.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("Self.performSnapshotAction("), "the actual sheet must use the tested action boundary")
        XCTAssertTrue(source.contains("actionTask?.cancel()"), "sheet-owned action preparation must cancel on dismissal/replacement")
    }

    @MainActor private final class ActionAuthority {
        var allowed = true
        var routed: [String] = []
    }

    func test_snapshotFocusedCallbacksOwnRoutingAndNeverFallBackWhenUnavailable() throws {
        let owner = ActionAuthority()
        let callbacks = SnapshotEpisodeActions(canPerform: { owner.allowed },
            playNext: { owner.routed.append("next") }, addToQueue: { owner.routed.append("queue") },
            markPlayed: { owner.routed.append("played") })
        for action in [SnapshotEpisodeActions.Action.playNext, .addToQueue, .markPlayed] {
            SnapshotEpisodeActions.route(action, snapshot: callbacks) { owner.routed.append("fallback") }
        }
        XCTAssertEqual(owner.routed, ["next", "queue", "played"])
        owner.allowed = false // Pending, invalid or dismissed sheet; retained callbacks lose authority.
        XCTAssertFalse(callbacks.isAvailable)
        SnapshotEpisodeActions.route(.addToQueue, snapshot: callbacks) { owner.routed.append("fallback") }
        XCTAssertEqual(owner.routed, ["next", "queue", "played"])
        SnapshotEpisodeActions.route(.addToQueue, snapshot: nil) { owner.routed.append("managed") }
        XCTAssertEqual(owner.routed.last, "managed")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let commands = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Mac/MacCommands.swift"), encoding: .utf8)
        XCTAssertTrue(commands.contains("SnapshotEpisodeActions.route("))
        XCTAssertTrue(commands.contains("snapshotEpisodeActions"))
        let sheet = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/EpisodeDetailSheet.swift"), encoding: .utf8)
        XCTAssertTrue(sheet.contains(#"focusedSceneValue(\.snapshotEpisodeActions"#))
        XCTAssertTrue(sheet.contains("isVisible"), "retained callbacks must reject a dismissed sheet")
    }

    func test_snapshotActionCancelledWhileReadIsHeldDoesNotInvokeAction() async throws {
        let store = try container()
        let context = store.mainContext
        let podcast = Podcast(url: "https://held-action.invalid/feed", title: "Podcast")
        let episode = Episode(guid: "held-action", title: "Episode", podcast: podcast)
        context.insert(podcast); context.insert(episode)
        XCTAssertTrue(context.safeSave())
        let manager = PodcastManager(modelContext: context)
        manager.subscriptions = [podcast]
        let before = await manager.noteEpisodeSnapshot(guid: episode.guid)
        let snapshot = try XCTUnwrap(before)
        let gate = ResultGate()
        let lookup = NoteEpisodeLookup(container: store, beforeReturn: { await gate.hold() })
        var actions = 0
        let task = Task { await EpisodeDetailSheet.performSnapshotAction(episode: snapshot.displayEpisode(), settings: snapshot.settings, podcast: manager, using: lookup) { _, _ in actions += 1 } }
        await gate.waitForArrival()
        task.cancel()
        await gate.open()
        _ = await task.value
        XCTAssertEqual(actions, 0)
    }

    func test_snapshotPlayAndClipApplyFreshSettingsToActualLoad() async throws {
        for (clip, pending) in [(false, false), (false, true), (true, false)] {
            let store = try container()
            let context = store.mainContext
            let podcast = Podcast(url: "https://note-load-\(UUID().uuidString).invalid/feed", title: "Podcast")
            let episode = Episode(guid: "snapshot-load", title: "Episode", audioUrl: "https://note-load.invalid/audio.mp3", durationSeconds: 600, podcast: podcast)
            episode.isPlayed = true
            context.insert(podcast); context.insert(episode)
            XCTAssertTrue(context.safeSave())
            let manager = PodcastManager(modelContext: context)
            manager.subscriptions = [podcast]
            let owner = try XCTUnwrap(manager.discoveryOwnerKey)
            let neighborFeed = "https://other-note-load.invalid/feed"
            var neighborData: Data?
            if pending {
                let work = PendingEpisodeWork(eventID: UUID(), ownerKey: owner, notificationBatchID: UUID())
                episode.pendingDiscoveryOwnerKey = owner
                episode.pendingDiscoveryData = try JSONEncoder().encode(work)
                let otherPodcast = Podcast(url: neighborFeed, title: "Other feed")
                let other = Episode(guid: episode.guid, title: "Other feed", audioUrl: episode.audioUrl, podcast: otherPodcast)
                other.pendingDiscoveryOwnerKey = owner
                neighborData = try JSONEncoder().encode(PendingEpisodeWork(eventID: UUID(), ownerKey: owner, notificationBatchID: UUID()))
                other.pendingDiscoveryData = neighborData
                context.insert(otherPodcast)
                context.insert(other)
                XCTAssertTrue(context.safeSave())
            }
            let before = await manager.noteEpisodeSnapshot(guid: episode.guid)
            let snapshot = try XCTUnwrap(before)
            episode.isPlayed = clip
            episode.listenedSeconds = clip ? 600 : 0
            var freshSettings = PodcastSettings()
            freshSettings.privacyMode = true
            freshSettings.playbackSpeed = 1.75
            freshSettings.trimSilence = true
            podcast.settings = freshSettings
            podcast.requiresAuth = true
            podcast.feedUsername = "private-user"
            XCTAssertTrue(context.safeSave())
            let name = "NoteLoad-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: name)!
            let media = try PlayableAudioFixture()
            let resolver = GatedURLResolver()
            await resolver.stub(episode.audioUrl!, resolvesTo: media.url.absoluteString)
            let audio = AudioManager(urlResolver: resolver, sessionActivator: NoSession(), queueDefaults: defaults)
            let player = PlayerManager(audioManager: audio)
            player.podcastManager = manager
            // The full-play row is now unfinished despite the old Replay snapshot.
            // Clip playback preserves played state. Neither creates an outbox write.
            defer { audio.stop(); media.cleanUp(); defaults.removePersistentDomain(forName: name) }
            let adopted = expectation(description: "fresh snapshot load adopted")
            audio.onItemChanged = { if $0?.id == "snapshot-load" { adopted.fulfill() } }
            var playback: Task<Void, Never>?
            await EpisodeDetailSheet.performSnapshotAction(episode: snapshot.displayEpisode(), settings: snapshot.settings, podcast: manager) { episode, settings in
                XCTAssertEqual(episode.isPlayed, clip)
                if clip {
                    player.playClip(episode, range: PlaybackClipRange(startSec: 0, endSec: 1), settingsOverride: settings)
                } else {
                    XCTAssertNil(episode.modelContext, "production callback carries a transient display projection")
                    playback = player.playEpisode(episode, position: episode.isPlayed ? 0 : nil, settingsOverride: settings)
                }
            }
            await fulfillment(of: [adopted], timeout: 5)
            await playback?.value
            XCTAssertEqual(audio.currentItem?.id, "snapshot-load")
            XCTAssertEqual(audio.currentItem?.privacyMode, true)
            XCTAssertEqual(audio.currentItem?.isPrivateFeed, true)
            XCTAssertEqual(audio.playbackRate, 1.75)
            XCTAssertTrue(audio.skipSilenceEnabled)
            XCTAssertEqual(audio.testablePlayerItemUrl, media.url)
            XCTAssertEqual(audio.currentPosition, 0, accuracy: 0.1)
            if pending {
                let reader = ModelContext(store)
                let rows = try reader.fetch(FetchDescriptor<Episode>())
                let target = try XCTUnwrap(rows.first { $0.podcastUrl == podcast.url && $0.guid == episode.guid })
                let data = try XCTUnwrap(target.pendingDiscoveryData)
                let work = try JSONDecoder().decode(PendingEpisodeWork.self, from: data)
                XCTAssertEqual(work.queue, .suppressed, "transient projection cannot let legacy saves revive pending queue work")
                XCTAssertEqual(work.download, .suppressed)
                XCTAssertEqual(work.notification, .pending)
                XCTAssertEqual(rows.first { $0.podcastUrl == neighborFeed }?.pendingDiscoveryData, neighborData,
                    "same GUID in another feed is not this snapshot's source")
            }
        }
    }

    private struct NoSession: AudioSessionActivating { func activate() async {} }

    func test_snapshotQueuePreparationKeepsExplicitSettings() async throws {
        let name = "NoteEpisodeSettings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let audio = AudioManager(sessionActivator: NoSession(), queueDefaults: defaults)
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio)
        defer { audio.stop() }
        let podcast = Podcast(url: "https://note.example/feed", title: "Podcast")
        let episode = Episode(guid: "snapshot", title: "Snapshot", audioUrl: "https://note.example/audio.mp3", podcast: podcast)
        var settings = PodcastSettings()
        settings.skipIntroSeconds = 12
        settings.skipOutroSeconds = 34
        settings.playbackSpeed = 1.75
        settings.privacyMode = true
        player.addToQueue(episode, settingsOverride: settings)
        XCTAssertEqual(audio.queue.first?.skipIntroSeconds, 12)
        XCTAssertEqual(audio.queue.first?.skipOutroSeconds, 34)
        XCTAssertEqual(audio.queue.first?.playbackSpeed, 1.75)
        XCTAssertEqual(audio.queue.first?.privacyMode, true)
    }
}

// MARK: - Lookups survive saves they have nothing to do with (views-other-11, views-player-3, views-player-4)

final class NoteEpisodeLookupResilienceTests: XCTestCase {
    private func container() throws -> ModelContainer {
        try ModelContainer(for: Podcast.self, Episode.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    @MainActor private func snapshot(_ store: ModelContainer) async throws -> (NoteEpisodeSnapshot, PodcastManager, Podcast, Episode) {
        let context = store.mainContext
        let podcast = Podcast(url: "https://resilient.example/feed", title: "Podcast")
        let episode = Episode(guid: "resilient", title: "Episode", podcast: podcast)
        context.insert(podcast); context.insert(episode)
        XCTAssertTrue(context.safeSave())
        let manager = PodcastManager(modelContext: context)
        manager.subscriptions = [podcast]
        let value = await manager.noteEpisodeSnapshot(guid: "resilient")
        return (try XCTUnwrap(value), manager, podcast, episode)
    }

    // MARK: retry

    /// `noteEpisodeSnapshot` gives up whenever ANY save lands while it is suspended, even an unrelated one,
    /// and a refresh or sync saves every few hundred milliseconds. A lookup the user is waiting on tries again.
    @MainActor func test_resolving_triesAgain_untilTheLookupAnswers() async throws {
        let store = try container()
        let (value, _, _, _) = try await snapshot(store)
        for (answers, expectedCalls, expectsValue) in [([nil, nil, value], 3, true), ([value], 1, true), ([nil, nil, nil, value], 3, false)] as [([NoteEpisodeSnapshot?], Int, Bool)] {
            var calls = 0
            let result = await NoteEpisodeLink.resolving { calls += 1; return answers[calls - 1] }
            XCTAssertEqual(calls, expectedCalls)
            XCTAssertEqual(result != nil, expectsValue)
        }
    }

    @MainActor func test_resolving_stopsWhenCancelled() async throws {
        var calls = 0
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await NoteEpisodeLink.resolving { calls += 1; return nil }
        }
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertEqual(calls, 0, "a cancelled request does not start another lookup")
    }

    private actor Gate {
        private var arrived = false
        private var arrival: CheckedContinuation<Void, Never>?
        private var release: CheckedContinuation<Void, Never>?
        func hold() async {
            await withCheckedContinuation { continuation in
                release = continuation
                arrived = true
                arrival?.resume(); arrival = nil
            }
        }
        func waitForArrival() async {
            if arrived { return }
            await withCheckedContinuation { arrival = $0 }
        }
        func open() { release?.resume(); release = nil }
    }

    /// The detail sheet opened from a note: Play, Queue, Play Next, Played and Hide went through one lookup, so
    /// an unrelated save landing during it made the button do nothing, with no sign why.
    @MainActor func test_snapshotAction_survivesAnUnrelatedSaveDuringTheLookup() async throws {
        let store = try container()
        let (value, manager, _, _) = try await snapshot(store)
        let gate = Gate()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let lookup = NoteEpisodeLookup(container: store, beforeReturn: {
            if calls.withLock({ $0 += 1; return $0 }) == 1 { await gate.hold() }
        })
        var actions = 0
        let task = Task { @MainActor in
            await EpisodeDetailSheet.performSnapshotAction(episode: value.displayEpisode(), settings: value.settings,
                                                           podcast: manager, using: lookup) { _, _ in actions += 1 }
        }
        await gate.waitForArrival()
        store.mainContext.insert(Podcast(url: "https://unrelated.example/feed", title: "Unrelated"))
        XCTAssertTrue(store.mainContext.safeSave())
        await gate.open()
        let ran = await task.value
        XCTAssertTrue(ran)
        XCTAssertEqual(actions, 1)
        XCTAssertEqual(calls.withLock { $0 }, 2, "the first lookup was dropped by the save; the second answered")
    }

    // MARK: cancelled lookups do not scan

    /// Cancelling the caller does not stop an actor call already queued, so every save used to leave a full-table
    /// guid scan behind. The scan is skipped for a caller that is already cancelled.
    @MainActor func test_aCancelledCaller_doesNotStartTheFetch() async throws {
        let store = try container()
        let (value, _, _, _) = try await snapshot(store)
        let fetches = OSAllocatedUnfairLock(initialState: 0)
        let lookup = NoteEpisodeLookup(container: store, onFetch: { _ in fetches.withLock { $0 += 1 } })
        let ids = [value.podcastID]
        let threw = await Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try await lookup.resolve(guid: "resilient", subscriptionIDs: ids); return false } catch { return true }
        }.value
        XCTAssertTrue(threw, "a cancelled lookup throws")
        XCTAssertEqual(fetches.withLock { $0 }, 0)
    }

    // MARK: which saves matter

    private final class NotificationBox: @unchecked Sendable {
        // Concurrency-safety: guarded by `lock`; the observer runs on whichever thread saved.
        private let lock = NSLock()
        private var held: Notification?
        func set(_ note: Notification) { lock.withLock { held = note } }
        var value: Notification? { lock.withLock { held } }
    }

    private func notification(_ work: (ModelContext) throws -> Void, in store: ModelContainer) throws -> Notification {
        let context = ModelContext(store)
        let captured = NotificationBox()
        let observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: nil) { note in
            captured.set(note)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try work(context)
        try context.save()
        return try XCTUnwrap(captured.value)
    }

    @MainActor func test_aLinkedEpisode_isRevalidatedOnlyWhenItOrItsShowIsDeleted() async throws {
        let store = try container()
        let (value, _, _, _) = try await snapshot(store)
        let linked = (episode: value.episodeID, podcast: value.podcastID)

        let unrelated = try notification({ $0.insert(Podcast(url: "https://other.example/feed", title: "Other")) }, in: store)
        XCTAssertFalse(NoteEpisodeLink.saveAffects(linked: linked, summary: .init(userInfo: unrelated.userInfo)),
                       "a sync inserting or updating other rows is not news to a link that is still there")

        let progress = try notification({ context in
            let episodes = try context.fetch(FetchDescriptor<Episode>())
            episodes.first?.listenedSeconds = 42
        }, in: store)
        XCTAssertFalse(NoteEpisodeLink.saveAffects(linked: linked, summary: .init(userInfo: progress.userInfo)), "progress is not a deletion")

        let deleted = try notification({ context in
            for episode in try context.fetch(FetchDescriptor<Episode>()) { context.delete(episode) }
        }, in: store)
        XCTAssertTrue(NoteEpisodeLink.saveAffects(linked: linked, summary: .init(userInfo: deleted.userInfo)))
        XCTAssertTrue(NoteEpisodeLink.saveAffects(linked: linked, summary: .init(userInfo: nil)), "a save that cannot be read is treated as news")
    }

    @MainActor func test_aLinkThatDidNotResolve_looksAgainWhenEpisodesArrive() async throws {
        let store = try container()
        let arrival = try notification({ context in
            let podcast = Podcast(url: "https://new.example/feed", title: "New")
            context.insert(podcast)
            context.insert(Episode(guid: "new", title: "New", podcast: podcast))
        }, in: store)
        XCTAssertTrue(NoteEpisodeLink.saveAffects(linked: nil, summary: .init(userInfo: arrival.userInfo)))
        let unrelated = try notification({ $0.insert(Podcast(url: "https://p.example/feed", title: "P")) }, in: store)
        XCTAssertFalse(NoteEpisodeLink.saveAffects(linked: nil, summary: .init(userInfo: unrelated.userInfo)), "no episode arrived")
    }

    // MARK: the sheets

    private func code(_ path: String) throws -> String {
        let root = SourceScanning.repoRoot(from: #filePath)
        return String(SourceScanning.prepared(try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)))
    }

    func test_theNoteEditor_keepsItsLinkWhileALookupRuns_andFiltersTheSaves() throws {
        let source = try code("YourPods/YourPods/Views/Components/AddEditNoteSheet.swift")
        let task = try XCTUnwrap(source.range(of: ".task(id: NoteEpisodeLookupRequest("))
        let beforeAwait = source[task.upperBound...].prefix(upTo: try XCTUnwrap(source[task.upperBound...].range(of: "await ")?.lowerBound))
        XCTAssertFalse(beforeAwait.contains("linkedEpisode = nil"), "blanking the link first made every row flip to plain text during each lookup")
        XCTAssertTrue(source.contains("NoteEpisodeLink.saveAffects("))
        XCTAssertTrue(source.contains("NoteEpisodeLink.resolving"))
    }

    func test_theDetailSheet_revalidatesOnRelevantSavesOnly() throws {
        let source = try code("YourPods/YourPods/Views/EpisodeDetailSheet.swift")
        let handler = try XCTUnwrap(source.range(of: "publisher(for: ModelContext.didSave)"))
        let body = String(source[handler.upperBound...].prefix(600))
        XCTAssertTrue(body.contains("NoteEpisodeLink.saveAffects("), "every save in the process used to restart the lookup")
    }
}
