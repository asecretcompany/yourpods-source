import Foundation
import OSLog
import SwiftData

/// Play and Add to Up Next for a playlist, or for some of its rows.
///
/// Up Next is filled here, on the device, through the same entry points the rest of the app uses, and reaches the server through
/// the normal Pro queue sync. This never calls the lists queue route.
///
/// **Order is awaited, not assumed.** A run first awaits the queue's restoration (`AudioManager.awaitQueueRestoration`), because a
/// queue that is still loading reads empty and would make "already there" and the room both wrong. Each add then goes through
/// `AudioManager.performQueueMutation`, the queue's own awaitable seam: it runs the add at once on a restored queue, and otherwise
/// waits in the same FIFO the deferred listener commands replay in. A clip add is that seam already (`addClipToUpNext`). Play awaits
/// the row's play (the task `playExplicitQueueItem` returns, or the clip row's `playEpisode`) before anything else goes on top. After
/// every step the runner reads Up Next again rather than trusting the call.
///
/// **One item at a time.** Each placement is the app's own single-item entry point, with that entry point's store work, so
/// the run gives the main actor back between items. Up Next can therefore change during a run, and its room and what it holds are
/// read again before every placement: a run never takes it past `PlayerManager.maxQueueSyncItems`.
///
/// **Finished episodes follow the listener's setting** (`SettingsManager.playlistSkipFinished`).
/// Play Again, the default, places them: every episode the run gives a new Up Next row gets exactly
/// one `/queue/add` on a Pro account that can write the queue (`addToQueue`'s relisten for one played here, which un-plays it
/// here; `sendPlaylistQueueAdd` for a library one not played here; `enqueueExternalItem` for one the library does not hold), all
/// through the one paced sender. Skip leaves out the episodes played here, sends no server write at all, and lets Play's first
/// slot ask the server about an episode the library does not hold. A clip row is never finished.
@MainActor
struct SavedListQueueRunner {
    enum Mode { case play, add }

    /// What a run did with the items it was named. Every named item is counted once:
    /// - `added`: given a new Up Next row;
    /// - `alreadyThere`: in Up Next, or playing, when its turn came (or named twice);
    /// - `unavailable`: cannot play here (`SavedListItemState`), or its add did not take;
    /// - `leftOut`: no room for it in Up Next when its turn came, or not reached because the first item did not start;
    /// - `finished`: under Skip, left out because it is played here, or (Play's first slot only) the server holds it finished,
    ///   wherever it sits: one already in Up Next is left where it is, never moved. Always 0 under Play Again;
    /// - `played`: Play started the first item that has a row (false whenever no item got one).
    struct Outcome: Equatable {
        var added: Int
        var alreadyThere: Int
        var unavailable: Int
        var leftOut: Int
        var finished: Int
        var played: Bool
    }

    let player: PlayerManager
    let library: PodcastManager?
    let account: String?
    /// The listener's "Finished Episodes in Playlists", read once, when the runner is made: Skip when true, else Play Again.
    private let skipsFinished: Bool

    private static let log = Logger(subsystem: "com.yourpods", category: "lists")

    /// - Parameters:
    ///   - player: whose Up Next the run fills and plays from.
    ///   - library: the one batched lookup a run makes for library episodes; nil where there is no library.
    ///   - account: the account key (`SavedListAccountKey`) whose bases say which clip items the server holds; nil when none is
    ///     active.
    init(player: PlayerManager, library: PodcastManager?, account: String?) {
        self.player = player
        self.library = library
        self.account = account
        self.skipsFinished = player.settingsManager?.playlistSkipFinished ?? false
    }

    // MARK: - What an item becomes

    /// One playable item, with the key its Up Next row has (`QueueRowKey`): the clip id, else `episodeGuid ?? episodeUrl`.
    private struct Candidate {
        enum Kind {
            /// An episode: the library's when the batched lookup holds it, else a row built from the item.
            case episode
            /// A moment or topic, as the run its row plays and the episode it plays from.
            case clip(UltraRun, UltraRunSource)
        }

