import Foundation
import CryptoKit

/// Deterministic download filenames + orphan-file detection for the watch.
/// hashValue is process-seeded — using it for filenames meant a re-download
/// after relaunch produced a second copy of the same episode.
enum WatchDownloadHygiene {

    static func filename(forEpisodeId episodeId: String) -> String {
        let sanitized = episodeId
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "?", with: "_")
            .replacingOccurrences(of: "&", with: "_")
            .replacingOccurrences(of: "=", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        if sanitized.count <= 100 {
            return "\(sanitized).mp3"
        }
        let digest = SHA256.hash(data: Data(episodeId.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined().prefix(32)
        return "episode_\(hex).mp3"
    }

    /// Whether a finished download is the episode, not an error page. A 401, 404 or 503
    /// body kept as `<id>.mp3` is recorded and then played instead of streaming, for good —
    /// nothing re-checks it. No response, or a non-HTTP one, is accepted: there is no status
    /// to judge. The watch twin of `DownloadManager.handleDownloadCompleted`'s check.
    static func acceptsDownloadResponse(_ response: URLResponse?) -> Bool {
        guard let http = response as? HTTPURLResponse else { return true }
        return (200..<300).contains(http.statusCode)
    }

    /// Links finished downloads to the episodes they belong to, for a list read from disk or built
    /// from a reply. A download that finishes while the app is relaunched headless finds no list to
    /// link into, so the saved list keeps `localPath == nil` while the file sits in Documents.
    ///
    /// - Parameters:
    ///   - downloadedFiles: filenames known to be on disk (a Documents listing, or the manifest).
    ///     An episode with no `localPath` whose deterministic filename is in it gets that filename.
    ///     A file the iPhone transfers is stored under the deterministic name too,
    ///     so it is found the same way. An existing `localPath` is never replaced
    ///     by this: a file an older build received keeps the name the iPhone gave it.
    ///   - pending: completions seen in this process before the lists loaded, by episode id. They
    ///     are the downloads that just finished, so they replace an older path.
    static func relink(
        _ episodes: [WatchEpisode], downloadedFiles: Set<String>, pending: [String: String] = [:]
    ) -> (episodes: [WatchEpisode], changed: Bool) {
        var changed = false
        let relinked = episodes.map { episode -> WatchEpisode in
            if let path = pending[episode.id] {
                guard path != episode.localPath else { return episode }
                changed = true
                return episode.with(localPath: path)
            }
            guard episode.localPath == nil else { return episode }
            let file = filename(forEpisodeId: episode.id)
            guard downloadedFiles.contains(file) else { return episode }
            changed = true
            return episode.with(localPath: file)
        }
        return (relinked, changed)
    }

    /// Files that no episode references and no download is producing.
    static func orphans(existingFiles: [String], referenced: Set<String>) -> [String] {
        existingFiles.filter { $0.hasSuffix(".mp3") && !referenced.contains($0) }
    }

    /// Whether a queue push should start an auto-download for an episode.
    /// `awaitingPhone`: the iPhone is sending its own file of the episode, so the Watch doesn't fetch it too.
    /// `queued`: the download is already waiting its turn, so a queue push doesn't ask for it again.
    static func shouldStartAutoDownload(hasLocalFile: Bool, isActive: Bool,
                                        completedThisSession: Bool, failedThisSession: Bool,
                                        awaitingPhone: Bool, queued: Bool) -> Bool {
        !hasLocalFile && !isActive && !completedThisSession && !failedThisSession && !awaitingPhone && !queued
    }

    /// What the Watch shows for an episode's download control.
    enum RowState: Equatable {
        case downloaded
        /// Progress 0...1.
        case downloading(Double)
        /// The iPhone is sending its own file; no byte progress reaches the Watch.
        case fromPhone
        /// The Watch can't fetch the episode itself: the feed needs a login the Watch doesn't have.
        case needsPhone
        /// Any other failure; a tap retries.
        case failed
        case notDownloaded
    }

    /// Which `RowState` an episode's download control is in. Precedence, first match wins: a local file, then
    /// progress, then waiting for the iPhone's file, then the failure the last attempt left, then not downloaded.
    static func rowState(hasLocalFile: Bool, progress: Double?, awaitingPhone: Bool,
                         failure: WatchAuthPolicy.DownloadFailure?) -> RowState {
        if hasLocalFile { return .downloaded }
        if let progress { return .downloading(progress) }
        if awaitingPhone { return .fromPhone }
        switch failure {
        case .needsPhone: return .needsPhone
        case .failed: return .failed
        case nil: return .notDownloaded
        }
    }

    /// The progress a row shows. The Watch asks the iPhone for its file before it downloads (up to
    /// `WatchPhoneTransfer.replyTimeout`), and a tap that shows nothing for that long is the bug this feature fixes.
    /// A download waiting its turn behind another is the same silence for as long as that one runs.
    /// So either reads as a download just started, and real progress is never hidden by them.
    static func displayedProgress(real: Double?, askInFlight: Bool, queued: Bool) -> Double? {
        real ?? (askInFlight || queued ? 0 : nil)
    }

    /// Whether the Watch's battery is too low to start a download: under 10 %, unless it is charging or full.
    /// A charger means the radio costs the listener nothing, and the original report was made on one.
    /// - Parameters:
    ///   - level: `WKInterfaceDevice.batteryLevel`, 0...1, or a negative value when unknown (monitoring off).
    ///   - charging: whether `batteryState` is `.charging` or `.full`.
    static func batteryTooLowForDownload(level: Float, charging: Bool) -> Bool {
        !charging && level >= 0 && level < 0.10
    }

    /// What a download skipped for low battery leaves behind. The listener's own tap must not end in
    /// silence, so it reads "Couldn't download", which a tap retries. A queue auto-download stays silent (logged): the
    /// next queue push tries again.
    static func batterySkipFailure(userOrigin: Bool) -> WatchAuthPolicy.DownloadFailure? {
        userOrigin ? .failed : nil
    }

    /// Whether a download's new progress is worth publishing: only when its rounded percent changes, or the
    /// first time. Every chunk publishing would redraw the player and the queue many times a second while audio
    /// plays, and that is a hot path.
    static func publishesProgress(previous: Double?, new: Double) -> Bool {
        guard let previous else { return true }
        return (previous * 100).rounded() != (new * 100).rounded()
    }

    /// The download failures to keep once a new set of feed logins has been applied. A "needs your
    /// iPhone" failure may now succeed with the Watch's own login, so it is forgotten and the next queue push retries
    /// it; any other failure stays until the listener taps.
    static func failuresAfterLoginsArrive(
        _ failures: [String: WatchAuthPolicy.DownloadFailure]
    ) -> [String: WatchAuthPolicy.DownloadFailure] {
        failures.filter { $0.value != .needsPhone }
    }
}
