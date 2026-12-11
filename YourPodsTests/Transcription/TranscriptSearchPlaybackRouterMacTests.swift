import XCTest
@testable import YourPods

@MainActor
final class TranscriptSearchPlaybackRouterMacTests: XCTestCase {
    func test_activationSafetyTable() async throws {
        let rows: [(String, (RouterFixture) -> Void, TranscriptActivationResult, Int)] = [
            ("publisher verified", { _ in }, .accepted, 1),
            ("publisher missing", { $0.local = .missing; $0.identity = nil }, .accepted, 1),
            ("publisher mismatch streams", { $0.local = .sourceMismatch; $0.identity = nil }, .accepted, 1),
            ("publisher conflict streams", { $0.local = .sourceConflict; $0.identity = nil }, .accepted, 1),
            ("locked", { $0.context.isUnlocked = false }, .locked, 0),
            ("closed", { $0.context.isVisible = false }, .superseded, 0),
            ("unavailable", { $0.snapshot = nil }, .episodeUnavailable, 0),
            ("changed original", { $0.replaceLiveAudio("https://one.example/new.mp3") }, .sourceChanged, 0),
            ("other snapshot feed", { $0.replaceLiveFeed("https://other.example/feed") }, .sourceChanged, 0),
            ("untimed", { $0.replaceCue(start: 0, duration: 0) }, .untimed, 0),
            ("NaN", { $0.replaceCue(start: .nan, duration: 2) }, .untimed, 0),
            ("infinite duration", { $0.replaceCue(start: 2, duration: .infinity) }, .untimed, 0),
            ("generated exact", { $0.useGenerated() }, .accepted, 1),
            ("generated missing", { $0.useGenerated(); $0.local = .missing; $0.identity = nil }, .sourceChanged, 0),
            ("generated replaced fingerprint", { $0.useGenerated(); $0.changeFingerprint() }, .sourceChanged, 0),
            ("current collision", { $0.context.current = $0.item(feed: "https://other.example/feed") }, .queueCollision, 0),
            ("queued ambiguous feed", { $0.context.queue = [$0.item(feed: "")] }, .queueCollision, 0),
            ("canonical rejected", { $0.acceptEntry = false }, .superseded, 1)
        ]
        for (name, change, expected, entryCalls) in rows {
            let fixture = RouterFixture()
            change(fixture)
            let router = fixture.makeRouter()
            let result = await router.activate(fixture.result)
            XCTAssertEqual(result, expected, name)
            XCTAssertEqual(fixture.entryCalls, entryCalls, name)
            XCTAssertEqual(fixture.mutations, expected == .accepted ? 1 : 0, name)
            if expected == .accepted {
                XCTAssertEqual(fixture.receivedPosition, 42.75, name)
                XCTAssertEqual(fixture.receivedSnapshot?.queueItem.audioUrl, fixture.result.episode.audioURL, name)
                XCTAssertEqual(fixture.receivedResolution, fixture.local, name)
            }
        }
    }

    func test_requestChangesAtEveryAwaitPreventCanonicalActivation() async {
        let changes: [(String, (RouterFixture) -> Void)] = [
            ("gate", { $0.context.isUnlocked = false; $0.context.gateRevision += 1 }),
            ("visibility", { $0.context.isVisible = false }),
            ("query", { $0.context.query = "new query" }),
            ("corpus", { $0.context.corpusRevision += 1 }),
            ("source preference", { $0.context.sourcePreferenceRevision += 1 }),
            ("source mutation", { $0.context.sourceRevision += 1 }),
            ("manual command", { $0.context.commandRevision += 1 })
        ]
        for boundary in RouterFixture.Boundary.allCases {
            for (name, change) in changes {
                let fixture = RouterFixture()
                fixture.useGenerated() // generated activation necessarily consults input proof
                fixture.suspendedBoundary = boundary
                let router = fixture.makeRouter()
                let pending = Task {
                    let result = await router.activate(fixture.result)
                    fixture.activationFinished = true
                    return result
                }
                await fixture.waitForArrival()
                change(fixture)
                fixture.release.open()
                let result = await pending.value
                XCTAssertNotEqual(result, .accepted, "\(boundary) / \(name)")
                XCTAssertEqual(fixture.entryCalls, 0, "\(boundary) / \(name)")
                XCTAssertEqual(fixture.mutations, 0, "\(boundary) / \(name)")
            }
        }
    }

