import Foundation

/// Controls which network types are allowed for automatic episode downloads.
/// Manual downloads from the UI are always unrestricted.
enum AutoDownloadNetworkPolicy: String, CaseIterable {
    /// Download only when on Wi-Fi (non-expensive network).
    case wifiOnly
    /// Download only when on cellular (expensive network).
    case cellularOnly
    /// Download on any available network.
    case wifiAndCellular
    
    /// User-facing display name for settings UI.
    var displayName: String {
        switch self {
        case .wifiOnly: return String(localized: "downloadNetwork.wifiOnly", defaultValue: "Wi-Fi Only", comment: "Download Network picker option: automatic downloads run only on Wi-Fi. Short picker row; use the platform's own word for Wi-Fi.")
        case .cellularOnly: return String(localized: "downloadNetwork.cellularOnly", defaultValue: "Cellular Only", comment: "Download Network picker option: automatic downloads run only on the mobile/cellular network. Short picker row.")
        case .wifiAndCellular: return String(localized: "downloadNetwork.wifiAndCellular", defaultValue: "Wi-Fi & Cellular", comment: "Download Network picker option: automatic downloads run on Wi-Fi or the mobile/cellular network. Short picker row.")
        }
    }
    
    /// Whether autodownloads should proceed given the current network state.
    /// - Parameter isExpensive: True when the network is cellular/hotspot/Low Data Mode.
    /// - Returns: True if downloads are allowed on this network type.
    func shouldDownload(isExpensive: Bool) -> Bool {
        switch self {
        case .wifiOnly:
            return !isExpensive
        case .cellularOnly:
            return isExpensive
        case .wifiAndCellular:
            return true
        }
    }
}
