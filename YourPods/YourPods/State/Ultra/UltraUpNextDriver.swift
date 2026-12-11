import Foundation
import Observation
import os

// MARK: - The episode set aside

/// What a tapped clip run's hand-over owes the episode it set aside. Decided when the session parks A,
/// the only moment the completion rule's inputs and the one-completion-per-transition marker are still A's.
enum UltraParkedCompletion: Equatable, Sendable {
    /// A was not past its completion point (or a clip covered it): the hand-over returns it, as before.
    case notReached
    /// A was past its completion point and its completion was not yet reported: the hand-over completes it, never returns it.
    case due
    /// A was past its completion point and its completion already fired for the transition in flight (the end-to-advance
    /// window): A is finished. The hand-over neither returns it nor completes it a second time.
    case alreadyReported
}

/// The listener's episode A, set aside while an Up Next clip plays: the session's stash, with what the driver needs to put it
/// back on top of Up Next.
struct UltraParkedEpisode: Equatable, Sendable {
    let item: QueueItem
    let position: TimeInterval
    let playbackEventTime: Date
    /// Whether A's position was observed in this launch: heard, not merely stamped by a play or a load whose audio
    /// had not started. Only an observed position is pushed.
    let observedThisLaunch: Bool
    /// Whether A was only adopted here, from another device's row, when it was set aside: its return then pushes nothing,
    /// as it made no claim. The Watch's relay is not one.
    var adoptedOnly: Bool = false
    /// Whether this launch acted on A (a Play, a load) but its audio never started, so its playhead was never heard: the act
    /// was a now-playing claim, and its return ends it with a stop that names no position.
    var claimedButUnheard: Bool = false
    /// What the hand-over owes A, as the session decided when it set A aside.
    var completion: UltraParkedCompletion = .notReached
}

// MARK: - What the driver needs

/// What the driver asks of the app: Up Next, the engine's session and the queue writes. `PlayerManager` and `AudioManager`
/// stand behind it; the tests use a fake.
@MainActor
protocol UpNextClipHost: AnyObject {
    /// Up Next as it stands now, head first. The driver reads it right after it asks for a row to be dropped, so a drop must
    /// already show here.
    var upNextRows: [QueueItem] { get }
    /// Whether the Ultra store is on. A clip row cannot play while it is off.
    var isUltraEnabled: Bool { get }
    /// The open session's stash item, nil when nothing is set aside.
    var parkedEpisode: UltraParkedEpisode? { get }
    /// `AudioManager.beginSegmentSession(parkingCurrent: false)`.
    func beginSessionLeavingCurrent()
    /// `AudioManager.endSegmentSession(restoringParked:)`.
    func endSession(restoringParked: Bool)
    /// After a done mark.
    func dropRowLocally(_ row: QueueItem)
    /// Next: `PlayerManager.removeClipRow`.
    func removeClipRow(_ row: QueueItem)
    /// A goes back on top of Up Next.
    func returnParkedEpisodeToTop(_ parked: UltraParkedEpisode)
    /// A was past its completion point when a tapped run set it aside, and the run has handed over to an
    /// episode, so A is finished instead of returned.
    func completeParkedEpisode(_ parked: UltraParkedEpisode)
    /// An ordinary play of an episode row, auto-playing. The row is the first episode in Up Next, but clip rows that failed
    /// in this session may sit above it: take it out by id, not as the head.
    func playEpisodeRow(_ row: QueueItem)
    /// "This clip can't play here".
    func announceClipCannotPlay()
    /// The length of the row's episode as the player measured it, when known.
    func measuredDurationSec(for row: QueueItem) -> Int?
    /// Whether Next left this row at the top of Up Next (`AudioManager.leftByNext`): what follows a run passes it.
    func isLeftByNext(_ row: QueueItem) -> Bool
    /// Whether the app's auto-advance gate (DriftOff, "End of Episode") vetoes what follows a clip that played to its natural
    /// end. Asking consumes the veto: the app's gate cancels DriftOff when it vetoes, so one DriftOff stops one end.
    func consumeAutoAdvanceVeto() -> Bool
}

/// The run player, as the driver sees it. `UltraRunPlayer` conforms.
@MainActor
protocol UpNextRunPlaying: AnyObject {
    /// Told once when a run that came from an Up Next row ends, with the row and how it ended.
    var onUpNextEnded: ((String, UltraUpNextOutcome) -> Void)? { get set }
    /// Starts `run`; one already live is replaced inside the same session.
    func play(_ run: UltraRun, source: UltraRunSource, origin: UltraRunOrigin)
    /// The driver ended an Up Next session after restoring (or handing off) its parked episode.
    func upNextSessionEnded(restoredParked: Bool)
}

