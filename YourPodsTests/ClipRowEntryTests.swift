import XCTest
@testable import YourPods

/// The engine's one way in for a clip row.
///
/// A clip row is a `QueueItem` whose episode fields describe the SOURCE episode, so handing it to the ordinary load path
/// plays the whole episode from the clip's start. Every route to `playEpisode` therefore stops at one router
/// (`AudioManager.clipRowRouter`) that decides what a clip row means. These tests drive each real entry (a tap, Next, the
/// auto-advance at the end of an episode) against a real `AudioManager` and a spy router.
@MainActor
final class ClipRowEntryTests: XCTestCase {

    // MARK: - Fixtures

    private struct Routed: Equatable {
        let id: String
        let entry: ClipRowEntry
    }

    /// Records every URL the engine asks to resolve, so "the clip row's enclosure was never loaded" is observable.
    private actor RecordingResolver: EpisodeURLResolving {
        private(set) var resolved: [String] = []
        func resolveUrl(_ originalUrl: String, headers: [String: String]?) async -> String {
            resolved.append(originalUrl)
            return originalUrl
        }
        func invalidate(_ url: String) {}
    }

    /// No real audio session: activating the shared one would outlive the test and leak into every later class.
    private struct NoopSession: AudioSessionActivating { func activate() async {} }

    private static let duration = 3600
    /// Every URL here is on a host that cannot resolve, so no test in this file opens a connection that a later class's timing
    /// could feel (a warm `example.com` connection makes a later class's failed load answer sooner).
    private static let clipSourceUrl = "https://clip-row-entry-tests.invalid/clip-source.mp3"

    /// An engine that persists to its own defaults suite and activates no audio session, stopped when the test ends, so
    /// nothing it does outlives the test (the persistence timer and the player would otherwise keep running).
    private func makeAudio(resolver: any EpisodeURLResolving) throws -> AudioManager {
        let suite = "ClipRowEntryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let audio = AudioManager(urlResolver: resolver, sessionActivator: NoopSession(), queueDefaults: defaults)
        addTeardownBlock { @MainActor in
            audio.stop()
            defaults.removePersistentDomain(forName: suite)
        }
        return audio
    }

    private func episode(_ id: String) -> QueueItem {
        QueueItem(id: id, title: "Episode \(id)", podcastTitle: "Pod",
                  audioUrl: "https://clip-row-entry-tests.invalid/\(id).mp3", artworkUrl: nil,
                  durationSeconds: Self.duration, positionSeconds: 0,
                  podcastUrl: "https://example.com/feed", pubDate: nil)
    }

    private func clipRow(_ id: String = "ultra-moment:m1", position: Int = 0) throws -> QueueItem {
        let clip = try XCTUnwrap(QueueClip(id: id, title: "A moment", startSec: 110, endSec: 420,
                                           parts: nil, episodeGuid: "clip-source"))
        let source = UltraRunSource(episodeGuid: "clip-source", podcastUrl: "https://example.com/feed",
                                    audioUrl: Self.clipSourceUrl, episodeTitle: "Source", podcastTitle: "Pod",
                                    artworkUrl: nil, durationSeconds: Self.duration)
        var row = QueueItem.clipRow(clip, source: source)
        row.positionSeconds = position
        return row
    }

    private struct Rig {
        let audio: AudioManager
        let resolver: RecordingResolver
        let clip: QueueItem
        var routed: Box = Box()

        final class Box { var calls: [Routed] = [] }
    }

    /// A is current (loaded through the production path) and Up Next is `[clip row, B]`. The router, when installed, records
    /// what it is asked.
    private func rig(withRouter: Bool = true, position: TimeInterval = 0) async throws -> Rig {
        let resolver = RecordingResolver()
        let audio = try makeAudio(resolver: resolver)
        await audio.playEpisode(episode("A"))
        let clip = try clipRow()
        audio.replaceQueue([clip, episode("B")])
        audio.testableSetPlaybackState(position: position, duration: TimeInterval(Self.duration))
        let rig = Rig(audio: audio, resolver: resolver, clip: clip)
        if withRouter {
            audio.clipRowRouter = { [calls = rig.routed] item, entry in calls.calls.append(Routed(id: item.id, entry: entry)) }
        }
        return rig
    }

    // MARK: - Every route in reaches the router

