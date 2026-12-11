import Foundation
import os

/// Why a vote was dropped and not sent again: what the server answered, or that its answer could not be read.
enum UltraVoteDrop: Equatable, Sendable {
    /// 409: the episode was reprocessed since the listener voted (`stale_generation`).
    case stale
    /// 403 `ratings_closed`: the server is not taking votes.
    case closed
    /// Any other refusal, which the server will give every time.
    case refused
    /// A 200 whose body could not be read: the server took the vote, so it is settled and not sent again.
    case unreadable
}

/// What one failed send means for the vote: sent again later, or never.
enum UltraVoteFailure: Equatable, Sendable {
    /// Keep the vote and stop. `afterSec` is the wait the server asked for (a 429's `Retry-After`), when it named one.
    case retry(afterSec: Int?)
    /// Settle the vote: it is no longer owed, and stays as the listener left it.
    case drop(UltraVoteDrop)
}

/// Sends the votes the listener owes the server (`UltraVoteBook.pendingVotes`) through `UltraVoteAPI.submitVote`, one at a
/// time, oldest first.
///
/// The drain runs right after a tap (the book's `onWrite`) and at a YourPods Pro sync, beside the done-mark drain, and only
/// while Ultra is on (`isEnabled`): with the flag off, or with no client, or with no account, nothing is sent and the votes
/// wait. It is the only caller of `submitVote`, and the thumbs row is the only writer of a vote. A drain after a tap for
/// an account that is not the client's is held back by `boundTo`, and the loop ends if the account changes between two sends:
/// a vote must not go through another account's client. Each answer is adopted as the server sent it
/// (`UltraVoteBook.adoptAnswer`), and a write made while a vote was on the wire stays owed and goes out in the same drain.
///
/// **Which failures drop a vote.** A vote is kept, and the drain stops, only for a failure that a later send could
/// get past: no network, a cancelled request, an unreadable response, a 5xx, a 408 timeout, a 401 (the session, after re-auth),
/// a 429 (the drain then also waits out `Retry-After`) and any error this does not know. Every other failure drops the vote:
/// the server would answer the same each time, and an offline vote that cannot land must not loop at every sync. A 409 tells
/// the app to re-read the episode (`onStale`); a 403 `ratings_closed` tells it to hide the thumbs (`onClosed`).
/// This follows the server's list of what a client retries, and so differs from `UltraPlayedOutbox.isTerminal`, which keeps the Ultra
/// 402 and the "account pending" 403: neither is kept here, and `isTerminal` is not reused.
@MainActor final class UltraVoteOutbox {

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    let book: UltraVoteBook
    /// Called with a vote the server refused as stale (409): the app re-reads that episode.
    var onStale: (@MainActor (UltraVoteTarget) -> Void)?
    /// Called when the server says ratings are closed (403 ratings_closed): the app hides every thumbs row.
    var onClosed: (@MainActor () -> Void)?

    private let now: () -> Date
    private let isEnabled: () -> Bool
    /// True while a `drain` runs. A second one returns at once: the running loop re-reads what is owed after each send, so it
    /// also sends a vote written meanwhile, and two loops would only send the same first vote twice.
    private var draining = false
    /// Set by a failure that names a wait (a 429's `Retry-After`): no drain sends before it. Held in memory only.
    private var waitUntil: Date?

    /// - Parameters:
    ///   - book: the votes. Its account is the one a vote is sent for.
    ///   - now: the clock the 429 wait is measured on.
    ///   - isEnabled: whether Ultra is on. `drain` sends nothing while it is false (the dark gate: nothing Ultra sends unless the
    ///     flag is on) and the votes wait for it. Last and with no default, like `UltraPlayedOutbox`'s, so no construction can
    ///     leave the gate out (`UltraDarkGuardTests` scans for it).
    init(book: UltraVoteBook, now: @escaping () -> Date = Date.init, isEnabled: @escaping () -> Bool) {
        self.book = book
        self.now = now
        self.isEnabled = isEnabled
    }

    /// The account the book writes under right now, nil when none is signed in. A sync captures it at its start.
    var activeAccount: String? { book.activeAccount }