    func test_newActivationSupersedesOlderSuspendedActivation() async {
        let fixture = RouterFixture()
        fixture.suspendedBoundary = .snapshot
        let router = fixture.makeRouter()
        let old = Task {
            let result = await router.activate(fixture.result)
            fixture.activationFinished = true
            return result
        }
        await fixture.waitForArrival()
        fixture.suspendedBoundary = nil
        let current = await router.activate(fixture.result)
        fixture.release.open()
        let stale = await old.value
        XCTAssertEqual(current, .accepted)
        XCTAssertEqual(stale, .superseded)
        XCTAssertEqual(fixture.entryCalls, 1)
        XCTAssertEqual(fixture.mutations, 1)
    }

    func test_suppliedFenceRejectsSupersessionAfterAcceptedSchedulingBeforeDeferredPreparation() async throws {
        for change in ["new activation with identical context", "changed context"] {
            let fixture = RouterFixture()
            let originalContext = fixture.context
            var fences: [TranscriptPlaybackRequestFence] = []
            var deferredPreparations: [@MainActor () -> Void] = []
            var preparationCount = 0
            let router = fixture.makeFencedRouter { _, _, _, requiringCurrentRequest in
                fences.append(requiringCurrentRequest)
                deferredPreparations.append {
                    guard requiringCurrentRequest() else { return }
                    preparationCount += 1
                }
                return true
            }
            let first = await router.activate(fixture.result)
            XCTAssertEqual(first, .accepted, change)
            let firstFence = try XCTUnwrap(fences.first, change)
            let firstPreparation = try XCTUnwrap(deferredPreparations.first, change)
            XCTAssertTrue(firstFence(), "Accepted scheduling retains ownership: \(change)")
            XCTAssertEqual(preparationCount, 0, change)

            if change == "new activation with identical context" {
                let second = await router.activate(fixture.result)
                XCTAssertEqual(second, .accepted, change)
                XCTAssertEqual(fixture.context, originalContext, "Only request ownership changed")
                XCTAssertEqual(fences.count, 2, change)
                let newestFence = try XCTUnwrap(fences.last, change)
                XCTAssertTrue(newestFence(), "Newest accepted request still owns preparation")
            } else {
                fixture.context.query = "different query"
            }
            XCTAssertFalse(firstFence(), "Fence must remain live after acceptance: \(change)")
            firstPreparation()
            XCTAssertEqual(preparationCount, 0, "Stale deferred preparation must not mutate: \(change)")
            if change == "new activation with identical context" {
                let newestPreparation = try XCTUnwrap(deferredPreparations.last, change)
                newestPreparation()
                XCTAssertEqual(preparationCount, 1, "The newest request is not over-rejected")
            }
        }
    }

    func test_cancelledActivationCannotCommitAfterItsSuspendedSourceReturns() async {
        let fixture = RouterFixture()
        fixture.suspendedBoundary = .localAudio
        let router = fixture.makeRouter()
        let pending = Task {
            let result = await router.activate(fixture.result)
            fixture.activationFinished = true
            return result
        }
        await fixture.waitForArrival()
        pending.cancel()
        fixture.release.open()
        let result = await pending.value
        XCTAssertEqual(result, .superseded)
        XCTAssertEqual(fixture.entryCalls, 0)
        XCTAssertEqual(fixture.mutations, 0)
    }

