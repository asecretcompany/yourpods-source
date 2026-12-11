import XCTest
@testable import YourPods

@MainActor
final class QueueBootstrapSiriTests: XCTestCase {
    private func item(_ id: String) -> QueueItem {
        QueueItem(id: id, title: id, podcastTitle: "Siri", audioUrl: "https://siri.example/\(id).mp3",
                  artworkUrl: nil, durationSeconds: 900, positionSeconds: 0,
                  podcastUrl: "https://siri.example/feed", pubDate: nil)
    }

    private func snapshot() -> QueueSnapshot {
        QueueSnapshot(revision: 1, queue: [item("next-a"), item("next-b")], currentItem: item("saved"),
                      position: 120, playbackEventTime: .distantPast, heardSinceStart: 0, leftByNext: [])
    }

    private func waitForEntry(_ gate: SnapshotTestGate) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await gate.entered { return true }
            await Task.yield()
        }
        return await gate.entered
    }

    private func waitForCommand(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(condition(), "command must either finish or reach its readiness wait")
    }

    func test_pauseAndStopReachDirectPlayDuringParkedOrFailedQueueRestore() async throws {
        for failed in [false, true] {
            for stop in [false, true] {
                let label = "\(stop ? "stop" : "pause"), \(failed ? "failed" : "parked") restore"
                let fixture = try AudioPersistenceFixture()
                defer { try? fixture.cleanUp() }
                let readGate = SnapshotTestGate(), playGate = SnapshotTestGate()
                let corrupt = Data("unsupported queue bytes".utf8)
                if failed { try corrupt.write(to: fixture.fileURL) }
                else { _ = try await QueueSnapshotStore(fileURL: fixture.fileURL).write(snapshot()) }
                let audio = AudioManager(urlResolver: SiriBootstrapResolver(gate: playGate),
                                         sessionActivator: SiriBootstrapSession(), queueDefaults: fixture.defaults,
                                         queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL,
                                             beforeLoad: { if !failed { await readGate.park() } }))
                let player = PlayerManager(audioManager: audio)
                let settings = SettingsManager(defaults: fixture.defaults), timer = SleepTimerManager()
                let handler = SiriIntentHandler(audio: audio, player: player, settings: settings, sleepTimer: timer,
                    podcastManager: nil, downloadManager: nil, navigationState: nil, chapterCoordinator: nil)
                if failed {
                    do { try await audio.awaitQueueRestoration(); XCTFail("corrupt file must fail") } catch { }
                } else {
                    let parked = await waitForEntry(readGate)
                    XCTAssertTrue(parked, label)
                    guard parked else { await readGate.release(); continue }
                }
                let play = Task { await audio.playEpisode(self.item("chosen")) }
                let playing = await waitForEntry(playGate)
                XCTAssertTrue(playing, "\(label): direct Play must start independently")
                guard playing else { play.cancel(); await readGate.release(); await playGate.release(); await play.value; continue }
                XCTAssertTrue(audio.wantsPlaybackForTest, label)
                let commandID = UUID()
                var waited = false
                var outcome: IntentOutcome?
                audio.queueRestorationWaitObserver = { if SiriBootstrapCommand.id == commandID { waited = true } }
                let command = Task {
                    await SiriBootstrapCommand.$id.withValue(commandID) {
                        outcome = await handler.handle(stop ? .stop : .pause)
                    }
                }
                await waitForCommand { outcome != nil || waited }
                XCTAssertEqual(outcome?.isFailure, false, "\(label): live transport control cannot wait for the saved queue")
                XCTAssertFalse(audio.wantsPlaybackForTest, label)
                XCTAssertFalse(audio.testableIsLoadingNewEpisode, label)
                XCTAssertEqual(audio.currentItem?.id, stop ? nil : "chosen", label)
                await readGate.release()
                await playGate.release()
                await command.value
                await play.value
                XCTAssertEqual(audio.testableEngineStartCount, 0, "cancelled direct load must not restart")
                if failed {
                    XCTAssertEqual(try Data(contentsOf: fixture.fileURL), corrupt, "transport control preserves corrupt authority")
                } else {
                    try await audio.awaitQueueRestoration()
                    XCTAssertEqual(audio.currentItem?.id, stop ? nil : "chosen", label)
                    XCTAssertEqual(audio.queue.map(\.id), ["next-a", "next-b"], label)
                    _ = try await audio.flushQueuePersistence()
                }
            }
        }
    }

    func test_settingsAndTimerCommandsDoNotDependOnParkedOrFailedQueueRestore() async throws {
        let commands: [SiriIntentCommand] = [.setSpeed(1.5), .setSleepTimer(minutes: 15),
                                            .cancelSleepTimer, .extendSleepTimer(minutes: 5)]
        for failed in [false, true] {
            for command in commands {
                let fixture = try AudioPersistenceFixture()
                defer { try? fixture.cleanUp() }
                let gate = SnapshotTestGate()
                let corrupt = Data("unreadable queue".utf8)
                if failed { try corrupt.write(to: fixture.fileURL) }
                let audio = AudioManager(queueDefaults: fixture.defaults,
                    queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL,
                        beforeLoad: { if !failed { await gate.park() } }))
                let player = PlayerManager(audioManager: audio)
                let settings = SettingsManager(defaults: fixture.defaults), timer = SleepTimerManager()
                defer { timer.stop() }
                if command == .cancelSleepTimer || command == .extendSleepTimer(minutes: 5) {
                    timer.start(minutes: 10)
                }
                let handler = SiriIntentHandler(audio: audio, player: player, settings: settings, sleepTimer: timer,
                    podcastManager: nil, downloadManager: nil, navigationState: nil, chapterCoordinator: nil)
                if failed {
                    do { try await audio.awaitQueueRestoration(); XCTFail("corrupt fixture must fail") } catch { }
                } else {
                    let entered = await waitForEntry(gate)
                    XCTAssertTrue(entered)
                    guard entered else { await gate.release(); continue }
                }
                let commandID = UUID()
                var waited = false
                var outcome: IntentOutcome?
                audio.queueRestorationWaitObserver = { if SiriBootstrapCommand.id == commandID { waited = true } }
                let handling = Task {
                    await SiriBootstrapCommand.$id.withValue(commandID) { outcome = await handler.handle(command) }
                }
                await waitForCommand { outcome != nil || waited }
                let label = "\(command.caseName), failed=\(failed)"
                XCTAssertFalse(waited, "\(label): no queue data is needed")
                XCTAssertEqual(outcome?.isFailure, false, label)
                switch command {
                case .setSpeed: XCTAssertEqual(audio.playbackRate, 1.5, label)
                case .setSleepTimer: XCTAssertTrue(timer.isActive, label); XCTAssertEqual(timer.selectedMinutes, 15, label)
                case .cancelSleepTimer: XCTAssertFalse(timer.isActive, label)
                case .extendSleepTimer: XCTAssertEqual(timer.selectedMinutes, 15, label)
                default: XCTFail("unexpected row")
                }
                await gate.release()
                await handling.value
                if failed { XCTAssertEqual(try Data(contentsOf: fixture.fileURL), corrupt) }
            }
        }
    }

    func test_queueGetterStillWaitsForAuthoritativeRestore_andRejectsFailure() async throws {
        for failed in [false, true] {
            let fixture = try AudioPersistenceFixture()
            defer { try? fixture.cleanUp() }
            let gate = SnapshotTestGate()
            if failed { try Data("unreadable queue".utf8).write(to: fixture.fileURL) }
            else { _ = try await QueueSnapshotStore(fileURL: fixture.fileURL).write(snapshot()) }
            let audio = AudioManager(queueDefaults: fixture.defaults,
                queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL,
                    beforeLoad: { if !failed { await gate.park() } }))
            let player = PlayerManager(audioManager: audio)
            let settings = SettingsManager(defaults: fixture.defaults), timer = SleepTimerManager()
            let handler = SiriIntentHandler(audio: audio, player: player, settings: settings, sleepTimer: timer,
                podcastManager: nil, downloadManager: nil, navigationState: nil, chapterCoordinator: nil)
            if !failed {
                let entered = await waitForEntry(gate)
                XCTAssertTrue(entered)
                guard entered else { await gate.release(); continue }
            }
            let commandID = UUID()
            var waited = false
            var outcome: IntentOutcome?
            audio.queueRestorationWaitObserver = { if SiriBootstrapCommand.id == commandID { waited = true } }
            let handling = Task {
                await SiriBootstrapCommand.$id.withValue(commandID) { outcome = await handler.handle(.getQueue) }
            }
            await waitForCommand { outcome != nil || waited }
            XCTAssertTrue(waited, "queue contents must always pass through readiness")
            if !failed { XCTAssertNil(outcome, "a loading queue cannot be reported as empty") }
            await gate.release()
            await handling.value
            XCTAssertEqual(outcome?.isFailure, failed)
            if !failed {
                guard case .episodes(let episodes, _)? = outcome else { XCTFail("expected restored queue"); continue }
                XCTAssertEqual(episodes.map(\.guid), ["next-a", "next-b"])
            }
        }
    }

    func test_siriPauseCancelsDeferredNextWithoutDiscardingSavedCurrent_orClaimingAnIdleObservation() async throws {
        for deferNext in [false, true] {
            let fixture = try AudioPersistenceFixture()
            defer { try? fixture.cleanUp() }
            let original = snapshot()
            _ = try await QueueSnapshotStore(fileURL: fixture.fileURL).write(original)
            let readGate = SnapshotTestGate(), playGate = SnapshotTestGate()
            await playGate.release()
            let audio = AudioManager(urlResolver: SiriBootstrapResolver(gate: playGate),
                sessionActivator: SiriBootstrapSession(), queueDefaults: fixture.defaults,
                queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL, beforeLoad: { await readGate.park() }))
            let player = PlayerManager(audioManager: audio)
            let settings = SettingsManager(defaults: fixture.defaults), timer = SleepTimerManager()
            let handler = SiriIntentHandler(audio: audio, player: player, settings: settings, sleepTimer: timer,
                podcastManager: nil, downloadManager: nil, navigationState: nil, chapterCoordinator: nil)
            let parked = await waitForEntry(readGate)
            XCTAssertTrue(parked)
            guard parked else { await readGate.release(); continue }
            let next = deferNext ? audio.skipToNext(intent: .byPosition) : nil
            XCTAssertNil(audio.currentItem, "saved selection is not published before restoration")
            let commandID = UUID()
            var waited = false
            var outcome: IntentOutcome?
            audio.queueRestorationWaitObserver = { if SiriBootstrapCommand.id == commandID { waited = true } }
            let pausing = Task {
                await SiriBootstrapCommand.$id.withValue(commandID) { outcome = await handler.handle(.pause) }
            }
            await waitForCommand { outcome != nil || waited }
            XCTAssertFalse(waited, "Pause reaches cancellation without waiting for a saved current item")
            XCTAssertEqual(outcome?.isFailure, true, "the existing nothing-playing response may stay")
            await readGate.release()
            try await audio.awaitQueueRestoration()
            await pausing.value
            await next?.value

            let label = deferNext ? "Next then Pause" : "idle Pause control"
            XCTAssertEqual(audio.currentItem?.id, "saved", label)
            XCTAssertEqual(audio.currentPosition, 120, label)
            XCTAssertEqual(audio.queue.map(\.id), ["next-a", "next-b"], label)
            XCTAssertFalse(audio.wantsPlaybackForTest, label)
            XCTAssertFalse(audio.playbackObservedThisLaunch, "\(label): idle Pause must not invent a listening observation")
            XCTAssertEqual(audio.playbackEventTime, original.playbackEventTime, label)
            XCTAssertEqual(audio.testableEngineStartCount, 0, label)
            let resolved = await playGate.entered
            XCTAssertFalse(resolved, "\(label): no superseded transition may reach audio resolution")
            _ = try await audio.flushQueuePersistence()
            let saved = try await QueueSnapshotStore(fileURL: fixture.fileURL).load()
            XCTAssertEqual(saved?.currentItem?.id, "saved", label)
            XCTAssertEqual(saved?.position, 120, label)
            XCTAssertEqual(saved?.queue.map(\.id), ["next-a", "next-b"], label)
        }
    }

    func test_siriStopInvalidatesNextAlreadyDeferredBehindBootstrap() async throws {
        let fixture = try AudioPersistenceFixture()
        defer { try? fixture.cleanUp() }
        _ = try await QueueSnapshotStore(fileURL: fixture.fileURL).write(snapshot())
        let gate = SnapshotTestGate(), playGate = SnapshotTestGate()
        await playGate.release()
        let audio = AudioManager(urlResolver: SiriBootstrapResolver(gate: playGate),
                                 sessionActivator: SiriBootstrapSession(), queueDefaults: fixture.defaults,
                                 queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL, beforeLoad: { await gate.park() }))
        let player = PlayerManager(audioManager: audio)
        let settings = SettingsManager(defaults: fixture.defaults), timer = SleepTimerManager()
        let handler = SiriIntentHandler(audio: audio, player: player, settings: settings, sleepTimer: timer,
            podcastManager: nil, downloadManager: nil, navigationState: nil, chapterCoordinator: nil)
        let parked = await waitForEntry(gate)
        XCTAssertTrue(parked)
        guard parked else { await gate.release(); return }
        let next = audio.skipToNext(intent: .byPosition)
        let commandID = UUID()
        var waited = false
        var outcome: IntentOutcome?
        audio.queueRestorationWaitObserver = { if SiriBootstrapCommand.id == commandID { waited = true } }
        let command = Task {
            await SiriBootstrapCommand.$id.withValue(commandID) { outcome = await handler.handle(.stop) }
        }
        await waitForCommand { outcome != nil || waited }
        XCTAssertEqual(outcome?.isFailure, false, "Stop must cancel pending playback before bootstrap is released")
        await gate.release()
        try await audio.awaitQueueRestoration()
        await command.value
        await next?.value
        XCTAssertNil(audio.currentItem, "explicit stop also suppresses restoring the saved current episode")
        XCTAssertEqual(audio.queue.map(\.id), ["next-a", "next-b"], "superseded Next must not consume an episode")
        _ = try await audio.flushQueuePersistence()
        let saved = try await QueueSnapshotStore(fileURL: fixture.fileURL).load()
        XCTAssertNil(saved?.currentItem)
        XCTAssertEqual(saved?.queue.map(\.id), ["next-a", "next-b"])
    }
}

private enum SiriBootstrapCommand { @TaskLocal static var id: UUID? }
private struct SiriBootstrapSession: AudioSessionActivating { nonisolated func activate() async {} }
private struct SiriBootstrapResolver: EpisodeURLResolving {
    let gate: SnapshotTestGate
    func resolveUrl(_ originalUrl: String, headers: [String: String]?) async -> String {
        await gate.park()
        return "http://["
    }
    func invalidate(_ url: String) async {}
}
