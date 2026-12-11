import Foundation

/// What this device has already told the user about Ultra (ported from the web's `ultraSeen`).
/// Per device and per account: kept in `UserDefaults` by `UltraStore`, never synced.
struct UltraSeenRecord: Codable, Equatable, Sendable {
    /// Request ids this device has announced, or has decided never to announce. Newest first.
    var announced: [String]
    /// Ids of ready requests whose episode sheet has been opened on this device. Newest first.
    var opened: [String]
    /// The start of the allowance period whose "paused" notice has been shown, in whole seconds.
    var pausedPeriod: Date?
}

/// What to announce after a requests read, and the record to keep.
struct UltraNoticePlan: Equatable {
    /// Newly ready, to announce: one notice for one, one collapsed notice for several.
    var ready: [UltraRequest]
    /// Requests that failed, to announce with their reason: unlocked by hand or from a followed podcast, since only the listener's Try again retries either (the web from 2026.10.395).
    var failed: [UltraRequest]
    /// The "automatic processing is paused" notice is due.
    var paused: Bool
    /// The record to keep. Equal to the `seen` it came from when nothing changed.
    var next: UltraSeenRecord
}

/// One notice on the banner (`UltraNoticeBanner` draws it). `seq` is stamped by `UltraStore` when it queues the notice (`stamped(_:)`), so every
/// queue entry has its own `id` and compares unequal to another of the same shape: `.task(id: head.id)` restarts for each head, and
/// `expireNotice` drops the notice it was started for, never a later twin. The pure planner emits `seq` 0.
enum UltraNotice: Equatable, Sendable, Identifiable {
    case ready(UltraRequest, seq: Int = 0)
    case readyMany(count: Int, seq: Int = 0)
    case failed(UltraRequest, seq: Int = 0)
    case paused(refillAt: Date?, seq: Int = 0)

    /// Unique per queue entry. `ready` and `readyMany` share a prefix, so merging a ready into a queued one keeps the entry's id.
    var id: String {
        switch self {
        case .ready(_, let seq), .readyMany(_, let seq): return "ready-\(seq)"
        case .failed(let request, let seq): return "failed-\(request.id)-\(seq)"
        case .paused(_, let seq): return "paused-\(seq)"
        }
    }

    var seq: Int {
        switch self {
        case .ready(_, let seq), .readyMany(_, let seq), .failed(_, let seq), .paused(_, let seq): return seq
        }
    }

    /// Whether the banner offers Open: a ready result and a failure have somewhere to go (a failure's card offers Try again); a pause is told and dismissed.
    var opensThePage: Bool {
        switch self {
        case .ready, .readyMany, .failed: return true
        case .paused: return false
        }
    }

    /// The request Open hands to the page: the one a ready or failed notice names. Nil for a collapsed notice, which opens the page alone, and for a pause.
    var requestIDToOpen: String? {
        switch self {
        case .ready(let request, _), .failed(let request, _): return request.id
        case .readyMany, .paused: return nil
        }
    }

    /// The same notice with its queue sequence number set.
    func stamped(_ seq: Int) -> UltraNotice {
        switch self {
        case .ready(let request, _): return .ready(request, seq: seq)
        case .readyMany(let count, _): return .readyMany(count: count, seq: seq)
        case .failed(let request, _): return .failed(request, seq: seq)
        case .paused(let refillAt, _): return .paused(refillAt: refillAt, seq: seq)
        }
    }
}

/// The seen record's rules: pure functions of their arguments.
enum UltraSeen {
    /// The record never holds more ids than this. The requests list holds at most 200, so no id still listed can be forgotten.
    static let cap = 400

    /// The request's guid key, then its audio key when it has an enclosure URL, each under the request's own feed key.
    /// Empty when the feed URL has no feed key.
    static func requestKeys(_ request: UltraRequest) -> [UltraEpisodeKey] {
        guard let feedKey = UltraFeedKey.key(request.feedUrl) else { return [] }
        var keys = [UltraEpisodeKey.guid(feedKey: feedKey, guid: request.guid)]
        if let enclosure = request.enclosureUrl, !enclosure.isEmpty { keys.append(.audio(feedKey: feedKey, url: enclosure)) }
        return keys
    }

