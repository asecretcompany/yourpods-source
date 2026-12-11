import XCTest
import WatchConnectivity
@testable import YourPods

/// Characterization of the `WCSessionDelegate` command path: what a message from the watch becomes at
/// `WatchService.onCustomCommand`. Nothing else exercised `session(_:didReceiveMessage:)`.
///
/// Swift 6 moved the payload reads (`episodeId`, `sentAt`, `position`, ...) from the main-queue hop
/// to the delegate thread, so that only Sendable values cross. These tests pin the forwarded payloads
/// (`sentAt` rides through) and that the forwarding happens in order, on the main queue.
@MainActor
final class WatchCommandDispatchTests: XCTestCase {

    private struct Forward {
        let command: String
        let payload: [String: Any]
    }

    /// One delegate message and what it must forward (`nil` = nothing).
    private struct Case {
        let message: [String: Any]
        let forwards: Forward?
    }

    func test_queueCommandsResolveTheirTargetAfterColdRestoration() async throws {
        for command in ["remove_from_queue", "mark_as_played"] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WatchColdQueue-\(UUID())")
            let file = directory.appendingPathComponent("queue.json")
            defer { try? FileManager.default.removeItem(at: directory) }
            let target = QueueItem(id: "target", title: "Target", podcastTitle: "Show",
                audioUrl: "https://example.test/target.mp3", artworkUrl: nil, durationSeconds: 300,
                podcastUrl: "https://example.test/feed", pubDate: nil)
            _ = try await QueueSnapshotStore(fileURL: file).write(QueueSnapshot(revision: 1,
                queue: [target], currentItem: nil, position: 0, playbackEventTime: .distantPast,
                heardSinceStart: 0, leftByNext: []))
            let gate = WatchColdRestoreGate()
            let entered = expectation(description: "restore entered")
            let audio = AudioManager(queueSnapshotStore: QueueSnapshotStore(fileURL: file, beforeLoad: {
                entered.fulfill()
                await gate.park()
            }))
            let player = PlayerManager(audioManager: audio, allowsLaunchMigrations: false)
            await fulfillment(of: [entered], timeout: 5)
            let started = expectation(description: "watch action starts")
            let action = Task {
                started.fulfill()
                return await player.handleWatchQueueCommand(command, episodeID: "target")
            }
            await fulfillment(of: [started], timeout: 5)
            await gate.release()
            try await audio.awaitQueueRestoration()
            let handled = await action.value
            XCTAssertTrue(handled, "\(command) must retain the command while its target is still loading")
            XCTAssertTrue(audio.queue.isEmpty, "\(command) must remove the restored target")
            _ = try await audio.flushQueuePersistence()
        }
    }

    // MARK: - Payload forwarding

    func test_watchCommands_forwardTheirPayloadToOnCustomCommand() async {
        let cases: [Case] = [
            Case(message: ["command": "remove_from_queue", "episodeId": "e1"],
                 forwards: Forward(command: "remove_from_queue", payload: ["episodeId": "e1"])),
            Case(message: ["command": "remove_from_queue"], forwards: nil),
            Case(message: ["command": "mark_as_played", "episodeId": "e2", "sentAt": 1_700_000_000.5],
                 forwards: Forward(command: "mark_as_played", payload: ["episodeId": "e2", "sentAt": 1_700_000_000.5])),
            Case(message: ["command": "mark_as_played", "episodeId": "e3"],
                 forwards: Forward(command: "mark_as_played", payload: ["episodeId": "e3"])),
            Case(message: ["command": "mark_as_played"], forwards: nil),
            Case(message: ["command": "update_progress", "episodeId": "e4", "position": 42, "sentAt": 1_700_000_001.25],
                 forwards: Forward(command: "update_progress",
                                   payload: ["episodeId": "e4", "position": 42, "sentAt": 1_700_000_001.25])),
            Case(message: ["command": "update_progress", "episodeId": "e5", "position": 7],
                 forwards: Forward(command: "update_progress", payload: ["episodeId": "e5", "position": 7])),
            Case(message: ["command": "update_progress", "episodeId": "e6"], forwards: nil),
            // A feed-check episode's actions name its feed, so the phone can keep them.
            Case(message: ["command": "mark_as_played", "episodeId": "e10", "sentAt": 1_700_000_002.0,
                           "feedUrl": "https://example.com/feed"],
                 forwards: Forward(command: "mark_as_played",
                                   payload: ["episodeId": "e10", "sentAt": 1_700_000_002.0,
                                             "feedUrl": "https://example.com/feed"])),
            Case(message: ["command": "update_progress", "episodeId": "e11", "position": 9,
                           "feedUrl": "https://example.com/feed"],
                 forwards: Forward(command: "update_progress",
                                   payload: ["episodeId": "e11", "position": 9,
                                             "feedUrl": "https://example.com/feed"])),
            Case(message: ["command": "playLatest", "podcastName": "Show"],
                 forwards: Forward(command: "playLatest", payload: ["podcastName": "Show"])),
            Case(message: ["command": "playLatest"], forwards: nil),
            Case(message: ["command": "request_episodes", "feedUrl": "https://example.com/feed"],
                 forwards: Forward(command: "request_episodes", payload: ["feedUrl": "https://example.com/feed"])),
            Case(message: ["command": "request_episodes"], forwards: nil),
            Case(message: ["command": "request_library"],
                 forwards: Forward(command: "request_library", payload: [:])),
            Case(message: ["command": "refresh_queue"],
                 forwards: Forward(command: "refresh_queue", payload: [:])),
            Case(message: ["command": "not_a_command"], forwards: nil),
            Case(message: ["episodeId": "no-command-key"], forwards: nil),
            // These act on the AudioManager and forward nothing (the next test pins that they reach it).
            Case(message: ["command": "play"], forwards: nil),
            Case(message: ["command": "pause"], forwards: nil),
            Case(message: ["command": "skipForward"], forwards: nil),
            Case(message: ["command": "skipBackward"], forwards: nil),
            Case(message: ["command": "playQueue"], forwards: nil),
            // WCSession delivers plist numbers as NSNumber. They must bridge exactly as the Swift literals above.
            Case(message: ["command": "update_progress", "episodeId": "e7",
                           "position": NSNumber(value: 99), "sentAt": NSNumber(value: 1_700_000_002.5)],
                 forwards: Forward(command: "update_progress",
                                   payload: ["episodeId": "e7", "position": 99, "sentAt": 1_700_000_002.5])),
            Case(message: ["command": "mark_as_played", "episodeId": "e8", "sentAt": NSNumber(value: 1_700_000_003.25)],
                 forwards: Forward(command: "mark_as_played", payload: ["episodeId": "e8", "sentAt": 1_700_000_003.25])),
            // Last, and always forwarded: the main queue is FIFO, so once this arrives every earlier
            // message has had its chance to forward.
            Case(message: ["command": "request_recent_episodes"],
                 forwards: Forward(command: "request_recent_episodes", payload: [:])),
        ]
        let expected = cases.compactMap(\.forwards)

        let service = WatchService.shared
        let saved = service.onCustomCommand
        let savedAudio = service.audioManager
        // play / pause / skip rows must not drive whichever AudioManager an earlier test left behind.
        service.audioManager = nil
        defer { service.onCustomCommand = saved; service.audioManager = savedAudio }

        var received: [Forward] = []
        let allForwarded = expectation(description: "every expected command forwarded")
        allForwarded.expectedFulfillmentCount = expected.count
        allForwarded.assertForOverFulfill = false
        service.onCustomCommand = { command, payload in
            XCTAssertTrue(Thread.isMainThread, "\(command) must reach onCustomCommand on the main thread")
            received.append(Forward(command: command, payload: payload))
            allForwarded.fulfill()
        }

        for testCase in cases {
            service.session(WCSession.default, didReceiveMessage: testCase.message)
        }
        await fulfillment(of: [allForwarded], timeout: 5)

        XCTAssertEqual(received.map(\.command), expected.map(\.command))
        for (got, want) in zip(received, expected) {
            XCTAssertEqual(got.payload as NSDictionary, want.payload as NSDictionary, "payload of \(want.command)")
        }
    }

    // MARK: - Playback commands

    /// play, pause, skipForward, skipBackward and playQueue are handled by the AudioManager on the main
    /// queue, and forward nothing to `onCustomCommand`.
    func test_playbackCommands_reachTheAudioManagerOnMain_andForwardNothing() async throws {
        let service = WatchService.shared
        let savedHandler = service.onCustomCommand
        let savedAudio = service.audioManager, savedPlayer = service.playerManager
        defer { service.onCustomCommand = savedHandler; service.audioManager = savedAudio; service.playerManager = savedPlayer }

        var forwarded: [String] = []
        service.onCustomCommand = { command, _ in forwarded.append(command) }
        // play and playQueue reach `AudioManager.play()`, which is a no-op with nothing loaded, current or
        // queued (gap4-4-rest), so each manager gets something to play. This test is about dispatch.
        let media = try? PlayableAudioFixture()
        defer { media?.cleanUp() }

        for command in ["play", "pause", "skipForward", "skipBackward", "playQueue"] {
            let manager = AudioManager()
            try await manager.awaitQueueRestoration()
            if let media { manager.testableInsertPlayerItem(media.url) }
            service.audioManager = manager
            let player = PlayerManager(audioManager: manager)   // skips go through it; `playerManager` is weak
            service.playerManager = player
            defer { withExtendedLifetime(player) {} }
            XCTAssertFalse(manager.playbackObservedThisLaunch, "\(command): a fresh AudioManager has observed nothing")
            // A pause of an idle engine changes nothing and observes nothing, so the pause is of an engine meant to play.
            if command == "pause" { manager.setWantsPlaybackForTest(true) }

            service.session(WCSession.default, didReceiveMessage: ["command": command])
            // The delegate hops to the main queue; this block is queued behind that hop.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }

            XCTAssertTrue(manager.playbackObservedThisLaunch, "\(command) must reach the AudioManager on main")
            if command == "pause" { XCTAssertFalse(manager.wantsPlaybackForTest, "pause must drop the intent") }
        }
        XCTAssertEqual(forwarded, [], "playback commands are handled in place, not forwarded")
    }

    /// A skip from the Watch is a jump like any other: it has to go through `PlayerManager`, which
    /// closes the open listening segment where it was and reopens it at the target. Driving
    /// `AudioManager` directly left the segment's start behind, and the next close counted the whole
    /// jump as listened content.
    func test_watchSkipForward_goesThroughThePlayerManager_soTheJumpIsNotListenedContent() async {
        let service = WatchService.shared
        let savedAudio = service.audioManager, savedPlayer = service.playerManager
        let savedSettings = service.settingsManager
        defer {
            service.audioManager = savedAudio; service.playerManager = savedPlayer
            service.settingsManager = savedSettings
            clearAudioPersistenceDefaults()
        }
        clearAudioPersistenceDefaults()
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        player.segmentClock = { now }
        service.audioManager = audio
        service.playerManager = player
        service.settingsManager = nil            // the default 30 s skip

        let item = QueueItem(id: "ep", title: "Episode", podcastTitle: "Pod",
                             audioUrl: "https://example.com/ep.mp3", artworkUrl: nil,
                             durationSeconds: 7200, positionSeconds: 0,
                             podcastUrl: "https://example.com/feed", pubDate: nil)
        audio.currentItem = item
        audio.testableSetPlaybackState(position: 600, duration: 7200)
        audio.onItemChanged?(item)               // the segment opens at 600
        now.addTimeInterval(10)
        audio.currentPosition = 610

        service.session(WCSession.default, didReceiveMessage: ["command": "skipForward"])
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
        now.addTimeInterval(60)
        audio.currentPosition = 700              // 60 s of listening after the 30 s skip to 640
        player.pause()

        let deadline = Date().addingTimeInterval(5)
        var events = await player.statsBuffer.pending
        while events.count < 2 && Date() < deadline {
            await Task.yield()
            events = await player.statsBuffer.pending
        }
        XCTAssertEqual(events.map(\.fromPosSec), [600, 640], "the skip must split the segment: \(events)")
        XCTAssertEqual(events.map(\.contentSec), [10, 60])
    }

    /// A pause from the Watch is a pause like any other. Through `PlayerManager` it closes the open listening segment
    /// (the listen is recorded) and runs the pause bookkeeping that pushes the final position. Straight to `AudioManager`
    /// the segment stayed open, and the position reached the server only at the next tick or flush.
    func test_watchPause_goesThroughThePlayerManager_soTheListenIsRecorded() async {
        let service = WatchService.shared
        let savedAudio = service.audioManager, savedPlayer = service.playerManager
        defer {
            service.audioManager = savedAudio; service.playerManager = savedPlayer
            clearAudioPersistenceDefaults()
        }
        clearAudioPersistenceDefaults()
        let audio = AudioManager()
        let player = PlayerManager(audioManager: audio)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        player.segmentClock = { now }
        service.audioManager = audio
        service.playerManager = player

        let item = QueueItem(id: "ep", title: "Episode", podcastTitle: "Pod",
                             audioUrl: "https://example.com/ep.mp3", artworkUrl: nil,
                             durationSeconds: 7200, positionSeconds: 0,
                             podcastUrl: "https://example.com/feed", pubDate: nil)
        audio.currentItem = item
        audio.testableSetPlaybackState(position: 600, duration: 7200)
        audio.onItemChanged?(item)               // the segment opens at 600
        now.addTimeInterval(10)
        audio.currentPosition = 610
        audio.setWantsPlaybackForTest(true)
        audio.isPlaying = true

        service.session(WCSession.default, didReceiveMessage: ["command": "pause"])
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }

        XCTAssertFalse(audio.isPlaying, "the Watch's pause paused the phone")
        let deadline = Date().addingTimeInterval(5)
        var events = await player.statsBuffer.pending
        while events.isEmpty && Date() < deadline {
            await Task.yield()
            events = await player.statsBuffer.pending
        }
        XCTAssertEqual(events.map(\.fromPosSec), [600], "the pause must close the listening segment: \(events)")
        XCTAssertEqual(events.map(\.contentSec), [10])
    }

    // MARK: - Reply path

    /// `refresh_queue` with a reply handler answers from the main actor, then still forwards the refresh.
    func test_refreshQueue_withReplyHandler_repliesOnMain_thenForwardsTheRefresh() async {
        let service = WatchService.shared
        let saved = service.onCustomCommand
        defer { service.onCustomCommand = saved }

        var events: [String] = []
        var reply: [String: Any]?
        let replied = expectation(description: "replied")
        let forwarded = expectation(description: "forwarded")
        service.onCustomCommand = { command, _ in
            guard command == "refresh_queue" else { return }
            events.append("forward")
            forwarded.fulfill()
        }

        service.session(WCSession.default, didReceiveMessage: ["command": "refresh_queue"]) { response in
            XCTAssertTrue(Thread.isMainThread, "the refresh_queue reply is built and sent on the main actor")
            events.append("reply")
            reply = response
            replied.fulfill()
        }
        await fulfillment(of: [replied, forwarded], timeout: 5, enforceOrder: true)

        XCTAssertEqual(reply?["status"] as? String, "ok")
        XCTAssertNotNil(reply?["queue"])
        XCTAssertEqual(events, ["reply", "forward"])
    }

    /// Any other command with a reply handler is answered `ok` at once, and still forwarded.
    func test_otherCommand_withReplyHandler_repliesOk_andForwards() async {
        let service = WatchService.shared
        let saved = service.onCustomCommand
        defer { service.onCustomCommand = saved }

        var reply: [String: Any]?
        let forwarded = expectation(description: "forwarded")
        service.onCustomCommand = { command, payload in
            guard command == "mark_as_played" else { return }
            XCTAssertEqual(payload["episodeId"] as? String, "e9")
            forwarded.fulfill()
        }

        service.session(WCSession.default,
                        didReceiveMessage: ["command": "mark_as_played", "episodeId": "e9"]) { response in
            reply = response
        }
        XCTAssertEqual(reply?["status"] as? String, "ok", "answered synchronously, before the main-queue hop")
        await fulfillment(of: [forwarded], timeout: 5)
    }
}

private actor WatchColdRestoreGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func park() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
