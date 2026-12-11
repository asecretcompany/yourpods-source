import Observation
import Synchronization
import XCTest
@testable import YourPods

@available(iOS 26, macOS 26, *)
@MainActor
final class MacTranscriptGeneratorTests: XCTestCase {
    func test_modelToDownload_queriesOnlyReadyEpisodes_andDoesNotStartTranscription() async {
        let german = Locale(identifier: "de-DE")
        let rows: [(language: String, downloaded: Bool, installed: Bool, expected: Locale?, inventoryCalls: Int)] = [
            ("de", true, false, german, 1),
            ("de", true, true, nil, 1),
            ("fr", true, false, nil, 0),
            ("de", false, false, nil, 0),
        ]
        for row in rows {
            let fixture = GeneratorFixture(episode: GeneratorValues.episode(language: row.language))
            await fixture.environment.setLocales([german])
            await fixture.engine.setModelInstalled(row.installed)
            if !row.downloaded { fixture.audio.resolution = .missing }

            let model = await fixture.generator.languageModelToDownload(for: fixture.episode)
            let queries = await fixture.engine.modelQueries
            let attempts = await fixture.engine.attempts
            XCTAssertEqual(model, row.expected, "\(row)")
            XCTAssertEqual(queries, Array(repeating: german, count: row.inventoryCalls), "\(row)")
            XCTAssertEqual(attempts, 0)
        }
    }

    func test_audioAdapter_distinguishesMissingMismatchConflictAndExactProof() async {
        let episode = GeneratorValues.episode()
        let good = GeneratorValues.identity()
        let rows: [(URL?, Bool, DownloadSourceIdentity?, DownloadedAudioResolution)] = [
            (nil, false, nil, .missing),
            (GeneratorValues.url, false, good, .missing),
            (GeneratorValues.url, true, nil, .sourceMismatch),
            (GeneratorValues.url, true, GeneratorValues.identity(audio: "https://one.example/changed.mp3"), .sourceMismatch),
            (GeneratorValues.url, true, GeneratorValues.identity(feed: "https://other.example/feed"), .sourceConflict),
            (GeneratorValues.url, true, good, .available(GeneratorValues.url))
        ]
        for (url, exists, proof, expected) in rows {
            let adapter = DownloadedEpisodeAudioProvider(waitUntilReady: {}, localURL: { guid in
                XCTAssertEqual(guid, "episode"); return url
            }, fileExists: { _ in exists }, verifiedIdentity: { guid, url in
                XCTAssertEqual(guid, "episode"); XCTAssertEqual(url, GeneratorValues.url); return proof
            })
            let resolution = await adapter.resolveDownloadedAudio(for: episode)
            let identity = await adapter.inputIdentity(for: episode)
            XCTAssertEqual(resolution, expected)
            XCTAssertEqual(identity, expected == .available(GeneratorValues.url) ? good : nil)
        }
    }

    func test_audioAdapter_waitsForReadinessAndRetriesReadFailure() async {
        let entered = expectation(description: "initialization awaited")
        let pause = GeneratorPause(onEnter: { entered.fulfill() })
        var pathReads = 0
        let adapter = DownloadedEpisodeAudioProvider(waitUntilReady: { await pause.wait() }, localURL: { _ in
            pathReads += 1; return GeneratorValues.url
        }, fileExists: { _ in true }, verifiedIdentity: { _, _ in GeneratorValues.identity() })
        let operation = Task { await adapter.resolveDownloadedAudio(for: GeneratorValues.episode()) }
        await fulfillment(of: [entered], timeout: 1)
        XCTAssertEqual(pathReads, 0, "An uninitialized map is not evidence of missing audio")
        await pause.release()
        let resolved = await operation.value
        XCTAssertEqual(resolved, .available(GeneratorValues.url))
        let failure = GeneratorLookupFailure()
        let retrying = DownloadedEpisodeAudioProvider(waitUntilReady: { try await failure.check() }, localURL: { _ in GeneratorValues.url },
            fileExists: { _ in true }, verifiedIdentity: { _, _ in GeneratorValues.identity() })
        let first = await retrying.resolveDownloadedAudio(for: GeneratorValues.episode())
        let second = await retrying.resolveDownloadedAudio(for: GeneratorValues.episode())
        XCTAssertEqual(first, .sourceMismatch)
        XCTAssertEqual(second, .available(GeneratorValues.url))
    }

