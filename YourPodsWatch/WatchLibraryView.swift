import SwiftUI

struct WatchLibraryView: View {
    @EnvironmentObject var sessionManager: WatchSessionManager
    
    var body: some View {
        let grouped = grouping
        List {
            if sessionManager.library.isEmpty {
                emptyState
            } else {
                syncRow(WatchLibrarySyncRow(loadState: sessionManager.libraryLoadState,
                                            isPhoneReachable: sessionManager.isPhoneReachable))
                if grouped.folders.isEmpty {
                    podcastRows(sessionManager.library)
                } else {
                    ForEach(grouped.folders) { folder in
                        NavigationLink {
                            List { podcastRows(folder.podcasts) }
                                .navigationTitle(folder.name)
                        } label: {
                            Label(folder.name, systemImage: "folder.fill")
                        }
                    }
                    if !grouped.ungrouped.isEmpty {
                        NavigationLink {
                            List { podcastRows(grouped.ungrouped) }
                                .navigationTitle("Ungrouped")
                        } label: {
                            Label("Ungrouped", systemImage: "tray")
                        }
                    }
                }
            }
        }
        .navigationTitle("Library")
        .onAppear {
            // An empty library always asks, so the screen can say why it is empty. A filled one
            // refreshes quietly when the phone is there, and is left alone when it is not.
            if sessionManager.library.isEmpty || sessionManager.isPhoneReachable {
                sessionManager.requestLibrary()
            }
        }
        .onChange(of: sessionManager.isPhoneReachable) { _, reachable in
            // The phone came into reach while the screen was waiting on it.
            if reachable && sessionManager.library.isEmpty {
                sessionManager.requestLibrary()
            }
        }
    }

    private struct Folder: Identifiable {
        let id: String
        let name: String
        let order: Int
        var podcasts: [WatchPodcast]
    }

    /// Rows retain the phone's subscription order; folder identity is independent of its display name.
    private var grouping: (folders: [Folder], ungrouped: [WatchPodcast]) {
        var byID: [String: Folder] = [:]
        var ungrouped: [WatchPodcast] = []
        for podcast in sessionManager.library {
            guard let id = podcast.folderId, !id.isEmpty,
                  let name = podcast.folderName, !name.isEmpty,
                  let order = podcast.folderOrder else {
                ungrouped.append(podcast)
                continue
            }
            if byID[id] == nil { byID[id] = Folder(id: id, name: name, order: order, podcasts: []) }
            byID[id]?.podcasts.append(podcast)
        }
        return (byID.values.sorted { ($0.order, $0.id) < ($1.order, $1.id) }, ungrouped)
    }

    private func podcastRows(_ podcasts: [WatchPodcast]) -> some View {
        ForEach(podcasts) { podcast in
            NavigationLink(destination: WatchPodcastEpisodesView(podcast: podcast)) {
                HStack(spacing: 10) {
                    WatchArtworkImage(urls: [podcast.artUri].compactMap { $0.flatMap(URL.init(string:)) },
                                      size: 40, cornerRadius: 8,
                                      placeholderSymbol: "mic.fill", placeholderFont: .caption)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(podcast.title).font(.headline).lineLimit(2)
                        if !podcast.author.isEmpty {
                            Text(podcast.author).font(.caption2).foregroundColor(.gray).lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    /// The failed state is only shown, and only tappable, while the phone is in reach:
    /// out of reach, the screen says so instead and retries by itself when that changes.
    private var canRetryByTap: Bool {
        sessionManager.libraryLoadState == .failed && sessionManager.isPhoneReachable
    }

    private var emptyState: some View {
        VStack(alignment: .center, spacing: 8) {
            if sessionManager.libraryLoadState == .loading {
                ProgressView().padding(.bottom, 4)
                Text("Loading library...")
                    .font(.caption).foregroundColor(.gray)
            } else if !sessionManager.isPhoneReachable {
                Image(systemName: "iphone.slash")
                    .font(.largeTitle).foregroundColor(.gray)
                    .accessibilityHidden(true)
                Text("iPhone Not Reachable")
                    .font(.headline)
                Text("Keep your iPhone nearby to load your library.")
                    .font(.caption2).foregroundColor(.gray)
                    .multilineTextAlignment(.center)
            } else if sessionManager.libraryLoadState == .failed {
                Image(systemName: "exclamationmark.arrow.circlepath")
                    .font(.largeTitle).foregroundColor(.gray)
                    .accessibilityHidden(true)
                Text("Couldn't Load Library")
                    .font(.headline)
                Text("Tap to try again.")
                    .font(.caption2).foregroundColor(.gray)
                    .multilineTextAlignment(.center)
            } else {
                Image(systemName: "books.vertical")
                    .font(.largeTitle)
                    .foregroundColor(.gray)
                    .accessibilityHidden(true)
                Text("No Podcasts")
                    .font(.headline)
                Text("Your library will appear here when synced from the iPhone app.")
                    .font(.caption2)
                    .foregroundColor(.gray)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .contentShape(Rectangle())
        .onTapGesture {
            if canRetryByTap {
                sessionManager.requestLibrary()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(canRetryByTap ? .isButton : [])
    }

    /// Sync with iPhone, heading a filled Library: it asks the iPhone for the library again, which also brings the
    /// podcast logins. An empty Library has its own states above. This replaced a toolbar refresh control that sent
    /// SwiftUI into a layout loop on watchOS 27, so it stays a list row (`WatchToolbarGuardTests`). The symbol is
    /// static while syncing: no animated indicator in this row.
    private func syncRow(_ row: WatchLibrarySyncRow) -> some View {
        Button {
            sessionManager.requestLibrary()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: Self.symbol(for: row))
                    .font(.title3)
                    .foregroundColor(row == .failed ? .orange : .blue)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    switch row {
                    case .syncNow: Text("Sync with iPhone").font(.headline)
                    case .syncing:
                        // One line: in it/fr/de the long word otherwise leaves the "…" alone on a second line.
                        Text("Syncing…").font(.headline).lineLimit(1).minimumScaleFactor(0.7)
                    case .failed:
                        Text("Couldn't Sync").font(.headline)
                        Text("Tap to try again.").font(.caption2).foregroundColor(.gray)
                    case .phoneNotReachable: Text("iPhone Not Reachable").font(.headline)
                    }
                }
            }
        }
        .disabled(!row.isTappable)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Gets your podcasts and their logins from your iPhone.")
    }

    private static func symbol(for row: WatchLibrarySyncRow) -> String {
        switch row {
        case .syncNow, .syncing: "arrow.triangle.2.circlepath"
        case .failed: "exclamationmark.arrow.circlepath"
        case .phoneNotReachable: "iphone.slash"
        }
    }
}