        let item: SavedListItem
        let key: String
        let kind: Kind

        var isClip: Bool {
            if case .clip = kind { return true }
            return false
        }
    }

    /// The item as Up Next would hold it. Nil for a clip whose run cannot be built (never force-unwrapped).
    private static func candidate(for item: SavedListItem) -> Candidate? {
        guard let clip = item.clip else {
            return Candidate(item: item, key: item.episodeGuid ?? item.episodeUrl, kind: .episode)
        }
        guard let queueClip = QueueClip(id: clip.id, title: clip.title, startSec: clip.startSec, endSec: clip.endSec,
                                        parts: clip.parts, episodeGuid: item.episodeGuid),
              let run = UltraRun(queueClip: queueClip) else {
            log.notice("⟦LISTQUEUE⟧ \(clip.id, privacy: .public) cannot become a run: unavailable")
            return nil
        }
        // The guid-less convention: an episode with no guid is named by its enclosure, which a part plays verbatim (never P3-stripped).
        let source = UltraRunSource(episodeGuid: item.episodeGuid ?? item.episodeUrl, podcastUrl: item.podcastUrl,
                                    audioUrl: item.episodeUrl, episodeTitle: item.title, podcastTitle: item.podcastTitle,
                                    artworkUrl: item.artUrl.isEmpty ? nil : item.artUrl, durationSeconds: nil)
        return Candidate(item: item, key: run.clipId, kind: .clip(run, source))
    }

    /// An episode the library does not hold, built from the item's own fields, as a search preview or a shared link is.
    private static func externalItem(_ item: SavedListItem) -> QueueItem {
        QueueItem(id: item.episodeGuid ?? item.episodeUrl, title: item.title, podcastTitle: item.podcastTitle,
                  audioUrl: item.episodeUrl, artworkUrl: item.artUrl.isEmpty ? nil : item.artUrl, durationSeconds: nil,
                  podcastUrl: item.podcastUrl, pubDate: nil)
    }

    // MARK: - Running

    /// Plays or adds the named items of `list`, all of them when `itemIds` is nil, in the list's order.
    ///
    /// Add puts each item that is not already there at the end of Up Next. Play puts the first item that gets a row on top and
    /// plays it as a tap on its Up Next row does (which puts the interrupted episode at the head of Up Next), and only then puts
    /// the rest on top in reverse, so Up Next reads the rest of the list, the interrupted episode, then what was there.
    /// Items are taken from the front while Up Next has room (`PlayerManager.maxQueueSyncItems`), read again before each
    /// placement; no existing row is ever removed to make room. A first item that is already playing plays on and is never
    /// restarted.
    func run(_ mode: Mode, list: SavedList, itemIds: [String]? = nil) async -> Outcome {
        var outcome = Outcome(added: 0, alreadyThere: 0, unavailable: 0, leftOut: 0, finished: 0, played: false)

        // 1. The named items, in list order.
        let named: [SavedListItem]
        if let itemIds {
            let wanted = Set(itemIds)
            named = list.items.filter { wanted.contains($0.id) }
        } else {
            named = list.items
        }

        // 2. What cannot play here.
        let canQueueClips = player.canQueueClips
        var candidates: [Candidate] = []
        for item in named {
            guard SavedListItemState.of(item, canQueueClips: canQueueClips) == .playable,
                  let candidate = Self.candidate(for: item) else {
                outcome.unavailable += 1
                continue
            }
            candidates.append(candidate)
        }

        // 3. A clip item this account has not synced may not be on the server yet: give the lists a pass first.
        // With no lists engine there is no gate, so this returns at once.
        if let engine = player.savedListEngine, candidates.contains(where: { $0.isClip && !isSynced($0.item, in: list) }) {
            Self.log.info("⟦LISTQUEUE⟧ a clip item may not be on the server yet: asking for a pass first")
            await engine.passNowIfAllowed(timeout: .seconds(3))
        }

        let audio = player.audioManager
        do {
            try await audio.awaitQueueRestoration()
        } catch {
            Self.log.error("⟦LISTQUEUE⟧ Up Next could not be restored, nothing was queued: \(String(describing: error), privacy: .public)")
            outcome.unavailable += candidates.count
            return outcome
        }
        guard !Task.isCancelled else {
            Self.log.notice("⟦LISTQUEUE⟧ cancelled before anything was queued")
            outcome.leftOut += candidates.count
            return outcome
        }

        // The one batched, synchronous library lookup a run makes (the global constraints' exception).
        let guids = candidates.filter { !$0.isClip }.map(\.key)
        let held = guids.isEmpty ? [] : (library?.episodes(withGuids: guids) ?? [])

        // 4 to 7. What is already there and what fits are read from Up Next as it is when each item is placed.
        switch mode {
        case .add:
            await add(candidates, held: held, into: &outcome)
        case .play:
            await play(candidates, held: held, into: &outcome)
        }

        Self.log.info("""
            ⟦LISTQUEUE⟧ \(mode == .play ? "play" : "add", privacy: .public) \(list.id, privacy: .public): \
            added=\(outcome.added) alreadyThere=\(outcome.alreadyThere) unavailable=\(outcome.unavailable) \
            leftOut=\(outcome.leftOut) finished=\(outcome.finished) played=\(outcome.played) \
            skipsFinished=\(skipsFinished) \
            current=\(audio.currentItem.map(QueueRowKey.of) ?? "none", privacy: .public) \
            head=\(audio.queue.prefix(5).map(QueueRowKey.of).joined(separator: ","), privacy: .public)
            """)
        return outcome
    }