    /// Sends the current account's owed votes in order, oldest first. A vote leaves the owed set on an answer or on a failure the
    /// server will give every time (`failure(of:)`); the first failure of any other kind keeps it and the rest and stops.
    /// Nothing is sent without a client, while Ultra is off, with no account, before a 429's wait has passed, or after the task is
    /// cancelled, and the loop ends if the account changes meanwhile. At most `UltraVoteBook.cap` sends per drain.
    /// - Parameter boundTo: the account the caller's client belongs to; nothing is sent while another account is active.
    func drain(using api: (any UltraVoteAPI)?, boundTo expected: String? = nil) async {
        guard let api else {
            Self.logger.debug("⟦ULTRA⟧ vote drain waits: no YourPods client")
            return
        }
        guard isEnabled() else {
            Self.logger.debug("⟦ULTRA⟧ vote drain waits: Ultra is off")
            return
        }
        guard !draining else {
            Self.logger.debug("⟦ULTRA⟧ vote drain waits: a drain is already running")
            return
        }
        if let waitUntil, now() < waitUntil {
            Self.logger.debug("⟦ULTRA⟧ vote drain waits: the server asked for a pause")
            return
        }
        guard let started = book.activeAccount else {
            Self.logger.debug("⟦ULTRA⟧ vote drain waits: no account")
            return
        }
        if let expected, expected != started {
            Self.logger.notice("⟦ULTRA⟧ vote drain waits: the active account is not the one this client belongs to")
            return
        }
        draining = true
        defer { draining = false }
        // Each pass settles a vote or returns, and a book holds at most `cap`; a vote written during the drain that is still owed
        // after the last pass waits for the next drain.
        for _ in 0..<UltraVoteBook.cap {
            guard !Task.isCancelled else {
                Self.logger.debug("⟦ULTRA⟧ vote drain cancelled")
                return
            }
            guard isEnabled(), book.activeAccount == started else {
                Self.logger.notice("⟦ULTRA⟧ vote drain stopped: Ultra or the account changed")
                return
            }
            guard let vote = book.pendingVotes(account: started).first else { return }
            let kind = vote.target.kind.rawValue
            do {
                let answer = try await api.submitVote(vote)
                book.adoptAnswer(answer, sent: vote, account: started)
                Self.logger.notice("⟦ULTRA⟧ vote sent kind=\(kind, privacy: .public) generation=\(vote.target.generation, privacy: .public) rating=\(vote.rating?.rawValue ?? "cleared", privacy: .public)")
            } catch {
                switch Self.failure(of: error) {
                case .retry(let seconds):
                    if let seconds { waitUntil = now().addingTimeInterval(TimeInterval(seconds)) }
                    Self.logger.notice("⟦ULTRA⟧ vote kept kind=\(kind, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    return
                case .drop(let why):
                    book.settle(vote, account: started)
                    Self.logger.notice("⟦ULTRA⟧ vote dropped kind=\(kind, privacy: .public) why=\(String(describing: why), privacy: .public)")
                    switch why {
                    case .stale: onStale?(vote.target)
                    case .closed: onClosed?()
                    case .refused, .unreadable: break
                    }
                }
            }
        }
        Self.logger.notice("⟦ULTRA⟧ vote drain stopped at its bound of \(UltraVoteBook.cap, privacy: .public) sends")
    }

    // MARK: Which failures drop a vote

    /// What a failed send means for its vote, by the server's retry list: a retry for the failures a later send could get past, a drop for every
    /// other one. Written as the retry list, so an error this does not know is kept and nothing is dropped by accident, and a
    /// 402 (either shape) falls to the drop with every other refusal, with no case of its own.
    nonisolated static func failure(of error: any Error) -> UltraVoteFailure {
        if let refusal = error as? UltraRefusal {
            switch refusal.status {
            case 409: return .drop(.stale)
            case 403 where refusal.reason == "ratings_closed": return .drop(.closed)
            case 408, 500...599: return .retry(afterSec: nil)
            default: return .drop(.refused)
            }
        }
        if let pro = error as? YourPodsProError {
            switch pro {
            case .rateLimited(let seconds): return .retry(afterSec: seconds)
            case .unauthorized, .connectionFailed, .requestCancelled, .serverError, .invalidResponse: return .retry(afterSec: nil)
            case .httpError(let status):
                if status == 408 || status >= 500 { return .retry(afterSec: nil) }
                return status == 409 ? .drop(.stale) : .drop(.refused)
            case .conflict, .conflictStale: return .drop(.stale)
            default: return .drop(.refused)
            }
        }
        if error is DecodingError { return .drop(.unreadable) }
        return .retry(afterSec: nil)
    }
}
