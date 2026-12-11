import Foundation
import Observation
import os

/// The listener's own Ultra ratings: one vote per section (summary, topics, moments) of
/// one result generation, with an optional reason, kept per account in `UserDefaults` under `ultraVotes_<account>`.
///
/// Every write is the whole vote and replaces the one before it on that target, so the latest dated entry per target is the
/// listener's word (the server keeps the latest too). A clear stays as an entry with no rating and its own time, so an
/// older vote that reaches the server later cannot bring it back. With no account a tap is dropped: there is nothing to key it
/// by. At most `cap` entries are kept, the least recently written first to go.
///
/// Nothing here sends: what is owed (`pendingVotes`) is sent by `UltraVoteOutbox`, and the book adopts each answer as the server
/// sent it (`adoptAnswer`). Each write is stamped in whole seconds that only go up per target, because the server compares whole
/// seconds and applies an equal stamp. A served read is merged by last write (`merge`).
@MainActor @Observable final class UltraVoteBook {

    /// The most votes kept for one account.
    static let cap = 500

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let account: () -> String?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let locale: () -> String
    /// Each account's votes as read from or written to `defaults`, oldest write first. Read lazily, so a view's read never
    /// writes observed state.
    @ObservationIgnored private var cache: [String: [UltraVote]] = [:]
    /// Moves on every write: the one observed value, so a thumbs row redraws when a vote changes.
    private var revision = 0
    /// The newest stamp this device wrote or adopted per account and target, held in memory: the next write is a second later,
    /// even when a read has since replaced the vote with an older one.
    @ObservationIgnored private var lastStamps: [String: [UltraVoteTarget: Date]] = [:]
    /// The `writeMark` each target's vote was last applied at (a tap, a reason or an adopted answer), per account. A read that
    /// started before that mark must not overwrite it (web trap 3).
    @ObservationIgnored private var appliedMarks: [String: [UltraVoteTarget: UInt64]] = [:]
    /// Fired after a tap or a reason was written, so the app sends what is owed. Never fired for an answer or a read.
    @ObservationIgnored var onWrite: (@MainActor () -> Void)?
    /// Moves on every vote applied here: a `choose`, a `setReason`, or an adopted answer. A read takes it when it starts and
    /// hands it back to `merge`.
    @ObservationIgnored private(set) var writeMark: UInt64 = 0

    /// - Parameters:
    ///   - account: the active account (`UltraStore.account`, lowercased), read at every use, so a profile switch re-points it.
    ///   - now: the clock a write is stamped with.
    ///   - locale: the app's language, sent with a vote so the server knows the language of its reason.
    init(defaults: UserDefaults, account: @escaping () -> String?, now: @escaping () -> Date = Date.init,
         locale: @escaping () -> String = UltraVoteBook.appLanguage) {
        self.defaults = defaults
        self.account = account
        self.now = now
        self.locale = locale
    }

    /// The language the app runs in, as a bare tag ("de").
    nonisolated static func appLanguage() -> String { Bundle.main.preferredLocalizations.first ?? "en" }

    /// The current account's vote on `target`, a clear included; nil when it never voted there.
    func vote(for target: UltraVoteTarget) -> UltraVote? {
        entries.first { $0.target == target }
    }

    /// The current account's rating on `target`; nil when it never voted or cleared its vote.
    func rating(for target: UltraVoteTarget) -> UltraRating? {
        vote(for: target)?.rating
    }

    /// The current account's votes, oldest write first.
    var entries: [UltraVote] {
        _ = revision
        guard let account = account() else { return [] }
        return table(account)
    }

    /// The account the book writes under right now (the live account), nil when none is signed in.
    var activeAccount: String? { account() }

    /// The account's votes not yet answered by the server, oldest write first.
    func pendingVotes(account: String) -> [UltraVote] {
        table(account).filter(\.pending)
    }

    /// A thumbs-up chosen: chosen again it clears the vote, over a thumbs-down it replaces it. Either way the reason goes.
    /// Up only: a thumbs-down is sent only with a reason, through `cast`.
    /// The write is owed to the server: it is stamped (`stamp(for:account:)`), marked pending, and `onWrite` fires.
    func chooseUp(on target: UltraVoteTarget, shownLanguage: String?) {
        guard let account = account() else {
            Self.logger.notice("⟦ULTRA⟧ vote dropped: no account kind=\(target.kind.rawValue, privacy: .public)")
            return
        }
        let previous = table(account).first { $0.target == target }?.rating
        let chosen: UltraRating? = previous == .up ? nil : .up
        apply(UltraVote(target: target, rating: chosen, comment: nil, locale: locale(), shownLanguage: shownLanguage,
                        updatedAt: stamp(for: target, account: account), pending: true), for: account)
        Self.logger.notice("⟦ULTRA⟧ vote kind=\(target.kind.rawValue, privacy: .public) generation=\(target.generation, privacy: .public) rating=\(chosen?.rawValue ?? "cleared", privacy: .public)")
        onWrite?()
    }