    /// 6. Add: each item at the end, in list order, so the room goes to the front of the list. Before each item the run gives the
    /// main actor back (every placement is a single-item entry point with its own store work), then reads Up Next again:
    /// an item there now is left where it is, with no server write (the single add would run its relisten on it), and
    /// once Up Next holds `PlayerManager.maxQueueSyncItems` rows nothing more is placed. Under Skip an episode played here is
    /// left out.
    private func add(_ candidates: [Candidate], held: [Episode], into outcome: inout Outcome) async {
        for candidate in candidates {
            await Task.yield()
            if Task.isCancelled {
                outcome.leftOut += 1
            } else if skipsFinished && isPlayedHere(candidate, held: held) {
                outcome.finished += 1
            } else if isThere(candidate.key) {
                outcome.alreadyThere += 1
            } else if !hasRoom {
                outcome.leftOut += 1
            } else if await place(candidate, playNext: false, held: held) {
                outcome.added += 1
            } else {
                outcome.unavailable += 1
            }
        }
    }

    /// 7. Play: the first item that can have a row goes on top and is played as its Up Next row's tap plays
    /// it; only then do the rest go on top, in reverse, so they read in list order above the interrupted episode.
    ///
    /// The first item's load is awaited, and Up Next can change meanwhile (a feed refresh's auto-queue, a Pro pull), so which of
    /// the rest fit is decided after it, from the front, and each placement reads Up Next again first, with the main actor
    /// given back between them. A first item that is already playing (the loaded episode, or the clip whose run plays now)
    /// plays on: it is never restarted.
    ///
    /// Under Skip, an episode played here is never the first item (`finished`, left where it is), and the first slot reads the
    /// server's row of an episode the library does not hold, one candidate at a time, before it plays it: one the server holds
    /// finished is skipped the same way. Only the first slot reads; a run cancelled during a read places nothing more.
    private func play(_ candidates: [Candidate], held: [Episode], into outcome: inout Outcome) async {
        let audio = player.audioManager
        // The first item that can have a row: already there, or new while there is room. New items before it do not fit.
        var firstIndex: Int?
        for (index, candidate) in candidates.enumerated() {
            if skipsFinished && isPlayedHere(candidate, held: held) {
                countFinished(candidate, into: &outcome)
                continue
            }
            guard isThere(candidate.key) || hasRoom else {
                outcome.leftOut += 1
                continue
            }
            if skipsFinished, !candidate.isClip, libraryEpisode(of: candidate, held: held) == nil, !isPlayingNow(candidate) {
                let finishedOnServer = await player.serverHoldsFinished(Self.externalItem(candidate.item))
                guard !Task.isCancelled else {
                    Self.log.notice("⟦LISTQUEUE⟧ play: cancelled during the first slot's read; nothing more is placed")
                    outcome.leftOut += candidates.count - index
                    return
                }
                if finishedOnServer {
                    Self.log.info("⟦LISTQUEUE⟧ play: \(candidate.key, privacy: .public) is finished on the server; skipped")
                    countFinished(candidate, into: &outcome)
                    continue
                }
                // Up Next may have changed during the read.
                guard isThere(candidate.key) || hasRoom else {
                    outcome.leftOut += 1
                    continue
                }
            }
            firstIndex = index
            break
        }
        guard let firstIndex else {
            Self.log.info("⟦LISTQUEUE⟧ play: no item got a row, nothing plays")
            return
        }
        let first = candidates[firstIndex]
        let rest = candidates[(firstIndex + 1)...]
        if isPlayingNow(first) {
            // Nothing is interrupted, and a playing clip is not tapped again (that would restart it, which Up Next's own rows never
            // do). It plays on, resumed when paused, as the player's Play does.
            Self.log.info("⟦LISTQUEUE⟧ play: \(first.key, privacy: .public) is already playing; it plays on")
            outcome.alreadyThere += 1
            if !player.isMeantToPlay { player.play() }
            outcome.played = true
        } else {
            let wasThere = isThere(first.key)
            guard await place(first, playNext: true, held: held) else {
                Self.log.error("⟦LISTQUEUE⟧ play: \(first.key, privacy: .public) did not reach Up Next; nothing plays")
                if wasThere { outcome.alreadyThere += 1 } else { outcome.unavailable += 1 }
                leaveOut(rest, held: held, into: &outcome)
                return
            }
            if wasThere { outcome.alreadyThere += 1 } else { outcome.added += 1 }
            outcome.played = await playRow(first)
            guard outcome.played, !Task.isCancelled else {
                // Putting the rest on top would bury the first item under them.
                Self.log.error("⟦LISTQUEUE⟧ play: \(first.key, privacy: .public) did not start; the rest stay out")
                leaveOut(rest, held: held, into: &outcome)
                return
            }
        }

        // Which of the rest get a row, from the front, against Up Next as the first item's load left it.
        var room = max(0, PlayerManager.maxQueueSyncItems - audio.queue.count)
        var plan: [Candidate] = []
        var fates: [String: Bool] = [first.key: true]   // key → taken, for an item named twice
        for candidate in rest {
            if let taken = fates[candidate.key] {
                if taken { outcome.alreadyThere += 1 } else { outcome.leftOut += 1 }
            } else if skipsFinished && isPlayedHere(candidate, held: held) {
                countFinished(candidate, into: &outcome)
            } else if isThere(candidate.key) {
                plan.append(candidate)
                fates[candidate.key] = true
            } else if room > 0 {
                room -= 1
                plan.append(candidate)
                fates[candidate.key] = true
            } else {
                outcome.leftOut += 1
                fates[candidate.key] = false
            }
        }
        // On top in reverse, each read against Up Next as it is now.
        for candidate in plan.reversed() {
            await Task.yield()
            if Task.isCancelled {
                outcome.leftOut += 1
            } else if !candidate.isClip, candidate.key == audio.currentItem.map(QueueRowKey.of) {
                // The episode loaded (or set aside by a clip) now is playing already: it is not put back in Up Next.
                Self.log.debug("⟦LISTQUEUE⟧ play: \(candidate.key, privacy: .public) is the loaded episode; left as it is")
                outcome.alreadyThere += 1
            } else if isThere(candidate.key) {
                // Already there, perhaps since the first item started: it still moves up.
                outcome.alreadyThere += 1
                _ = await place(candidate, playNext: true, held: held)
            } else if !hasRoom {
                outcome.leftOut += 1
            } else if await place(candidate, playNext: true, held: held) {
                outcome.added += 1
            } else {
                outcome.unavailable += 1
            }
        }
    }

