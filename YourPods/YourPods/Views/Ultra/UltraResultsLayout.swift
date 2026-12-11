import Foundation

// MARK: - The decisions of the results in the episode sheet
//
// Foundation only, on purpose: every rule here is a function of its arguments, so it runs in a host test with no SwiftUI, store or
// player behind it. The views (`UltraEpisodeResultsView` and its rows) ask these functions and draw the answer.

/// The sections of an unlocked episode's results (web `UltraEpisodeTabs`).
enum UltraResultsTab: Hashable { case all, summary, topics, moments, notes }

/// What the All section says where the topics would be.
enum UltraTopicsNotice: Equatable {
    /// Nothing: topics are listed, or the episode simply has none.
    case none
    /// The picker gave up: the line and Try again.
    case omitted
    /// A re-run is pending: the line and "Trying again", with no button.
    case retrying
}

/// The heading over the summary area of the results: the summary's own, or the bottom line's when one is shown (web `UltraEpisodeTabs`).
enum UltraSummaryHeading: Equatable { case summary, bottomLine }

/// What the summary area draws on a tab: its heading, the bottom line under it, whether the summary follows under a "Summary"
/// sub-heading, and whether the summary paragraph is drawn at all.
struct UltraSummaryBlock: Equatable {
    let heading: UltraSummaryHeading
    /// Non-nil exactly when `heading == .bottomLine`.
    let bottomLine: String?
    /// The "Summary" sub-heading over the summary: the Summary tab under a bottom line, when there is a summary.
    let summarySubheading: Bool
    let showsSummary: Bool
}

/// One chapter of Ultra's file on the All tab, with the claims that sit under it (`chapterNotes`).
struct UltraChapterRow: Equatable {
    let chapter: Chapter
    let notes: [UltraChapterNote]
}

/// The rows of the All tab's Chapters section, and how many claims matched no chapter (logged, never drawn).
struct UltraChapterRows: Equatable {
    let rows: [UltraChapterRow]
    let unmatchedNotes: Int
}

/// How the key points are drawn: today's plain list of strings, or the server's details, with a limit on All.
enum UltraKeyPointsMode: Equatable {
    case plain
    case detailed([UltraKeyPointDetail], limit: Int?)
}

/// The clip a key point's source card plays.
enum UltraSourceClip: Equatable {
    case moment(UltraMoment, wholeTopic: UltraTopic?)
    case topic(UltraTopic, number: Int)
}

/// What a row's run control shows for the run that is on now.
enum UltraRowRun: Equatable {
    case idle, loading, playing, paused, failed

    /// A run on this row that is loading, playing or paused: the row shows its live block.
    var isLive: Bool { self == .loading || self == .playing || self == .paused }
}

/// What pressing a row's run control does.
enum UltraRowAction: Equatable { case play, pause, resume, nothing }

/// The one line a jump shows on the results (web `JumpNote`): the note, or the neutral line while the note is off or not yet up.
enum UltraJumpLine: Equatable { case laterInEpisode, jumpingAhead }

/// The direction of a VoiceOver adjust on the joined time line.
enum UltraAdjustDirection: Equatable { case increment, decrement }

enum UltraResultsLayout {
    /// How many topics and moments the All section shows before "See all N".
    static let shownOnAll = 3
    /// How many key points the All section shows, when the response carries details, before "See all N" (web `UltraKeyPoints`).
    static let keyPointsShownOnAll = 6
    /// The step of a VoiceOver adjust on the joined time line, in seconds.
    static let adjustStepSec: TimeInterval = 15

    // MARK: Tabs and lists

    /// All, Summary, then Topics, Moments and Show notes only when there is something to show (web `tabs`).
    static func tabs(topics: Int, moments: Int, hasNotes: Bool) -> [UltraResultsTab] {
        var tabs: [UltraResultsTab] = [.all, .summary]
        if topics > 0 { tabs.append(.topics) }
        if moments > 0 { tabs.append(.moments) }
        if hasNotes { tabs.append(.notes) }
        return tabs
    }

    /// The topics a player can run, in the server's order (web `drawableTopics`). The decoder already drops a topic whose parts
    /// are malformed; this keeps a hand-built one from being drawn, counted or played as an episode.
    static func drawableTopics(_ topics: [UltraTopic]) -> [UltraTopic] {
        topics.filter { UltraTopic.partsAreValid($0.parts) }
    }

