// YourPods/YourPods/Mac/MacWindowHost.swift
import SwiftUI

/// The Mac main window's own behaviour. It covers:
/// - a minimum size;
/// - a toolbar Refresh button (`.refreshable` has no pull gesture on macOS 26);
/// - podcast files dropped on the window, opened in the importer's review;
/// - the File menu's OPML panels;
/// - the Episode menu's Export as Markdown… sheet;
/// - the routing that sends a `yourpods://` URL to the open window instead of opening a second
///   one (spike M4 saw a second window open).
struct MacWindowHost: ViewModifier {
    let importer: PodcastImporter
    let podcastManager: PodcastManager
    let playerManager: PlayerManager
    let downloadManager: DownloadManager
    let settingsManager: SettingsManager
    let navigation: NavigationState
    @Bindable var requests: MacMenuRequests
    // The export sheet is a window of its own on the Mac and inherits no environment, so this modifier reads the two optional
    // keys where it is applied (the app seeds them again just after its MacWindowHost call) and seeds them on that sheet.
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.savedListLibrary) private var savedListLibrary
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(\.transcriptTools) private var transcriptTools

    func body(content: Content) -> some View {
        content
            .background {
                MacOpenPlayerRequestConsumer(navigation: navigation, requestedAt: navigation.openPlayerRequestedAt)
                    .frame(width: 0, height: 0)
            }
            .frame(minWidth: 760, minHeight: 520)
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task {
                            await AllRecentEpisodesView.performRefreshAndSync(
                                podcastManager: podcastManager, playerManager: playerManager,
                                downloadManager: downloadManager, settingsManager: settingsManager)
                        }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(podcastManager.isRefreshing || podcastManager.isSyncing)
                    .accessibilityLabel("Refresh")
                    .help("Refresh")
                }
            }
            // The macOS 26 form; the older Bool-returning overload is marked for deprecation.
            .dropDestination(for: URL.self) { urls, _ in
                guard let file = urls.first(where: OPMLTransfer.isOPMLFile) else { return }
                Task { await importer.openFile(at: file) }
            }
            .fileImporter(isPresented: $requests.isImportingOPML,
                          allowedContentTypes: ImportSourceView.fileTypes,
                          allowsMultipleSelection: false) { result in
                guard case .success(let urls) = result, let file = urls.first else { return }
                Task { await importer.openFile(at: file) }
            }
            .fileExport(url: $requests.opmlExportURL)
            .sheet(item: $requests.exportEpisode) { item in
                EpisodeExportSheet(episode: item.episode)
                    .environment(settingsManager)
                    .environment(podcastManager)
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.savedListLibrary, savedListLibrary)
                    .environment(\.transcriptPresentation, transcriptPresentation)
                    .environment(\.transcriptTools, transcriptTools)
            }
    }
}

/// Attached only to the main window. Reading the stamp here makes an existing window update
/// when Controls › Open Player raises a request; reading it only inside `updateNSView` would not.
private struct MacOpenPlayerRequestConsumer: NSViewRepresentable {
    let navigation: NavigationState
    let requestedAt: Date?

    func makeNSView(context: Context) -> MacOpenPlayerRequestView {
        MacOpenPlayerRequestView(navigation: navigation)
    }

    func updateNSView(_ view: MacOpenPlayerRequestView, context: Context) {
        guard requestedAt != nil else { return }
        view.scheduleConsumption()
    }

    static func dismantleNSView(_ view: MacOpenPlayerRequestView, coordinator: ()) {
        view.stopObservingWindow()
    }
}

private final class MacOpenPlayerRequestView: NSView {
    private let navigation: NavigationState
    private var isConsumerAttached = false

    init(navigation: NavigationState) {
        self.navigation = navigation
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopObservingWindow()
        guard let window else { return }
        isConsumerAttached = true
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidBecomeMain(_:)),
                                               name: NSWindow.didBecomeMainNotification, object: window)
        scheduleConsumption()
    }

    func stopObservingWindow() {
        isConsumerAttached = false
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeMainNotification, object: nil)
    }

    @objc private func windowDidBecomeMain(_ notification: Notification) {
        scheduleConsumption()
    }

    func scheduleConsumption() {
        guard let window else { return }
        // Never publish navigation while SwiftUI is updating this representable. Check the
        // actual window again on the later turn: it may have closed or the view may have moved.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.isConsumerAttached, self.window === window else { return }
            self.navigation.consumeOpenPlayerRequest(isMainWindowVisible: window.isVisible)
        }
    }
}