    /// The items a Play did not reach: under Skip one played here is finished, what Up Next holds anyway is already there, and
    /// the rest is left out.
    private func leaveOut(_ candidates: ArraySlice<Candidate>, held: [Episode], into outcome: inout Outcome) {
        for candidate in candidates {
            if skipsFinished && isPlayedHere(candidate, held: held) {
                outcome.finished += 1
            } else if isThere(candidate.key) {
                outcome.alreadyThere += 1
            } else {
                outcome.leftOut += 1
            }
        }
    }

    /// Skip's count for an item it leaves out as finished, wherever it sits: one already in Up Next is left where it is.
    private func countFinished(_ candidate: Candidate, into outcome: inout Outcome) {
        if isThere(candidate.key) {
            Self.log.debug("⟦LISTQUEUE⟧ \(candidate.key, privacy: .public) is finished and already in Up Next; left where it is")
        }
        outcome.finished += 1
    }

    /// The library's own episode for an episode item: the batched lookup's episode with its guid and its enclosure, still in the
    /// store. Nil for a clip, or an episode the library does not hold.
    private func libraryEpisode(of candidate: Candidate, held: [Episode]) -> Episode? {
        guard !candidate.isClip else { return nil }
        return held.first {
            $0.modelContext != nil && !$0.isDeleted && $0.guid == candidate.key && $0.audioUrl == candidate.item.episodeUrl
        }
    }

