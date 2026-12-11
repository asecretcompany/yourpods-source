// YourPods/YourPods/Services/DownloadTransport.swift
import Foundation

/// Which background session a download runs on.
enum DownloadSessionKind: String, Sendable, Codable {
    /// Any network, cellular included.
    case anyNetwork
    /// Non-expensive networks only: iOS starts the task on Wi-Fi, even while the app is suspended.
    case wifiOnly
}

/// A transfer the sessions know about, as the manager needs it at launch.
struct DownloadTransportTask: Sendable, Equatable {
    /// A `DownloadTaskID`, never the session's raw `taskIdentifier`.
    let taskIdentifier: Int
    let context: DownloadTaskSourceContext
    let session: DownloadSessionKind
    let bytesReceived: Int64
    let bytesExpected: Int64
}

/// The manager's handle on one transfer: the session's own `taskIdentifier` with the session folded in.
///
/// `URLSessionTask.taskIdentifier` is unique only within its session, and each session counts from 1.
/// Keying `backgroundTokens` and `retiredBackgroundTasks` on the raw number would let a retired
/// any-network task 1 silence wifi task 1. An identifier made here is unique across both sessions and
/// still an `Int`, so every `DownloadTransport` signature keeps the shape the contract gave it.
enum DownloadTaskID {
    /// Above any identifier a session hands out in practice (they count up from 1).
    private static let wifiOnlyTag = 1 << 32

    static func make(taskIdentifier: Int, session: DownloadSessionKind) -> Int {
        switch session {
        case .anyNetwork: taskIdentifier
        case .wifiOnly: taskIdentifier | wifiOnlyTag
        }
    }

    static func session(of identifier: Int) -> DownloadSessionKind {
        identifier & wifiOnlyTag == 0 ? .anyNetwork : .wifiOnly
    }

    /// The number the `URLSession` itself knows the task by.
    static func sessionTaskIdentifier(of identifier: Int) -> Int {
        identifier & (wifiOnlyTag - 1)
    }
}

extension DownloadRecord {
    /// The session this download belongs to.
    var sessionKind: DownloadSessionKind { cellularAllowed ? .anyNetwork : .wifiOnly }
}

/// The two background sessions behind `DownloadManager`, as a seam tests can fake.
/// A task's `taskDescription` is its JSON `DownloadTaskSourceContext`, which the OS keeps across
/// relaunches (a bare GUID from an older build still decodes).
@MainActor
protocol DownloadTransport: AnyObject {
    /// Creates and starts a download task; returns its `DownloadTaskID`.
    func start(context: DownloadTaskSourceContext, url: URL, session: DownloadSessionKind) throws -> Int
    /// Creates and starts a task from saved partial data; returns its `DownloadTaskID`.
    func resume(context: DownloadTaskSourceContext, resumeData: Data, session: DownloadSessionKind) throws -> Int
    /// Cancels the task, returning resume data when the server allows a range request.
    func cancelProducingResumeData(taskIdentifier: Int) async -> Data?
    func cancel(taskIdentifier: Int)
    func allTasks() async -> [DownloadTransportTask]
}

/// The real transport: two background `URLSession`s sharing one delegate, the manager, on the main queue.
/// Sharing the delegate is what keeps the delegate methods' existing `MainActor.assumeIsolated` calls
/// covering both sessions, with no new ones.
@MainActor
final class URLSessionDownloadTransport: DownloadTransport {
    private let anyNetworkSession: URLSession
    private let wifiOnlySession: URLSession

    /// - Parameter ephemeral: tests (a manager with its own directory) get ephemeral sessions.
    init(delegate: URLSessionDownloadDelegate, ephemeral: Bool) {
        func makeSession(identifier: String, wifiOnly: Bool) -> URLSession {
            let config = ephemeral
                ? URLSessionConfiguration.ephemeral
                : URLSessionConfiguration.background(withIdentifier: identifier)
            config.sessionSendsLaunchEvents = true
            config.isDiscretionary = false
            // A background session cannot carry headers set at the *task* level (see the note at the top
            // of DownloadManager.swift), but the configuration's own headers ride along on every task it
            // runs. Episode downloads go to podcast hosts, so this is the frozen string.
            config.httpAdditionalHeaders = ["User-Agent": HTTPUserAgent.thirdParty]
            if wifiOnly { config.allowsExpensiveNetworkAccess = false }
            return URLSession(configuration: config, delegate: delegate, delegateQueue: .main)
        }
        anyNetworkSession = makeSession(identifier: DownloadManager.backgroundSessionIdentifier, wifiOnly: false)
        wifiOnlySession = makeSession(identifier: DownloadManager.wifiOnlySessionIdentifier, wifiOnly: true)
    }

    private func session(for kind: DownloadSessionKind) -> URLSession {
        switch kind {
        case .anyNetwork: anyNetworkSession
        case .wifiOnly: wifiOnlySession
        }
    }

    func start(context: DownloadTaskSourceContext, url: URL, session kind: DownloadSessionKind) throws -> Int {
        let description = try context.taskDescription()   // before the task exists: a throw leaves nothing behind
        let task = session(for: kind).downloadTask(with: url)
        task.taskDescription = description
        task.resume()
        return DownloadTaskID.make(taskIdentifier: task.taskIdentifier, session: kind)
    }

    func resume(context: DownloadTaskSourceContext, resumeData: Data, session kind: DownloadSessionKind) throws -> Int {
        let description = try context.taskDescription()
        let task = session(for: kind).downloadTask(withResumeData: resumeData)
        task.taskDescription = description
        task.resume()
        return DownloadTaskID.make(taskIdentifier: task.taskIdentifier, session: kind)
    }

    func cancelProducingResumeData(taskIdentifier: Int) async -> Data? {
        let raw = DownloadTaskID.sessionTaskIdentifier(of: taskIdentifier)
        let urlSession = session(for: DownloadTaskID.session(of: taskIdentifier))
        for task in await urlSession.allTasks where task.taskIdentifier == raw {
            if let download = task as? URLSessionDownloadTask {
                return await download.cancelByProducingResumeData()
            }
            task.cancel()
            return nil
        }
        return nil
    }

    func cancel(taskIdentifier: Int) {
        let raw = DownloadTaskID.sessionTaskIdentifier(of: taskIdentifier)
        let urlSession = session(for: DownloadTaskID.session(of: taskIdentifier))
        Task {
            for task in await urlSession.allTasks where task.taskIdentifier == raw { task.cancel() }
        }
    }

    func allTasks() async -> [DownloadTransportTask] {
        var result: [DownloadTransportTask] = []
        for kind in [DownloadSessionKind.anyNetwork, .wifiOnly] {
            for task in await session(for: kind).allTasks {
                guard task.state == .running || task.state == .suspended,
                      let description = task.taskDescription,
                      let context = try? DownloadTaskSourceContext.decodeTaskDescription(description) else { continue }
                result.append(DownloadTransportTask(
                    taskIdentifier: DownloadTaskID.make(taskIdentifier: task.taskIdentifier, session: kind),
                    context: context, session: kind,
                    bytesReceived: task.countOfBytesReceived, bytesExpected: task.countOfBytesExpectedToReceive))
            }
        }
        return result
    }
}