    func test_readiness_tableDoesNotStartSpeech() async {
        let rows: [(Bool, String?, [Locale], DownloadedAudioResolution, TranscriptGenerationReadiness)] = [
            (false, "en", [], .available(GeneratorValues.url), .speechUnavailable),
            (true, nil, [], .available(GeneratorValues.url), .missingFeedLanguage),
            (true, "  ", [], .available(GeneratorValues.url), .missingFeedLanguage),
            (true, "fr", [Locale(identifier: "en-US")], .available(GeneratorValues.url), .unsupportedLanguage),
            (true, "en", [Locale(identifier: "en-US")], .missing, .downloadRequired),
            (true, "en", [Locale(identifier: "en-US")], .sourceMismatch, .downloadSourceMismatch),
            (true, "en", [Locale(identifier: "en-US")], .sourceConflict, .downloadSourceConflict),
            (true, "en", [Locale(identifier: "en-US")], .available(GeneratorValues.url), .ready)
        ]
        for (available, language, locales, resolution, expected) in rows {
            let fixture = GeneratorFixture(episode: GeneratorValues.episode(language: language))
            fixture.speechAvailable = available
            fixture.audio.resolution = resolution
            await fixture.environment.setLocales(locales)
            let generator = fixture.generator
            let readiness = await generator.readiness(for: fixture.episode)
            XCTAssertEqual(readiness, expected)
            XCTAssertEqual(generator.speechIsAvailable, available)
            let attempts = await fixture.engine.attempts
            XCTAssertEqual(attempts, 0, "Readiness must not install models or analyze audio")
        }
    }

    // Transcription with Apple's speech model is free. The generator takes no purchase input,
    // and a downloaded episode is ready and transcribes with nothing bought.
    func test_generationNeedsNoMacPurchase() async throws {
        let fixture = GeneratorFixture()
        let readiness = await fixture.generator.readiness(for: fixture.episode)
        XCTAssertEqual(readiness, .ready)
        assertSuccess(await fixture.start().value)
        let record = try await fixture.store.record(for: fixture.episode.id, source: .generatedOnThisMac)
        XCTAssertEqual(record?.cues, GeneratorValues.cues)
    }

    func test_readiness_retriesAvailabilityAndLocaleFailureWithoutPoisoningLanguage() async {
        let fixture = GeneratorFixture()
        fixture.speechAvailable = false
        let unavailable = await fixture.generator.readiness(for: fixture.episode)
        XCTAssertEqual(unavailable, .speechUnavailable)
        fixture.speechAvailable = true
        await fixture.environment.failNextQuery()
        let failed = await fixture.generator.readiness(for: fixture.episode)
        let retried = await fixture.generator.readiness(for: fixture.episode)
        XCTAssertEqual(failed, .speechUnavailable)
        XCTAssertEqual(retried, .ready)
    }

    func test_savedSourcesRemainReadableWhenSpeechUnavailable() async throws {
        let fixture = GeneratorFixture()
        try await fixture.seed(source: .generatedOnThisMac, text: "Saved local words")
        try await fixture.seed(source: .publisher, text: "Publisher words")
        fixture.speechAvailable = false
        let generated = await fixture.generator.transcript(for: fixture.episode.id, source: .generatedOnThisMac)
        let publisher = await fixture.generator.transcript(for: fixture.episode.id, source: .publisher)
        XCTAssertEqual(generated?.items.map(\.text), ["Saved local words"])
        XCTAssertEqual(publisher?.items.map(\.text), ["Publisher words"])
        let other = await fixture.generator.transcript(for: GeneratorValues.episode(feed: "https://other.example/feed").id, source: .generatedOnThisMac)
        XCTAssertNil(other)
    }

    func test_successForwardsFeedLocaleAndSavesCapturedProofExactlyOnce() async throws {
        let fixture = GeneratorFixture(episode: GeneratorValues.episode(language: "nl"))
        await fixture.environment.setLocales([Locale(identifier: "en-US"), Locale(identifier: "nl-NL")])
        let outcome = await fixture.start().value
        assertSuccess(outcome)
        let calls = await fixture.engine.inputs
        XCTAssertEqual(calls.map(\.0), [GeneratorValues.url])
        XCTAssertEqual(calls.map(\.1), ["nl-NL"])
        let record = try await fixture.store.record(for: fixture.episode.id, source: .generatedOnThisMac)
        XCTAssertEqual(record?.cues, GeneratorValues.cues)
        XCTAssertEqual(record?.inputSource, GeneratorValues.identity())
        XCTAssertEqual(record?.languageIdentifier, "nl-NL")
        XCTAssertEqual(record?.episode.id, fixture.episode.id)
        XCTAssertEqual(fixture.generator.transcriptRevision, 1)
        XCTAssertNil(fixture.generator.activeEpisodeID)
        XCTAssertNil(fixture.generator.generationProgress)
    }

    func test_singleSlotOwnsProgressAndRejectsSecondCallerWithoutStoppingFirst() async {
        let entered = expectation(description: "analysis active")
        let pause = GeneratorPause(onEnter: { entered.fulfill() })
        let fixture = GeneratorFixture()
        await fixture.engine.setPause(pause)
        let first = fixture.start()
        await fulfillment(of: [entered], timeout: 1)
        XCTAssertEqual(fixture.generator.activeEpisodeID, fixture.episode.id)
        let readiness = await fixture.generator.readiness(for: GeneratorValues.episode(guid: "second"))
        XCTAssertEqual(readiness, .busy)
        assertFailure(await fixture.start(episode: GeneratorValues.episode(guid: "second")).value, .notReady(.busy))
        for phase in [TranscriptGenerationProgress.Phase.installingLanguageAsset, .preparingAnalyzer, .transcribing] {
            let delivered = expectation(description: phase.rawValue)
            fixture.onProgress = { value in if value.phase == phase { delivered.fulfill() } }
            await fixture.engine.emit(.init(phase: phase, fractionCompleted: 0.5))
            await fulfillment(of: [delivered], timeout: 1)
            XCTAssertEqual(fixture.generator.generationProgress?.phase, phase)
            XCTAssertEqual(fixture.generator.transcriptRevision, 0)
        }
        fixture.onProgress = nil
        let attempts = await fixture.engine.attempts
        XCTAssertEqual(attempts, 1)
        await pause.release()
        assertSuccess(await first.value)
    }

