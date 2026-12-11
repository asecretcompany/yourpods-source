import Foundation

/// Where a download request came from.
enum DownloadOrigin: Sendable {
    /// The user tapped Download: Queue, episode sheet, show page, context menu, search, shared link.
    case tapped
    /// New episodes, or the existing-episode limit.
    case automatic
    /// "Download my queue" / "download the latest".
    case siri
    /// The user pressed Download Now on a waiting download.
    case downloadNow
}

/// What to do with a download request under the network rule.
enum DownloadRoute: Equatable, Sendable {
    /// Start it, on the any-network session when `cellularAllowed`, else the Wi-Fi-only one.
    case start(cellularAllowed: Bool)
    /// Ask "Download Now" or "Wait for Wi-Fi" first.
    case ask
    /// Don't download (automatic downloads under Cellular Only on Wi-Fi, as before).
    case skip

    static func decide(origin: DownloadOrigin, policy: AutoDownloadNetworkPolicy, isExpensive: Bool,
                       isConnected: Bool, platform: DevicePlatform) -> DownloadRoute {
        // A Mac has no cellular plan to protect in the app.
        if platform == .macOS { return .start(cellularAllowed: true) }
        switch origin {
        case .downloadNow:
            return .start(cellularAllowed: true)
        case .tapped:
            guard policy == .wifiOnly else { return .start(cellularAllowed: true) }
            if !isConnected { return .start(cellularAllowed: false) }
            return isExpensive ? .ask : .start(cellularAllowed: true)
        case .automatic:
            switch policy {
            case .wifiOnly: return .start(cellularAllowed: false)
            case .cellularOnly: return policy.shouldDownload(isExpensive: isExpensive) ? .start(cellularAllowed: true) : .skip
            case .wifiAndCellular: return .start(cellularAllowed: true)
            }
        case .siri:
            // Siri has already said "Downloading…", so it never skips.
            return .start(cellularAllowed: policy != .wifiOnly)
        }
    }
}
