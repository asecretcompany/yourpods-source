import Foundation

/// The iPhone's file first. When the Watch wants an episode, it asks the iPhone first, and the
/// iPhone sends its own downloaded copy when it has one. That is cheaper than a second download, and it works for a
/// protected feed the Watch can't fetch itself. Every other answer, an error, or no answer in time means the Watch
/// downloads the episode itself.
///
/// The pure decisions, shared by the iPhone (which answers) and the Watch (which asks), so YourPodsTests can test them.
/// Foundation only.
enum WatchPhoneTransfer {
    /// Watch → iPhone, `sendMessage` with a reply: `["command", "episodeId", "origin"]`.
    static let requestCommand = "request_episode_file"
    /// Watch → iPhone, durable: stop sending `episodeId`. The Watch is downloading it itself, or no longer wants it.
    static let cancelCommand = "cancel_episode_file"
    /// iPhone → Watch, durable (`transferUserInfo`): the transfer of `episodeId` failed, so the Watch downloads it.
    static let failedCommand = "episode_file_failed"
    /// How long the Watch waits for the iPhone's answer. Long enough for the iPhone app to be launched in the
    /// background to answer.
    static let replyTimeout: TimeInterval = 10

    enum ReplyDecision: Equatable { case awaitPhone, downloadOnWatch }

    /// What the Watch does with the iPhone's answer. `nil` is an error or no answer in time.
    ///
    /// Only `"transferring"` waits. An iPhone build older than this change answers every unknown command
    /// `["status": "ok"]` at once, and it never sends a file (plan Review Focus 1).
    static func decision(forReply reply: [String: Any]?) -> ReplyDecision {
        reply?["status"] as? String == "transferring" ? .awaitPhone : .downloadOnWatch
    }

    /// What the Watch does when its request settles.
    enum SettleAction: Equatable {
        /// The episode's file landed while the request was out: nothing to wait for or download.
        case alreadyHere
        /// Wait for the iPhone's file. If the iPhone reads out of reach, the reachability check decides later, as for
        /// every pending transfer.
        case awaitPhone
        /// Download on the Watch: the iPhone isn't sending its file.
        case downloadOnWatch
    }

    /// Whether the Watch gives up on the iPhone's pending transfers and downloads them itself. Only while
    /// the app is active: watchOS reports the iPhone reachable only while the Watch app is in the foreground (or a
    /// high-priority background state), so a background launch or a lowered wrist reads "unreachable" with the iPhone
    /// right there. The sweep then waits for the app to be active, and for the iPhone to stay out of reach.
    static func sweepsPendingTransfers(appActive: Bool, phoneReachable: Bool) -> Bool {
        appActive && !phoneReachable
    }

    /// How long the reachability check waits before it reads the app's state and the iPhone's reach: the
    /// launch blip reads unreachable for a moment with the iPhone right there, and a burst of callbacks leaves one check.
    static let reachabilitySettleDelay: TimeInterval = 2

    /// What a settled request does with its decision.
    ///
    /// A "transferring" always waits, even when the iPhone reads out of reach as it settles: that is what a lowered
    /// wrist reads, and only the reachability check, with the app active, gives up on the iPhone. The caller asks
    /// for that check. Deciding here instead was a second way a lowered wrist cancelled the iPhone's file.
    ///
    /// - Parameter fileLanded: the episode's file completed while this request was out. Not "completed at some point
    ///   this session": that file may have been deleted since, or never linked to the row the listener tapped.
    static func settleAction(decision: ReplyDecision, fileLanded: Bool) -> SettleAction {
        guard !fileLanded else { return .alreadyHere }
        switch decision {
        case .awaitPhone: return .awaitPhone
        case .downloadOnWatch: return .downloadOnWatch
        }
    }

    /// What a pending transfer does when the Watch would download the episode itself instead.
    enum FallbackAction: Equatable {
        /// Keep waiting for the iPhone's file: the Watch can't download now, and the iPhone may still send it.
        case keepWaiting
        /// Stop waiting and download on the Watch. `sendCancel`: tell the iPhone to stop sending.
        case downloadOnWatch(sendCancel: Bool)
    }

    /// The fallback from a pending transfer.
    ///
    /// - Parameters:
    ///   - phoneStillSending: the iPhone may still send its file (it went out of reach). False when it said its transfer
    ///     failed, or its file arrived but couldn't be kept: there is nothing left to wait for.
    ///   - canDownloadOnWatch: whether a Watch download could start now (the battery). A low battery never ends a wait
    ///     the iPhone may still answer, and never sends the cancel.
    static func fallbackAction(phoneStillSending: Bool, canDownloadOnWatch: Bool) -> FallbackAction {
        if phoneStillSending && !canDownloadOnWatch { return .keepWaiting }
        return .downloadOnWatch(sendCancel: phoneStillSending)
    }

    /// Whether the Watch keeps a file the iPhone sent. Only while something on the Watch still wants the
    /// episode: a pending transfer, a request still out (the file can outrun its "transferring"), a Watch download
    /// running or waiting its turn (the file came first), or a failed attempt. Otherwise the listener cancelled, or
    /// deleted the episode, while the file was on its way, and keeping it would bring the episode back.
    static func keepsArrivingFile(pending: Bool, asking: Bool, downloading: Bool, queued: Bool, failed: Bool) -> Bool {
        pending || asking || downloading || queued || failed
    }

    /// Whether an answer that comes after its request settled (a timeout, an error, a cancel, a queue change) means the
    /// iPhone must be told to stop: a late "transferring" started a transfer nothing on the Watch tracks.
    static func lateAnswerSendsCancel(_ decision: ReplyDecision) -> Bool {
        decision == .awaitPhone
    }

    /// The iPhone's answer to `request_episode_file`. `fileURL` is its completed download of the episode, if any. The
    /// answer carries only a status, never the file's path.
    static func reply(syncEnabled: Bool, fileURL: URL?) -> [String: Any] {
        guard syncEnabled else { return ["status": "disabled"] }
        return ["status": fileURL == nil ? "unavailable" : "transferring"]
    }

    /// An episode the iPhone is sending. It holds what the Watch needs to download the episode itself if the file
    /// never comes. URLs and a title, never a login.
    struct Pending: Codable, Equatable, Sendable {
        /// The enclosure the Watch would download.
        let url: String
        let title: String
        /// `WatchDownloadManager.DownloadOrigin`'s raw value: `"user"` or `"queue"`.
        let origin: String
        /// The episode's feed, whose login answers the host's challenge. Nil when unknown.
        let feedUrl: String?
    }

    /// The Watch's pending transfers in `UserDefaults`: JSON `Data` of `[episodeId: Pending]`.
    static let pendingDefaultsKey = "watch_phone_transfers"

    static func pendingData(_ pending: [String: Pending]) -> Data? {
        try? JSONEncoder().encode(pending)
    }

    /// The pending transfers stored as `pendingData`. Nothing stored, or a blob that doesn't decode, is none pending.
    static func pending(fromDefaultsData data: Data?) -> [String: Pending] {
        guard let data else { return [:] }
        return (try? JSONDecoder().decode([String: Pending].self, from: data)) ?? [:]
    }

    /// The queue-origin transfers whose episode is no longer in the queue, sorted. A queue auto-download follows queue
    /// membership; a listener's download stays until the listener cancels it.
    static func transfersToAbandon(pending: [String: Pending], queueIds: Set<String>) -> [String] {
        pending.filter { $0.value.origin == "queue" && !queueIds.contains($0.key) }.keys.sorted()
    }
}