    func test_everyRowPlay_reachesTheRouter() async throws {
        let rows: [(name: String, expected: ClipRowEntry, act: @MainActor (Rig) async -> Void)] = [
            ("a tap (UpNextQueueRow, CarPlay, the Home quick action, the menu bar)", .tapped,
             { rig in
                 await rig.audio.playEpisode(rig.clip, initialPosition: TimeInterval(rig.clip.positionSeconds),
                                             preserveCurrent: true)
             }),
            ("Next at the head", .automatic(autoPlay: true),
             { rig in await rig.audio.skipToNext()?.value }),
            ("Next with auto-play off", .automatic(autoPlay: false),
             { rig in await rig.audio.skipToNext(autoPlay: false)?.value }),
            ("the end of the episode", .automatic(autoPlay: true),
             { rig in
                 rig.audio.testableSetPlaybackState(position: 3599, duration: TimeInterval(Self.duration))
                 await rig.audio.testableDeliverEndOfItem()?.value
             }),
        ]
        for row in rows {
            let rig = try await rig()
            let queueBefore = rig.audio.queue.map(\.id)

            await row.act(rig)

            XCTAssertEqual(rig.routed.calls, [Routed(id: rig.clip.id, entry: row.expected)], "[\(row.name)]")
            XCTAssertEqual(rig.audio.queue.map(\.id), queueBefore, "[\(row.name)] the clip row stays in Up Next, and A is not re-queued")
            XCTAssertEqual(rig.audio.currentItem?.id, "A", "[\(row.name)] the router decides; the engine leaves the player alone")
            XCTAssertFalse(rig.audio.testableIsLoadingNewEpisode, "[\(row.name)]")
            let resolved = await rig.resolver.resolved
            XCTAssertFalse(resolved.contains(Self.clipSourceUrl), "[\(row.name)] the clip row's enclosure was loaded: \(resolved)")
        }
    }

    /// The tap sites pass `preserveCurrent: true`, which is how the router tells a tap from an automatic entry. A site that
    /// dropped it would read as an automatic entry and hand the playing episode over.
    func test_theRowPlayCallSites_stillPassPreserveCurrent() throws {
        let sites: [(file: String, anchor: String, end: String?)] = [
            ("YourPods/YourPods/Views/QueueView.swift", "private func play()", nil),
            ("YourPods/YourPods/Views/QueueView.swift", "private func playClip()", nil),
            ("YourPods/YourPods/Views/Ultra/UpNextClipCardSection.swift", "private func playClip()", nil),
            ("YourPods/YourPods/Services/CarPlayService.swift", "private func playQueueItem(", nil),
            ("YourPods/YourPods/Views/Home/QuickActionsSection.swift", "case .playTopOfQueue:", "case .shuffleQueue:"),
            ("YourPods/YourPods/Mac/MacMenuBarLiveSource.swift", "MenuBarActions(play: {", nil),
        ]
        let repo = SourceScanning.repoRoot()
        for site in sites {
            let text = SourceScanning.masked(try String(contentsOf: repo.appendingPathComponent(site.file), encoding: .utf8))
            let anchors = SourceScanning.indices(of: site.anchor, in: text)
            XCTAssertEqual(anchors.count, 1, "\(site.file): anchor `\(site.anchor)` found \(anchors.count) times")
            guard let start = anchors.first else { continue }

            let region: ArraySlice<Character>
            if let end = site.end {
                let stop = try XCTUnwrap(SourceScanning.indices(of: end, in: text).first { $0 > start }, "\(site.file): no `\(end)`")
                region = text[start..<stop]
            } else {
                let open = try XCTUnwrap(text[start...].firstIndex(of: "{"), "\(site.file): no body after `\(site.anchor)`")
                let close = try XCTUnwrap(SourceScanning.matching(text, open: open), "\(site.file): unbalanced body")
                region = text[open...close]
            }
            let body = Array(region)
            let methods = ["playEpisode", "playExplicitQueueItem"]
            let calls = methods.flatMap { method in
                SourceScanning.indices(of: method + "(", in: body).map { (method, $0) }
            }
            XCTAssertFalse(calls.isEmpty, "\(site.file): no playback call in `\(site.anchor)`")
            if site.anchor == "private func playClip()" {
                XCTAssertEqual(calls.map { $0.0 }, ["playEpisode"], "clip rows retain their own playback route")
            }
            for (method, call) in calls {
                let open = call + method.count
                let close = try XCTUnwrap(SourceScanning.matching(body, open: open))
                let arguments = String(body[open...close])
                XCTAssertTrue(arguments.contains("preserveCurrent: true"),
                              "\(site.file) line \(SourceScanning.line(of: call, in: body)): a row play must pass preserveCurrent: true - \(arguments)")
            }
        }
    }

