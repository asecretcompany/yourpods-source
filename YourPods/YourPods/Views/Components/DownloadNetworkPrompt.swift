import SwiftUI

/// Applies the network rule to downloads the user taps, asking first on cellular when Download
/// Network is Wi-Fi Only.
///
/// Install it at every presentation root: the main window and each sheet that offers Download.
/// The innermost one wins through the environment, so a question raised in a sheet appears in
/// that sheet. Two rules follow from how the environment works. The view that READS
/// `requestDownload` must be a descendant of the view that applies this modifier, because a view
/// never sees the environment its own modifiers set. And the modifier must be applied BEFORE the
/// `.environment(…)` calls that inject its input, because it reads `SettingsManager` from above
/// itself. That read is optional because a Mac sheet doesn't inherit it, and a missing one must
/// never trap. The network comes from the manager (`DownloadManager.networkMonitor`), which no
/// sheet has to inject.
struct DownloadNetworkPrompt: ViewModifier {
    @Environment(SettingsManager.self) private var settings: SettingsManager?
    @State private var pending: Pending?

    struct Pending: Identifiable {
        let id = UUID()
        let request: DownloadRequest
        let manager: DownloadManager
    }

    /// The two answers to the question.
    enum Choice {
        case downloadNow, waitForWiFi
        /// Whether the download may use cellular: only Download Now spends the user's data.
        var cellularAllowed: Bool { self == .downloadNow }
    }

    /// Starts the held download the way `choice` says.
    static func answer(_ choice: Choice, to pending: Pending) {
        pending.manager.download(pending.request, cellularAllowed: choice.cellularAllowed)
    }

    /// The decision for a tapped download.
    static func route(policy: AutoDownloadNetworkPolicy, isExpensive: Bool, isConnected: Bool,
                      platform: DevicePlatform) -> DownloadRoute {
        DownloadRoute.decide(origin: .tapped, policy: policy, isExpensive: isExpensive,
                             isConnected: isConnected, platform: platform)
    }

    func body(content: Content) -> some View {
        let settings = settings
        let pendingBinding = $pending
        return content
            .environment(\.requestDownload, DownloadRequestAction { request, manager in
                switch Self.route(policy: settings?.autoDownloadNetworkPolicy ?? .wifiOnly,
                                  isExpensive: manager.networkMonitor?.isExpensive ?? false,
                                  isConnected: manager.networkMonitor?.isConnected ?? true,
                                  platform: .current) {
                case .start(let cellularAllowed): manager.download(request, cellularAllowed: cellularAllowed)
                case .ask: pendingBinding.wrappedValue = Pending(request: request, manager: manager)
                case .skip: break
                }
            })
            .confirmationDialog("Download on Cellular?",
                                isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                                titleVisibility: .visible,
                                presenting: pending) { pending in
                Button("Download Now") { Self.answer(.downloadNow, to: pending) }
                Button("Wait for Wi-Fi") { Self.answer(.waitForWiFi, to: pending) }
                Button("Cancel", role: .cancel) { }
            } message: { _ in
                Text("You're using cellular data. Download now, or wait until you're on Wi-Fi?")
            }
    }
}

extension View {
    /// Installs the network rule and the cellular question for tapped downloads below this view.
    func downloadNetworkPrompt() -> some View { modifier(DownloadNetworkPrompt()) }
}