    /// The reason for the current vote, cleaned (`UltraVote.cleanedComment`); a blank one removes a thumbs-up's reason. Ignored
    /// without a vote, and for a blank reason on a thumbs-down, whose reason cannot be emptied. Like a tap, it is a
    /// new owed write.
    func setReason(_ text: String, for target: UltraVoteTarget) {
        guard let account = account(), var vote = table(account).first(where: { $0.target == target }), vote.rating != nil else {
            Self.logger.debug("⟦ULTRA⟧ vote reason ignored: no vote on this section")
            return
        }
        let cleaned = UltraVote.cleanedComment(text)
        guard cleaned != nil || vote.rating != .down else {
            Self.logger.debug("⟦ULTRA⟧ vote reason ignored: a thumbs-down keeps its reason")
            return
        }
        vote.comment = cleaned
        vote.updatedAt = stamp(for: target, account: account)
        vote.pending = true
        let hasReason = vote.comment != nil
        apply(vote, for: account)
        Self.logger.notice("⟦ULTRA⟧ vote reason \(hasReason ? "set" : "removed", privacy: .public) kind=\(target.kind.rawValue, privacy: .public)")
        onWrite?()
    }

    /// Casts `rating` with its reason in one owed write: stamped, pending, and `onWrite` fires. A thumbs-down is
    /// sent only with a reason: one whose cleaned reason is nil writes nothing. Replaces whatever vote is held.
    func cast(_ rating: UltraRating, comment: String?, on target: UltraVoteTarget, shownLanguage: String?) {
        guard let account = account() else {
            Self.logger.notice("⟦ULTRA⟧ vote dropped: no account kind=\(target.kind.rawValue, privacy: .public)")
            return
        }
        let cleaned = comment.flatMap(UltraVote.cleanedComment)
        guard rating != .down || cleaned != nil else {
            Self.logger.debug("⟦ULTRA⟧ vote not cast: a thumbs-down needs a reason kind=\(target.kind.rawValue, privacy: .public)")
            return
        }
        apply(UltraVote(target: target, rating: rating, comment: cleaned, locale: locale(), shownLanguage: shownLanguage,
                        updatedAt: stamp(for: target, account: account), pending: true), for: account)
        Self.logger.notice("⟦ULTRA⟧ vote kind=\(target.kind.rawValue, privacy: .public) generation=\(target.generation, privacy: .public) rating=\(rating.rawValue, privacy: .public) reason=\(cleaned != nil, privacy: .public)")
        onWrite?()
    }

    /// Clears the vote on `target`: an owed, stamped clear (the dated `DELETE`), even when nothing is held, so a vote the server
    /// holds from another device goes too.
    func clear(_ target: UltraVoteTarget) {
        guard let account = account() else {
            Self.logger.notice("⟦ULTRA⟧ vote clear dropped: no account kind=\(target.kind.rawValue, privacy: .public)")
            return
        }
        apply(UltraVote(target: target, rating: nil, comment: nil, locale: locale(), shownLanguage: nil,
                        updatedAt: stamp(for: target, account: account), pending: true), for: account)
        Self.logger.notice("⟦ULTRA⟧ vote kind=\(target.kind.rawValue, privacy: .public) generation=\(target.generation, privacy: .public) rating=cleared")
        onWrite?()
    }

    /// Forgets every vote kept for `account`, owed or not: its stored value, its table in memory and the stamps and marks kept for it.
    /// Another account's votes stay. Nothing is sent: a vote owed by an account that is leaving this device must not go out after it.
    func dropAll(account: String) {
        defaults.removeObject(forKey: key(account))
        cache[account] = nil
        lastStamps[account] = nil
        appliedMarks[account] = nil
        revision += 1
        Self.logger.notice("⟦ULTRA⟧ votes dropped for an account")
    }

