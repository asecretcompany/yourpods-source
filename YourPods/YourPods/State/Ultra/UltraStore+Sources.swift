import Foundation
import os

private let sourcesLogger = Logger(subsystem: "com.yourpods", category: "ultra")

/// A file address as a reader sees it: an empty string is no address, since no loader can use it.
private func fileAddress(_ raw: String?) -> String? {
    raw.flatMap { $0.isEmpty ? nil : $0 }
}

/// What the store says about an episode's Ultra files. These read the states the store holds, or ask for them through
/// `loadEpisode`. Nothing here is persisted, and nothing runs on a playback tick: a view reads them through a `TrackedValue`.
extension UltraStore {

    /// The address of Ultra's transcript or chapters file for the subject. Nil unless the store shows the subject's results (Ultra is
    /// on, or its podcast is a showcase podcast) and the row has results.
    func ultraFileURL(kind: UltraSourceKind, subject: UltraSubject) -> String? {
        guard showsResults(for: subject), let row = episode(for: subject), Self.hasResults(row) else { return nil }
        switch kind {
        case .transcript: return fileAddress(row.transcriptUrl)
        case .chapters: return fileAddress(row.chaptersUrl)
        }
    }

    /// Whether Ultra's files may exist for the subject: the store shows its results, the row is ready, and either its results are not
    /// loaded yet (so nothing says there is no file) or they name a transcript file.
    func ultraFilesMayExist(subject: UltraSubject) -> Bool {
        guard showsResults(for: subject), let row = episode(for: subject), row.state == .ready else { return false }
        return !Self.hasResults(row) || fileAddress(row.transcriptUrl) != nil
    }

    /// The length Ultra measured for the subject's audio. Nil unless the store shows the subject's results and the row has results.
    func ultraMeasuredDurationSec(subject: UltraSubject) -> Int? {
        guard showsResults(for: subject), let row = episode(for: subject), Self.hasResults(row) else { return nil }
        return row.measuredDurationSec
    }

    /// Loads the per-episode results for a ready row that has none, behind `showsResults(for:)` (Ultra is on, or the podcast is a
    /// showcase podcast), isConnected and !isRateLimited (the guards `EpisodeDetailSheet.loadUltraResults` and `rereadWhileRetrying`
    /// apply). Sends nothing in any other state, and logs each guard that fires (`⟦ULTRA⟧ prepareUltraFiles skipped: …`).
    ///
    /// A showcase episode has no `/requests` row, so nothing says it is ready until its podcast's states are read: with no row held,
    /// the podcast is read first. This is the read's trigger when a showcase episode plays or its transcript opens.
    func prepareUltraFiles(subject: UltraSubject) async {
        guard showsResults(for: subject) else {
            sourcesLogger.debug("⟦ULTRA⟧ prepareUltraFiles skipped: store not enabled and not a showcase feed")
            return
        }
        guard isConnected else {
            sourcesLogger.debug("⟦ULTRA⟧ prepareUltraFiles skipped: offline")
            return
        }
        guard !isRateLimited else {
            sourcesLogger.debug("⟦ULTRA⟧ prepareUltraFiles skipped: rate limited")
            return
        }
        if episode(for: subject) == nil, isShowcase(feedKey: subject.feedKey) {
            await loadFeed(feedUrl: subject.podcastUrl, fresh: false)
        }
        guard let row = episode(for: subject), row.state == .ready else {
            sourcesLogger.debug("⟦ULTRA⟧ prepareUltraFiles skipped: no ready row for the episode")
            return
        }
        guard !Self.hasResults(row) else {
            sourcesLogger.debug("⟦ULTRA⟧ prepareUltraFiles skipped: the results are already held")
            return
        }
        await loadEpisode(subject)
    }

    /// Ultra's side of the transcript reader: the closures the presentation provider holds, so the reader never
    /// names the store. Each keys the reader's descriptor as the store's subject. A descriptor with no subject (a feed address
    /// with no feed key) carries only the listener's two settings levels, and every other closure answers its default.
    ///
    /// The store is held weakly, as every closure the app root hands out holds it; a lookup that outlives it answers the defaults.
    func transcriptLookup() -> UltraTranscriptLookup {
        UltraTranscriptLookup(
            inputs: { [weak self] descriptor in
                guard let self else { return Self.noSourceInputs }
                let settings = self.sourceSettings(kind: .transcript, feedUrl: descriptor.id.feedURL)
                guard let subject = Self.subject(of: descriptor) else {
                    return TranscriptSourceInputs(episodeChoice: nil, podcastOverride: settings.podcastOverride,
                                                  global: settings.global, ultraURL: nil)
                }
                return TranscriptSourceInputs(episodeChoice: self.sourceChoice(kind: .transcript, subject: subject),
                                              podcastOverride: settings.podcastOverride, global: settings.global,
                                              ultraURL: self.ultraFileURL(kind: .transcript, subject: subject))
            },
            choose: { [weak self] source, kind, descriptor in
                guard let self, let subject = Self.subject(of: descriptor) else {
                    sourcesLogger.debug("⟦ULTRA⟧ source pick skipped: the episode has no Ultra subject")
                    return
                }
                self.chooseSource(kind: kind, subject: subject, source: source)
            },
            prepare: { [weak self] descriptor in
                guard let self, let subject = Self.subject(of: descriptor) else {
                    sourcesLogger.debug("⟦ULTRA⟧ prepareUltraFiles skipped: the episode has no Ultra subject")
                    return
                }
                await self.prepareUltraFiles(subject: subject)
            },
            mayExist: { [weak self] descriptor in
                // The cheap gate first: an account with neither Ultra nor a showcase list pays one read, not a subject (a feed-key parse).
                guard let self, self.mayShowResults, let subject = Self.subject(of: descriptor) else { return false }
                return self.ultraFilesMayExist(subject: subject)
            },
            measuredDurationSec: { [weak self] descriptor in
                // The cheap gate first, as in `mayExist`.
                guard let self, self.mayShowResults, let subject = Self.subject(of: descriptor) else { return nil }
                return self.ultraMeasuredDurationSec(subject: subject)
            },
            ratingTarget: { [weak self] descriptor in
                // The flag first, as in `mayExist`.
                guard let self, self.isEnabled, let subject = Self.subject(of: descriptor) else { return nil }
                return self.ratingTarget(for: subject, kind: .transcript)
            },
            votes: { [weak self] in self?.voteBook })
    }

