#if os(iOS)
import BackgroundTasks
import os

/// Adapts the system's continued-processing task to the single transcription job that requested it.
@available(iOS 26, *)
@MainActor
final class ContinuedProcessingScheduler: TranscriptJobScheduling {
    static let identifierPrefix = "com.asecretcompany.yourpods.transcribe."
    private static let logger = Logger(subsystem: "com.yourpods", category: "transcription")
    /// Every per-job identifier registered with BGTaskScheduler stays here and stays registered: nothing releases either, so
    /// both grow only with the number of jobs started in one process lifetime.
    private static var registered = Set<String>()

    func submit(title: String, subtitle: String,
                didPrepare: @MainActor (any TranscriptJobSystemTask) -> Void) async -> Bool {
        let identifier = Self.identifierPrefix + UUID().uuidString
        guard Self.registered.insert(identifier).inserted else {
            Self.logger.error("Refusing to register a duplicate transcription task identifier")
            return false
        }

        let handle = Handle()
        // The registration can outlive the job. Retain the handle only until delivery or refusal.
        var pending: Handle? = handle
        let delivered = NSHashTable<BGTask>(options: [.weakMemory, .objectPointerPersonality])
        guard BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main, launchHandler: { task in
            guard !delivered.contains(task) else {
                Self.logger.debug("Ignoring duplicate delivery of a transcription system task")
                return
            }
            delivered.add(task)
            guard let handle = pending else {
                Self.logger.debug("Completing transcription system delivery without a pending handle")
                task.setTaskCompleted(success: false)
                return
            }
            pending = nil
            handle.attach(task)
        }) else {
            Self.logger.error("Transcription task identifier is not permitted")
            return false
        }

        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
        request.strategy = .fail
        didPrepare(handle)
        do {
            if #available(iOS 27, *) {
                try await BGTaskScheduler.shared.submitTaskRequest(request)
            } else {
                try BGTaskScheduler.shared.submit(request)
            }
        } catch {
            let refusal = error as NSError
            Self.logger.notice("System refused transcription task: \(refusal.domain, privacy: .public) code=\(refusal.code)")
            pending = nil
            return false
        }
        return true
    }

    @MainActor
    private final class Handle: TranscriptJobSystemTask {
        private var task: BGContinuedProcessingTask?
        private var completion: Bool?
        private var units: Int64 = 0
        var isRunning: Bool { task != nil }
        var onExpire: (@MainActor () -> Void)?

        func attach(_ delivered: BGTask) {
            guard let task = delivered as? BGContinuedProcessingTask else {
                ContinuedProcessingScheduler.logger.error("Unexpected task type delivered for transcription")
                delivered.setTaskCompleted(success: false)
                return
            }
            if let completion {
                task.setTaskCompleted(success: completion)
                return
            }
            self.task = task
            task.expirationHandler = { @Sendable [weak self] in
                performOnMainActor { [weak self] in self?.expire() }
            }
            self.task?.progress.totalUnitCount = 100
            self.task?.progress.completedUnitCount = units
        }

        func report(fractionCompleted: Double?) {
            if let fractionCompleted, fractionCompleted.isFinite, completion == nil {
                units = Int64(min(1, max(0, fractionCompleted)) * 100)
                task?.progress.completedUnitCount = units
            }
        }

        func complete(success: Bool) {
            guard completion == nil else { return }
            completion = success
            let finishedTask = task
            task = nil
            finishedTask?.expirationHandler = nil
            finishedTask?.setTaskCompleted(success: success)
        }

        private func expire() {
            guard completion == nil else { return }
            // The owner installs the callback before submission, including the async path.
            let callback = onExpire
            onExpire = nil
            callback?()
            complete(success: false)
        }
    }
}
#endif