extension UltraRunPlayer: UpNextRunPlaying {}

// MARK: - The driver

/// Decides what follows a clip row in Up Next. The run player stays the only engine
/// driver: this type starts runs on it and reacts to how each one ended.
///
/// **A.** The episode the listener had in the player when a clip row took over. A tapped row parks it (the run player opens
/// the session and sets it aside), and the driver keeps its own copy of what is parked, because the run player forgets it
/// the moment a run ends. A comes back to the top of Up Next only when the clips are followed by another episode (or one is
/// played over them), A is not finished, and A was parked by a tapped entry: an automatic entry has already handed A over.
/// An A that was past its completion point when it was set aside (`UltraParkedEpisode.completion`) is finished at that
/// hand-over instead, never returned, when this launch heard it and it was not merely adopted; one whose
/// completion was already reported is neither returned nor completed again. Older builds put such an A back at the top
/// unfinished, and nothing repairs those rows.
///
/// **What follows** is always the head of Up Next, never the row below the one that played, and a row that failed is skipped
/// for the rest of the session, as is a row Next left at the top. Three failures in a row (a play that failed, or a row
/// that could not become a run) end the session with A restored, so a queue of unplayable rows cannot loop. A row that finished or was skipped with Next breaks the
/// run of failures.
///
/// **Order.** The run player reports `.stopped`, `.keptListening`, `.superseded` and `.replacedByEpisode` BEFORE it acts, so
/// the driver answers those without touching the engine. It reports `.done`, `.next` and `.failed` after its own reset, so
/// continuing from them may start the next run from inside the report.
@MainActor
@Observable
final class UltraUpNextDriver {
    /// The row whose run plays now; nil when none does.
    private(set) var playingRowId: String?
    /// Rows that could not play in this session; cleared with the session.
    private(set) var failedRowIds: Set<String> = []
    /// A, as the driver remembers it. Read-only, for the tests.
    @ObservationIgnored private(set) var parked: UltraParkedEpisode?
    /// Whether A goes back on top when the run is followed by an episode. Read-only, for the tests.
    @ObservationIgnored private(set) var returnsA = false

    /// Weak: the host (the player) owns the driver.
    @ObservationIgnored private weak var host: (any UpNextClipHost)?
    @ObservationIgnored private let runner: any UpNextRunPlaying
    /// A session the driver opened (or joined with a tapped row) and has not ended.
    @ObservationIgnored private var inSession = false
    @ObservationIgnored private var consecutiveFailures = 0
    @ObservationIgnored private let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    private static let maxConsecutiveFailures = 3

    /// A clip row that can play: the run, and the episode it plays.
    private struct Playable {
        let run: UltraRun
        let source: UltraRunSource
    }

    init(host: any UpNextClipHost, runner: any UpNextRunPlaying) {
        self.host = host
        self.runner = runner
        runner.onUpNextEnded = { [weak self] rowId, outcome in
            self?.handle(rowId: rowId, outcome: outcome)
        }
    }

    // MARK: - Failures

    /// The listener put a row that failed in this session back in play (added it again, or moved it with Play Next): it is no
    /// longer passed over, so the advance may play it again. A no-op for a row that did not fail. The count of failures in a
    /// row is not touched: it is the cap on a queue of unplayable rows, and a row put back in play is not one of them.
    func forgetFailure(of rowId: String) {
        guard failedRowIds.remove(rowId) != nil else { return }
        logger.info("⟦CLIPROW⟧ driver: \(rowId, privacy: .public) may play again")
    }

    // MARK: - Entering

    /// A clip row reached the engine's one way in (`AudioManager.clipRowRouter`).
    func enter(_ row: QueueItem, _ entry: ClipRowEntry) {
        guard let host else {
            logger.error("⟦CLIPROW⟧ driver: no host, row \(row.id, privacy: .public) not entered")
            return
        }
        switch entry {
        case .tapped:
            enterTapped(row, host: host)
        case .automatic(autoPlay: false):
            // Hand A over and leave the player empty. A clip never starts sounding on a path that loads an episode paused.
            logger.info("⟦CLIPROW⟧ driver: automatic entry without auto-play, \(row.id, privacy: .public) left at the head, nothing plays")
            host.beginSessionLeavingCurrent()
            host.endSession(restoringParked: false)
            clear()
        case .automatic(autoPlay: true):
            enterAutomatic(row, host: host)
        }
    }

