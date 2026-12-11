import SwiftUI

struct WatchPodcastEpisodesView: View {
    let podcast: WatchPodcast
    @EnvironmentObject var sessionManager: WatchSessionManager
    @ObservedObject private var downloadManager = WatchDownloadManager.shared
    
    private var episodes: [WatchEpisode] {
        sessionManager.libraryEpisodes[podcast.feedUrl] ?? []
    }

    /// True once the phone has replied for this feed (even with zero episodes) —
    /// distinguishes "reply arrived, feed is empty" from "no reply yet".
    private var replyArrived: Bool {
        sessionManager.libraryEpisodes[podcast.feedUrl] != nil
    }

    private var requestFailed: Bool {
        sessionManager.episodeRequestFailed.contains(podcast.feedUrl)
    }

    private var feedCheck: WatchFeedCheckState? {
        sessionManager.feedCheckState[podcast.feedUrl]
    }

    /// The check row on a screen with no rows: only where the iPhone did not answer, and kept
    /// once a check has started. See `WatchFeedCheck.showsCheckRow`.
    private var canOfferFeedCheck: Bool {
        WatchFeedCheck.showsCheckRow(replyArrived: replyArrived, requestFailed: requestFailed,
                                     phoneReachable: sessionManager.isPhoneReachable,
                                     checkStarted: feedCheck != nil)
    }