    func test_Scenario_expiryThroughTheRunner_savesNoRecord() async throws {
        let entered = expectation(description: "analysis active")
        let pause = GeneratorPause(onEnter: { entered.fulfill() })
        let fixture = GeneratorFixture()
        await fixture.engine.setPause(pause)
        let task = FakeJobSystemTask()
        let runner = BackgroundTranscriptJobRunner(
            inner: fixture.generator, scheduler: FakeJobScheduler(next: task),
            title: { ("Transcribing Episode", $0.episodeTitle) })
        let job = Task { try await runner.generate(fixture.episode) { _ in } }
        await fulfillment(of: [entered], timeout: 1)
        XCTAssertEqual(runner.activeEpisodeID, fixture.episode.id)
        task.onExpire?()
        await pause.release()

        assertCancelled(await job.result)
        let record = try await fixture.store.record(for: fixture.episode.id, source: .generatedOnThisMac)
        let files = try await fixture.files.listJSONFiles(in: URL(fileURLWithPath: "/in-memory/generator-records"))
        XCTAssertNil(record)
        XCTAssertTrue(files.isEmpty)
        XCTAssertEqual(task.completions, [false])
        XCTAssertNil(fixture.generator.activeEpisodeID)
        XCTAssertEqual(fixture.generator.transcriptRevision, 0)
        let readiness = await fixture.generator.readiness(for: fixture.episode)
        XCTAssertEqual(readiness, .ready)
    }

    func test_Scenario_backgroundBeforeQueuedActionClaimsTheRunner_savesNothing_andRequiresAFreshTap() async throws {
        for foregroundBeforeOwnerRuns in [false, true] {
            let fixture = GeneratorFixture()
            let scheduler = FakeJobScheduler()
            let runner = BackgroundTranscriptJobRunner(inner: fixture.generator, scheduler: scheduler,
                title: { ("Transcribing Episode", $0.episodeTitle) })
            let composition = MacTranscriptUIComposition(generator: runner,
                readPreference: { _ in false }, writePreference: { _, _ in })
            let owner = try XCTUnwrap(composition.actionOwner)
            let episode = fixture.episode

            XCTAssertTrue(owner.start(episode))
            XCTAssertEqual(owner.activeEpisodeID, episode.id)
            XCTAssertNil(runner.activeEpisodeID, "The queued action has not entered the runner")
            // Both events are delivered on the same actor, before its queued Task can run.
            composition.sceneDidEnterBackground()
            if foregroundBeforeOwnerRuns { composition.sceneDidBecomeActive() }
            await transcriptPoll("queued owner reset") { owner.activeEpisodeID == nil }

            let attempts = await fixture.engine.attempts
            let files = try await fixture.files.listJSONFiles(in: URL(fileURLWithPath: "/in-memory/generator-records"))
            let record = try await fixture.store.record(for: episode.id, source: .generatedOnThisMac)
            XCTAssertEqual(scheduler.submissions.count, 0)
            XCTAssertEqual(attempts, 0)
            XCTAssertTrue(files.isEmpty)
            XCTAssertNil(record)
            XCTAssertNil(owner.lastError)

            composition.sceneDidBecomeActive()
            XCTAssertNil(owner.activeEpisodeID)
            owner.request(episode, from: .reader)
            await transcriptPoll("fresh request finished") { owner.activeEpisodeID == nil }
            let saved = try await fixture.store.record(for: episode.id, source: .generatedOnThisMac)
            XCTAssertNotNil(saved)
            XCTAssertEqual(scheduler.submissions.count, 1)
            XCTAssertNil(owner.lastError)
        }
    }