    /// Whether an episode item is played here: the batched lookup holds an episode with its guid, at its enclosure or in its
    /// show's feed, that is played. The feed match is what `subscribedEpisode(feedURL:guid:)` finds for a followed show, read from
    /// the one lookup the run already made rather than a fetch per item. A clip never is.
    private func isPlayedHere(_ candidate: Candidate, held: [Episode]) -> Bool {
        guard !candidate.isClip else { return false }
        return held.contains { episode in
            guard episode.modelContext != nil, !episode.isDeleted, episode.guid == candidate.key, episode.isPlayed else {
                return false
            }
            if episode.audioUrl == candidate.item.episodeUrl { return true }
            // Reading a deleted model's persisted properties traps: the show is guarded as the episode is.
            guard let podcast = episode.podcast, !podcast.isDeleted else { return false }
            return podcast.url == candidate.item.podcastUrl
        }
    }

    /// Whether Up Next holds a row with this key now, or it is the loaded episode (`QueueRowKey`). Read live, never cached.
    private func isThere(_ key: String) -> Bool {
        let audio = player.audioManager
        return audio.currentItem.map(QueueRowKey.of) == key || audio.queue.contains { QueueRowKey.of($0) == key }
    }

    /// Whether Up Next has a free row now: it never holds more than `PlayerManager.maxQueueSyncItems`, and no row is removed
    /// to make room.
    private var hasRoom: Bool {
        player.audioManager.queue.count < PlayerManager.maxQueueSyncItems
    }

    /// Whether the candidate plays now: the loaded episode, or the clip row whose run plays (`UltraUpNextDriver.playingRowId`,
    /// what Up Next marks as playing).
    private func isPlayingNow(_ candidate: Candidate) -> Bool {
        if candidate.isClip { return player.upNextDriver?.playingRowId == candidate.key }
        return candidate.key == player.audioManager.currentItem.map(QueueRowKey.of)
    }

