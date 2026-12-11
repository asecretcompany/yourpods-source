import Foundation
import Observation
import os

// MARK: - Settings and words

/// What the run player reads at a jump: the three synced settings, as plain values.
struct UltraRunSettings: Equatable, Sendable {
    /// Show "Later in the episode" at a jump and announce it to a screen reader.
    var jumpNote: Bool
    /// Play the chime at a jump.
    var jumpSound: Bool
    /// Next leaves the topic for the next Up Next item, instead of jumping to the next part.
    var nextLeavesTopic: Bool
}

/// What the full player's Previous and Next do while a run owns it.
struct UltraRunControls: Equatable, Sendable {
    let kind: UltraRun.Kind
    /// Next goes to the topic's next part (or plays it now, during the jump) rather than out of the clip.
    let nextGoesToAPart: Bool
    let fromUpNext: Bool
}

/// The words of the jump, through the string catalog.
enum UltraRunCopy {
    /// Shown and announced at a jump when the note is on.
    static var laterInEpisode: String {
        String(localized: "ultra.topic.laterInEpisode",
               defaultValue: "Later in the episode",
               comment: "Shown on the player and read aloud by VoiceOver while a topic jumps from one stretch of the episode to a later one. Short: it replaces the time line for about three seconds.")
    }

    /// Shown in place of the time line during a jump when the note is off.
    static var jumpingAhead: String {
        String(localized: "ultra.topic.jumpingAhead",
               defaultValue: "Jumping ahead",
               comment: "Shown on the player in place of the time line while a topic jumps to a later stretch of the episode and the listener turned the note off. Neutral and short.")
    }
}

// MARK: - Where a run came from

/// Where a run was started: an Ultra screen (the sheet, the results lists), or an Up Next clip row.
enum UltraRunOrigin: Equatable, Sendable {
    case screen
    case upNext(rowId: String)
}

/// How an Up Next run ended, as `UltraRunPlayer.onUpNextEnded` reports it. The driver decides what plays next.
enum UltraUpNextOutcome: Equatable, Sendable {
    /// The last part ended (the done mark was handed over).
    case done
    /// Next left the run.
    case next
    /// A part could not play.
    case failed
    /// Playback stopped: the engine's session ended, or the run was stopped.
    case stopped
    /// "Keep listening from here" (the done mark was handed over).
    case keptListening
    /// An ordinary episode started playing over the run.
    case replacedByEpisode(itemId: String)
    /// Another run started in the same session.
    case superseded(by: UltraRunOrigin)
}

// MARK: - The run player

/// Plays a moment or a topic as a run of parts on the segment seam, and makes the jump between parts.
///
/// The seam is `PlaylistSegmentEngine` (`PlayerManager` in the app). The run opens a segment session, which sets the
/// listener's episode aside, loads one part at a time as a bounded segment item, and closes the session to put the
/// episode back. It writes nothing about the episode: every write funnel already bails on `isPlaylistSegment`.
///
/// **One arbiter.** `handle(_:)` receives every engine event and only records and schedules. Every reaction that loads,
/// ends or seeks runs through `enqueue`, a chain of main-actor tasks, so nothing tears the item out of the engine from
/// inside the periodic time observer that raised `.reachedEnd`. A reaction that finds the world has moved on since the
/// event (a generation bump) drops itself.
///
/// **The jump**: the next part loads paused, the chime plays, "Later in the episode" shows and is
/// announced, and the part plays, ready or not. While it runs, Pause holds the run at the next part's start, Next
/// cuts the cue and plays on, and Previous replays the part that just ended. Everything that abandons a jump bumps
/// `generation`, cuts a playing chime and cancels the announcement wait, through the one `bump()`.
@MainActor
@Observable
final class UltraRunPlayer {
    enum Status: Sendable, Equatable { case idle, loading, playing, paused, jumping, failed }

    /// What the host does with a seek the listener asked for inside the run.
    enum SeekDecision: Sendable, Equatable {
        /// Seek the file to this second.
        case seek(TimeInterval)
        /// The seek lands at or past the part's end: it is the end of the part.
        case endOfPart
        /// The run moved itself with a load at the target: the host seeks nothing.
        case handled
    }

    /// The run loading, playing, paused or jumping, or the one that failed.
    private(set) var status: Status = .idle
    private(set) var run: UltraRun?
    private(set) var source: UltraRunSource?
    private(set) var origin: UltraRunOrigin = .screen
    private(set) var partIndex = 0
    /// "Later in the episode" is on screen: from step 3 of the jump until the 3 s timer that starts there fires (a stop,
    /// a Pause or a newer jump clears it sooner).
    private(set) var showsJumpNote = false
    /// Paused while the engine's load was in flight (a jump's own, or a part loading): Pause invalidated that load, so
    /// the next Play reloads the part at its start instead of resuming what is not there.
    private(set) var heldAtJump = false

    /// How far from the asked-for second a load may land before the part is called unplayable.
    private static let landingTolerance: TimeInterval = 3
    private static let noteDuration: Duration = .seconds(3)
    private static let announcementLimit: Duration = .seconds(3)

