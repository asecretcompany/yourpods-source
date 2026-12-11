import Observation
import XCTest
@testable import YourPods

@MainActor
final class BackgroundTranscriptJobRunnerTests: XCTestCase {
    func test_refusedSubmit_runsInline_andSceneBackgroundCancels() async {
        let f = Fixture(task: nil)
        let job = f.start()
        await transcriptPoll("inline job running") { f.inner.gate.arrived }
        XCTAssertEqual(f.scheduler.submissions.count, 1)
        f.runner.sceneDidEnterBackground()
        f.inner.gate.open()
        let outcome = await job.result
        XCTAssertTrue(outcome.failed(with: CancellationError.self))
        XCTAssertEqual(f.inner.cancelled, [f.episode.id])
        XCTAssertFalse(f.inner.committed)
    }

    func test_refusedSubmit_canFinishInlineInTheForeground() async throws {
        let f = Fixture(task: nil)
        f.inner.gate.open()
        let transcript = try await f.start().value
        XCTAssertEqual(transcript.items.map(\.text), ["Transcript"])
        XCTAssertEqual(f.scheduler.submissions.count, 1)
    }

    func test_expiry_cancelsTheJob_andCompletesOnceWithFailure() async {
        let task = FakeJobSystemTask()
        let f = Fixture(task: task)
        let job = f.start()
        await transcriptPoll("job running") { f.inner.gate.arrived }
        let expire = task.onExpire
        XCTAssertNotNil(expire)
        expire?()
        expire?()
        f.inner.gate.open()
        let outcome = await job.result
        XCTAssertTrue(outcome.failed(with: CancellationError.self))
        XCTAssertEqual(f.inner.cancelled, [f.episode.id])
        XCTAssertFalse(f.inner.committed)
        XCTAssertEqual(task.completions, [false])
        XCTAssertNil(task.onExpire)
    }

    func test_runningSystemTask_survivesTheBackground_reportsProgress_andCompletesOnce() async throws {
        let task = FakeJobSystemTask()
        let f = Fixture(task: task)
        var progress: [Double?] = []
        let job = f.start { progress.append($0.fractionCompleted) }
        await transcriptPoll("job running") { f.inner.gate.arrived }
        f.runner.sceneDidEnterBackground()
        XCTAssertTrue(task.completions.isEmpty)
        f.inner.gate.open()
        let transcript = try await job.value
        XCTAssertEqual(transcript.items.map(\.text), ["Transcript"])
        XCTAssertTrue(f.inner.cancelled.isEmpty)
        XCTAssertTrue(f.inner.committed)
        XCTAssertEqual(progress, [0.25, 0.5])
        XCTAssertEqual(task.fractions, [0.25, 0.5])
        XCTAssertEqual(task.completions, [true])
        XCTAssertEqual(f.scheduler.submissions.map(\.title), ["Transcribing Episode"])
        XCTAssertEqual(f.scheduler.submissions.map(\.subtitle), [f.episode.episodeTitle])
    }

    func test_everyOtherEnding_completesExactlyOnce() async {
        for ending in [Ending.innerFailure, .callerCancellation, .background, .explicitCancellation] {
            let task = FakeJobSystemTask()
            task.isRunning = ending != .background
            let f = Fixture(task: task)
            if ending == .innerFailure { f.inner.failure = SyntheticFailure.failed }
            let job = f.start()
            await transcriptPoll("job running: \(ending)") { f.inner.gate.arrived }
            f.end(job, with: ending)
            f.inner.gate.open()
            let result = await job.result
            if ending == .innerFailure {
                XCTAssertTrue(result.failed(with: SyntheticFailure.self))
            } else {
                XCTAssertTrue(result.failed(with: CancellationError.self), "\(ending)")
            }
            XCTAssertEqual(task.completions, [false], "\(ending)")
            XCTAssertFalse(f.inner.committed, "\(ending)")
        }
    }