    /// Decides what to announce after a requests read.
    ///
    /// A `nil` `seen` is a device (or an account) with no record: everything already settled is old news, recorded and not announced.
    /// Otherwise a request is announced the first time it is seen `ready` or `failed` (a followed podcast's failure too); never for an
    /// episode whose sheet is open, where the card already says so. A pause is announced once per allowance period.
    static func plan(seen: UltraSeenRecord?, requests: [UltraRequest], follows: [UltraFollow], periodStart: Date?,
                     openKeys: Set<UltraEpisodeKey>) -> UltraNoticePlan {
        let settled = requests.filter { $0.state == .ready || $0.state == .failed }
        let period = periodStart.map(wholeSeconds)
        let pausedNow = follows.contains { $0.pausedSince != nil }

        guard let seen else {
            return UltraNoticePlan(
                ready: [], failed: [], paused: false,
                next: UltraSeenRecord(announced: capped(settled.map(\.id)),
                                      opened: capped(settled.filter { $0.state == .ready }.map(\.id)),
                                      pausedPeriod: pausedNow ? period : nil))
        }

        var announced = Set(seen.announced)
        let opened = Set(seen.opened)
        var ready: [UltraRequest] = []
        var failed: [UltraRequest] = []
        var newlyAnnounced: [String] = []
        var newlyOpened: [String] = []
        for request in settled where !announced.contains(request.id) {
            announced.insert(request.id)
            newlyAnnounced.append(request.id)
            let sheetOpen = requestKeys(request).contains { openKeys.contains($0) }
            if request.state == .ready {
                if opened.contains(request.id) { continue }
                if sheetOpen { newlyOpened.append(request.id) } else { ready.append(request) }
            } else if !sheetOpen {
                failed.append(request)
            }
        }

        let paused = pausedNow && period != nil && seen.pausedPeriod != period
        if newlyAnnounced.isEmpty && !paused { return UltraNoticePlan(ready: ready, failed: failed, paused: false, next: seen) }
        return UltraNoticePlan(
            ready: ready, failed: failed, paused: paused,
            next: UltraSeenRecord(announced: capped(newlyAnnounced + seen.announced),
                                  opened: newlyOpened.isEmpty ? seen.opened : capped(newlyOpened + seen.opened),
                                  pausedPeriod: paused ? period : seen.pausedPeriod))
    }

    /// "New" on the Ultra page and the tab badge: a ready result not yet opened on this device.
    static func isNew(seen: UltraSeenRecord?, request: UltraRequest) -> Bool {
        guard let seen, request.state == .ready else { return false }
        return !seen.opened.contains(request.id)
    }

    /// The record after the sheet of the episode with these keys was opened: its ready requests are no longer New.
    /// The same record when there is nothing to add, and `nil` before a record exists.
    static func markOpened(seen: UltraSeenRecord?, requests: [UltraRequest], keys: Set<UltraEpisodeKey>) -> UltraSeenRecord? {
        guard let seen, !keys.isEmpty else { return seen }
        let already = Set(seen.opened)
        let ids = requests.filter { request in
            request.state == .ready && !already.contains(request.id) && requestKeys(request).contains { keys.contains($0) }
        }.map(\.id)
        guard !ids.isEmpty else { return seen }
        var next = seen
        next.opened = capped(ids + seen.opened)
        return next
    }

    /// The notices a plan asks for, in the order they show: one ready (or one collapsed notice for several), then each failure, then the pause.
    static func notices(for plan: UltraNoticePlan, refillAt: Date?) -> [UltraNotice] {
        var out: [UltraNotice] = []
        if plan.ready.count == 1, let only = plan.ready.first {
            out.append(.ready(only))
        } else if plan.ready.count > 1 {
            out.append(.readyMany(count: plan.ready.count))
        }
        out += plan.failed.map { .failed($0) }
        if plan.paused { out.append(.paused(refillAt: refillAt)) }
        return out
    }

    private static func capped(_ ids: [String]) -> [String] {
        ids.count > cap ? Array(ids.prefix(cap)) : ids
    }

    /// `date` rounded down to the second, so a period start with fractional seconds compares equal after any date coding.
    private static func wholeSeconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }
}