    @ObservationIgnored private weak var engine: (any PlaylistSegmentEngine)?
    @ObservationIgnored private let cue: any UltraCuePlaying
    @ObservationIgnored private let announcer: any UltraJumpAnnouncing
    @ObservationIgnored private let settings: () -> UltraRunSettings
    @ObservationIgnored private let resumeListener: () -> Void
    /// Whether the listener's episode should resume after a natural screen-run completion.
    /// Defaults to today's behavior; automatic End-of-Episode may veto it.
    @ObservationIgnored private let shouldResumeAfterNaturalEnd: () -> Bool
    @ObservationIgnored private let currentItemId: () -> String?
    @ObservationIgnored private let localFile: (String) -> URL?
    @ObservationIgnored private let account: () -> String?
    @ObservationIgnored private let onFinished: (UltraRun, String) -> Void
    @ObservationIgnored private let sleep: (Duration) async -> Void
    /// The background-task lease of an advance (`AudioManager.advanceProtection(name:)`), held by an Up Next run's first part load.
    @ObservationIgnored private let protectLoad: (String) -> (@Sendable () -> Void)?
    @ObservationIgnored private let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    /// Told once when a run that came from an Up Next row ends, with the row and how it ended. Never called for a screen run.
    @ObservationIgnored var onUpNextEnded: ((_ rowId: String, _ outcome: UltraUpNextOutcome) -> Void)?

    /// Bumped by everything that starts, ends or abandons work, so a task that wakes up after one bows out.
    @ObservationIgnored private var generation: UInt64 = 0
    /// Whether the listener's episode was playing when the session began, and which episode it was: read BEFORE
    /// `beginSegmentSession()`, which pauses it. Kept from the first run when a second one starts inside the session.
    @ObservationIgnored private var wasPlaying = false
    @ObservationIgnored private var stashedEpisodeId: String?
    /// The account the run started under: a done mark is that account's, and is dropped if another is active when it is earned.
    @ObservationIgnored private var boundAccount: String?
    /// The tail of the reaction chain.
    @ObservationIgnored private var pendingWork: Task<Void, Never>?
    /// The jump that owns the chime now playing, if any; `stopCueIfPlaying()` cuts it exactly once.
    @ObservationIgnored private var cueOwner: UInt64?
    @ObservationIgnored private var announceTask: Task<Void, Never>?
    @ObservationIgnored private var noteTask: Task<Void, Never>?
    /// Next arrived during the jump: skip the rest of the wait and play.
    @ObservationIgnored private var jumpCut = false
    /// The run itself is pausing the engine (the jump's step 1); the echo is not the listener's Pause.
    @ObservationIgnored private var ownPauseInFlight = false
    /// A part's load is in flight: from the moment it is asked for until its landing was checked. The jump's own paused
    /// load counts, including the window after step 4 where the engine was told to play but the load has not settled.
    @ObservationIgnored private var loadUnsettled = false
    /// The last in-part seek accepted while the load was unsettled. The load may land there instead of at its own start,
    /// so a skip right after a part begins is not read as a bad landing.
    @ObservationIgnored private var acceptedSeek: TimeInterval?
    /// The file second the part load in flight was asked to start at: where a skip pressed before that load lands builds from,
    /// because the engine's own position is still the part that was playing. Set by `scheduleLoad`, cleared when the load settles.
    @ObservationIgnored private var loadTarget: TimeInterval?
    /// A `.resumed` arrived while a part's load was in flight: a Play that landed before a paused load did, and the engine
    /// honours it. The load must then settle on `.playing` whatever it was asked for, or the row shows Play over sound.
    @ObservationIgnored private var resumedDuringLoad = false
    /// The advance lease an Up Next run's first part load holds (`protectLoad`), given back when that load settles or is abandoned.
    @ObservationIgnored private var loadLease: (@Sendable () -> Void)?