    private func enterTapped(_ row: QueueItem, host: any UpNextClipHost) {
        guard let playable = playable(row, host: host) else {
            // A tapped row that cannot play changes nothing.
            logger.notice("⟦CLIPROW⟧ driver: tapped row \(row.id, privacy: .public) cannot play, nothing changed")
            host.announceClipCannotPlay()
            return
        }
        logger.info("⟦CLIPROW⟧ driver: tapped row \(row.id, privacy: .public) plays")
        runner.play(playable.run, source: playable.source, origin: .upNext(rowId: row.id))
        // After play: it opened the session (setting A aside) or kept the one that was open (a screen run's stash is A).
        parked = host.parkedEpisode
        returnsA = parked != nil
        playingRowId = row.id
        inSession = true
    }

    private func enterAutomatic(_ row: QueueItem, host: any UpNextClipHost) {
        if !inSession {
            // Next or the end of an episode found the row: A has ended or was skipped, so it is handed over, not parked.
            logger.info("⟦CLIPROW⟧ driver: automatic entry, \(row.id, privacy: .public) starts a session, A handed over")
            host.beginSessionLeavingCurrent()
            inSession = true
            parked = nil
            returnsA = false
        }
        guard let playable = playable(row, host: host) else {
            logger.notice("⟦CLIPROW⟧ driver: row \(row.id, privacy: .public) cannot play, skipped")
            rowCannotPlay(row.id, host: host)
            return
        }
        logger.info("⟦CLIPROW⟧ driver: automatic row \(row.id, privacy: .public) plays")
        runner.play(playable.run, source: playable.source, origin: .upNext(rowId: row.id))
        playingRowId = row.id
    }

    /// The row as a run and its source, or nil when the store is off or the row cannot become a run.
    private func playable(_ row: QueueItem, host: any UpNextClipHost) -> Playable? {
        guard host.isUltraEnabled else {
            logger.notice("⟦CLIPROW⟧ driver: the store is disabled")
            return nil
        }
        guard let clip = row.queueClip, let run = UltraRun(queueClip: clip), var source = UltraRunSource(queueItem: row) else {
            logger.notice("⟦CLIPROW⟧ driver: row \(row.id, privacy: .public) does not convert to a run")
            return nil
        }
        source.measuredDurationSec = host.measuredDurationSec(for: row)
        return Playable(run: run, source: source)
    }

    // MARK: - The end of a run

    /// An Up Next run ended (`UltraRunPlayer.onUpNextEnded`).
    func handle(rowId: String, outcome: UltraUpNextOutcome) {
        guard let host else {
            logger.error("⟦CLIPROW⟧ driver: no host, the end of \(rowId, privacy: .public) was dropped")
            return
        }
        // The run player reports each run once, and the driver names its row before any report can arrive: a report for another
        // row is a late or duplicate one, and acting on it would drop, remove or continue from a row that did not play. (The
        // one report made from inside `runner.play` is the old row's `.superseded`, and that row is still `playingRowId`.)
        guard rowId == playingRowId else {
            logger.info("⟦CLIPROW⟧ driver: stale outcome for \(rowId, privacy: .public) ignored")
            return
        }
        // The outcome can carry an episode id (`.replacedByEpisode`, `.superseded(by: .upNext)`): private, as the run player logs it.
        logger.info("⟦CLIPROW⟧ driver: \(rowId, privacy: .public) ended: \(String(describing: outcome), privacy: .private)")
        switch outcome {
        case .done:
            // The run player handed over the done mark; the driver drops the row and goes on.
            playingRowId = nil
            consecutiveFailures = 0
            if let row = upNextRow(rowId, host: host) { host.dropRowLocally(row) }
            // A natural end is the one place DriftOff is asked (never `.next` or `.failed`), as `AudioManager` asks it only
            // on auto-advance. A veto is consumed with the ask. The session ends with A restored paused, and the runner is told
            // `restoredParked: false` (not `endSession`'s paired answer) so its resume rule runs nothing, even for an A that played.
            if host.consumeAutoAdvanceVeto() {
                logger.info("⟦CLIPROW⟧ driver: DriftOff ends the session at the clip's end")
                host.endSession(restoringParked: true)
                runner.upNextSessionEnded(restoredParked: false)
                clear()
                return
            }
            continueSession(host: host)
        case .next:
            // Next leaves the clip without a done mark: the row is removed as a removal, then the advance goes on.
            playingRowId = nil
            consecutiveFailures = 0
            if let row = upNextRow(rowId, host: host) { host.removeClipRow(row) }
            continueSession(host: host)
        case .failed:
            playingRowId = nil
            rowCannotPlay(rowId, host: host)
        case .stopped, .superseded(by: .screen):
            // The row stays. The engine restored A (stop), or a screen run now owns the stash: either way A is not the driver's.
            clear()
        case .superseded(by: .upNext):
            // The driver's own replacement inside the session: A stays, and the new row's entry sets the playing row.
            break
        case .replacedByEpisode(let playedId):
            handOver(unlessPlaying: playedId, host: host)
            clear()
        case .keptListening:
            if let row = upNextRow(rowId, host: host) { host.dropRowLocally(row) }
            clear()
        }
    }