    /// After an Ultra history purge (the sync contract client duty 2): every vote the server answered goes (the purge removed it),
    /// and so does every owed vote stamped at or before the purge in whole seconds (the server would drop it). An owed vote stamped
    /// later is new activity: it stays and is sent. Another account's votes stay.
    func dropForPurge(account: String, purgedAt: Date) {
        let all = table(account)
        let kept = all.filter { $0.pending && !UltraPurgeClock.isAtOrBefore($0.updatedAt, purgedAt: purgedAt) }
        let keptTargets = Set(kept.map(\.target))
        cache[account] = kept
        lastStamps[account] = lastStamps[account]?.filter { keptTargets.contains($0.key) }
        appliedMarks[account] = appliedMarks[account]?.filter { keptTargets.contains($0.key) }
        revision += 1
        if kept.isEmpty { defaults.removeObject(forKey: key(account)) } else { save(kept, for: account) }
        Self.logger.notice("⟦ULTRA⟧ votes after a purge: dropped \(all.count - kept.count, privacy: .public), kept \(kept.count, privacy: .public) owed from after it")
    }

    // MARK: The server's word

    /// The server answered `sent` with the vote it now holds: that vote is taken as it is, never inferred from the stamps,
    /// and it is no longer owed. Left alone when a newer write replaced `sent` while it was on the wire (stamps are
    /// unique per target, so an unequal stamp means a newer write): that write is still owed and goes out next. Filed under
    /// `account`, the account the vote was sent for. Never fires `onWrite`.
    func adoptAnswer(_ answer: UltraFeedbackVote, sent: UltraVote, account: String) {
        guard let held = table(account).first(where: { $0.target == sent.target }), held.updatedAt == sent.updatedAt else {
            Self.logger.notice("⟦ULTRA⟧ vote answer not adopted: a newer write is owed kind=\(sent.target.kind.rawValue, privacy: .public)")
            return
        }
        guard answer.kind == sent.target.kind else {
            Self.logger.error("⟦ULTRA⟧ vote answer is for another section, settled instead kind=\(sent.target.kind.rawValue, privacy: .public)")
            settle(sent, account: account)
            return
        }
        apply(UltraVote(target: sent.target, rating: answer.rating, comment: answer.comment, locale: held.locale,
                        shownLanguage: held.shownLanguage, updatedAt: answer.clientUpdatedAt, pending: false), for: account)
        Self.logger.notice("⟦ULTRA⟧ vote answered kind=\(sent.target.kind.rawValue, privacy: .public) rating=\(answer.rating?.rawValue ?? "cleared", privacy: .public)")
    }

    /// `sent` was refused or its answer was unreadable: it is no longer owed, and the vote stays as the listener left it.
    /// Left alone when a newer write replaced it. Filed under `account`.
    func settle(_ sent: UltraVote, account: String) {
        guard var held = table(account).first(where: { $0.target == sent.target }), held.updatedAt == sent.updatedAt, held.pending else { return }
        held.pending = false
        write(held, for: account)
        Self.logger.notice("⟦ULTRA⟧ vote settled kind=\(sent.target.kind.rawValue, privacy: .public)")
    }

    /// A served `GET /ultra/episode` for `subject` at `generation`, merged by last write on whole seconds. `mark` is the
    /// `writeMark` when the read started: a vote applied after it is kept. For each kind:
    /// 1. a vote applied here after the read started is kept;
    /// 2. an owed vote is kept when the server lists no vote for the kind, or lists one that is no later (in whole seconds),
    ///    else the server's vote replaces it;
    /// 3. a served vote replaces whatever is held, owed or not, but the same write read back keeps the held language (`take`);
    /// 4. a held vote with a rating that the server no longer lists reads as cleared (`feedback` lists live votes only);
    /// 5. otherwise nothing.
    /// A merge never makes anything owed, and never moves `writeMark` or fires `onWrite`.
    func merge(_ served: [UltraFeedbackVote], subject: UltraSubject, generation: Int, readStartedAt mark: UInt64) {
        guard let account = account() else {
            Self.logger.debug("⟦ULTRA⟧ vote read ignored: no account")
            return
        }
        var taken = 0
        var kept = 0
        for kind in UltraRatingKind.allCases {
            guard let target = UltraVoteTarget.make(subject: subject, generation: generation, kind: kind) else { continue }
            let server = served.first { $0.kind == kind }
            let held = table(account).first { $0.target == target }
            if held != nil, (appliedMarks[account]?[target] ?? 0) > mark {
                kept += 1
            } else if let held, held.pending {
                if let server, Self.wholeSecond(held.updatedAt) < Self.wholeSecond(server.clientUpdatedAt) {
                    take(server, for: target, over: held, account: account)
                    taken += 1
                } else {
                    kept += 1
                }
            } else if let server {
                take(server, for: target, over: held, account: account)
                taken += 1
            } else if var held, held.rating != nil {
                held.rating = nil
                held.comment = nil
                held.pending = false
                write(held, for: account)
                taken += 1
            }
        }
        Self.logger.notice("⟦ULTRA⟧ vote read merged generation=\(generation, privacy: .public) taken=\(taken, privacy: .public) kept=\(kept, privacy: .public)")
    }