    var body: some View {
        List {
            if episodes.isEmpty {
                VStack(alignment: .center, spacing: 8) {
                    if replyArrived {
                        Image(systemName: "tray")
                            .font(.largeTitle).foregroundColor(.gray)
                        Text("No Episodes")
                            .font(.headline)
                        Text("This podcast has no episodes on your iPhone.")
                            .font(.caption2).foregroundColor(.gray)
                            .multilineTextAlignment(.center)
                    } else if requestFailed {
                        Image(systemName: "exclamationmark.arrow.circlepath")
                            .font(.largeTitle).foregroundColor(.gray)
                        Text("Couldn't Load Episodes")
                            .font(.headline)
                        Text("Tap to try again.")
                            .font(.caption2).foregroundColor(.gray)
                            .multilineTextAlignment(.center)
                    } else if sessionManager.isPhoneReachable {
                        ProgressView().padding(.bottom, 4)
                        Text("Loading episodes...")
                            .font(.caption).foregroundColor(.gray)
                    } else {
                        Image(systemName: "iphone.slash")
                            .font(.largeTitle).foregroundColor(.gray)
                        Text("iPhone Not Reachable")
                            .font(.headline)
                        Text("Open YourPods on your iPhone to browse episodes.")
                            .font(.caption2).foregroundColor(.gray)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .contentShape(Rectangle())
                .onTapGesture {
                    // Retry via the existing request path — no new plumbing.
                    if requestFailed {
                        sessionManager.requestEpisodes(feedUrl: podcast.feedUrl)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(requestFailed ? .isButton : [])

                // Its own row: the block above is one VoiceOver element with a whole-block tap.
                if canOfferFeedCheck {
                    feedCheckRow
                }
            } else {
                ForEach(episodes) { episode in
                    NavigationLink(destination: PlayerView(episode: episode)) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(episode.title)
                                    .font(.headline)
                                    .lineLimit(2)
                                if episode.duration > 0 {
                                    Text(formatDuration(episode.duration))
                                        .font(.caption2)
                                        .foregroundColor(.gray)
                                }
                            }
                            
                            Spacer()
                            
                            episodeStatusView(for: episode)
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        let downloadState = sessionManager.downloadRowState(for: episode)
                        // Not while a request is out or the iPhone is sending the file: a second one would do nothing.
                        // A failed or iPhone-needing episode keeps it, which is how the listener retries. While the iPhone
                        // sends the file, Cancel is the way out.
                        if episode.streamUrl != nil && Self.offersDownload(in: downloadState) {
                            Button {
                                sessionManager.downloadOnWatch(episode: episode)
                            } label: {
                                Label("Download", systemImage: "arrow.down.circle")
                            }
                            .tint(.blue)
                        } else if downloadState == .fromPhone {
                            Button {
                                sessionManager.cancelOnWatchDownload(episodeId: episode.id)
                            } label: {
                                Label("Cancel", systemImage: "xmark.circle")
                            }
                        } else if downloadState == .downloaded {
                            Button(role: .destructive) {
                                sessionManager.deleteLocalFile(for: episode)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }

                // A state next to a list means a check filled it (the iPhone's list clears the
                // state). Say so, and offer to read the feed again.
                if feedCheck != nil {
                    Text("From the podcast's feed")
                        .font(.footnote)
                        .foregroundColor(.gray)
                        .listRowBackground(Color.clear)
                    feedCheckRow
                }
            }
        }
        .navigationTitle(podcast.title)
        .onAppear {
            sessionManager.requestEpisodes(feedUrl: podcast.feedUrl)
        }
        .onChange(of: sessionManager.isPhoneReachable) { _, reachable in
            // The iPhone came into reach while this screen showed something that is not its list:
            // nothing yet, or rows a feed check read (a check fills `libraryEpisodes` too, and the
            // iPhone's list clears the state). Ask; its list replaces them. No feed check here.
            if reachable && (!replyArrived || feedCheck != nil) {
                sessionManager.requestEpisodes(feedUrl: podcast.feedUrl)
            }
        }
        .onDisappear {
            sessionManager.endFeedCheck(feedUrl: podcast.feedUrl)
        }
    }

    /// Phone-free feed check. Manual only: nothing here runs by itself.
    @ViewBuilder
    private var feedCheckRow: some View {
        switch feedCheck {
        case .checking:
            HStack(spacing: 8) {
                ProgressView()
                Text("Checking feed...")
                    .font(.caption).foregroundColor(.gray)
            }
            .accessibilityElement(children: .combine)
        case .needsPhone:
            Text("This podcast needs your iPhone.")
                .font(.caption2).foregroundColor(.gray)
                .multilineTextAlignment(.center)
        case .noneFound:
            // Not a dead end: without this the feed could not be read again without leaving.
            Button {
                sessionManager.checkFeed(for: podcast)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("No Episodes Found")
                        .font(.headline)
                    Text("Tap to try again.")
                        .font(.caption2).foregroundColor(.gray)
                }
            }
        case .failed:
            Button {
                sessionManager.checkFeed(for: podcast)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Couldn't Check Feed")
                        .font(.headline)
                    Text("Tap to try again.")
                        .font(.caption2).foregroundColor(.gray)
                }
            }
        case .found, nil:
            Button {
                sessionManager.checkFeed(for: podcast)
            } label: {
                Label("Check Feed", systemImage: "dot.radiowaves.left.and.right")
            }
        }
    }

    /// Whether the swipe action may start a download from this state.
    private static func offersDownload(in state: WatchDownloadHygiene.RowState) -> Bool {
        switch state {
        case .notDownloaded, .needsPhone, .failed: return true
        case .downloaded, .downloading, .fromPhone: return false
        }
    }

    @ViewBuilder
    private func episodeStatusView(for episode: WatchEpisode) -> some View {
        let downloadState = sessionManager.downloadRowState(for: episode)
        switch downloadState {
        case .downloaded:
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
        case .downloading(let progress):
            ZStack {
                Circle()
                    .stroke(Color.gray.opacity(0.3), lineWidth: 2)
                    .frame(width: 20, height: 20)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(Color.blue, lineWidth: 2)
                    .frame(width: 20, height: 20)
                    .rotationEffect(.degrees(-90))
            }
            // The ring also stands for the ask of the iPhone and a download waiting its turn: VoiceOver
            // says so with the queue row's word.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(localized: "a11y.watch.queueRow.downloading", defaultValue: "downloading",
                                       comment: "VoiceOver, spoken at the end of an Apple Watch queue row: the episode is being downloaded to the watch now. Lower case because it follows a comma inside a longer label. Heard, not read."))
        case .fromPhone, .needsPhone, .failed:
            WatchDownloadStateGlyph(state: downloadState)
                .font(.caption)
        case .notDownloaded:
            if episode.streamUrl != nil {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .foregroundColor(.orange)
                    .font(.caption)
            } else {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundColor(.gray)
                    .font(.caption)
            }
        }
    }
    
    private func formatDuration(_ seconds: Int) -> String {
        DurationFormatting.compact(TimeInterval(seconds))
    }
}