    /// The transcribing phase carries the time left, measured from the job's first reading; other phases don't.
    func test_transcribingProgress_carriesTheTimeLeft() async {
        let entered = expectation(description: "analysis active")
        let pause = GeneratorPause(onEnter: { entered.fulfill() })
        let fixture = GeneratorFixture()
        await fixture.engine.setPause(pause)
        let job = fixture.start()
        await fulfillment(of: [entered], timeout: 1)
        let start = Date(timeIntervalSince1970: 5_000)
        let readings: [(at: TimeInterval, phase: TranscriptGenerationProgress.Phase, fraction: Double, left: Double?)] = [
            (0, .preparingAnalyzer, 0.5, nil),
            (1, .transcribing, 0.1, nil),
            (11, .transcribing, 0.3, 35),
        ]
        for reading in readings {
            fixture.now = start.addingTimeInterval(reading.at)
            let delivered = expectation(description: "\(reading.at)")
            fixture.onProgress = { value in if value.fractionCompleted == reading.fraction { delivered.fulfill() } }
            await fixture.engine.emit(.init(phase: reading.phase, fractionCompleted: reading.fraction))
            await fulfillment(of: [delivered], timeout: 1)
            let left = fixture.generator.generationProgress?.estimatedSecondsRemaining
            if let expected = reading.left {
                XCTAssertEqual(left ?? -1, expected, accuracy: 0.001, "at \(reading.at) s")
            } else {
                XCTAssertNil(left, "at \(reading.at) s")
            }
        }
        fixture.onProgress = nil
        await pause.release()
        assertSuccess(await job.value)
    }

    func test_coalescedProgress_publishesOnlyAdmittedReadings() async {
        let now = ContinuousClock.now
        let coalescer = TranscriptProgressCoalescer(interval: .milliseconds(250), now: { now })
        let fixture = GeneratorFixture(coalescer: coalescer)
        let entered = expectation(description: "analysis active")
        let pause = GeneratorPause(onEnter: { entered.fulfill() })
        await fixture.engine.setPause(pause)
        let job = fixture.start()
        await fulfillment(of: [entered], timeout: 1)
        for fraction in [0.1, 0.2, 0.3] {
            await fixture.engine.emit(.init(phase: .transcribing, fractionCompleted: fraction))
        }
        await transcriptPoll("first progress admitted") { !fixture.progress.isEmpty }
        await pause.release()
        assertSuccess(await job.value)
        XCTAssertEqual(fixture.progress.count, 1)
        XCTAssertEqual(fixture.progress.first?.fractionCompleted, 0.1)
    }

    func test_coalescedProgress_aRetiredJobCannotConsumeTheNextJobsFirstReading() async {
        let now = ContinuousClock.now
        for cancelFirst in [false, true] {
            let fixture = GeneratorFixture(coalescer: .init(interval: .milliseconds(250), now: { now }))
            let firstEntered = expectation(description: "first analysis active")
            let firstPause = GeneratorPause(onEnter: { firstEntered.fulfill() })
            await fixture.engine.setPause(firstPause)
            let first = fixture.start()
            await fulfillment(of: [firstEntered], timeout: 1)
            await fixture.engine.emit(.init(phase: .transcribing, fractionCompleted: 0.1))
            await transcriptPoll("first job's progress") { fixture.progress.count == 1 }
            if cancelFirst { fixture.generator.cancel(episodeID: fixture.episode.id) }
            await firstPause.release()
            if cancelFirst { assertCancelled(await first.value) } else { assertSuccess(await first.value) }

            let nextEntered = expectation(description: "next analysis active")
            let nextPause = GeneratorPause(onEnter: { nextEntered.fulfill() })
            await fixture.engine.setPause(nextPause)
            let next = fixture.start()
            await fulfillment(of: [nextEntered], timeout: 1)
            await fixture.engine.emit(.init(phase: .transcribing, fractionCompleted: 0.99), index: 0)
            await fixture.engine.emit(.init(phase: .transcribing, fractionCompleted: 0.2))
            await nextPause.release()
            assertSuccess(await next.value)
            XCTAssertEqual(fixture.progress.compactMap(\.fractionCompleted), [0.1, 0.2], "cancelled first: \(cancelFirst)")
        }
    }

    func test_matchingCancelInvalidatesProgressImmediatelyAndNonmatchingCancelDoesNothing() async {
        let entered = expectation(description: "active")
        let pause = GeneratorPause(onEnter: { entered.fulfill() })
        let fixture = GeneratorFixture()
        await fixture.engine.setPause(pause)
        let operation = fixture.start()
        await fulfillment(of: [entered], timeout: 1)
        fixture.generator.cancel(episodeID: GeneratorValues.episode(guid: "other").id)
        XCTAssertEqual(fixture.generator.activeEpisodeID, fixture.episode.id)
        fixture.generator.cancel(episodeID: fixture.episode.id)
        XCTAssertNil(fixture.generator.activeEpisodeID)
        XCTAssertNil(fixture.generator.generationProgress)
        let before = fixture.progress.count
        await fixture.engine.emit(.init(phase: .transcribing, fractionCompleted: 1))
        await pause.release()
        assertCancelled(await operation.value)
        XCTAssertEqual(fixture.progress.count, before)
        XCTAssertEqual(fixture.generator.transcriptRevision, 0)
    }

    func test_callerCancellationReachesOwnedAnalysisTaskAndPreservesOldRecord() async throws {
        let entered = expectation(description: "active")
        let pause = GeneratorPause(onEnter: { entered.fulfill() })
        let fixture = GeneratorFixture()
        try await fixture.seed()
        await fixture.engine.setPause(pause)
        let operation = fixture.start()
        await fulfillment(of: [entered], timeout: 1)
        operation.cancel()
        await pause.release()
        assertCancelled(await operation.value)
        let sawCancellation = await fixture.engine.sawCancellation
        XCTAssertTrue(sawCancellation, "Cancellation must reach the separately owned analysis task")
        await assertOldRecord(fixture)
    }

