import Foundation
import Observation

/// The set of favorited (starred) episode GUIDs, in a form SwiftUI can observe.
///
/// A direct sibling of `HiddenEpisodesStore`, and a separate type for the same
/// reason: Observation tracks per *property*, so making the whole 2,400-line
/// `EpisodeActionSyncService` observable would enrol every field it churns
/// during a sync cycle, and a view that read one of those while building its
/// body would start re-running on sync traffic. Favorited-ness is one of the two
/// pieces of that state the UI filters on; hidden-ness is the other.
///
/// Every reader funnels through `EpisodeActionSyncService.isFavorite(guid:)`, so
/// this one tracked property covers all of them at once — the row star, the
/// Favorites tab, the Home section, and the Library filter chip.
///
/// **Not a stored property on `Episode`.** Three reasons, each one a scar this
/// repo already carries:
///
/// 1. `Podcast.episodes` cascade-deletes, so an `isFavorite` column would
///    silently destroy a user's favorites when they unsubscribe from a show.
///    A GUID-keyed set outlives the model objects.
/// 2. A new stored property on a type reached through `@testable import` is the
///    known DerivedData layout-mismatch trap — it surfaces
///    as impossible assertion values rather than as a compile error.
/// 3. It would repeat the conflation that hidden-ness was extracted *out of*,
///    where one write carried exclusion, invalidation and durability at once.
///    Favorited and hidden are independent axes and stay that way.
///
/// Mutate through `guids` in place (`guids.insert(…)`) rather than reading,
/// copying and assigning back: the `@Observable` macro emits a `_modify`
/// accessor, so in-place mutation stays O(1) and does not copy the set.
///
/// Pinned by `FavoriteStateObservationTests`.
///
/// **`snapshots`** is what each star remembers about its episode, keyed
/// by the same GUID, so the Favorites list can draw a star whose `Episode` row is gone.
/// A separate property rather than a `[String: Snapshot]` in place of `guids`, so the
/// row star — which reads only `isFavorite(guid:)` — is not re-evaluated when a
/// snapshot's metadata is refreshed from the feed. Every key in `snapshots` is in
/// `guids`; the service keeps it that way on every write, and the persistence layer
/// re-enforces it on every read.
@MainActor
@Observable
final class FavoriteEpisodesStore {
    var guids: Set<String> = []
    var snapshots: [String: FavoriteEpisodeSnapshot] = [:]
}
