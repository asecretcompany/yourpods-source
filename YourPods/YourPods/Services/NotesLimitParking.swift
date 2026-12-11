import Foundation
import Observation
import os

/// The episodes whose notes the server refused for the account's episode limit (`episode_limit`), kept
/// per local profile.
///
/// The server holds live notes on at most 100 episodes per account. A note on an episode past that is refused, and the
/// refusal is final until the listener frees a slot (deletes the last live note on another episode). Pushing such a note
/// again on every sync would be refused every time, so the sync leaves a parked episode's live notes out of its pushes. They
/// stay on this device and stay dirty, and Notes says they are not syncing. A tombstone is never parked: the server never
/// refuses one for the limit, and sending one is how a slot gets freed.
///
/// Notes are not profile-scoped, but the server account is, so the park is kept per local profile id and persisted as one
/// JSON blob under `annotationEpisodeLimitParked` (`[profileId: [episodeUrl]]`). No code here counts slots:
/// the park is released whenever a delete is confirmed, for every profile (the limit is per account and the notes are
/// device-global), and the notes that still do not fit are refused, and parked, again.
@MainActor
@Observable
final class NotesLimitParking {
    /// The `UserDefaults` key of the persisted blob. One key for every profile: clearing one profile edits the blob.
    static let defaultsKey = "annotationEpisodeLimitParked"

    private static let logger = Logger(subsystem: "com.yourpods", category: "annotations")

    private let defaults: UserDefaults
    /// The parked episode URLs per profile id. A stored property, so a view that read it re-renders when it changes.
    private var parked: [String: Set<String>]

    /// - Parameter defaults: where the blob is kept. The app uses `.standard`; a test passes its own suite.
    init(defaults: UserDefaults) {
        self.defaults = defaults
        // A blob this build cannot read parks nothing: a parked episode only holds back pushes, and the next refusal parks it again.
        let stored = defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode([String: [String]].self, from: $0) } ?? [:]
        self.parked = stored.mapValues(Set.init).filter { !$0.value.isEmpty }
    }

    /// The episodes of `profileId` whose live notes are left out of the push.
    func parkedEpisodeUrls(profileId: String) -> Set<String> {
        parked[profileId] ?? []
    }

    /// Parks `episodeUrls` for `profileId`, on top of those already parked.
    func park(episodeUrls: Set<String>, profileId: String) {
        let merged = (parked[profileId] ?? []).union(episodeUrls)
        guard !merged.isEmpty, merged != parked[profileId] else { return }
        parked[profileId] = merged
        persist()
        Self.logger.info("Notes limit: \(episodeUrls.count) episode(s) parked for the profile — their live notes stay on this device until a delete frees a slot")
    }

    /// Releases every parked episode of `profileId`, so their live notes go out with the next push.
    func releaseAll(profileId: String) {
        guard parked[profileId] != nil else { return }
        parked[profileId] = nil
        persist()
        Self.logger.info("Notes limit: the profile's parked episodes are released — their notes are tried again on the next push")
    }

    /// Releases every parked episode of every profile. A confirmed delete frees a slot on the ACCOUNT's limit (`liveNoteEpisodesSQL`
    /// has no profile), and notes are shared by every local profile, so one profile seeing the delete is
    /// every profile's news. Over-releasing costs at most one refused push for a profile on another account.
    func releaseEverything() {
        guard !parked.isEmpty else { return }
        parked = [:]
        persist()
        Self.logger.info("Notes limit: every profile's parked episodes are released — their notes are tried again on the next push")
    }

    /// Writes the blob, or removes the key once nothing is parked for any profile: removed, never rewritten as an empty value.
    private func persist() {
        guard !parked.isEmpty else {
            defaults.removeObject(forKey: Self.defaultsKey)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        do {
            defaults.set(try encoder.encode(parked.mapValues { $0.sorted() }), forKey: Self.defaultsKey)
        } catch {
            Self.logger.error("Notes limit: the parked episodes were not saved: \(error.localizedDescription, privacy: .public)")
        }
    }
}