    func test_emptyAndFailedAnalysisPreservePreviousRecordAndAllowRetry() async throws {
        for empty in [true, false] {
            let fixture = GeneratorFixture()
            try await fixture.seed()
            await fixture.engine.setResult(empty ? [] : GeneratorValues.cues, fails: !empty)
            let first = await fixture.start().value
            if empty { assertFailure(first, .noResults) }
            else {
                switch first { case .failure(let error): XCTAssertTrue(error is GeneratorSyntheticFailure)
                case .success: XCTFail("A failed engine must not publish partial cues") }
            }
            await assertOldRecord(fixture)
            XCTAssertNil(fixture.generator.activeEpisodeID)
            await fixture.engine.setResult(GeneratorValues.cues, fails: false)
            assertSuccess(await fixture.start().value)
            XCTAssertEqual(fixture.generator.transcriptRevision, 1)
        }
    }

    func test_completedJobReleasesHandleWhileGeneratorRemainsAlive() async {
        let control = makePlainLifetimeWitness()
        XCTAssertFalse(control.isAlive, "A scoped plain object must not be retained by the weak witness")

        let fixture = GeneratorFixture()
        let witness = await completeJobLifetimeAttempt(fixture)
        XCTAssertFalse(witness.isAlive, "A completed job must release its handle")
        XCTAssertNil(fixture.generator.activeEpisodeID)
    }

    func test_liveDescriptorRemovalIdentityAndAudioChangesRejectFinalSave() async throws {
        let rows: [(TranscriptEpisodeDescriptor?, MacTranscriptGenerationError)] = [
            (nil, .episodeUnavailable),
            (GeneratorValues.episode(feed: "https://other.example/feed"), .sourceChanged),
            (GeneratorValues.episode(guid: "changed"), .sourceChanged),
            (GeneratorValues.episode(audio: "https://one.example/changed.mp3"), .sourceChanged)
        ]
        for (descriptor, expected) in rows {
            let fixture = GeneratorFixture()
            try await fixture.seed()
            await fixture.live.set(descriptor)
            assertFailure(await fixture.start().value, expected)
            await assertOldRecord(fixture)
        }
    }

    func test_finalSourceChangesRejectSaveEvenWhenAnalysisSucceeded() async throws {
        let rows: [(DownloadedAudioResolution, DownloadSourceIdentity?)] = [
            (.missing, nil), (.sourceMismatch, nil), (.sourceConflict, nil),
            (.available(URL(fileURLWithPath: "/synthetic/replaced.m4a")), GeneratorValues.identity()),
            (.available(GeneratorValues.url), GeneratorValues.identity(size: 600)),
            (.available(GeneratorValues.url), GeneratorValues.identity(modified: 9000))
        ]
        for (resolution, identity) in rows {
            let entered = expectation(description: "analysis")
            let pause = GeneratorPause(onEnter: { entered.fulfill() })
            let fixture = GeneratorFixture()
            try await fixture.seed()
            await fixture.engine.setPause(pause)
            let operation = fixture.start()
            await fulfillment(of: [entered], timeout: 1)
            fixture.audio.resolution = resolution
            fixture.audio.identity = identity
            await pause.release()
            assertFailure(await operation.value, .sourceChanged)
            await assertOldRecord(fixture)
        }
    }

    func test_cancelWhileLeasePendingCannotSave() async throws {
        let entered = expectation(description: "waiting lease")
        let pause = GeneratorPause(onEnter: { entered.fulfill() })
        let fixture = GeneratorFixture()
        try await fixture.seed()
        await fixture.lease.setEntryPause(pause)
        let operation = fixture.start()
        await fulfillment(of: [entered], timeout: 1)
        fixture.generator.cancel(episodeID: fixture.episode.id)
        await pause.release()
        assertCancelled(await operation.value)
        await assertOldRecord(fixture)
    }

    func test_cancelAtStagedWriterPreservesOldBytes() async throws {
        let entered = expectation(description: "staged writer")
        let pause = GeneratorPause(onEnter: { entered.fulfill() })
        let fixture = GeneratorFixture()
        try await fixture.seed()
        await fixture.files.configure(pause: pause, afterCommit: false)
        let operation = fixture.start()
        await fulfillment(of: [entered], timeout: 1)
        fixture.generator.cancel(episodeID: fixture.episode.id)
        // No main-actor yield between the cancel and releasing the writer:
        // the owned task must be cancelled synchronously, before its commit check.
        XCTAssertTrue(fixture.files.cancellationObserved, "Staged writer cancellation must be synchronous")
        await pause.release()
        assertCancelled(await operation.value)
        await assertOldRecord(fixture)
    }