    /// Plays the candidate's Up Next row exactly as a tap on it does, and says whether it started. An episode row goes through
    /// `playExplicitQueueItem` (`QueueView`'s row `play()`), a clip row through `playEpisode` with `preserveCurrent`
    /// (`UpNextClipRow.playClip()`), which hands it to the clip router; both put the interrupted episode where a tap does.
    private func playRow(_ candidate: Candidate) async -> Bool {
        let audio = player.audioManager
        switch candidate.kind {
        case .clip:
            guard let row = audio.queue.first(where: { $0.queueClip?.id == candidate.key }) else { return false }
            await audio.playEpisode(row, initialPosition: 0, preserveCurrent: true)
            return player.upNextDriver?.playingRowId == candidate.key
        case .episode:
            guard let live = audio.queue.first(where: { !$0.isClipRow && $0.id == candidate.key }) else { return false }
            let player = player
            // No explicit position: the row's saved position is a resume, and an episode still played at the tap starts at
            // 0 as a relisten (PR #7), both decided by `playExplicitQueueItem`.
            guard let started = player.playExplicitQueueItem(
                live, preserveCurrent: true,
                requiringCurrentRequest: { player.queue.contains { $0.matchesExactSource(live) } }) else {
                return false
            }
            _ = await started.value
            return audio.currentItem.map(QueueRowKey.of) == candidate.key
        }
    }

    /// Adds the candidate to Up Next (at the end, or on top with `playNext`, which moves a queued row up) through the app's own
    /// entry point for its kind, then says whether Up Next now holds its row.
    /// - A library episode (same guid and enclosure, still in the store) goes through the single `addToQueue`, never the batch
    ///   form. Under Play Again, one played here is relistened by it (un-played here, one `/queue/add`); one not played here that
    ///   gets a new row gets its one `/queue/add` from `sendPlaylistQueueAdd`. A move of a row already there follows `addToQueue`.
    ///   Under Skip only unplayed ones get here, and `addToQueue` sends nothing for them.
    /// - Any other episode is an external item, prepared as a search preview is: under Play Again enqueued as one (one
    ///   `/queue/add`, or the relisten of a followed episode played here), under Skip with no server write.
    /// - A clip goes through `addClipToUpNext` (the queue push carries it).
    private func place(_ candidate: Candidate, playNext: Bool, held: [Episode]) async -> Bool {
        let audio = player.audioManager
        let player = player
        do {
            switch candidate.kind {
            case .clip(let run, let source):
                _ = try await player.addClipToUpNext(run, source: source, playNext: playNext)
            case .episode:
                if let episode = libraryEpisode(of: candidate, held: held) {
                    let wasPlayed = episode.isPlayed
                    let isNew = !audio.queue.contains { QueueRowKey.of($0) == candidate.key }
                    try await audio.performQueueMutation { player.addToQueue(episode, playNext: playNext, playlistLane: true) }
                    if !skipsFinished, isNew, !wasPlayed,
                       let row = audio.queue.first(where: { !$0.isClipRow && $0.id == candidate.key }) {
                        await player.sendPlaylistQueueAdd(row, playNext: playNext)
                    }
                } else if skipsFinished {
                    let item = player.preparedExternalItem(Self.externalItem(candidate.item))
                    _ = try await audio.performQueueMutation { player.enqueueExternalItemWithoutServerWrite(item, playNext: playNext) }
                } else {
                    let item = player.preparedExternalItem(Self.externalItem(candidate.item))
                    _ = try await audio.performQueueMutation { player.enqueueExternalItem(item, playNext: playNext, playlistLane: true) }
                }
            }
        } catch {
            Self.log.error("⟦LISTQUEUE⟧ \(candidate.key, privacy: .public) was not queued: \(String(describing: error), privacy: .public)")
            return false
        }
        guard audio.queue.contains(where: { QueueRowKey.of($0) == candidate.key }) else {
            Self.log.error("⟦LISTQUEUE⟧ \(candidate.key, privacy: .public) has no Up Next row after its add")
            return false
        }
        return true
    }

    /// Whether this account's server copy names the item: its id is in the account's base.
    private func isSynced(_ item: SavedListItem, in list: SavedList) -> Bool {
        guard let account, let base = list.bases[account] else { return false }
        return base.itemIds.contains(item.id)
    }
}

// MARK: - What VoiceOver says