    func test_sceneBackground_usesLiveGrantStateBeforeSubmitReturns() async {
        for grantFirst in [true, false] {
            let task = FakeJobSystemTask()
            task.isRunning = false
            let f = Fixture(task: task)
            let submit = TranscriptTestGate()
            f.scheduler.submitGate = submit
            let job = f.start()
            defer { submit.open(); f.inner.gate.open() }
            guard await transcriptPoll("submit is suspended", { submit.arrived }) else { continue }

            if grantFirst { task.deliverGrant() }
            f.runner.sceneDidEnterBackground()
            if !grantFirst {
                task.deliverGrant()
                XCTAssertEqual(task.lateGrantCompletions, [false], "Retire late delivery even while submit is suspended")
                XCTAssertFalse(task.isRunning)
            }
            XCTAssertTrue(f.inner.started.isEmpty, "Analysis cannot start until submission resolves")
            submit.open()
            f.inner.gate.open()
            let result = await job.result
            if grantFirst {
                XCTAssertEqual((try? result.get())?.items.map(\.text), ["Transcript"], "A live grant must survive background entry")
            } else {
                XCTAssertTrue(result.failed(with: CancellationError.self))
            }
            XCTAssertEqual(f.inner.started, grantFirst ? [f.episode.id] : [])
            XCTAssertEqual(f.inner.committed, grantFirst)
            XCTAssertTrue(f.inner.cancelled.isEmpty, "No cancellation should reach the inner generator in either ordering")
            XCTAssertEqual(task.completions, [grantFirst])
        }
    }

    func test_expiryBeforeSubmitReturns_retiresTheGrantWithoutStartingAnalysis() async {
        let task = FakeJobSystemTask()
        task.isRunning = false
        let f = Fixture(task: task)
        let submit = TranscriptTestGate()
        f.scheduler.submitGate = submit
        let job = f.start()
        defer { submit.open(); f.inner.gate.open() }
        guard await transcriptPoll("submit is suspended", { submit.arrived }) else { return }
        task.deliverGrant()
        let expire = task.onExpire
        XCTAssertNotNil(expire, "Arm the owner before the system can deliver and expire the grant")
        expire?()
        expire?()
        XCTAssertEqual(task.completions, [false])
        submit.open()
        f.inner.gate.open()
        let result = await job.result
        XCTAssertTrue(result.failed(with: CancellationError.self))
        XCTAssertTrue(f.inner.started.isEmpty)
        XCTAssertTrue(f.inner.cancelled.isEmpty)
        XCTAssertEqual(task.completions, [false])
        XCTAssertNil(task.onExpire)
    }

    func test_cancellingWhileSubmitIsSuspended_neverStartsAnalysis_completesOnlyTheOwnedHandle() async {
        let rows: [(ending: Ending, prepared: Bool)] = [
            (.background, true), (.explicitCancellation, true), (.callerCancellation, true), (.background, false)
        ]
        for (ending, prepared) in rows {
            let task = FakeJobSystemTask()
            task.isRunning = false
            let f = Fixture(task: prepared ? task : nil)
            let submit = TranscriptTestGate()
            f.scheduler.submitGate = submit
            let job = f.start()
            await transcriptPoll("submit or unexpected analysis: \(ending)") {
                submit.arrived || f.inner.gate.arrived
            }
            XCTAssertTrue(submit.arrived, "\(ending)")
            XCTAssertTrue(f.inner.started.isEmpty, "\(ending)")
            f.end(job, with: ending)
            XCTAssertEqual(task.completions, prepared && ending != .callerCancellation ? [false] : [], "\(ending)")
            submit.open()
            f.inner.gate.open()
            let result = await job.result
            XCTAssertTrue(result.failed(with: CancellationError.self), "\(ending)")
            XCTAssertTrue(f.inner.started.isEmpty, "\(ending)")
            XCTAssertTrue(f.inner.cancelled.isEmpty, "Do not cancel analysis that was never started")
            XCTAssertEqual(task.completions, prepared ? [false] : [], "\(ending)")
        }
    }

    func test_refusalAfterPreparingAHandle_retiresIt_andCannotStartInlineAfterBackgroundEntry() async {
        for backgrounded in [false, true] {
            let task = FakeJobSystemTask()
            task.isRunning = false
            let f = Fixture(task: task)
            let submit = TranscriptTestGate()
            f.scheduler.submitGate = submit
            f.scheduler.refusesAfterPreparing = true
            let job = f.start()
            defer { submit.open(); f.inner.gate.open() }
            guard await transcriptPoll("submit is suspended", { submit.arrived }) else { continue }
            if backgrounded {
                task.deliverGrant()
                f.runner.sceneDidEnterBackground()
                XCTAssertTrue(task.completions.isEmpty, "The grant is live until submission refuses it")
            }
            submit.open()
            f.inner.gate.open()
            let result = await job.result
            if backgrounded {
                XCTAssertTrue(result.failed(with: CancellationError.self))
            } else {
                XCTAssertEqual((try? result.get())?.items.map(\.text), ["Transcript"])
            }
            XCTAssertEqual(f.inner.started, backgrounded ? [] : [f.episode.id])
            XCTAssertTrue(task.fractions.isEmpty)
            XCTAssertEqual(task.completions, [false])
            XCTAssertNil(task.onExpire)
        }
    }