    func test_oldCompletionAndProgressCannotClearNewAttempt() async {
        let firstEntered = expectation(description: "first analysis")
        let firstPause = GeneratorPause(onEnter: { firstEntered.fulfill() })
        let fixture = GeneratorFixture()
        await fixture.engine.setPause(firstPause)
        let first = fixture.start()
        await fulfillment(of: [firstEntered], timeout: 1)
        fixture.generator.cancel(episodeID: fixture.episode.id)
        let secondEntered = expectation(description: "second analysis")
        let secondPause = GeneratorPause(onEnter: { secondEntered.fulfill() })
        await fixture.engine.setPause(secondPause)
        let second = fixture.start()
        await fulfillment(of: [secondEntered], timeout: 1)
        await fixture.engine.emit(.init(phase: .transcribing, fractionCompleted: 0.99), index: 0)
        await firstPause.release()
        assertCancelled(await first.value)
        XCTAssertEqual(fixture.generator.activeEpisodeID, fixture.episode.id)
        XCTAssertFalse(fixture.progress.contains { $0.fractionCompleted == 0.99 })
        await secondPause.release()
        assertSuccess(await second.value)
        XCTAssertEqual(fixture.generator.transcriptRevision, 1)
    }

    func test_readingAnotherListeningEpisodeDoesNotCancelActiveGeneration() async {
        let entered = expectation(description: "analysis")
        let pause = GeneratorPause(onEnter: { entered.fulfill() })
        let fixture = GeneratorFixture()
        await fixture.engine.setPause(pause)
        let operation = fixture.start()
        await fulfillment(of: [entered], timeout: 1)
        let other = GeneratorValues.episode(feed: "https://other.example/feed")
        _ = await fixture.generator.transcript(for: other.id, source: .generatedOnThisMac)
        _ = await fixture.generator.readiness(for: other)
        XCTAssertEqual(fixture.generator.activeEpisodeID, fixture.episode.id)
        await pause.release()
        assertSuccess(await operation.value)
    }

    func test_finalLeaseSpansStagedSaveAndExcludesReplacementAndDeletion() async throws {
        for deletion in [false, true] {
            let entered = expectation(description: "staged under lease")
            let pause = GeneratorPause(onEnter: { entered.fulfill() })
            let fixture = GeneratorFixture()
            await fixture.files.configure(pause: pause, afterCommit: false)
            let operation = fixture.start()
            await fulfillment(of: [entered], timeout: 1)
            let held = await fixture.lease.isHeld
            XCTAssertTrue(held, "The final lease must remain held across the writer await")
            let queued = expectation(description: "source mutation queued")
            let mutation = Task {
                await fixture.lease.mutate(onQueued: { queued.fulfill() })
                await fixture.live.set(deletion ? nil : GeneratorValues.episode(audio: "https://one.example/replaced.mp3"))
            }
            await fulfillment(of: [queued], timeout: 1)
            let mutationCount = await fixture.lease.mutations
            XCTAssertEqual(mutationCount, 0)
            await pause.release()
            assertSuccess(await operation.value)
            await mutation.value
            let finalMutations = await fixture.lease.mutations
            XCTAssertEqual(finalMutations, 1)
            let record = try await fixture.store.record(for: fixture.episode.id, source: .generatedOnThisMac)
            XCTAssertEqual(record?.episode.audioURL, "https://one.example/audio.mp3")
        }
    }

    private func assertSuccess(_ result: Result<Transcript, any Error>, file: StaticString = #filePath, line: UInt = #line) {
        switch result {
        case .success(let transcript): XCTAssertEqual(transcript.items.map(\.text), ["Completed words"], file: file, line: line)
        case .failure(let error): XCTFail("Expected completed transcript, got \(error)", file: file, line: line)
        }
    }

    private func makePlainLifetimeWitness() -> GeneratorWeakJob {
        GeneratorWeakJob(GeneratorPlainLifetime())
    }

    private func completeJobLifetimeAttempt(_ fixture: GeneratorFixture) async -> GeneratorWeakJob {
        let entered = expectation(description: "job retained during analysis")
        let pause = GeneratorPause(onEnter: { entered.fulfill() })
        await fixture.engine.setPause(pause)
        await fixture.engine.clearProgressOnSuccess()
        let operation = fixture.start()
        await fulfillment(of: [entered], timeout: 1)
        let witness = GeneratorWeakJob(fixture.generator.activeJobLifetime)
        XCTAssertTrue(witness.isAlive, "The active coordinator owns a concrete cancellation handle")
        await pause.release()
        assertSuccess(await operation.value)
        return witness
    }

    private func assertFailure(_ result: Result<Transcript, any Error>, _ expected: MacTranscriptGenerationError,
                               file: StaticString = #filePath, line: UInt = #line) {
        switch result {
        case .failure(let error): XCTAssertEqual(error as? MacTranscriptGenerationError, expected, file: file, line: line)
        case .success: XCTFail("Expected recoverable \(expected)", file: file, line: line)
        }
    }

    private func assertCancelled(_ result: Result<Transcript, any Error>, file: StaticString = #filePath, line: UInt = #line) {
        switch result {
        case .failure(let error): XCTAssertTrue(error is CancellationError, "Expected cancellation, got \(error)", file: file, line: line)
        case .success: XCTFail("Cancelled work must never report late success", file: file, line: line)
        }
    }