    /// What a reader without a store (or an episode the store cannot key) reads: no pick, no settings, no file.
    private static let noSourceInputs = TranscriptSourceInputs(episodeChoice: nil, podcastOverride: nil, global: nil, ultraURL: nil)

    /// The store's subject for a transcript descriptor, or nil when the server could not be asked about it.
    private static func subject(of descriptor: TranscriptEpisodeDescriptor) -> UltraSubject? {
        UltraSubject(podcastUrl: descriptor.id.feedURL, guid: descriptor.id.guid, audioUrl: descriptor.audioURL)
    }
}

// MARK: - Ultra's chapters, for the chapter coordinator

/// The coordinator reaches Ultra only through this protocol, so it never names the store. Each witness reads state the
/// store holds, or makes the one request the reader would. None runs on a playback tick: the coordinator calls them once per
/// resolution and once per files change. `ratingTarget(forItem:kind:)` and `voteBook` are declared with the ratings members in
/// `UltraStore.swift`.
extension UltraStore: UltraChapterSourceProviding {

    /// Whether Ultra's chapters may be shown for the item: Ultra is on, or the item's podcast is a showcase podcast. A clip
    /// row is about its episode.
    func servesUltraChapters(for item: QueueItem) -> Bool {
        isEnabled || (Self.chapterSubject(of: item).map { isShowcase(feedKey: $0.feedKey) } ?? false)
    }

    /// Ultra's chapters file for the item's episode, and whether the listener's settings put it first. Nil unless the store shows the
    /// episode's results (Ultra is on, or its podcast is a showcase podcast) and its row is ready with results that name a chapters file. A ready row that has no results yet is read
    /// first (`prepareUltraFiles`: one request, and none while offline, rate limited or off), so the answer is the file, not "not
    /// yet". A clip row is about its episode.
    ///
    /// `preferred` is the listener's wanted source: this session's one-off pick, else the podcast's override, else the global key,
    /// else Ultra. A chapters one-off of `mine` is a value this kind does not know, so it reads as unset like every other source
    /// reader treats it (`UltraSourceResolver.value`).
    func ultraChapterChoice(for item: QueueItem) async -> UltraChapterChoice? {
        // The cheap gate before the subject, so a listener without Ultra or a showcase list never parses a feed key.
        guard mayShowResults else {
            sourcesLogger.debug("⟦ULTRA⟧ ultraChapterChoice skipped: store not enabled and no showcase list")
            return nil
        }
        guard let subject = Self.chapterSubject(of: item) else {
            sourcesLogger.debug("⟦ULTRA⟧ ultraChapterChoice skipped: the episode has no Ultra subject")
            return nil
        }
        guard showsResults(for: subject) else {
            sourcesLogger.debug("⟦ULTRA⟧ ultraChapterChoice skipped: store not enabled and not a showcase feed")
            return nil
        }
        await prepareUltraFiles(subject: subject)
        guard let url = ultraFileURL(kind: .chapters, subject: subject) else {
            sourcesLogger.debug("⟦ULTRA⟧ ultraChapterChoice: no chapters file held for the episode")
            return nil
        }
        let settings = sourceSettings(kind: .chapters, feedUrl: item.podcastUrl)
        let pick = sourceChoice(kind: .chapters, subject: subject).flatMap { UltraSourceResolver.value($0.rawValue, kind: .chapters) }
        let wanted = UltraSourceResolver.wanted(kind: .chapters, episodeChoice: pick, podcastOverride: settings.podcastOverride,
                                                global: settings.global)
        return UltraChapterChoice(url: url, preferred: wanted == .ultra, measuredDurationSec: ultraMeasuredDurationSec(subject: subject))
    }

    /// Ultra's chapters from the file at `url`. Behind `mayShowResults`: Ultra may end between the choice and this fetch, and a file's
    /// address reaches a loader only while the store shows results. The address only ever comes from a gated `ultraChapterChoice`.
    func ultraChapters(url: String) async -> [Chapter] {
        guard mayShowResults else {
            sourcesLogger.debug("⟦ULTRA⟧ ultraChapters skipped: store not enabled and no showcase list")
            return []
        }
        return await ChapterService.shared.fetchUltraChapters(url: url)
    }

    /// Holds the listener's one-off chapters pick for the item's episode (memory only, no key written, any account).
    func chooseChapterSource(_ source: UltraSource, for item: QueueItem) {
        guard let subject = Self.chapterSubject(of: item) else {
            sourcesLogger.debug("⟦ULTRA⟧ chapters source pick skipped: the episode has no Ultra subject")
            return
        }
        chooseSource(kind: .chapters, subject: subject, source: source)
    }

    /// The store's subject for a queue item: a clip row's is the episode behind it. Nil when the server could not be asked about it.
    private static func chapterSubject(of item: QueueItem) -> UltraSubject? {
        UltraSubject(queueItem: item.episodeOfClip ?? item)
    }
}
