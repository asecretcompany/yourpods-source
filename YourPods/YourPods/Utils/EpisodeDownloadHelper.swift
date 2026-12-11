import Foundation

/// Helper providing consistent label, icon, and accessibility strings for episode download
/// context menu items across the app (QueueView, HomeView, PodcastDetailView).
enum EpisodeDownloadHelper {
    
    // MARK: - Naming the action the tap will actually perform
    //
    // All three producers take BOTH states and neither has a one-argument
    // form. `DownloadManager` never removes a `.failed` entry (only success
    // does, DownloadManager.swift:126), so "the last attempt failed" is a
    // state the user sits in until they retry — and an affordance that still
    // says "Download", with the never-tried glyph, tells them nothing went
    // wrong. `QueueView` learned that; every other screen kept passing
    // `isDownloaded` alone because that was the only question the helper
    // asked.
    //
    // A surviving one-argument overload (or a defaulted `isFailed`) is how a
    // call site silently keeps the old behaviour — the same shape as the
    // defaulted parameter this branch deliberately refused on
    // `handleDownloadCompleted(response:)`. Requiring the argument makes the
    // compiler ask every caller the question.
    //
    // `isDownloaded` wins over `isFailed`: if the file is on disk the action
    // is "remove it", whatever some earlier attempt did.
    //
    // The strings go through `String(localized:)` rather than being returned
    // as bare literals. `Label(_ title: S, systemImage:)` and `Text(_ content:
    // S)` bind `StringProtocol` for a `String` argument and render it
    // verbatim, so the literals these functions used to return were English in
    // every language — silently, since nothing in the pipeline can tell a
    // deliberate English string from an untranslated one. All three keys
    // already ship translated in de/es/fr/it/nl (they are the same keys
    // `QueueView`'s literals extract to); the comments below are the catalog's
    // own, kept verbatim so an extraction run cannot rewrite them.

    /// The menu label for the download action.
    /// - Returns: "Download", "Retry Download" or "Remove Download", localized.
    static func downloadLabel(isDownloaded: Bool, isFailed: Bool) -> String {
        if isDownloaded {
            return String(localized: "Remove Download",
                          comment: "Menu label and VoiceOver action that deletes an episode's downloaded audio file while keeping the episode itself. It replaces 'Download' once a file exists.")
        }
        if isFailed {
            return String(localized: "Retry Download",
                          comment: "VoiceOver action name replacing 'Download' on an episode row once the previous download attempt failed; activating it retries. Pairs with 'Download' / 'Remove Download' — keep the verb consistent across all three.")
        }
        return String(localized: "Download",
                      comment: "Menu label and VoiceOver action on an episode that saves its audio for offline listening. The VERB 'to download', not a noun for the saved file; it becomes 'Remove Download' once the file exists.")
    }

    /// The SF Symbol for the download action icon.
    /// - Returns: "trash", "arrow.clockwise.circle" or "arrow.down.circle".
    ///
    /// The retry glyph matches the one `QueueView`'s menu already ships, so the
    /// two screens cannot disagree about what a retry looks like. (The *row
    /// button's* failure glyph is `exclamationmark.circle.fill` — a state
    /// indicator, not a menu command.)
    static func downloadIcon(isDownloaded: Bool, isFailed: Bool) -> String {
        if isDownloaded { return "trash" }
        return isFailed ? "arrow.clockwise.circle" : "arrow.down.circle"
    }

    /// The VoiceOver accessibility action name for the download button.
    ///
    /// Forwards to `EpisodeAccessibility.Action` for the two states it defines,
    /// so this and the rotor action lists share one catalog key per command. A
    /// second literal there would be a second key, free to drift to a different
    /// word in German. The retry name reuses the catalog key `QueueView`'s
    /// literals already extract to, for the same reason.
    static func accessibilityActionName(isDownloaded: Bool, isFailed: Bool) -> String {
        if isDownloaded { return EpisodeAccessibility.Action.removeDownload }
        if isFailed {
            return String(localized: "Retry Download",
                          comment: "VoiceOver action name replacing 'Download' on an episode row once the previous download attempt failed; activating it retries. Pairs with 'Download' / 'Remove Download' — keep the verb consistent across all three.")
        }
        return EpisodeAccessibility.Action.download
    }

    // MARK: - Busy / Failed State
    //
    // DownloadManager only ever removes an `activeDownloads` entry on success
    // (DownloadManager.swift:126); a `.failed` entry is left in place so the
    // manager's own retry guard (`:65`, `existing.status != .failed`) can see
    // it. A caller that treats "has any entry" as "busy" can never observe
    // that guard clearing — the spinner shows and the control stays disabled
    // forever. These two predicates are the single source of truth for all
    // three call sites (EpisodeDetailSheet, LibraryEpisodeListView,
    // PodcastDetailView) so a status-handling regression can't drift between
    // them.

    /// Whether a download is in flight for this task: running, paused with its partial data kept, or
    /// held until Wi-Fi. The only states that show a spinner and disable the control; a paused or
    /// waiting download's own controls (Resume, Cancel) live on the Downloads screen. A held protected download counts as in flight: without it its row offers a Download
    /// button whose tap `shouldStartDownload` refuses.
    /// - Parameter task: The `activeDownloads[guid]` entry, or `nil` if there
    ///   isn't one (never downloaded, or removed after success).
    static func isDownloadInProgress(_ task: DownloadTask?) -> Bool {
        task?.status == .downloading || task?.status == .paused || task?.status == .waitingForWiFi
    }

    /// Whether the most recent download attempt for this task failed.
    /// A failed task remains in `activeDownloads` (see above) until the user
    /// retries or a fresh attempt replaces it.
    static func isDownloadFailed(_ task: DownloadTask?) -> Bool {
        task?.status == .failed
    }

    // MARK: - The tap-to-start decision, extracted
    //
    // `PodcastDetailView.swift`'s `downloadAction` used to gate its own call
    // to `downloadEpisode` on `activeDownloads[guid] == nil` directly,
    // instead of going through this file. That check is always false for a
    // `.failed` entry (only success removes one, DownloadManager.swift:126),
    // so once `isDownloading` above started meaning `.downloading`-only, the
    // button unlocked for a failed download but every tap still hit this
    // dead gate: `downloadEpisode` was never called, and the retry silently
    // no-op'd. `shouldStartDownload` is the exact decision the view now
    // consumes at that call site, mirroring `DownloadManager.downloadEpisode`'s
    // own re-entrancy guard (`existing.status != .failed`,
    // DownloadManager.swift:65) so the view can never disagree with the
    // manager about whether a tap should proceed.

    /// Whether a tap on the download control should call
    /// `DownloadManager.downloadEpisode` for this task state: true when
    /// there is no entry yet (never attempted, or cleared after success), or
    /// the entry represents a failed attempt (a retry). False only while a
    /// download is genuinely in flight.
    static func shouldStartDownload(for task: DownloadTask?) -> Bool {
        task == nil || task?.status == .failed
    }
}