    private func assertOldRecord(_ fixture: GeneratorFixture, file: StaticString = #filePath, line: UInt = #line) async {
        let record = try? await fixture.store.record(for: fixture.episode.id, source: .generatedOnThisMac)
        XCTAssertEqual(record?.cues.map(\.text), ["Older words"], file: file, line: line)
        XCTAssertEqual(fixture.generator.transcriptRevision, 0, file: file, line: line)
    }
}

private enum GeneratorValues {
    static let url = URL(fileURLWithPath: "/synthetic/episode.m4a")
    static let cues = [TranscriptCue(text: "Completed words", start: 2, duration: 3)]
    static func episode(feed: String = "https://one.example/feed", guid: String = "episode", language: String? = "en",
                        audio: String = "https://one.example/audio.mp3") -> TranscriptEpisodeDescriptor {
        TranscriptEpisodeDescriptor(id: .init(feedURL: feed, guid: guid), episodeTitle: "Episode", podcastTitle: "Podcast",
            feedLanguage: language, audioURL: audio, transcriptURL: nil, transcriptType: nil, durationSeconds: 60,
            publishedAt: nil, artworkURL: nil)
    }
    static func identity(feed: String = "https://one.example/feed", audio: String = "https://one.example/audio.mp3",
                         size: Int64 = 512, modified: Int64 = 1000) -> DownloadSourceIdentity {
        DownloadSourceIdentity(podcastURL: feed, originalAudioURL: audio, fileSizeBytes: size, fileModificationTimeMilliseconds: modified)
    }
}

@MainActor
private final class GeneratorAudio: LocalEpisodeAudioProviding {
    var resolution: DownloadedAudioResolution = .available(GeneratorValues.url)
    var identity: DownloadSourceIdentity? = GeneratorValues.identity()
    func resolveDownloadedAudio(for episode: TranscriptEpisodeDescriptor) async -> DownloadedAudioResolution { resolution }
    func inputIdentity(for episode: TranscriptEpisodeDescriptor) async -> DownloadSourceIdentity? { identity }
}

@available(iOS 26, macOS 26, *)
@MainActor
private final class GeneratorFixture {
    let episode: TranscriptEpisodeDescriptor
    let audio = GeneratorAudio()
    let engine = GeneratorEngine()
    let files = GeneratorMemoryFiles()
    let environment = GeneratorSpeechEnvironment()
    let lease = GeneratorLease()
    let live: GeneratorLiveDescriptor
    let store: TranscriptLocalFileStore
    private let coalescer: TranscriptProgressCoalescer?
    var speechAvailable = true
    var progress: [TranscriptGenerationProgress] = []
    var onProgress: ((TranscriptGenerationProgress) -> Void)?
    var now = Date(timeIntervalSince1970: 0)
    lazy var generator = makeGenerator()
    private func makeGenerator() -> MacTranscriptGenerator {
        let environment = environment, live = live, lease = lease
        let supportedLocales: @Sendable () async throws -> [Locale] = { try await environment.locales() }
        let descriptor: @Sendable (TranscriptEpisodeID) async throws -> TranscriptEpisodeDescriptor? = { id in await live.get(id) }
        let sourceLease: MacTranscriptGenerator.SourceLease = { guid, operation in
            try await lease.run(guid: guid, operation: operation)
        }
        return MacTranscriptGenerator(audioProvider: audio, store: store, engine: engine,
            speechIsAvailable: { [weak self] in self?.speechAvailable ?? false },
            supportedLocales: supportedLocales, loadLiveDescriptor: descriptor, withSourceLease: sourceLease,
            progressCoalescer: coalescer,
            now: { [weak self] in self?.now ?? Date(timeIntervalSince1970: 0) })
    }
    init(episode: TranscriptEpisodeDescriptor = GeneratorValues.episode(), coalescer: TranscriptProgressCoalescer? = nil) {
        self.episode = episode
        self.coalescer = coalescer
        live = GeneratorLiveDescriptor(episode)
        store = TranscriptLocalFileStore(directory: URL(fileURLWithPath: "/in-memory/generator-records"), fileAccess: files)
    }
    func start(episode value: TranscriptEpisodeDescriptor? = nil) -> Task<Result<Transcript, any Error>, Never> {
        let generator = generator, episode = value ?? episode
        return Task { [weak self] in
            do {
                let transcript = try await generator.generate(episode) { [weak self] value in
                    self?.progress.append(value); self?.onProgress?(value)
                }
                return .success(transcript)
            } catch { return .failure(error) }
        }
    }
    func seed(source: TranscriptRecordSource = .generatedOnThisMac, text: String = "Older words") async throws {
        let record = TranscriptRecord(source: source, episode: episode, createdAt: Date(timeIntervalSince1970: 42),
            languageIdentifier: "en-US", cues: [.init(text: text, start: 1, duration: 2)], inputSource: GeneratorValues.identity())
        try await store.save(record)
    }
}