    init(engine: any PlaylistSegmentEngine, cue: any UltraCuePlaying, announcer: any UltraJumpAnnouncing,
         settings: @escaping () -> UltraRunSettings, resumeListener: @escaping () -> Void,
         currentItemId: @escaping () -> String?, localFile: @escaping (String) -> URL?,
         account: @escaping () -> String?, onFinished: @escaping (UltraRun, String) -> Void,
         sleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) },
         protectLoad: @escaping (String) -> (@Sendable () -> Void)? = { _ in nil },
         shouldResumeAfterNaturalEnd: @escaping () -> Bool = { true }) {
        self.engine = engine
        self.cue = cue
        self.announcer = announcer
        self.settings = settings
        self.resumeListener = resumeListener
        self.shouldResumeAfterNaturalEnd = shouldResumeAfterNaturalEnd
        self.currentItemId = currentItemId
        self.localFile = localFile
        self.account = account
        self.onFinished = onFinished
        self.sleep = sleep
        self.protectLoad = protectLoad
    }

    // MARK: - Reading the run

    var isJumping: Bool { status == .jumping }

    private var isLive: Bool {
        switch status {
        case .loading, .playing, .paused, .jumping: true
        case .idle, .failed: false
        }
    }

    private var currentPart: UltraPart? {
        guard let run, run.parts.indices.contains(partIndex) else { return nil }
        return run.parts[partIndex]
    }

    private var currentPartItemId: String? { run?.partItemId(partIndex) }

    /// The id of the run an Ultra screen started, for its rows to show; nil for an Up Next run, which owns the full player.
    var screenRunClipId: String? { origin == .screen ? run?.clipId : nil }

    /// Whether `clipId` is the run that plays now, or jumps: its row's button reads Pause.
    func isPlaying(clipId: String) -> Bool {
        origin == .screen && run?.clipId == clipId && (status == .playing || status == .jumping)
    }

    /// The joined time line: where the file position falls across the parts, and the length of them
    /// all. Nil when nothing is live. A failed run has no time line either: its session is over.
    func joinedProgress(filePosition: TimeInterval) -> (elapsed: TimeInterval, total: TimeInterval)? {
        guard let run, isLive else { return nil }
        return (run.joinedSeconds(part: partIndex, filePosition: filePosition), Double(run.totalSec))
    }

    /// What the full player's Previous and Next do now. Nil unless a run is loading, playing, paused or jumping.
    ///
    /// `nextGoesToAPart` mirrors `handleNext`. The part test comes first, so the settings closure (three `UserDefaults` reads in the
    /// app) is called only when Next could go to a part: a moment, or a topic's last part, reads none. The full player reads this
    /// once per body pass, and its body runs on every position tick while a run owns it.
    var controls: UltraRunControls? {
        guard isLive, let run else { return nil }
        let nextGoesToAPart = (status == .jumping || partIndex + 1 < run.parts.count) && !settings().nextLeavesTopic
        return UltraRunControls(kind: run.kind, nextGoesToAPart: nextGoesToAPart, fromUpNext: isUpNextRun)
    }

    // MARK: - Starting and stopping

    /// Plays `run` from its first part. A run already live is replaced inside the same session; if that run came from an
    /// Up Next row, it is reported as `.superseded(by: origin)` first.
    func play(_ run: UltraRun, source: UltraRunSource, origin: UltraRunOrigin = .screen) {
        guard let engine else {
            logger.debug("⟦ULTRA⟧ run: play ignored (no engine)")
            return
        }
        if isLive { endUpNextRun(.superseded(by: origin)) }
        let mine = bump()
        if !engine.isInSegmentSession {
            // Before the session begins: beginning it pauses the listener's episode, and after that the answer is no. The
            // intent, not the sound: an episode that is buffering has `engineIsPlaying` false and still means to play.
            wasPlaying = engine.engineIntendsPlayback
            stashedEpisodeId = currentItemId()
            engine.beginSegmentSession()
        }
        self.run = run
        self.source = source
        self.origin = origin
        boundAccount = account()
        partIndex = 0
        heldAtJump = false
        status = .loading
        logger.info("⟦ULTRA⟧ run: playing \(run.clipId, privacy: .public), \(run.parts.count) part(s)")
        if case .upNext(let rowId) = origin {
            // An Up Next row is often reached with the screen locked and nothing playing (an episode's end, the clip before it):
            // the transition that got here has already given its lease back, so the first part's load holds one of its own.
            loadLease = protectLoad("Up Next clip \(rowId)")
        }
        // The run's first load resolves its show's speed; every later part load keeps the listener's.
        scheduleLoad(part: 0, at: nil, autoPlay: true, keepingRate: false, mine: mine)
    }

    /// Pauses the run (during a jump too: Pause holds it). The engine answers with `.paused`.
    func pause() {
        guard status == .playing || status == .jumping else {
            logger.debug("⟦ULTRA⟧ run: pause ignored while \(String(describing: self.status), privacy: .public)")
            return
        }
        engine?.pauseSegment()
    }

    /// Resumes a paused run. One held at a jump reloads its part, as `interceptPlay()` does.
    func resume() {
        guard status == .paused else {
            logger.debug("⟦ULTRA⟧ run: resume ignored while \(String(describing: self.status), privacy: .public)")
            return
        }
        if heldAtJump {
            reloadHeldPart()
        } else {
            engine?.resumeSegment()
        }
    }

    /// Ends the run: the listener's episode comes back, resumed if it was playing (the resume rule). Returns the file
    /// position read BEFORE the end, because `endSegmentSession()` resets the engine's position to the stash.
    @discardableResult
    func stop(resume: Bool = true) -> TimeInterval {
        guard let engine else {
            logger.debug("⟦ULTRA⟧ run: stop with no engine: the run is dropped")
            endUpNextRun(.stopped)
            bump()
            reset()
            return 0
        }
        guard status != .idle else {
            logger.debug("⟦ULTRA⟧ run: stop ignored (idle)")
            return engine.enginePosition
        }
        let position = engine.enginePosition
        endUpNextRun(.stopped)
        bump()
        // After a failure the session is already over; nothing is ended twice.
        let resumeNow = status == .failed ? false : closeSession(resume: resume)
        reset()
        if resumeNow { resumeListener() }
        return position
    }

    /// "Keep listening from here": the done mark, then stop without the resume rule. The host plays the episode from
    /// the returned file position.
    func keepListening() -> TimeInterval {
        guard let engine else {
            logger.debug("⟦ULTRA⟧ run: keep listening ignored (no engine)")
            return 0
        }
        guard isLive, let run else {
            logger.debug("⟦ULTRA⟧ run: keep listening ignored while \(String(describing: self.status), privacy: .public)")
            return engine.enginePosition
        }
        let position = engine.enginePosition
        markDone(run)
        endUpNextRun(.keptListening)
        stop(resume: false)
        return position
    }

    // MARK: - The host's seams

    /// `PlayerManager.play()` asks first. During a jump the press is the run's (nothing extra: the jump goes on); a run
    /// held at a jump reloads its part at its start. Anything else is the engine's ordinary play.
    func interceptPlay() -> Bool {
        switch status {
        case .jumping:
            logger.debug("⟦ULTRA⟧ run: play during the jump: nothing extra")
            return true
        case .paused where heldAtJump:
            reloadHeldPart()
            return true
        default:
            return false
        }
    }

    /// `PlayerManager.seek` asks first. Nil when the run does not own the current item. A target before the part's start
    /// lands on that start, one at or past its end is the end of the part: a run never plays audio that is not in it.
    ///
    /// During the jump a seek cannot leave the part about to play (`partIndex` already names it, and it is loaded paused
    /// at its start), so it answers that start whatever the target, and the jump's landing check stays true. A seek
    /// accepted while a part's load is still in flight is remembered as a place the load may land (`acceptedSeek`). One while the
    /// run is held at a jump is the run's own (`.handled`): it loads the part at the target, which clears the hold.
    func seekDecision(forFileTarget target: TimeInterval) -> SeekDecision? {
        guard isLive, let part = currentPart, let id = currentPartItemId, currentItemId() == id else { return nil }
        let start = Double(part.startSec)
        if status == .jumping { return .seek(start) }
        if !(target >= start) {   // also catches NaN
            noteSeek(start)
            return .seek(start)
        }
        if target >= Double(part.endSec) { return .endOfPart }
        if heldAtJump, let run {
            // The Pause invalidated the engine's load, so a seek on its item is lost and Play would reload the part at its start:
            // the run loads the part paused at the target instead, as a skip or a scrub of the joined time line does.
            seek(toJoined: run.joinedSeconds(part: partIndex, filePosition: target))
            return .handled
        }
        noteSeek(target)
        return .seek(target)
    }

    /// A seek landed at or past the part's end: the same path as `.reachedEnd`.
    func handleEndOfPart() {
        guard isLive, status != .jumping else {
            logger.debug("⟦ULTRA⟧ run: end of part ignored (not in a part)")
            return
        }
        let index = partIndex
        enqueue { await self.handlePartEnd(index) }
    }

    /// Scrubbing the joined time line. In the same part it is a seek; in another it loads that part at the matching
    /// second. A run held at a jump loads the part too, even in the same one (paused, which clears the hold): the Pause
    /// invalidated the engine's load, so a seek would be lost and Play would reload the part at its start. Scrubbing is not a
    /// jump: no cue, no note.
    func seek(toJoined seconds: TimeInterval) {
        guard let run, let engine, isLive else {
            logger.debug("⟦ULTRA⟧ run: scrub ignored while \(String(describing: self.status), privacy: .public)")
            return
        }
        let target = run.location(forJoined: seconds)
        if target.part == partIndex, status != .jumping, !heldAtJump {
            engine.seekSegment(to: target.fileSec)
            noteSeek(target.fileSec)
            return
        }
        let autoPlay = status != .paused
        let mine = bump()
        partIndex = target.part
        heldAtJump = false
        if autoPlay { status = .loading }
        scheduleLoad(part: target.part, at: Int(target.fileSec), autoPlay: autoPlay, keepingRate: true, mine: mine)
    }

    /// Skip back or forward by `delta` seconds along the joined time line, as the seek bar moves: from where the run stands
    /// (or, while a part load is in flight, from where that load is going, so two quick presses add up) to the matching part and
    /// second. A skip never plays the chime or shows the note, and across a boundary it is a fresh part load, paused if the run
    /// is paused. It clamps at the clip's start and, past the clip's end, takes the done path. During the jump it cuts the chime
    /// and lands from the boundary (the start of the part that was about to play).
    ///
    /// A press that lands in the part whose load is still in flight does not seek the engine: its player still holds the outgoing
    /// item until the load's URL resolve finishes, so the seek would be lost and the load would land where the first press aimed.
    /// The load is asked for again at the new place, behind the one in flight: the run ignores the older load's landing.
    ///
    /// True when the run took the skip. False when no run is live, or the engine's current item is not one of the run's parts:
    /// the caller then goes on with its own seek.
    @discardableResult
    func skip(by delta: TimeInterval) -> Bool {
        guard isLive, let run, let engine, let current = currentItemId(), run.partIndex(forItemId: current) != nil else { return false }
        let elapsed: TimeInterval
        if status == .jumping {
            elapsed = run.joinedSeconds(part: partIndex, filePosition: Double(run.parts[partIndex].startSec))
        } else {
            let file = loadUnsettled ? (acceptedSeek ?? loadTarget ?? engine.enginePosition) : engine.enginePosition
            elapsed = run.joinedSeconds(part: partIndex, filePosition: file)
        }
        let target = max(0, elapsed + delta)
        logger.debug("⟦ULTRA⟧ run: skip \(delta) s → joined \(target)")
        if target >= Double(run.totalSec) {
            // Cuts a chime that is playing, and the note; the done path is the part-end path's, through the same chain.
            bump()
            enqueue { [weak self] in
                guard let self, self.isLive, let run = self.run else { return }
                self.endOfRun(run)
            }
            return true
        }
        let location = run.location(forJoined: target)
        // `loadTarget` is set only by `scheduleLoad`: the jump's own paused load has none, and a press inside it stays an accepted seek.
        if loadUnsettled, loadTarget != nil, location.part == partIndex, status != .jumping, !heldAtJump {
            logger.debug("⟦ULTRA⟧ run: skip during the part \(location.part + 1) load: asking for it again at \(Int(location.fileSec)) s")
            let autoPlay = status != .paused
            // The run is still loading, so an Up Next run's first load keeps its lease: the new load gives it back when it settles.
            let lease = loadLease
            loadLease = nil
            let mine = bump()
            loadLease = lease
            if autoPlay { status = .loading }
            scheduleLoad(part: location.part, at: Int(location.fileSec), autoPlay: autoPlay, keepingRate: true, mine: mine)
            return true
        }
        seek(toJoined: target)
        return true
    }

    // MARK: - Engine events

    /// Records and schedules; never ends the session from inside the engine's tick callback.
    func handle(_ event: SegmentPlaybackEvent) {
        switch event {
        case .reachedEnd(let itemId):
            guard isLive, itemId == currentPartItemId else {
                logger.debug("⟦ULTRA⟧ run: ignoring a stale end report for \(itemId, privacy: .private)")
                return
            }
            let index = partIndex
            enqueue { await self.handlePartEnd(index) }
        case .requestNext:
            handleNext()
        case .requestPrevious:
            handlePrevious()
        case .paused:
            handlePaused()
        case .resumed:
            if loadUnsettled { resumedDuringLoad = true }
            if status == .paused {
                status = .playing
                heldAtJump = false
            }
        case .failed(let itemId):
            guard isLive, itemId == currentPartItemId else {
                logger.debug("⟦ULTRA⟧ run: ignoring a failure report for \(itemId, privacy: .private)")
                return
            }
            // A failure while the chime plays must not wait behind the jump task that awaits it.
            if status == .jumping { bump() }
            enqueue { self.fail() }
        case .sessionEnded:
            // AudioManager restores A before reporting an Up Next stop, so the original run's resume rule can
            // check that the same episode came back. Screen-run stop keeps its existing paused behavior.
            let shouldResume = isUpNextRun && wasPlaying && stashedEpisodeId != nil && currentItemId() == stashedEpisodeId
            finishUpNextRun(.stopped)
            if shouldResume { resumeListener() }
        case .sessionReplaced(let itemId):
            // The same, because another episode started playing over the run.
            finishUpNextRun(.replacedByEpisode(itemId: itemId))
        }
    }

    private func handleNext() {
        guard isLive, let run else {
            logger.debug("⟦ULTRA⟧ run: Next ignored while \(String(describing: self.status), privacy: .public)")
            return
        }
        let leaves = settings().nextLeavesTopic
        if status == .jumping {
            if leaves {
                bump()
                enqueue { self.leaveByNext() }
            } else {
                // Cut the chime and the announcement wait; the jump itself goes on and plays the part now.
                logger.debug("⟦ULTRA⟧ run: Next during the jump: playing the part now")
                jumpCut = true
                stopCueIfPlaying()
                announceTask?.cancel()
            }
            return
        }
        let index = partIndex
        if !leaves, index + 1 < run.parts.count {
            enqueue { await self.jump(from: index) }
        } else {
            enqueue { self.leaveByNext() }   // item mode, or the last part: leaves the topic, no done mark
        }
    }

    private func handlePrevious() {
        guard isLive, let part = currentPart else {
            logger.debug("⟦ULTRA⟧ run: Previous ignored while \(String(describing: self.status), privacy: .public)")
            return
        }
        if status == .jumping, partIndex > 0 {
            // Replay the part that just ended, from its start.
            let ended = partIndex - 1
            let mine = bump()
            partIndex = ended
            heldAtJump = false
            status = .loading
            scheduleLoad(part: ended, at: nil, autoPlay: true, keepingRate: true, mine: mine)
        } else {
            // "Restart the stretch".
            enqueue {
                self.engine?.seekSegment(to: Double(part.startSec))
                self.noteSeek(Double(part.startSec))
            }
        }
    }

    private func handlePaused() {
        guard !ownPauseInFlight else {
            logger.debug("⟦ULTRA⟧ run: the engine's echo of the run's own pause is not the listener's")
            return
        }
        switch status {
        case .playing where !loadUnsettled:
            status = .paused
        case .playing, .jumping, .loading:
            // Pause invalidated the engine's load in flight (a jump's, or the jump's own after its play was asked for
            // but before it settled): the run holds, and Play reloads the part at its start.
            logger.info("⟦ULTRA⟧ run: paused while \(String(describing: self.status), privacy: .public) with a load in flight")
            bump()
            status = .paused
            heldAtJump = true
        case .paused, .idle, .failed:
            break
        }
    }

    // MARK: - Reactions (all run through the chain)

    /// A part reached its end, or a seek landed at it: the jump, or the end of the run.
    private func handlePartEnd(_ index: Int) async {
        guard isLive, status != .jumping, index == partIndex, let run else {
            logger.debug("⟦ULTRA⟧ run: end of part \(index + 1) is stale")
            return
        }
        if index + 1 < run.parts.count {
            await jump(from: index)
        } else {
            endOfRun(run)
        }
    }

    /// The end of the run: the last part ended, or a skip went past the clip's end. The done mark, then the session ends and the
    /// resume rule runs. An Up Next run keeps the session open instead, for the driver's next item.
    private func endOfRun(_ run: UltraRun) {
        markDone(run)
        if isUpNextRun {
            finishUpNextRun(.done)
        } else {
            stop(resume: shouldResumeAfterNaturalEnd())
        }
    }

    /// The jump. Every step after an await checks `generation == mine`, so a Pause, a Previous, a stop
    /// or a new run that arrived meanwhile ends it quietly.
    private func jump(from index: Int) async {
        guard let engine, let run, let source, isLive, index == partIndex, index + 1 < run.parts.count else {
            logger.debug("⟦ULTRA⟧ run: jump from part \(index + 1) is stale")
            return
        }
        let mine = bump()
        let next = index + 1
        partIndex = next
        status = .jumping
        heldAtJump = false
        jumpCut = false
        let flags = settings()
        logger.info("⟦ULTRA⟧ run: jump to part \(next + 1) (chime \(flags.jumpSound, privacy: .public), note \(flags.jumpNote, privacy: .public))")

        // Step 1: the part that was playing pauses (a Next or a seek past the end leaves it playing), and the next one
        // starts loading, paused, so it buffers while the chime plays. The intent counts as well as the rate: a part's end
        // silences the engine but keeps the intent to play (`finishClip`'s hand-off), and `isPlaying` mirrors the rate
        // late. A start `play()` deferred behind the audio session's activation reads only that intent, so left standing
        // it restarted the engine during the chime, and the paused load then put part 2 into a running player.
        if engine.engineIsPlaying || engine.engineIntendsPlayback {
            ownPauseInFlight = true
            engine.pauseSegment()
            ownPauseInFlight = false
        }
        let item = QueueItem.ultraPart(run: run, index: next, source: source, localFile: localFile(source.episodeGuid))
        loadUnsettled = true
        let load = Task { @MainActor in await engine.loadSegment(item, autoPlay: false, keepingRate: true) }
        await Task.yield()   // the paused load takes its first step before the chime starts
        guard generation == mine else { return }

        // Step 2: the chime plays to its end (a Next that arrived before it started skips it).
        if flags.jumpSound, !jumpCut {
            cueOwner = mine
            await cue.playCue()
            if cueOwner == mine { cueOwner = nil }
            guard generation == mine else { return }
        }

        // Step 3: the note, and the announcement after the chime, never over it. The announcer returns at once when no
        // screen reader runs, the app is not active, or the platform cannot tell when speech ends.
        if flags.jumpNote, !jumpCut {
            showJumpNote(mine)
            let text = UltraRunCopy.laterInEpisode
            let announcement = Task { @MainActor [announcer] in
                await announcer.announce(text, limit: Self.announcementLimit)
            }
            announceTask = announcement
            await announcement.value
            if announceTask == announcement { announceTask = nil }
            guard generation == mine else { return }
        }

        // Step 4: the part plays, ready or not. The engine's paused load honours a Play that arrives mid-load.
        status = .playing
        heldAtJump = false
        engine.resumeSegment()

        // Step 5: it must have landed where it was asked to.
        await load.value
        guard generation == mine, isLive else { return }
        let landedWell = landed(near: item.positionSeconds)
        settleLoad()
        if !landedWell {
            logger.error("⟦ULTRA⟧ run: part \(next + 1) landed off its start")
            fail()
        }
    }

    /// Loads a part and settles the run on it: `.playing` (or `.paused` for a paused load) when it landed, `.failed`
    /// when it did not. A load that wakes after a bump (a Pause, a stop, a newer load) does nothing.
    ///
    /// `keepingRate`: a run's later parts keep the rate the listener chose in it; only its first
    /// load resolves the show's speed.
    private func load(part index: Int, at fileSec: Int?, autoPlay: Bool, keepingRate: Bool, mine: UInt64) async {
        guard let engine, let run, let source, run.parts.indices.contains(index) else {
            logger.debug("⟦ULTRA⟧ run: load of part \(index + 1) dropped (no engine or no such part)")
            return
        }
        let item = QueueItem.ultraPart(run: run, index: index, source: source, startAt: fileSec,
                                       localFile: localFile(source.episodeGuid))
        await engine.loadSegment(item, autoPlay: autoPlay, keepingRate: keepingRate)
        guard generation == mine, isLive else {
            logger.debug("⟦ULTRA⟧ run: load of part \(index + 1) was superseded")
            return
        }
        let resumed = resumedDuringLoad
        let landedWell = landed(near: item.positionSeconds)
        settleLoad()
        guard landedWell else {
            logger.error("⟦ULTRA⟧ run: part \(index + 1) landed off its start")
            fail()
            return
        }
        status = (autoPlay || resumed) ? .playing : .paused
    }

    /// Asks for a part's load through the chain, marking it in flight from now (so a seek accepted before it starts
    /// is remembered too).
    private func scheduleLoad(part index: Int, at fileSec: Int?, autoPlay: Bool, keepingRate: Bool, mine: UInt64) {
        loadUnsettled = true
        let start = fileSec ?? run.flatMap { $0.parts.indices.contains(index) ? $0.parts[index].startSec : nil }
        loadTarget = start.map { TimeInterval($0) }
        enqueue { await self.load(part: index, at: fileSec, autoPlay: autoPlay, keepingRate: keepingRate, mine: mine) }
    }

    /// Whether the engine stands where the load was asked to start, or where the last seek accepted during it put it.
    private func landed(near requested: Int) -> Bool {
        guard let engine else { return false }
        let position = engine.enginePosition
        if abs(position - Double(requested)) <= Self.landingTolerance { return true }
        if let seek = acceptedSeek, abs(position - seek) <= Self.landingTolerance { return true }
        return false
    }

    /// The load is over: nothing in flight, nothing to remember, and the first load's lease given back. `bump()` runs it too, so a
    /// load that is abandoned (a stop, a Pause, a newer run) gives its lease back as well.
    private func settleLoad() {
        loadUnsettled = false
        acceptedSeek = nil
        loadTarget = nil
        resumedDuringLoad = false
        if let release = loadLease {
            loadLease = nil
            release()
        }
    }

    /// Remembers an in-part seek accepted while a load is in flight; a no-op otherwise.
    private func noteSeek(_ target: TimeInterval) {
        if loadUnsettled { acceptedSeek = target }
    }

    /// Play on a run held at a jump: the engine's load was invalidated by the Pause, so the part loads again at its
    /// start, playing.
    private func reloadHeldPart() {
        let index = partIndex
        let mine = bump()
        heldAtJump = false
        status = .loading
        scheduleLoad(part: index, at: nil, autoPlay: true, keepingRate: true, mine: mine)
    }

    /// The run cannot play: the session ends and the resume rule runs, but the run and its part stay so the row can show
    /// the failure block with that part's start.
    private func fail() {
        guard isLive else {
            logger.debug("⟦ULTRA⟧ run: failure ignored while \(String(describing: self.status), privacy: .public)")
            return
        }
        logger.error("⟦ULTRA⟧ run: part \(self.partIndex + 1) cannot play")
        if isUpNextRun {
            // The driver announces it and decides what plays next: no announcement here, the session stays open, no failure block.
            finishUpNextRun(.failed)
            return
        }
        bump()
        // The run keeps playing with the sheet closed, so no view can be relied on to say it failed: it is said here, once
        // (`isLive` above is false from now on, so a failed run cannot fail twice), without waiting for the speech, and not as
        // the jump's announcement task, which a later `stop()` would cancel. The announcer says nothing when no screen reader runs.
        let line = run?.kind == .topic ? UltraResultsCopy.topicCannotPlay : UltraResultsCopy.momentCannotPlay
        Task { @MainActor [announcer] in await announcer.announce(line, limit: .zero) }
        let resumeNow = closeSession(resume: true)
        status = .failed
        heldAtJump = false
        if resumeNow { resumeListener() }
    }

    // MARK: - Internals

    private var isUpNextRun: Bool {
        if case .upNext = origin { return true }
        return false
    }

    /// Takes the Up Next row off the run, so whatever path comes next reports nothing: an Up Next run is reported once.
    private func takeUpNextRow() -> String? {
        guard case .upNext(let rowId) = origin else { return nil }
        origin = .screen
        return rowId
    }

    private func reportUpNextEnd(_ rowId: String?, _ outcome: UltraUpNextOutcome) {
        guard let rowId else { return }
        logger.info("⟦ULTRA⟧ run: Up Next run \(rowId, privacy: .private) ended: \(String(describing: outcome), privacy: .public)")
        onUpNextEnded?(rowId, outcome)
    }

    /// Reports the end of an Up Next run (nothing for a screen run), leaving the run itself for the caller to close.
    private func endUpNextRun(_ outcome: UltraUpNextOutcome) {
        reportUpNextEnd(takeUpNextRow(), outcome)
    }

    /// A run ends without the player closing the session: the engine already did (`.sessionEnded`, `.sessionReplaced`), or an
    /// Up Next run leaves it open for the driver's next item (no resume rule). Reports an Up Next run after the reset, so a
    /// driver that starts the next run from it finds an idle player.
    private func finishUpNextRun(_ outcome: UltraUpNextOutcome, preservingSession: Bool? = nil) {
        let row = takeUpNextRow()
        bump()
        let keepSession = preservingSession ?? {
            switch outcome {
            case .done, .next, .failed, .superseded: true
            case .stopped, .keptListening, .replacedByEpisode: false
            }
        }()
        reset(preservingSession: keepSession)
        reportUpNextEnd(row, outcome)
    }

    /// Ends a session that the Up Next driver has closed. The stash is already restored; resume it with the existing
    /// listener rule only when this run's original episode is back. Ordinary PlayerManager playback hooks run on resume.
    func upNextSessionEnded(restoredParked: Bool) {
        let shouldResume = restoredParked && wasPlaying && stashedEpisodeId != nil && currentItemId() == stashedEpisodeId
        reset()
        if shouldResume { resumeListener() }
    }

    /// Next leaves the run: an Up Next run goes without a done mark and leaves the session open; a screen run stops.
    private func leaveByNext() {
        if isUpNextRun {
            guard isLive else {
                logger.debug("⟦ULTRA⟧ run: Next ignored while \(String(describing: self.status), privacy: .public)")
                return
            }
            finishUpNextRun(.next)
        } else {
            stop()
        }
    }

    /// Hands the finished run to the host for its done mark, with the account the run started under, but only while that account
    /// is still the active one: a mark earned under an account the listener has since left would be filed, or marked played, under
    /// the wrong one. The run ends either way; only the mark is dropped.
    private func markDone(_ run: UltraRun) {
        guard let bound = boundAccount, account() == bound else {
            logger.notice("⟦ULTRA⟧ run: done mark dropped for \(run.clipId, privacy: .public): the account is not the one the run started under")
            return
        }
        onFinished(run, bound)
    }

    /// Ends the engine's session. True when the listener's episode should now resume: it was playing before the run,
    /// and the engine put the same episode back (a server adopt may have swapped it).
    private func closeSession(resume: Bool) -> Bool {
        guard let engine else { return false }
        let shouldResume = resume && wasPlaying && engine.isInSegmentSession
        engine.endSegmentSession()
        guard shouldResume, let stashed = stashedEpisodeId else { return false }
        return currentItemId() == stashed
    }

    /// Back to idle with nothing remembered.
    private func reset(preservingSession: Bool = false) {
        status = .idle
        run = nil
        source = nil
        partIndex = 0
        heldAtJump = false
        if !preservingSession {
            wasPlaying = false
            stashedEpisodeId = nil
        }
        boundAccount = nil
        origin = .screen
    }

    /// Abandons whatever async work is in flight: invalidates it, cuts a playing chime, cancels the announcement wait
    /// and the note timer, and clears the note. Returns the new generation.
    @discardableResult
    private func bump() -> UInt64 {
        generation &+= 1
        settleLoad()
        stopCueIfPlaying()
        announceTask?.cancel()
        announceTask = nil
        noteTask?.cancel()
        noteTask = nil
        showsJumpNote = false
        return generation
    }

    /// `AudioManager.playCue()` has no cancellation handler: a task awaiting it stays suspended until the chime ends
    /// or this is called. Every path that abandons a jump comes through here, and only the first cuts the chime.
    private func stopCueIfPlaying() {
        guard cueOwner != nil else { return }
        cueOwner = nil
        cue.stopCue()
    }

    /// The note shows now and goes about 3 s later, on the injected `sleep` (no timer).
    private func showJumpNote(_ mine: UInt64) {
        showsJumpNote = true
        noteTask?.cancel()
        noteTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.sleep(Self.noteDuration)
            guard !Task.isCancelled, self.generation == mine else { return }
            self.showsJumpNote = false
        }
    }

    /// Chains `work` after the reaction before it. It runs only if nothing has bumped the generation since it was
    /// scheduled: a reaction to an event the world has already moved past is dropped.
    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = pendingWork
        let scheduled = generation
        pendingWork = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            guard self.generation == scheduled else {
                self.logger.debug("⟦ULTRA⟧ run: dropping a reaction scheduled before the run moved on")
                return
            }
            await work()
        }
    }
}