    /// The drawable topics by id: what a moment's `topicId` is looked up in. An id that names nothing here (a topic dropped for
    /// bad parts, or one the episode never had) offers no link.
    static func topicLookup(_ topics: [UltraTopic]) -> [String: UltraTopic] {
        Dictionary(drawableTopics(topics).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The topic a moment can play whole: its `topicId`, if the lookup has it.
    static func wholeTopic(for moment: UltraMoment, in lookup: [String: UltraTopic]) -> UltraTopic? {
        moment.topicId.flatMap { lookup[$0] }
    }

    /// The moments a player can run, in the server's order: a start at or after zero and an end after the start, the rule
    /// `UltraRun(moment:)` applies. Any other is not drawn or counted for a tab, so a bad range from the wire cannot reach the clock
    /// arithmetic.
    static func drawableMoments(_ moments: [UltraMoment]) -> [UltraMoment] {
        moments.filter { $0.startSec >= 0 && $0.endSec > $0.startSec }
    }

    /// A topic's length in seconds: its parts added up, a backwards part counting nothing, clamped to `maxSec`. Added as `Double`,
    /// so wire ints of any size neither overflow nor trap. (`totalSec` on the wire is only a label.)
    static func topicLength(_ parts: [UltraPart]) -> Int {
        var total = 0.0
        for part in parts { total += max(0, Double(part.endSec) - Double(part.startSec)) }
        return Int(min(total, Double(maxSec)))
    }

    /// A position or length as whole seconds, in `0...maxSec`: NaN reads as zero and infinity as the cap, so `Int(_:)` can never trap.
    static func wholeSeconds(_ seconds: TimeInterval) -> Int {
        guard !seconds.isNaN else { return 0 }
        return Int(min(max(seconds, 0), Double(maxSec)))
    }

    /// A whole-second wire value kept inside `0...maxSec`.
    private static func clamped(_ seconds: Int) -> Int { min(max(seconds, 0), maxSec) }

    // MARK: The episode map

    /// The map rows a tab shows: the full map on All, a compact one of its own rows on Topics and Moments, none on
    /// Summary and Show notes.
    static func mapRows(for tab: UltraResultsTab) -> UltraMapRows? {
        switch tab {
        case .all: .all
        case .topics: .topics
        case .moments: .moments
        case .summary, .notes: nil
        }
    }

    // MARK: Who is on the episode

    /// The "In this episode" chips draw on All only, and only for an episode whose response carried at least one person (web
    /// `UltraEpisodeTabs`). A missing or empty roster draws nothing: no heading either.
    static func showsRoster(tab: UltraResultsTab, roster: [UltraPerson]?) -> Bool {
        tab == .all && !(roster ?? []).isEmpty
    }

    // MARK: The summary area

    /// The headings and paragraphs of the summary area on `tab` (web `UltraEpisodeTabs`).
    ///
    /// A bottom line that is shown leads the area under its own heading. On All it takes the summary's place: no "Summary" heading and
    /// no summary paragraph. On Summary the summary follows under a "Summary" sub-heading, when there is one. A bottom line is never
    /// translated, so while the summary is shown translated it is not shown at all, and the translated summary keeps its "Summary"
    /// heading and its place (the web reads `tr?.summary ? undefined : bottomLine`).
    static func summaryBlock(tab: UltraResultsTab, bottomLine: String?, hasSummary: Bool, summaryTranslated: Bool) -> UltraSummaryBlock {
        guard let shown = summaryTranslated ? nil : bottomLine else {
            return UltraSummaryBlock(heading: .summary, bottomLine: nil, summarySubheading: false, showsSummary: hasSummary)
        }
        let summaryFollows = tab == .summary && hasSummary
        return UltraSummaryBlock(heading: .bottomLine, bottomLine: shown, summarySubheading: summaryFollows, showsSummary: summaryFollows)
    }

    // MARK: Key points

    /// How the key points are drawn: the server's details (the first six on All, every one on Summary), or today's plain list of
    /// strings when the response has no details.
    static func keyPointsMode(details: [UltraKeyPointDetail]?, tab: UltraResultsTab) -> UltraKeyPointsMode {
        guard let details, !details.isEmpty else { return .plain }
        return .detailed(details, limit: tab == .all ? keyPointsShownOnAll : nil)
    }

    /// The clip a key point's card plays, from its ids only and never by time: the `momentId` if it names a moment a player can
    /// run (with its whole topic, when that is one a player can run too), else the `topicId` if it names a topic a player can run, with
    /// its place among the drawable topics (the map's lane number), else nil. A re-run clears the ids, so no card is drawn for them.
    /// Both lists are filtered here, so a hand-built one cannot draw a card that cannot play.
    static func sourceClip(for detail: UltraKeyPointDetail, moments: [UltraMoment], topics: [UltraTopic]) -> UltraSourceClip? {
        if let momentId = detail.momentId, let moment = drawableMoments(moments).first(where: { $0.id == momentId }) {
            return .moment(moment, wholeTopic: wholeTopic(for: moment, in: topicLookup(topics)))
        }
        let drawable = drawableTopics(topics)
        if let topicId = detail.topicId, let index = drawable.firstIndex(where: { $0.id == topicId }) {
            return .topic(drawable[index], number: index + 1)
        }
        return nil
    }

    /// The text of the key point at `index`. A translation is used by position, and only while it lines up with the details: the same
    /// number of key points, and this one still reads as the detail's own text. Anything else shows the detail's text as sent. An
    /// index outside the details is empty.
    static func keyPointText(at index: Int, details: [UltraKeyPointDetail], keyPoints: [String]?, overlay: UltraTextOverlay?) -> String {
        guard details.indices.contains(index) else { return "" }
        let own = details[index].text
        guard let keyPoints, keyPoints.count == details.count, keyPoints[index] == own,
              let translated = overlay?.keyPoint(at: index, of: details.count) else { return own }
        return translated
    }

    // MARK: Ultra's chapters on All

    /// The key a claim finds its chapter by: the chapter's start truncated to whole seconds (244.6 is 244, never rounded), as the server
    /// matches `chapterStartSec`. A start that is not finite, is before zero or is past `maxSec` has no key, so `Int(_:)` is never asked
    /// about it and nothing can be matched to it.
    static func noteChapterKey(_ startTime: Double) -> Int? {
        guard startTime.isFinite, startTime >= 0, startTime <= Double(maxSec) else { return nil }
        return Int(startTime.rounded(.towardZero))
    }

    /// Ultra's chapters as the All tab lists them, each with its claims (`chapterNotes`).
    ///
    /// The rows are the chapters that are not hidden (`toc: false`) and start at a finite time at or after zero, in the list's order. A
    /// claim goes under the first row whose `noteChapterKey` is its `chapterStartSec`, so two chapters that truncate to the same second
    /// never both have it, and a hidden chapter never takes a key from the visible one beside it. Claims keep the server's order. One that
    /// matches no row is not drawn and is counted. Silent and O(chapters + claims), because the results view's body runs on every
    /// playback tick: the count is logged by the section's keyed task.
    static func chapterRows(_ chapters: [Chapter], notes: [UltraChapterNote]?) -> UltraChapterRows {
        let visible = chapters.filter { !$0.isHidden && $0.startTime.isFinite && $0.startTime >= 0 }
        var owner: [Int: Int] = [:]
        for (index, chapter) in visible.enumerated() {
            if let key = noteChapterKey(chapter.startTime), owner[key] == nil { owner[key] = index }
        }
        var claims = [[UltraChapterNote]](repeating: [], count: visible.count)
        var unmatched = 0
        for note in notes ?? [] {
            if let index = owner[note.chapterStartSec] { claims[index].append(note) } else { unmatched += 1 }
        }
        return UltraChapterRows(rows: visible.indices.map { UltraChapterRow(chapter: visible[$0], notes: claims[$0]) },
                                unmatchedNotes: unmatched)
    }

    /// The Chapters section draws on All only, and only when Ultra's file has a chapter to list (web `UltraEpisodeTabs`, since
    /// 2026-10-05). It has no heading of its own without rows.
    static func showsChapters(tab: UltraResultsTab, rows: [UltraChapterRow]) -> Bool {
        tab == .all && !rows.isEmpty
    }

    // MARK: Meta lines

    /// "18 min · 3 parts", or "7 min" for one part (web `topicMetaLabel`; minutes only, no hours form, so
    /// 3,700 s reads "62 min"). The length is the total seconds rounded to the nearest minute, at least one.
    static func topicMeta(totalSec: Int, parts: Int) -> String {
        let minutes = max(1, Int((Double(clamped(totalSec)) / 60).rounded()))
        let length = UltraResultsCopy.topicLength(minutes: minutes)
        guard parts > 1 else { return length }
        return UltraResultsCopy.topicMeta(length: length, parts: parts)
    }

    /// The most seconds a length or a time is formatted for (a million hours): a hostile wire value can neither overflow the
    /// arithmetic nor reach a formatter at a size it was never asked for.
    static let maxSec = 3_600_000_000

    /// "12:34–13:39 · 1:05": where a moment starts and stops, then how long it is. Both ends are clamped first.
    static func momentMeta(startSec: Int, endSec: Int) -> String {
        let start = clamped(startSec)
        let end = clamped(endSec)
        return UltraResultsCopy.momentMeta(start: DurationFormatting.timestamp(TimeInterval(start)),
                                           end: DurationFormatting.timestamp(TimeInterval(end)),
                                           length: DurationFormatting.timestamp(TimeInterval(max(0, end - start))))
    }

    // MARK: What the All section says where the topics would be

    /// Web: the omitted section shows only for an episode with no drawable topics whose picker gave up. While a re-run is pending
    /// the button is replaced by the retrying line. An episode that simply has no topics, or a house re-run over listed topics,
    /// says nothing.
    static func topicsNotice(hasTopics: Bool, omitted: Bool, retrying: Bool) -> UltraTopicsNotice {
        guard !hasTopics, omitted else { return .none }
        return retrying ? .retrying : .omitted
    }

    /// A Try again that did not go through: the store recorded a refusal, or the server rate-limited the call (which records none).
    static func tryAgainFailed(refusal: UltraAttemptRefusal?, rateLimited: Bool) -> Bool {
        refusal != nil || rateLimited
    }

    // MARK: A row's run control

    /// What this row's control shows: the run player's state if the run on now is this row's, else idle.
    static func rowRun(clipId: String, runClipId: String?, status: UltraRunPlayer.Status) -> UltraRowRun {
        guard runClipId == clipId else { return .idle }
        switch status {
        case .idle: return .idle
        case .loading: return .loading
        case .playing, .jumping: return .playing   // the button reads Pause during the jump
        case .paused: return .paused
        case .failed: return .failed
        }
    }

    /// Pressing the control. It stays enabled while loading, as a disabled control drops VoiceOver and keyboard focus, but does nothing.
    static func action(for state: UltraRowRun) -> UltraRowAction {
        switch state {
        case .idle, .failed: .play
        case .loading: .nothing
        case .playing: .pause
        case .paused: .resume
        }
    }

    /// The jump line: "Later in the episode" from step 3 of the jump until its 3 s are up, the neutral line for the rest of the
    /// jump, and nothing once the run is over. Only for a run that is one of this screen's clips (`ownClipIds`: the topics and
    /// moments of the result on show): another episode's run, or one started elsewhere, shows nothing here.
    static func jumpLine(status: UltraRunPlayer.Status, showsJumpNote: Bool, runClipId: String?,
                         ownClipIds: Set<String>) -> UltraJumpLine? {
        guard let runClipId, ownClipIds.contains(runClipId) else { return nil }
        switch status {
        case .idle, .failed: return nil
        case .jumping: return showsJumpNote ? .laterInEpisode : .jumpingAhead
        case .loading, .playing, .paused: return showsJumpNote ? .laterInEpisode : nil
        }
    }

    // MARK: The player while a run owns it

    /// Whether the run owns the in-app player: it is on (loading, playing, paused or jumping) and the engine's current item is one of
    /// its parts. A run that is idle or failed has no session, and an item that is not a part means another episode took the engine:
    /// either way the player is the episode's own and draws nothing of the run. The item is judged only for a run that is on, so a
    /// player with no run (nearly always) reads nothing per position tick.
    static func ownsPlayer(status: UltraRunPlayer.Status, itemIsRunPart: @autoclosure () -> Bool) -> Bool {
        switch status {
        case .loading, .playing, .paused, .jumping: itemIsRunPart()
        case .idle, .failed: false
        }
    }

    /// Whether a play control shows its spinner (and says "Loading"). The engine sets its buffering flag for every part load, the
    /// jump's own paused load included; during the jump the control reads Pause and the spinner waits until the part
    /// plays. Outside a jump this is the engine's flag, as it always was.
    static func showsLoading(isBuffering: Bool, isJumping: Bool) -> Bool {
        isBuffering && !isJumping
    }

    // MARK: The episode the player's controls act on

    /// The episode behind the player's episode-level controls (Add Note, Share Episode and Share Position, Details and Hide).
    ///
    /// While a run owns the player the engine's current item is one of its PARTS: its id is `ultra-topic:…#n` and its title is the
    /// topic's, so a note or a share keyed to it names an episode that does not exist. Those controls act on the run's source episode
    /// instead. The file position they send is already episode time (a part plays the episode's own file).
    struct PlayerEpisode: Equatable, Sendable {
        let guid: String
        let podcastUrl: String
        let audioUrl: String
        let title: String
        let podcastTitle: String
        let artworkUrl: String?
        let transcriptUrl: String?
        /// Whether this is the run's source episode rather than the engine's current item.
        let isRunSource: Bool
    }

    /// The episode the player's controls act on: the run's source while a run owns the player (`ownsPlayer`, the one gate each player
    /// view computes) and the engine's current item is one of its parts, and the item itself in every other case. A source has no
    /// transcript address, and the player hides its Transcript while a run owns it.
    static func playerEpisode(for item: QueueItem, runSource: UltraRunSource?, ownsPlayer: Bool) -> PlayerEpisode {
        if ownsPlayer, item.isUltraRunPart, let source = runSource {
            return PlayerEpisode(guid: source.episodeGuid, podcastUrl: source.podcastUrl, audioUrl: source.audioUrl,
                                 title: source.episodeTitle, podcastTitle: source.podcastTitle, artworkUrl: source.artworkUrl,
                                 transcriptUrl: nil, isRunSource: true)
        }
        return PlayerEpisode(guid: item.id, podcastUrl: item.podcastUrl, audioUrl: item.audioUrl, title: item.title,
                             podcastTitle: item.podcastTitle, artworkUrl: item.artworkUrl, transcriptUrl: item.transcriptUrl,
                             isRunSource: false)
    }

    // MARK: The player while an Up Next clip owns it

    /// The line under the run's title in the full player and the mini player.
    ///
    /// A screen run is started from an episode's own screen, so the podcast alone is enough there. An Up Next clip can come from any
    /// episode of any show, so while one owns the player the line names its episode too: "{episode} · {podcast}".
    /// In every other case it is the item's podcast, as it always was. `separator` is the middle dot on screen and the
    /// list separator in a spoken label.
    static func playerSubtitle(for item: QueueItem, runSource: UltraRunSource?, origin: UltraRunOrigin, ownsPlayer: Bool,
                               separator: String = " \u{00B7} ") -> String {
        guard ownsPlayer, item.isUltraRunPart, origin != .screen, let source = runSource else { return item.podcastTitle }
        return [source.episodeTitle, source.podcastTitle].filter { !$0.isEmpty }.joined(separator: separator)
    }

    /// The time line the mini player's progress line draws: the clip's own (joined) length for an Up Next run, nil for a screen run,
    /// whose bar stays in file time, and nil when nothing is live.
    static func upNextTimeline(origin: UltraRunOrigin, progress: (elapsed: TimeInterval, total: TimeInterval)?)
        -> (elapsed: TimeInterval, total: TimeInterval)? {
        origin == .screen ? nil : progress
    }

    /// The listed clip row an Up Next run was started from, or nil: for a screen run, for a row that has left Up Next, and for an
    /// episode row that happens to share the id. The mini player hands it to the episode sheet so Details leads with the clip.
    static func upNextClipRow(origin: UltraRunOrigin, queue: [QueueItem]) -> QueueItem? {
        guard case .upNext(let rowId) = origin else { return nil }
        return queue.first { $0.id == rowId && $0.queueClip != nil }
    }

    // MARK: The reads

    /// The sheet reads an episode's results only when the podcast's read or the request list says it is ready.
    static func shouldLoadEpisode(held: UltraEpisodeState?, request: UltraRequest?) -> Bool {
        held?.state == .ready || request?.state == .ready
    }

    // MARK: The joined time line

    /// Where a VoiceOver step lands: 15 s either way, kept inside the run. An unknown position reads as the start and an unknown
    /// or empty length goes nowhere.
    static func adjustedSeek(elapsed: TimeInterval, total: TimeInterval, direction: UltraAdjustDirection) -> TimeInterval {
        let end = total.isFinite && total > 0 ? total : 0
        let from = elapsed.isNaN ? 0 : min(max(elapsed, 0), end)
        let step = direction == .increment ? adjustStepSec : -adjustStepSec
        return min(max(from + step, 0), end)
    }
}