    func test_duplicateRequest_doesNotSubmitOrCompleteAnotherHandle() async throws {
        for pending in [true, false] {
            let owned = FakeJobSystemTask(), unowned = FakeJobSystemTask()
            let f = Fixture(task: owned)
            let submit = TranscriptTestGate()
            if pending { f.scheduler.submitGate = submit } else { submit.open() }
            let first = f.start()
            await transcriptPoll("first request suspended") { submit.arrived || f.inner.gate.arrived }
            f.scheduler.next = unowned
            var duplicate: Result<Transcript, any Error>?
            let second = Task { duplicate = await f.start().result }
            let rejected = await transcriptPoll("duplicate rejected while the first request owns the slot") {
                duplicate != nil || (pending && submit.arrived && f.inner.gate.arrived)
            }
            switch duplicate {
            case .some(.failure(let error)):
                XCTAssertEqual(error as? MacTranscriptGenerationError, .notReady(.busy))
            case .some(.success):
                XCTFail("The second caller must not start analysis")
            case nil:
                if rejected { XCTFail("The duplicate entered analysis while the first submit was suspended") }
            }
            XCTAssertEqual(f.scheduler.submissions.count, 1)
            XCTAssertTrue(owned.completions.isEmpty)
            submit.open()
            f.inner.gate.open()
            await second.value
            _ = try await first.value
            XCTAssertEqual(f.inner.started, [f.episode.id])
            XCTAssertEqual(owned.completions, [true])
            XCTAssertTrue(unowned.completions.isEmpty)
        }
    }

    func test_staleCallbacks_cannotCancelOrReportProgressForTheNextAttemptOfTheSameEpisode() async throws {
        let firstTask = FakeJobSystemTask()
        let f = Fixture(task: firstTask)
        var firstProgress: [Double?] = []
        let first = f.start { firstProgress.append($0.fractionCompleted) }
        await transcriptPoll("first attempt running") { f.inner.gate.arrived }
        let staleExpiry = firstTask.onExpire
        XCTAssertNotNil(staleExpiry)
        let staleProgress = try XCTUnwrap(f.inner.progressCallback)
        f.inner.gate.open()
        _ = try await first.value

        let secondTask = FakeJobSystemTask()
        f.scheduler.next = secondTask
        f.inner.gate = TranscriptTestGate()
        let second = f.start()
        await transcriptPoll("retry running") { f.inner.gate.arrived }
        staleExpiry?()
        staleProgress(.init(phase: .transcribing, fractionCompleted: 0.99))
        f.runner.cancel(episodeID: .init(feedURL: f.episode.id.feedURL, guid: "other"))
        f.inner.gate.open()
        _ = try await second.value

        XCTAssertFalse(f.inner.cancelled.contains(f.episode.id))
        XCTAssertEqual(firstProgress, [0.25, 0.5])
        XCTAssertEqual(firstTask.fractions, [0.25, 0.5])
        XCTAssertEqual(secondTask.fractions, [0.25, 0.5])
        XCTAssertEqual(firstTask.completions, [true])
        XCTAssertEqual(secondTask.completions, [true])
    }

    func test_theRunner_forwardsTheGeneratorsStateAndObservation() async {
        let f = Fixture(task: nil)
        let changed = expectation(description: "inner progress invalidates readers of the runner")
        withObservationTracking { _ = f.runner.generationProgress } onChange: { changed.fulfill() }

        f.inner.speechIsAvailable = false
        f.inner.activeEpisodeID = f.episode.id
        f.inner.generationProgress = .init(phase: .transcribing, fractionCompleted: 0.75)
        f.inner.transcriptRevision = 42
        await fulfillment(of: [changed], timeout: 1)
        XCTAssertFalse(f.runner.speechIsAvailable)
        XCTAssertEqual(f.runner.activeEpisodeID, f.episode.id)
        XCTAssertEqual(f.runner.generationProgress?.fractionCompleted, 0.75)
        XCTAssertEqual(f.runner.transcriptRevision, 42)
        let readiness = await f.runner.readiness(for: f.episode)
        XCTAssertEqual(readiness, .downloadSourceConflict)
        let transcript = await f.runner.transcript(for: f.episode.id, source: .publisher)
        XCTAssertEqual(transcript?.items.map(\.text), ["Transcript"])
        f.runner.cancel(episodeID: f.episode.id)
        XCTAssertEqual(f.inner.cancelled, [f.episode.id])
    }
}

