import os

/// Runs one transcription, inline unless the system grants it time to continue in the background.
@MainActor
final class BackgroundTranscriptJobRunner: TranscriptGenerating {
    @MainActor
    private final class Job {
        let episodeID: TranscriptEpisodeID
        var systemTask: (any TranscriptJobSystemTask)?
        var hasStarted = false
        var isCancelled = false
        var didEnterBackground = false

        init(episodeID: TranscriptEpisodeID) { self.episodeID = episodeID }
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "transcription")
    private let inner: any TranscriptGenerating
    private let scheduler: any TranscriptJobScheduling
    private let title: @MainActor (TranscriptEpisodeDescriptor) -> (title: String, subtitle: String)
    private var job: Job?

    init(inner: any TranscriptGenerating, scheduler: any TranscriptJobScheduling,
         title: @escaping @MainActor (TranscriptEpisodeDescriptor) -> (title: String, subtitle: String)) {
        self.inner = inner
        self.scheduler = scheduler
        self.title = title
    }

    var speechIsAvailable: Bool { inner.speechIsAvailable }
    var activeEpisodeID: TranscriptEpisodeID? { inner.activeEpisodeID }
    var generationProgress: TranscriptGenerationProgress? { inner.generationProgress }
    var transcriptRevision: UInt64 { inner.transcriptRevision }

    func readiness(for episode: TranscriptEpisodeDescriptor) async -> TranscriptGenerationReadiness {
        await inner.readiness(for: episode)
    }

    func transcript(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> Transcript? {
        await inner.transcript(for: id, source: source)
    }

    func generate(_ episode: TranscriptEpisodeDescriptor,
                  progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript {
        try Task.checkCancellation()
        guard job == nil else {
            Self.logger.debug("Transcription request rejected while another job owns the slot")
            throw MacTranscriptGenerationError.notReady(.busy)
        }
        let job = Job(episodeID: episode.id)
        // A scene change or explicit cancel can arrive before the scheduler returns.
        self.job = job
        var succeeded = false
        defer {
            self.job = nil
            finishSystemTask(for: job, success: succeeded)
        }

        let labels = title(episode)
        let accepted = await scheduler.submit(title: labels.title, subtitle: labels.subtitle) { task in
            // The launch handler can make this handle live while the submit call is suspended.
            job.systemTask = task
            if job.isCancelled {
                finishSystemTask(for: job, success: false)
                return
            }
            task.onExpire = { [weak self, weak job] in
                guard let self, let job, self.job === job else { return }
                Self.logger.debug("System transcription task expired")
                self.cancel(job)
            }
        }
        if !accepted {
            finishSystemTask(for: job, success: false)
            // Without a grant, a request that crossed background entry must not fall back to inline work.
            if job.didEnterBackground { cancel(job) }
        }
        try checkCancellation(job)
        if !accepted { Self.logger.debug("System transcription task refused; using inline generation") }

        job.hasStarted = true
        // Stay in the caller's task so its cancellation reaches the inner generator.
        let transcript = try await inner.generate(episode) { [weak self, weak job] value in
            guard let self, let job, self.job === job, !job.isCancelled else { return }
            job.systemTask?.report(fractionCompleted: value.fractionCompleted)
            progress(value)
        }
        try checkCancellation(job)
        succeeded = true
        return transcript
    }

    func cancel(episodeID: TranscriptEpisodeID) {
        if let job, job.episodeID == episodeID {
            cancel(job)
        } else {
            inner.cancel(episodeID: episodeID)
        }
    }

    /// Cancels a pending or running job unless its system task is running.
    func sceneDidEnterBackground() {
        guard let job else { return }
        job.didEnterBackground = true
        guard job.systemTask?.isRunning != true else { return }
        Self.logger.debug("Cancelling transcription on background entry without a running system task")
        cancel(job)
    }

    private func cancel(_ job: Job) {
        guard !job.isCancelled else { return }
        job.isCancelled = true
        if job.hasStarted {
            inner.cancel(episodeID: job.episodeID)
        } else {
            // Latch failure before a late launch can attach, even if submit has not returned.
            finishSystemTask(for: job, success: false)
        }
    }

    private func finishSystemTask(for job: Job, success: Bool) {
        let task = job.systemTask
        job.systemTask = nil
        task?.onExpire = nil
        task?.complete(success: success)
    }

    private func checkCancellation(_ job: Job) throws {
        try Task.checkCancellation()
        if job.isCancelled { throw CancellationError() }
    }
}
