import SwiftUI

/// How a view asks for a first download it was tapped for.
///
/// Call it like `dismiss`: `requestDownload(request, using: downloadManager)`. The default starts the
/// download at once. `.downloadNetworkPrompt()` installs the Wi-Fi rule and the cellular question
/// at each presentation root. Replacing a finished download is not a first download: those call sites use
/// `DownloadManager.redownload(_:)` directly.
struct DownloadRequestAction: Sendable {
    let handler: @MainActor (DownloadRequest, DownloadManager) -> Void

    @MainActor
    func callAsFunction(_ request: DownloadRequest, using manager: DownloadManager) {
        handler(request, manager)
    }
}

private struct DownloadRequestActionKey: EnvironmentKey {
    static let defaultValue = DownloadRequestAction { request, manager in manager.download(request) }
}

extension EnvironmentValues {
    /// See `DownloadRequestAction`.
    var requestDownload: DownloadRequestAction {
        get { self[DownloadRequestActionKey.self] }
        set { self[DownloadRequestActionKey.self] = newValue }
    }
}
