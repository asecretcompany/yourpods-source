import Foundation

/// Per-episode membership predicates for Library filters. Both lenses reach these
/// through `LibraryEpisodeList.matches` — the podcast lens
/// (`LibraryView.filteredSubscriptions`) asks whether any episode of a show matches,
/// the episode lens which episodes match — so the two can never diverge. Sharing
/// these predicates alone was not enough for that: the hide check used to live in
/// the episode lens, and Downloaded / In Progress silently skipped it on the podcast
/// side. Kept pure (no manager reads) via injected closures/cutoff.
enum EpisodeFilterPredicate {

    /// Unplayed against an explicit cutoff (testable, pure).
    ///
    /// `pubDate` is only consulted when there is a cutoff to compare it against.
    /// It used to be required unconditionally, which quietly made every episode of
    /// an undated feed invisible under Unplayed — `RSSService` leaves `pubDate` nil
    /// whenever `<pubDate>` is absent or `parseRSSDate` declines it, and the same
    /// episode still shows under All and Downloaded. With a cutoff set the guard is
    /// kept and still excludes: an undated episode cannot be shown to be newer than
    /// the cutoff, so "mark everything before X as played" keeps its meaning.
    static func isUnplayed(_ ep: Episode, markedPlayedBefore: Date?) -> Bool {
        guard !ep.isStale else { return false }
        guard !ep.isPlayed else { return false }
        guard let cutoff = markedPlayedBefore else { return true }
        guard let pubDate = ep.pubDate else { return false }
        return pubDate > cutoff
    }

    /// Unplayed using the episode's own podcast cutoff, excluding episodes the
    /// user has shelved (used by app code).
    ///
    /// `isHidden` is required rather than defaulted on purpose. Hidden episodes
    /// used to be excluded here for free, because every hide path wrote
    /// `isPlayed = true` and the `!ep.isPlayed` guard above caught them. Now
    /// that shelving no longer forges a play, a caller that forgets to pass
    /// hidden-ness would surface the user's whole shelved back catalogue as
    /// unplayed. Making the parameter mandatory turns that into a compile
    /// error instead of a silent regression.
    static func isUnplayed(_ ep: Episode, isHidden: (Episode) -> Bool) -> Bool {
        guard !isHidden(ep) else { return false }
        return isUnplayed(ep, markedPlayedBefore: ep.podcast?.effectiveSettings.markedPlayedBefore)
    }

    /// Downloaded: non-stale and present on disk.
    static func isDownloaded(_ ep: Episode, isDownloaded: (String) -> Bool) -> Bool {
        !ep.isStale && isDownloaded(ep.guid)
    }

    /// In progress: started but not finished (per the episode-lens design).
    ///
    /// Reads the episode's own playhead, deliberately *not* the sync action map.
    /// "Has an episode action" is not "is in progress", which is what this used to
    /// ask: finishing an episode and Mark as Played both write `action:"play"` at
    /// `position == total`, Mark as Unplayed writes `action:"new"`, and nothing
    /// prunes `actionMap` outside a profile reset. So membership only ever grew,
    /// into "every episode the user has ever touched", and the filter never
    /// emptied — completed episodes sat on the In Progress list forever.
    ///
    /// `isPlayed` + `listenedSeconds` are also exactly what the row's own progress
    /// bar draws from, so the list and the rows in it can no longer disagree.
    static func isInProgress(_ ep: Episode) -> Bool {
        guard !ep.isStale else { return false }
        guard !ep.isPlayed else { return false }
        return ep.listenedSeconds > 0
    }
}
