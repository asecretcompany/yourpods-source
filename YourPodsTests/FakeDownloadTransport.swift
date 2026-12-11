// YourPodsTests/FakeDownloadTransport.swift
import XCTest
@testable import YourPods

/// Stands in for the two background sessions.
///
/// Identifiers are numbered **per session, from 1**, the way `URLSession` numbers its tasks, and then
/// built with `DownloadTaskID.make`. A fake that counted up across both sessions would keep every test
/// green while production confused wifi task 1 with any-network task 1.
@MainActor
final class FakeDownloadTransport: DownloadTransport {
    struct Started: Equatable {
        let taskIdentifier: Int
        let context: DownloadTaskSourceContext
        let url: URL
        let session: DownloadSessionKind
    }
    struct Resumed: Equatable {
        let taskIdentifier: Int
        let context: DownloadTaskSourceContext
        let data: Data
        let session: DownloadSessionKind
    }

    var started: [Started] = []
    var resumed: [Resumed] = []
    var cancelled: [Int] = []
    var cancelledProducingData: [Int] = []
    /// What `cancelProducingResumeData` hands back, by episode GUID.
    var resumeDataToReturn: [String: Data] = [:]
    /// What `allTasks` reports.
    var tasks: [DownloadTransportTask] = []
    /// Makes `start` throw, as a task description that won't encode would.
    var startError: Error?
    /// Observe durable state at the exact transport-start boundary.
    var willStart: (@MainActor (DownloadTaskSourceContext) throws -> Void)?
    /// Runs inside `cancelProducingResumeData`, before it returns: where URLSession delivers the
    /// cancellation callback.
    var whileCancellingForResumeData: (@MainActor (Int) -> Void)?
    /// Runs inside `cancel(taskIdentifier:)`, after the call is recorded: where URLSession can deliver the
    /// cancellation callback for a plain cancel.
    var whileCancelling: (@MainActor (Int) -> Void)?

    private var contexts: [Int: DownloadTaskSourceContext] = [:]
    private var lastRawIdentifier: [DownloadSessionKind: Int] = [:]

    /// Makes the next task started on `session` carry `raw` as its session-local number, so a test can line a
    /// fake task up with a real `URLSessionTask` and send that task's callbacks through the delegate methods.
    func numberNextTask(_ raw: Int, on session: DownloadSessionKind) { lastRawIdentifier[session] = raw - 1 }

    private func issueIdentifier(for context: DownloadTaskSourceContext, session: DownloadSessionKind) -> Int {
        let raw = (lastRawIdentifier[session] ?? 0) + 1
        lastRawIdentifier[session] = raw
        let identifier = DownloadTaskID.make(taskIdentifier: raw, session: session)
        contexts[identifier] = context
        return identifier
    }

    func start(context: DownloadTaskSourceContext, url: URL, session: DownloadSessionKind) throws -> Int {
        if let startError { throw startError }
        try willStart?(context)
        let identifier = issueIdentifier(for: context, session: session)
        started.append(Started(taskIdentifier: identifier, context: context, url: url, session: session))
        return identifier
    }

    func resume(context: DownloadTaskSourceContext, resumeData: Data, session: DownloadSessionKind) throws -> Int {
        if let startError { throw startError }
        let identifier = issueIdentifier(for: context, session: session)
        resumed.append(Resumed(taskIdentifier: identifier, context: context, data: resumeData, session: session))
        return identifier
    }

    func cancelProducingResumeData(taskIdentifier: Int) async -> Data? {
        cancelledProducingData.append(taskIdentifier)
        whileCancellingForResumeData?(taskIdentifier)
        return contexts[taskIdentifier].flatMap { resumeDataToReturn[$0.guid] }
    }

    func cancel(taskIdentifier: Int) {
        cancelled.append(taskIdentifier)
        whileCancelling?(taskIdentifier)
    }

    /// Holds `allTasks()` until opened: a launch whose rehydration has not finished.
    var allTasksGate: DownloadTestGate?
    /// Signals actual enumeration entry before the optional startup gate.
    var willEnumerate: (@MainActor () -> Void)?

    func allTasks() async -> [DownloadTransportTask] {
        willEnumerate?()
        await allTasksGate?.wait()
        return tasks
    }

    /// The newest task started for `guid`. A manager starts its transfers only once it is ready, so a
    /// test reads this after `waitForSettledOperations()`, never straight after `download(_:)`.
    func lastStart(of guid: String, file: StaticString = #filePath, line: UInt = #line) throws -> Started {
        try XCTUnwrap(started.last { $0.context.guid == guid },
                      "no transport task was started for \(guid)", file: file, line: line)
    }
}

/// A finished-download temp file, as URLSession would hand the delegate.
enum DownloadTestFiles {
    /// Big enough to be a plausible episode; moved into the manager's staging area by `handleTaskFinished`.
    static func episodeFile(bytes: Int = 16 * 1024) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dm-src-\(UUID().uuidString).tmp")
        try Data(repeating: 0x42, count: bytes).write(to: url)
        return url
    }
}