    // MARK: - No router, no session

    func test_withNoRouter_aClipRowIsSkipped_neverLoaded() async throws {
        let rig = try await rig(withRouter: false)
        let queueBefore = rig.audio.queue.map(\.id)
        let assetBefore = rig.audio.testableLoadedAssetUrl()

        await rig.audio.playEpisode(rig.clip, initialPosition: 0, preserveCurrent: true)

        XCTAssertEqual(rig.audio.currentItem?.id, "A")
        XCTAssertFalse(rig.audio.testableIsLoadingNewEpisode)
        XCTAssertEqual(rig.audio.testableLoadedAssetUrl(), assetBefore, "the player still holds A")
        XCTAssertEqual(rig.audio.queue.map(\.id), queueBefore)
        let resolved = await rig.resolver.resolved
        XCTAssertFalse(resolved.contains(Self.clipSourceUrl), "the enclosure was resolved: \(resolved)")
    }

    /// The router check sits BEFORE the stash drop. A tapped clip row during a screen run leaves the listener's episode
    /// set aside; only an ordinary episode replaces it.
    func test_aTappedClipRow_duringASession_keepsTheStash() async throws {
        let rig = try await rig()
        rig.audio.beginSegmentSession()
        var events: [SegmentPlaybackEvent] = []
        rig.audio.onSegmentEvent = { events.append($0) }

        await rig.audio.playEpisode(rig.clip, initialPosition: 0, preserveCurrent: true)

        XCTAssertEqual(rig.audio.segmentSession?.item?.id, "A", "A stays set aside")
        XCTAssertEqual(events, [], "no .sessionReplaced and no .sessionEnded: the session is still the run's")
        XCTAssertEqual(rig.routed.calls, [Routed(id: rig.clip.id, entry: .tapped)])
    }

    // MARK: - P3: Next onto a clip row hands A over exactly like Next onto an episode

    func test_EDGE_nextFromAOntoAClipRow_handsAOverLikeNextOntoAnEpisode() async throws {
        let cases: [(name: String, intent: AudioManager.AdvanceIntent, position: TimeInterval)] = [
            ("Next, finished", .finished, 1200),
            ("Next by position, near the end", .byPosition, 3599),
            ("Next by position, mid-episode", .byPosition, 1200),
        ]
        for testCase in cases {
            // (a) Next onto an episode row: the existing path.
            let onEpisode = try makeAudio(resolver: RecordingResolver())
            await onEpisode.playEpisode(episode("A"))
            onEpisode.replaceQueue([episode("B")])
            onEpisode.testableSetPlaybackState(position: testCase.position, duration: TimeInterval(Self.duration))
            var episodeLeft: [String] = []
            var episodeCompleted: [String] = []
            onEpisode.onItemWillChange = { episodeLeft.append($0.id) }
            onEpisode.onEpisodeCompleted = { episodeCompleted.append($0.id) }
            await onEpisode.skipToNext(intent: testCase.intent)?.value

            // (b) Next onto a clip row: the router's automatic path begins the run's session (the run driver stands here).
            let onClip = try makeAudio(resolver: RecordingResolver())
            await onClip.playEpisode(episode("A"))
            onClip.replaceQueue([try clipRow()])
            onClip.testableSetPlaybackState(position: testCase.position, duration: TimeInterval(Self.duration))
            var clipLeft: [String] = []
            var clipCompleted: [String] = []
            onClip.onItemWillChange = { clipLeft.append($0.id) }
            onClip.onEpisodeCompleted = { clipCompleted.append($0.id) }
            onClip.clipRowRouter = { [unowned onClip] _, entry in
                if case .automatic = entry { onClip.beginSegmentSession(parkingCurrent: false) }
            }
            await onClip.skipToNext(intent: testCase.intent)?.value

            XCTAssertEqual(episodeLeft, ["A"], "[\(testCase.name)] precondition: Next onto an episode hands A over")
            XCTAssertEqual(clipLeft, episodeLeft, "[\(testCase.name)] the same outgoing episode, handed over once")
            XCTAssertEqual(clipCompleted, episodeCompleted, "[\(testCase.name)] the same completion calls")
            XCTAssertTrue(onClip.isInSegmentSession, "[\(testCase.name)]")
            XCTAssertNil(onClip.segmentSession?.item, "[\(testCase.name)] nothing is set aside")
        }
    }
}