    func test_generatedDeferredFenceRequiresCurrentCheckedProofBeforeMutationSettles() async throws {
        for change in ["proof withdrawn", "fingerprint replaced", "mutation pending"] {
            let fixture = RouterFixture()
            fixture.useGenerated()
            var checked = fixture.identity
            let originalContext = fixture.context
            var capturedFence: TranscriptPlaybackRequestFence?
            let router = fixture.makeFencedRouter(checkedInputIdentity: { descriptor in
                XCTAssertEqual(descriptor.id, fixture.result.episodeID)
                return checked
            }) { _, _, _, fence in
                capturedFence = fence
                return true
            }
            let accepted = await router.activate(fixture.result)
            XCTAssertEqual(accepted, .accepted, change)
            let fence = try XCTUnwrap(capturedFence, change)
            XCTAssertTrue(fence(), "Accepted current proof retains preparation ownership")
            switch change {
            case "proof withdrawn": checked = nil
            case "fingerprint replaced":
                checked = .init(podcastURL: fixture.result.episodeID.feedURL,
                    originalAudioURL: fixture.result.episode.audioURL,
                    fileSizeBytes: 201, fileModificationTimeMilliseconds: 301)
            default: fixture.context.isSourceSettled = false
            }
            XCTAssertEqual(fixture.context.sourceRevision, originalContext.sourceRevision,
                           "A source mutation need not have settled or advanced its revision")
            XCTAssertEqual(fixture.context.commandRevision, originalContext.commandRevision)
            XCTAssertFalse(fence(), "Old generated timing must never prepare after \(change)")
        }
    }
}

@MainActor
private final class RouterReleaseGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}

@MainActor
private final class RouterFixture {
    enum Boundary: CaseIterable { case localAudio, currentIdentity, snapshot }
    var context = TranscriptPlaybackRequestContext(isUnlocked: true, isVisible: true, query: "passage",
        corpusRevision: 1, sourcePreferenceRevision: 1, sourceRevision: 1, gateRevision: 1,
        commandRevision: 7, current: nil, queue: [])
    var local: DownloadedAudioResolution = .available(URL(fileURLWithPath: "/fixture/audio.mp3"))
    var identity: DownloadSourceIdentity? = .init(podcastURL: "https://one.example/feed",
        originalAudioURL: "https://one.example/original.mp3", fileSizeBytes: 200, fileModificationTimeMilliseconds: 300)
    var snapshot: PlaybackEpisodeSnapshot?
    var result: TranscriptSearchResult
    var acceptEntry = true
    var suspendedBoundary: Boundary?
    private(set) var arrived = false
    var activationFinished = false
    let release = RouterReleaseGate()
    private(set) var entryCalls = 0
    private(set) var mutations = 0
    private(set) var receivedSnapshot: PlaybackEpisodeSnapshot?
    private(set) var receivedPosition: Double?
    private(set) var receivedResolution: DownloadedAudioResolution?

