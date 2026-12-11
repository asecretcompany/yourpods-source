import XCTest
@testable import YourPods

final class EpisodeFilterPredicateTests: XCTestCase {

    private func ep(guid: String = "g", pubDate: Date? = Date(timeIntervalSince1970: 1_700_000_000),
                    isPlayed: Bool = false, isStale: Bool = false) -> Episode {
        let e = Episode(guid: guid, title: "T", pubDate: pubDate)
        e.isPlayed = isPlayed
        e.isStale = isStale
        return e
    }

    // MARK: isUnplayed (explicit cutoff — pure)

    func test_isUnplayed_true_whenUnplayedNonStale_noCutoff() {
        XCTAssertTrue(EpisodeFilterPredicate.isUnplayed(ep(), markedPlayedBefore: nil))
    }
    func test_isUnplayed_false_whenPlayed() {
        XCTAssertFalse(EpisodeFilterPredicate.isUnplayed(ep(isPlayed: true), markedPlayedBefore: nil))
    }
    func test_isUnplayed_false_whenStale() {
        XCTAssertFalse(EpisodeFilterPredicate.isUnplayed(ep(isStale: true), markedPlayedBefore: nil))
    }
    func test_isUnplayed_respectsCutoff() {
        let cutoff = Date(timeIntervalSince1970: 1_700_000_000)
        let older = ep(pubDate: cutoff.addingTimeInterval(-1))
        let newer = ep(pubDate: cutoff.addingTimeInterval(1))
        XCTAssertFalse(EpisodeFilterPredicate.isUnplayed(older, markedPlayedBefore: cutoff),
                       "Episodes at/older than the cutoff are treated as already caught up")
        XCTAssertTrue(EpisodeFilterPredicate.isUnplayed(newer, markedPlayedBefore: cutoff))
    }

    // MARK: isDownloaded (closure-injected) / isInProgress (model state) — both pure

    func test_isDownloaded_usesClosureAndStaleGuard() {
        let e = ep(guid: "d1")
        XCTAssertTrue(EpisodeFilterPredicate.isDownloaded(e, isDownloaded: { $0 == "d1" }))
        XCTAssertFalse(EpisodeFilterPredicate.isDownloaded(e, isDownloaded: { _ in false }))
        let stale = ep(guid: "d1", isStale: true)
        XCTAssertFalse(EpisodeFilterPredicate.isDownloaded(stale, isDownloaded: { _ in true }),
                       "Stale episodes never count as downloaded")
    }
    func test_isInProgress_falseWhenStale() {
        let stale = ep(guid: "p1", isStale: true)
        stale.listenedSeconds = 120
        XCTAssertFalse(EpisodeFilterPredicate.isInProgress(stale),
                       "Stale episodes never count as in progress")
    }

    // MARK: isInProgress — started-not-finished (the episode-lens design)

    /// The reported bug. Every terminal action leaves a row in `actionMap` —
    /// completion and "mark as played" write `action:"play"` at `position == total`,
    /// "mark as unplayed" writes `action:"new"` — and nothing ever prunes the map
    /// (only a profile reset calls `removeAll()`). So "has an action" grew into
    /// "every episode the user has ever touched" and In Progress never emptied.
    func test_isInProgress_false_whenPlayed() {
        let e = ep(guid: "done", isPlayed: true)
        e.listenedSeconds = 3_600
        XCTAssertFalse(EpisodeFilterPredicate.isInProgress(e),
                       "A finished episode is not in progress, however loudly its play action persists")
    }

    /// EDGE: an action row exists but the playhead is at zero — this is exactly what
    /// "mark as unplayed" leaves behind (`action:"new"` + `listenedSeconds = 0`).
    func test_isInProgress_false_whenNotStarted() {
        let e = ep(guid: "reset")
        e.listenedSeconds = 0
        XCTAssertFalse(EpisodeFilterPredicate.isInProgress(e),
                       "An episode with no playhead has not been started")
    }

    func test_isInProgress_true_whenStartedAndUnfinished() {
        let e = ep(guid: "mid")
        e.listenedSeconds = 120
        XCTAssertTrue(EpisodeFilterPredicate.isInProgress(e))
    }

    // MARK: isUnplayed — an absent pubDate only matters against a cutoff

    /// A feed whose `<pubDate>` is missing or unparseable leaves `pubDate` nil
    /// (`RSSService` only assigns what `parseRSSDate` returns). With no "mark played
    /// before" cutoff there is nothing to compare the date against, so its absence
    /// must not make a never-played episode permanently invisible under Unplayed —
    /// the same episode is visible under All and Downloaded today.
    func test_isUnplayed_true_whenNoPubDateAndNoCutoff() {
        XCTAssertTrue(EpisodeFilterPredicate.isUnplayed(ep(pubDate: nil), markedPlayedBefore: nil),
                      "An undated, never-played episode is unplayed when no cutoff applies")
    }

    /// EDGE: with a cutoff, an undated episode cannot be shown to be newer than it, so
    /// it stays excluded — "mark everything before X as played" keeps its meaning.
    func test_isUnplayed_false_whenNoPubDateAndCutoffSet() {
        XCTAssertFalse(EpisodeFilterPredicate.isUnplayed(
            ep(pubDate: nil), markedPlayedBefore: Date(timeIntervalSince1970: 1_700_000_000)))
    }
}
