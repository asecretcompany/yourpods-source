// YourPods/YourPods/Services/EpisodeExport/EpisodeNoteUltraReading.swift
import Foundation

/// The Ultra reads the export needs, and nothing else. There is deliberately no unlock requirement here: an export
/// reads results the listener already paid for and never buys any.
@MainActor
protocol EpisodeNoteUltraReading: AnyObject {
    var isEnabled: Bool { get }
    var isConnected: Bool { get }
    /// What the store holds for the episode, if anything.
    func exportHeldState(for subject: UltraSubject) -> UltraEpisodeState?
    /// Whether the podcast's read or the request list says the episode is ready: the gate the episode sheet puts before
    /// every results read (`UltraResultsLayout.shouldLoadEpisode`). Without it a read would go out for an episode that was
    /// never unlocked, and the export may only read Ultra for an episode already unlocked.
    func exportIsReportedReady(for subject: UltraSubject) -> Bool
    /// `GET /ultra/episodes?feedUrl=`, fresh: the podcast's states, which say which episodes are ready. The store refuses a
    /// feed outside the library by itself, so a browsed podcast's address never leaves the device.
    func exportLoadFeed(_ subject: UltraSubject) async
    /// `GET /ultra/episode`: a read that spends nothing, skipped by the store when results are already held.
    func exportLoad(_ subject: UltraSubject) async
}

// Named `export…`, not `episode(for:)` / `loadEpisode`, and forwarded explicitly: a defaulted `fresh:` parameter on the
// wrapped method must not be left to witness a protocol requirement (a witness whose signature differs is silently never called).
extension UltraStore: EpisodeNoteUltraReading {
    func exportHeldState(for subject: UltraSubject) -> UltraEpisodeState? { episode(for: subject) }
    func exportIsReportedReady(for subject: UltraSubject) -> Bool {
        let index = requestIndex
        let request = subject.keys.lazy.compactMap { index[$0] }.first
        return UltraResultsLayout.shouldLoadEpisode(held: episode(for: subject), request: request)
    }
    func exportLoadFeed(_ subject: UltraSubject) async { await loadFeed(feedUrl: subject.podcastUrl, fresh: true) }
    func exportLoad(_ subject: UltraSubject) async { await loadEpisode(subject, fresh: false) }
}
