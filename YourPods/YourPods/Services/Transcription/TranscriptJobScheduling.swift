/// One system task that lets a transcription keep running after the listener leaves the app.
@MainActor
protocol TranscriptJobSystemTask: AnyObject {
    /// True while the system is running the task. False before it starts and after it ends.
    var isRunning: Bool { get }
    /// Called at most once, when the system expires the task.
    var onExpire: (@MainActor () -> Void)? { get set }
    func report(fractionCompleted: Double?)
    /// Called exactly once by the owner, whatever way the job ended.
    func complete(success: Bool)
}

@MainActor
protocol TranscriptJobScheduling: AnyObject {
    /// Hands the owner its provisional handle before the system can launch the task, then returns whether
    /// submission was accepted. The owner must complete any handed-off handle, even on refusal.
    func submit(title: String, subtitle: String,
                didPrepare: @MainActor (any TranscriptJobSystemTask) -> Void) async -> Bool
}
