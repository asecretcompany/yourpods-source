import Foundation

/// What unlocking an episode is expected to cost, worked out before the tap.
///
/// Integer arithmetic, as on the server: in floating point an exact hour at 1.1 a minute comes to 66.00000000000001
/// and its ceiling is 67, but the server charges 66.
enum UltraEstimate {
    /// The longest feed-stated length that counts as stated: 48 hours. The server zeroes a longer one and reserves the
    /// default estimate instead, so the card does the same.
    static let maxStatedSec = 48 * 3600

    /// Bounds on two numbers the server sends, so a hostile body cannot overflow the integer maths below. A real rate
    /// and a real default estimate are far inside them.
    private static let maxRatePerMinute = 1_000_000.0
    private static let maxDefaultEstimateMin = 100_000

    /// `max(minCharge, ceil(seconds * round(creditsPerMinute * 1000) / 60000))`, where `seconds` is the feed-stated
    /// length when that is 1...`maxStatedSec` and `defaultEstimateMin * 60` otherwise. `lengthKnown` is true only for a
    /// stated length: an estimate made from the default is a guess, and the card never blocks the button on a guess.
    static func cost(durationSec: Int?, rates: UltraCredits) -> (credits: Int, lengthKnown: Bool) {
        let stated = durationSec.flatMap { (1...maxStatedSec).contains($0) ? $0 : nil }
        let seconds = stated ?? min(max(rates.defaultEstimateMin, 0), maxDefaultEstimateMin) * 60
        // Infinity clamps like any other rate past the bound; only a NaN, which orders against nothing, reads as no rate.
        let rate = rates.creditsPerMinute.isNaN ? 0 : min(max(rates.creditsPerMinute, 0), maxRatePerMinute)
        let perMinuteMilli = Int((rate * 1000).rounded())
        let full = (seconds * perMinuteMilli + 59_999) / 60_000
        return (max(rates.minCharge, full), stated != nil)
    }
}

/// Whether automatic processing of one podcast is off, running, or paused by the server.
enum UltraAutoState: Equatable, Sendable { case off, on, paused }

/// The arithmetic of automatic processing, ported from the web player's.
enum UltraFollowMath {
    /// Paused: the server last skipped a new episode of this podcast for lack of allowance.
    static func autoState(follow: UltraFollow?) -> UltraAutoState {
        guard let follow else { return .off }
        return follow.pausedSince == nil ? .on : .paused
    }

    /// How many finished automatic (`source == "follow"`) requests of this podcast were created since `periodStart`.
    /// A nil `periodStart` counts every such request; a request with no `createdAt` is not counted under a known period.
    /// Read from the requests list the store holds (the newest 200).
    static func usage(requests: [UltraRequest], feedUrl: String, periodStart: Date?) -> Int {
        guard let feedKey = UltraFeedKey.key(feedUrl) else { return 0 }
        return requests.filter { request in
            guard request.source == "follow", request.state == .ready, UltraFeedKey.key(request.feedUrl) == feedKey else { return false }
            guard let periodStart else { return true }
            guard let createdAt = request.createdAt else { return false }
            return createdAt >= periodStart
        }.count
    }
}