@MainActor
final class FakeJobSystemTask: TranscriptJobSystemTask {
    var isRunning = true
    var onExpire: (@MainActor () -> Void)?
    private(set) var fractions: [Double?] = []
    private(set) var completions: [Bool] = []
    private(set) var lateGrantCompletions: [Bool] = []
    func deliverGrant() {
        if let completion = completions.last {
            lateGrantCompletions.append(completion)
        } else {
            isRunning = true
        }
    }
    func report(fractionCompleted: Double?) { fractions.append(fractionCompleted) }
    func complete(success: Bool) {
        completions.append(success)
        isRunning = false
    }
}

@MainActor
final class FakeJobScheduler: TranscriptJobScheduling {
    var next: FakeJobSystemTask?
    var submitGate: TranscriptTestGate?
    var refusesAfterPreparing = false
    private(set) var submissions: [(title: String, subtitle: String)] = []
    init(next: FakeJobSystemTask? = nil) { self.next = next }
    func submit(title: String, subtitle: String,
                didPrepare: @MainActor (any TranscriptJobSystemTask) -> Void) async -> Bool {
        submissions.append((title, subtitle))
        let task = next
        if let task { didPrepare(task) }
        if submissions.count == 1 { await submitGate?.hold() }
        return task != nil && !refusesAfterPreparing
    }
}

@Observable @MainActor
final class RunnerInner: TranscriptGenerating {
    var gate = TranscriptTestGate()
    var speechIsAvailable = true
    var activeEpisodeID: TranscriptEpisodeID?
    var generationProgress: TranscriptGenerationProgress?
    var transcriptRevision: UInt64 = 0
    var failure: (any Error)?
    private(set) var progressCallback: (@MainActor (TranscriptGenerationProgress) -> Void)?
    private(set) var started: [TranscriptEpisodeID] = []
    private(set) var cancelled: [TranscriptEpisodeID] = []
    private(set) var committed = false

    private let sample = Transcript(items: [.init(text: "Transcript", start: 0, duration: 1)], type: "text/plain")
    func readiness(for episode: TranscriptEpisodeDescriptor) async -> TranscriptGenerationReadiness { .downloadSourceConflict }
    func transcript(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> Transcript? {
        id == activeEpisodeID && source == .publisher ? sample : nil
    }

    func generate(_ episode: TranscriptEpisodeDescriptor,
                  progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript {
        started.append(episode.id)
        progressCallback = progress
        for fraction in [0.25, 0.5] { progress(.init(phase: .transcribing, fractionCompleted: fraction)) }
        if !gate.arrived { await gate.hold() }
        try Task.checkCancellation()
        if cancelled.contains(episode.id) { throw CancellationError() }
        if let failure { throw failure }
        committed = true
        return sample
    }

    func cancel(episodeID: TranscriptEpisodeID) { cancelled.append(episodeID) }
}

private enum Ending { case innerFailure, callerCancellation, background, explicitCancellation }
private enum SyntheticFailure: Error { case failed }

@MainActor
private final class Fixture {
    let inner = RunnerInner()
    let scheduler: FakeJobScheduler
    let runner: BackgroundTranscriptJobRunner
    let episode = TranscriptEpisodeDescriptor(
        id: .init(feedURL: "https://one.example/feed", guid: "episode"),
        episodeTitle: "Episode", podcastTitle: "Podcast", feedLanguage: "en",
        audioURL: "https://one.example/audio.mp3", transcriptURL: nil, transcriptType: nil,
        durationSeconds: 60, publishedAt: nil, artworkURL: nil)

    init(task: FakeJobSystemTask?) {
        scheduler = FakeJobScheduler(next: task)
        runner = BackgroundTranscriptJobRunner(inner: inner, scheduler: scheduler,
            title: { ("Transcribing Episode", $0.episodeTitle) })
    }

    func start(progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void = { _ in })
        -> Task<Transcript, any Error> {
        Task { try await runner.generate(episode, progress: progress) }
    }

    func end(_ job: Task<Transcript, any Error>, with ending: Ending) {
        switch ending {
        case .innerFailure: break
        case .callerCancellation: job.cancel()
        case .background: runner.sceneDidEnterBackground()
        case .explicitCancellation: runner.cancel(episodeID: episode.id)
        }
    }
}

private extension Result {
    func failed<E: Error>(with type: E.Type) -> Bool {
        if case .failure(let error) = self { return error is E }
        return false
    }
}