    init() {
        let item = QueueItem(id: "shared", title: "Live title", podcastTitle: "Show",
            audioUrl: "https://one.example/original.mp3", artworkUrl: nil, durationSeconds: 500,
            podcastUrl: "https://one.example/feed", pubDate: nil)
        snapshot = PlaybackEpisodeSnapshot(queueItem: item)
        let descriptor = TranscriptEpisodeDescriptor(id: .init(feedURL: item.podcastUrl, guid: item.id),
            episodeTitle: "Saved title", podcastTitle: "Show", feedLanguage: "en", audioURL: item.audioUrl,
            transcriptURL: nil, transcriptType: nil, durationSeconds: 500, publishedAt: nil, artworkURL: nil)
        result = TranscriptSearchResult(episode: descriptor, cue: .init(text: "passage", start: 42.75, duration: 3),
                                       cueIndex: 2, source: .publisher, inputSource: nil)
    }
    func item(feed: String = "https://one.example/feed", audio: String = "https://one.example/original.mp3") -> QueueItem {
        QueueItem(id: "shared", title: "Live title", podcastTitle: "Show", audioUrl: audio,
            artworkUrl: nil, durationSeconds: 500, podcastUrl: feed, pubDate: nil)
    }
    func replaceLiveAudio(_ value: String) { snapshot = .init(queueItem: item(audio: value)) }
    func replaceLiveFeed(_ value: String) { snapshot = .init(queueItem: item(feed: value)) }
    func replaceCue(start: Double, duration: Double) {
        result = .init(episode: result.episode, cue: .init(text: "passage", start: start, duration: duration),
                       cueIndex: result.cueIndex, source: result.source, inputSource: result.inputSource)
    }
    func useGenerated() {
        result = .init(episode: result.episode, cue: result.cue, cueIndex: result.cueIndex,
                       source: .generatedOnThisMac, inputSource: identity)
    }
    func changeFingerprint() {
        identity = .init(podcastURL: result.episode.id.feedURL, originalAudioURL: result.episode.audioURL,
                         fileSizeBytes: 201, fileModificationTimeMilliseconds: 301)
    }
    private func suspend(_ boundary: Boundary) async {
        guard boundary == suspendedBoundary else { return }
        arrived = true
        await release.wait()
    }
    func waitForArrival() async {
        let deadline = Date().addingTimeInterval(2)
        while !arrived {
            if activationFinished { XCTFail("Activation returned before reaching its dependency"); return }
            if Date() >= deadline { XCTFail("Expected suspended dependency to be reached"); return }
            await Task.yield()
        }
    }
    func makeFencedRouter(checkedInputIdentity: (@MainActor (TranscriptEpisodeDescriptor) -> DownloadSourceIdentity?)? = nil,
        activate: @escaping @MainActor (PlaybackEpisodeSnapshot, TimeInterval,
        DownloadedAudioResolution, @escaping TranscriptPlaybackRequestFence) -> Bool) -> TranscriptSearchPlaybackRouter {
        TranscriptSearchPlaybackRouter(resolveLocalAudio: { descriptor in
            XCTAssertEqual(descriptor.id, self.result.episodeID)
            await self.suspend(.localAudio)
            return self.local
        }, currentInputIdentity: { descriptor in
            XCTAssertEqual(descriptor.audioURL, self.result.episode.audioURL)
            await self.suspend(.currentIdentity)
            return self.identity
        }, loadPlaybackSnapshot: { identity in
            XCTAssertEqual(identity.feedURL, self.result.episodeID.feedURL)
            XCTAssertEqual(identity.guid, self.result.episodeID.guid)
            await self.suspend(.snapshot)
            return self.snapshot
        }, activateSnapshotAtWithFence: activate, checkedInputIdentity: checkedInputIdentity, context: { self.context })
    }
    func makeRouter() -> TranscriptSearchPlaybackRouter {
        TranscriptSearchPlaybackRouter(resolveLocalAudio: { descriptor in
            XCTAssertEqual(descriptor.id, self.result.episodeID)
            await self.suspend(.localAudio)
            return self.local
        }, currentInputIdentity: { descriptor in
            XCTAssertEqual(descriptor.audioURL, self.result.episode.audioURL)
            await self.suspend(.currentIdentity)
            return self.identity
        }, loadPlaybackSnapshot: { identity in
            XCTAssertEqual(identity.feedURL, self.result.episodeID.feedURL)
            XCTAssertEqual(identity.guid, self.result.episodeID.guid)
            await self.suspend(.snapshot)
            return self.snapshot
        }, activateSnapshotAt: { snapshot, position, resolution in
            self.entryCalls += 1
            guard self.acceptEntry else { return false }
            self.mutations += 1
            self.receivedSnapshot = snapshot
            self.receivedPosition = position
            self.receivedResolution = resolution
            return true
        }, context: { self.context })
    }
}