/// What VoiceOver says after a run, or nil when nothing needs saying.
///
/// A Play that started says nothing: playback is the confirmation. A Play that started nothing says why (Up Next is full,
/// everything here is already played, or nothing here can be played); if a row was placed but the player refused to start it, the
/// player has reported that itself. An Add says what it added, or that everything was already there, then what Skip left out as
/// already played, then what was left out for room and what cannot be played.
func savedListQueueAnnouncement(_ mode: SavedListQueueRunner.Mode, _ o: SavedListQueueRunner.Outcome) -> String? {
    switch mode {
    case .play:
        guard !o.played, o.added + o.alreadyThere == 0 else { return nil }
        if o.leftOut > 0 {
            return String(localized: "savedLists.queue.full", defaultValue: "Up Next is full",
                          comment: "Spoken by VoiceOver when the listener presses Play on a playlist and nothing plays, because the Up Next queue already holds the most rows it can (200). Spoken, so it must sound complete. 'Up Next' is the queue's screen name.")
        }
        if o.finished > 0 && o.unavailable == 0 {
            return String(localized: "savedLists.queue.allFinished", defaultValue: "Everything here is already played",
                          comment: "Spoken by VoiceOver when the listener presses Play on a playlist (or one of its rows) and nothing plays, because every episode in it was already played and the 'Finished Episodes in Playlists' setting is Skip. 'Here' is the playlist; 'played' as in 'Mark as Played'. Spoken, so it must sound complete.")
        }
        return String(localized: "savedLists.queue.nothingPlayable", defaultValue: "Nothing here can be played",
                      comment: "Spoken by VoiceOver when the listener presses Play on a playlist (or one of its rows) and nothing plays, because none of its items can be played on this device, for example topics and moments without Ultra. 'Here' is the playlist. Spoken, so it must sound complete.")
    case .add:
        var parts: [String] = []
        if o.added > 0 {
            parts.append(String(localized: "savedLists.queue.added", defaultValue: "Added \(o.added) to Up Next",
                                comment: "Spoken by VoiceOver after the listener adds a playlist, or one of its rows, to the Up Next queue. Argument 1 is how many items were added: episodes, topics or moments, the playlist's 'items' (as in '%lld items'). Needs a plural form. Spoken, so it must sound complete; may be followed by another sentence. 'Up Next' is the queue's screen name."))
        } else if o.alreadyThere > 0 {
            parts.append(String(localized: "savedLists.queue.alreadyThere", defaultValue: "Already in Up Next",
                                comment: "Spoken by VoiceOver when the listener adds a playlist, or one of its rows, to the Up Next queue and everything was already there, so nothing changed. It may be one item or several: keep it neutral in number. Spoken, so it must sound complete; may be followed by another sentence. 'Up Next' is the queue's screen name."))
        }
        if o.finished > 0 {
            parts.append(String(localized: "savedLists.queue.finished", defaultValue: "\(o.finished) already played",
                                comment: "Spoken by VoiceOver after the listener adds a playlist to the Up Next queue with the 'Finished Episodes in Playlists' setting on Skip, for the episodes left out because they were already played. Argument 1 is how many: episodes, the playlist's 'items'. Needs a plural form. 'Played' as in 'Mark as Played'. Spoken, so it must sound complete; may be followed by another sentence."))
        }
        if o.leftOut > 0 {
            parts.append(String(localized: "savedLists.queue.leftOut", defaultValue: "Up Next is full: \(o.leftOut) left out",
                                comment: "Spoken by VoiceOver after the listener adds a playlist to the Up Next queue, when the queue reached the most rows it can hold (200) and some items did not go in. Argument 1 is how many items were left out: episodes, topics or moments, the playlist's 'items'. Needs a plural form. Spoken, so it must sound complete. 'Up Next' is the queue's screen name."))
        }
        if o.unavailable > 0 {
            parts.append(String(localized: "savedLists.queue.unavailable", defaultValue: "\(o.unavailable) can't be played",
                                comment: "Spoken by VoiceOver after the listener adds a playlist to the Up Next queue, for the items that were skipped because they cannot be played on this device (for example topics and moments without Ultra). Argument 1 is how many: episodes, topics or moments, the playlist's 'items'. Needs a plural form. Spoken, so it must sound complete."))
        }
        return parts.isEmpty ? nil : parts.joined(separator: ". ")
    }
}