private enum GeneratorSyntheticFailure: Error { case transient }
private final class GeneratorPlainLifetime {}

@MainActor
private final class GeneratorWeakJob {
    private weak var object: AnyObject?
    init(_ object: AnyObject?) { self.object = object }
    var isAlive: Bool { object != nil }
}

private actor GeneratorLookupFailure {
    private var failed = false
    func check() throws {
        if !failed { failed = true; throw GeneratorSyntheticFailure.transient }
    }
}

private actor GeneratorSpeechEnvironment {
    private var supported = [Locale(identifier: "en-US")]
    private var shouldFail = false
    func setLocales(_ values: [Locale]) { supported = values }
    func failNextQuery() { shouldFail = true }
    func locales() throws -> [Locale] {
        if shouldFail { shouldFail = false; throw GeneratorSyntheticFailure.transient }
        return supported
    }
}

private actor GeneratorLiveDescriptor {
    private var descriptor: TranscriptEpisodeDescriptor?
    init(_ descriptor: TranscriptEpisodeDescriptor) { self.descriptor = descriptor }
    func set(_ descriptor: TranscriptEpisodeDescriptor?) { self.descriptor = descriptor }
    func get(_ id: TranscriptEpisodeID) -> TranscriptEpisodeDescriptor? { descriptor }
}

private actor GeneratorPause {
    private let onEnter: @Sendable () -> Void
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    init(onEnter: @escaping @Sendable () -> Void) { self.onEnter = onEnter }
    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            onEnter()
        }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor GeneratorEngine: MacSpeechTranscribing {
    private var modelInstalled = true
    private(set) var modelQueries: [Locale] = []
    private var pause: GeneratorPause?
    private var cues = GeneratorValues.cues
    private var fails = false
    private var releasesProgressOnSuccess = false
    private var callbacks: [@Sendable (TranscriptGenerationProgress) -> Void] = []
    private(set) var inputs: [(URL, String)] = []
    private(set) var attempts = 0
    private(set) var sawCancellation = false
    func setModelInstalled(_ installed: Bool) { modelInstalled = installed }
    func languageModelInstalled(for locale: Locale) async -> Bool {
        modelQueries.append(locale)
        return modelInstalled
    }
    func setPause(_ pause: GeneratorPause?) { self.pause = pause }
    func setResult(_ cues: [TranscriptCue], fails: Bool) { self.cues = cues; self.fails = fails }
    func clearProgressOnSuccess() { releasesProgressOnSuccess = true }
    func emit(_ value: TranscriptGenerationProgress, index: Int? = nil) {
        let selected = index ?? callbacks.count - 1
        if callbacks.indices.contains(selected) { callbacks[selected](value) }
    }
    func transcribe(audioFileURL: URL, locale: Locale,
                    progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) async throws -> [TranscriptCue] {
        attempts += 1; inputs.append((audioFileURL, locale.identifier)); callbacks.append(progress)
        let pause = pause
        if let pause { await pause.wait() }
        if Task.isCancelled { sawCancellation = true; throw CancellationError() }
        if fails { throw GeneratorSyntheticFailure.transient }
        if releasesProgressOnSuccess { callbacks.removeAll() }
        return cues
    }
}

private actor GeneratorMemoryFiles: TranscriptFileAccess {
    private let cancelled = Mutex(false)
    private var bytes: [URL: Data] = [:]
    private var pause: GeneratorPause?
    private var afterCommit = false
    nonisolated var cancellationObserved: Bool { cancelled.withLock { $0 } }
    func configure(pause: GeneratorPause, afterCommit: Bool) { self.pause = pause; self.afterCommit = afterCommit }
    func read(_ url: URL) async throws -> Data? { bytes[url] }
    func listJSONFiles(in directory: URL) async throws -> [URL] { Array(bytes.keys) }
    func writeAtomically(_ data: Data, to url: URL) async throws {
        try await withTaskCancellationHandler {
            if let pause, !afterCommit { await pause.wait() }
            try Task.checkCancellation()
            bytes[url] = data
            if let pause, afterCommit { await pause.wait() }
            try Task.checkCancellation()
        } onCancel: {
            self.cancelled.withLock { $0 = true }
        }
    }
}

private actor GeneratorLease {
    private var entryPause: GeneratorPause?
    private(set) var isHeld = false
    private(set) var mutations = 0
    private var mutationWaiters: [CheckedContinuation<Void, Never>] = []
    func setEntryPause(_ pause: GeneratorPause) { entryPause = pause }
    func run(guid: String, operation: @Sendable () async throws -> Void) async throws {
        if let entryPause { await entryPause.wait() }
        try Task.checkCancellation()
        isHeld = true
        defer {
            isHeld = false
            for waiter in mutationWaiters { waiter.resume() }
            mutationWaiters.removeAll()
        }
        try await operation()
    }
    func mutate(onQueued: @Sendable () -> Void) async {
        if isHeld {
            await withCheckedContinuation { continuation in mutationWaiters.append(continuation); onQueued() }
        } else { onQueued() }
        mutations += 1
    }
}