    /// The row announced and marked failed for this session; the advance goes on, or ends at the third failure in a row.
    private func rowCannotPlay(_ rowId: String, host: any UpNextClipHost) {
        host.announceClipCannotPlay()
        failedRowIds.insert(rowId)
        consecutiveFailures += 1
        guard consecutiveFailures < Self.maxConsecutiveFailures else {
            logger.notice("⟦CLIPROW⟧ driver: \(self.consecutiveFailures) failures in a row, the session ends and A is restored")
            endSession(restoringParked: true, host: host)
            clear()
            return
        }
        continueSession(host: host)
    }

    /// What follows: the head of Up Next that did not fail in this session, never the row below the one that played. A row Next
    /// left at the top is passed, as Next and the end of an episode pass it: it is never auto-played.
    private func continueSession(host: any UpNextClipHost) {
        guard let head = host.upNextRows.first(where: {
            !($0.isClipRow && failedRowIds.contains($0.id)) && !host.isLeftByNext($0)
        }) else {
            logger.info("⟦CLIPROW⟧ driver: nothing playable is left, the session ends and A is restored")
            endSession(restoringParked: true, host: host)
            clear()
            return
        }
        if head.isClipRow {
            logger.info("⟦CLIPROW⟧ driver: the head is clip row \(head.id, privacy: .public)")
            enter(head, .automatic(autoPlay: true))
            return
        }
        logger.info("⟦CLIPROW⟧ driver: the head is episode \(head.id, privacy: .public), the session ends")
        endSession(restoringParked: false, host: host)
        handOver(unlessPlaying: head.id, host: host)
        host.playEpisodeRow(head)
        clear()
    }

    /// The runner retains the original run's playback intent and episode identity across clip-to-clip continuation.
    private func endSession(restoringParked: Bool, host: any UpNextClipHost) {
        host.endSession(restoringParked: restoringParked)
        runner.upNextSessionEnded(restoredParked: restoringParked)
    }

    /// What the run's hand-over to an episode owes A: it goes back on top of Up Next, is finished, or
    /// is left alone. Only the two ends that put an episode in play reach it (the advance finds one, or one is played over the
    /// run), and only when a tapped entry parked A (`returnsA`). A Stop, a screen run, Keep listening, clips with nothing after
    /// them and three failures in a row never do, which is how an explicit removal or a Stop opts out. The order is load-bearing.
    private func handOver(unlessPlaying playedId: String, host: any UpNextClipHost) {
        guard returnsA, let parked else { return }
        guard !parked.item.isPlayed else {
            logger.info("⟦CLIPROW⟧ driver: A is finished, not returned")
            return
        }
        // Its completion already fired for the transition in flight (the end-to-advance window): finished, and one completion
        // per transition means no second one. Its `isPlayed` snapshot can still read false there.
        guard parked.completion != .alreadyReported else {
            logger.info("⟦CLIPROW⟧ driver: A's completion was already reported: finished, not returned")
            return
        }
        guard parked.item.id != playedId else {
            logger.info("⟦CLIPROW⟧ driver: the episode that plays is A, not returned")
            return
        }
        // Past its completion point, heard in this launch and not merely adopted: a finished episode is never returned.
        // Otherwise (adopt-only, played but never heard, not observed in this launch) nothing is owed: the plain return.
        if parked.completion == .due, parked.observedThisLaunch, !parked.adoptedOnly {
            logger.info("⟦CLIPROW⟧ driver: A was past its completion point: finished, not returned")
            host.completeParkedEpisode(parked)
        } else {
            logger.info("⟦CLIPROW⟧ driver: A returns to the top of Up Next")
            host.returnParkedEpisodeToTop(parked)
        }
    }

    /// The row as Up Next holds it now; nil when the listener already removed it.
    private func upNextRow(_ rowId: String, host: any UpNextClipHost) -> QueueItem? {
        guard let row = host.upNextRows.first(where: { $0.id == rowId }) else {
            logger.info("⟦CLIPROW⟧ driver: row \(rowId, privacy: .public) is no longer in Up Next")
            return nil
        }
        return row
    }

    /// The session is over: nothing is playing, parked or failed.
    private func clear() {
        playingRowId = nil
        failedRowIds = []
        parked = nil
        returnsA = false
        inSession = false
        consecutiveFailures = 0
    }
}
