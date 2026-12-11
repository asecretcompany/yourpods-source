import Foundation

/// A button on a Downloading row.
enum DownloadRowControl: Hashable {
    case pause, resume, retry, remove, cancel, downloadNow
}

/// What a Downloading row says.
///
/// Waiting for Wi-Fi is derived, not stored, for background downloads: a task on the Wi-Fi-only
/// session with no bytes yet is waiting while the device is on an expensive network or offline. A protected
/// download never derives it: it runs in the foreground and reports no bytes while it runs, so its waiting
/// is the stored `.waitingForWiFi` status the manager sets when it holds the download.
enum DownloadDisplayState: Equatable {
    case starting
    case downloading(fraction: Double, bytesWritten: Int64, bytesExpected: Int64)
    case waitingForWiFi
    case paused
    case failed(DownloadFailureReason)

    static func make(task: DownloadTask, isExpensive: Bool, isConnected: Bool,
                     platform: DevicePlatform, hasRecord: Bool = true) -> DownloadDisplayState {
        switch task.status {
        case .failed: return .failed(task.failure ?? .other)
        case .paused: return .paused
        case .waitingForWiFi: return .waitingForWiFi
        case .downloading, .completed:
            guard task.bytesWritten > 0 else {
                if task.session == .wifiOnly, !task.isProtected, platform == .iOS, isExpensive || !isConnected { return .waitingForWiFi }
                // Running, with nothing to measure: a protected download (the foreground session reports no bytes
                // while it runs) and a live task with no record (one an older build started, found again at
                // launch). "Starting…" is for a task that has not begun, and these never leave it, so they show
                // no total instead.
                if task.isProtected || !hasRecord { return .downloading(fraction: 0, bytesWritten: 0, bytesExpected: 0) }
                return .starting
            }
            return .downloading(fraction: task.progress, bytesWritten: task.bytesWritten,
                                bytesExpected: task.bytesExpected)
        }
    }

    /// The buttons the row offers, in order.
    ///
    /// Only what the manager will act on: `resume(guid:)` and `retry(guid:)` both need the download's
    /// record, so a row without one drops them rather than offer a button that silently does nothing
    /// (Remove or Cancel stays). A protected download cannot pause. Whether Pause is enabled right now
    /// is live manager state (`canPause`), so the view decides that.
    ///
    /// Download Now is offered only on a waiting row, and `downloadNow(guid:)` reads the record too. A
    /// running protected download is `.starting` or `.downloading`, never waiting, so it never gets one:
    /// there is nothing to release. A protected download that waits is a held pending entry, which Download
    /// Now does release.
    func controls(isProtected: Bool, hasRecord: Bool) -> [DownloadRowControl] {
        switch self {
        case .starting, .downloading: isProtected ? [.cancel] : [.pause, .cancel]
        case .waitingForWiFi: hasRecord ? [.downloadNow, .cancel] : [.cancel]
        case .paused: hasRecord ? [.resume, .cancel] : [.cancel]
        case .failed: hasRecord ? [.retry, .remove] : [.remove]
        }
    }
}