    /// Writes the server's vote for `target` in place of `held`, not owed. Skipped when the book already holds exactly that.
    /// A served vote never carries `locale` or `shownLanguage`, and absent means unknown, not none. So when it is the
    /// very write `held` is (the same rating, in the same whole second since 1970), `held` keeps both: a later reason is then
    /// sent with the language the vote was shown in, and the server does not clear it. Any other served write is a different
    /// vote: it takes the app's current language and no `shownLanguage`.
    private func take(_ server: UltraFeedbackVote, for target: UltraVoteTarget, over held: UltraVote?, account: String) {
        let sameWrite = held.flatMap {
            Self.wholeSecond($0.updatedAt) == Self.wholeSecond(server.clientUpdatedAt) && $0.rating == server.rating ? $0 : nil
        }
        let vote = UltraVote(target: target, rating: server.rating, comment: server.comment,
                             locale: sameWrite?.locale ?? locale(), shownLanguage: sameWrite?.shownLanguage,
                             updatedAt: server.clientUpdatedAt, pending: false)
        guard vote != held else { return }
        write(vote, for: account)
    }

    // MARK: Stamps

    /// The stamp of the next write to `target`: the latest of now, this device's last stamp plus a second and the held vote's
    /// stamp plus a second, each in whole seconds (`nextUltraVoteStamp`). Two writes in one second are so a second apart, which
    /// the server needs: it truncates to the second and applies an equal stamp.
    private func stamp(for target: UltraVoteTarget, account: String) -> Date {
        var seconds = Self.wholeSecond(now())
        if let last = lastStamps[account]?[target] { seconds = max(seconds, Self.wholeSecond(last) + 1) }
        if let held = table(account).first(where: { $0.target == target }) { seconds = max(seconds, Self.wholeSecond(held.updatedAt) + 1) }
        return Date(timeIntervalSince1970: seconds)
    }

    /// `date` in whole seconds since 1970, rounded down.
    private static func wholeSecond(_ date: Date) -> TimeInterval { date.timeIntervalSince1970.rounded(.down) }

    // MARK: Storage

    /// Writes a vote applied here (a tap, a reason or an adopted answer): `writeMark` moves, the target remembers that mark so a
    /// read that started earlier cannot overwrite the vote, and the target's last stamp only goes up.
    private func apply(_ vote: UltraVote, for account: String) {
        write(vote, for: account)
        writeMark += 1
        appliedMarks[account, default: [:]][vote.target] = writeMark
        lastStamps[account, default: [:]][vote.target] = max(lastStamps[account]?[vote.target] ?? .distantPast, vote.updatedAt)
    }

    /// Replaces the account's entry for the vote's target and puts it last (the newest write).
    private func write(_ vote: UltraVote, for account: String) {
        var votes = table(account).filter { $0.target != vote.target }
        votes.append(vote)
        if votes.count > Self.cap {
            let dropped = votes.count - Self.cap
            votes.removeFirst(dropped)
            Self.logger.notice("⟦ULTRA⟧ votes over the cap: dropped \(dropped, privacy: .public) oldest")
        }
        cache[account] = votes
        revision += 1
        save(votes, for: account)
    }

    private func key(_ account: String) -> String { "ultraVotes_\(account)" }

    private func table(_ account: String) -> [UltraVote] {
        if let cached = cache[account] { return cached }
        let loaded = load(account)
        cache[account] = loaded
        return loaded
    }

    private func load(_ account: String) -> [UltraVote] {
        guard let data = defaults.data(forKey: key(account)) else { return [] }
        do {
            return try JSONDecoder().decode([UltraVote].self, from: data)
        } catch {
            Self.logger.error("⟦ULTRA⟧ votes unreadable, treated as empty: \(error.localizedDescription)")
            return []
        }
    }

    private func save(_ votes: [UltraVote], for account: String) {
        do {
            defaults.set(try JSONEncoder().encode(votes), forKey: key(account))
        } catch {
            Self.logger.error("⟦ULTRA⟧ votes not saved: \(error.localizedDescription)")
        }
    }
}
