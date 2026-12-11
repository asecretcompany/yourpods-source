import Foundation
import Observation

/// The set of hidden episode GUIDs, in a form SwiftUI can observe.
///
/// Hidden-ness used to be stored as `Episode.isPlayed` on the `@Model`, so
/// every hide was an Observation-tracked write and every list that filtered on
/// it re-ran for free. Separating the two axes moved the state onto
/// `EpisodeActionSyncService` — a plain `Set` on a class SwiftUI does not
/// observe — and the exclusion kept working while the invalidation quietly
/// stopped: the episode was hidden on disk and still on screen until an
/// unrelated refresh happened to re-run the filter.
///
/// Every reader funnels through `EpisodeActionSyncService.isHidden(guid:)`, so
/// this one tracked property covers all of them at once — Home, the library,
/// the queue, search, the detail sheet, the Now Playing bar, and the CarPlay
/// and Watch list builders.
///
/// A type of its own rather than `@Observable` on the whole sync service,
/// because Observation tracks per *property*: making that 2,400-line class
/// observable would enrol every field it churns during a sync cycle, and a view
/// that read one of those while building its body would start re-running on
/// sync traffic. Hidden-ness is the one piece of that state the UI filters on.
///
/// Mutate through `guids` in place (`guids.insert(…)`) rather than reading,
/// copying and assigning back: the `@Observable` macro emits a `_modify`
/// accessor, so in-place mutation stays O(1) and does not copy the set. That
/// matters on the auto-hide-on-subscribe sweep, which hides hundreds of
/// episodes in one batch.
///
/// Pinned by `HiddenStateObservationTests`.
@MainActor
@Observable
final class HiddenEpisodesStore {
    var guids: Set<String> = []
}
