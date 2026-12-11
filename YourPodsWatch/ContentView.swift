import SwiftUI
import WatchKit

struct ContentView: View {

    /// The final word of the watch's Now Playing VoiceOver labels.
    ///
    /// These were bare `"playing"` / `"paused"` literals interpolated into the
    /// label. The label itself is a `LocalizedStringKey` and extracts fine, but
    /// a literal inside an interpolation is a plain Swift `String` — so the one
    /// word that says whether audio is actually running stayed English in every
    /// language, inside a sentence that was otherwise translated.
    private static func spokenPlaybackState(isPlaying: Bool) -> String {
        isPlaying
            ? String(localized: "a11y.playbackState.playing", defaultValue: "playing",
                     comment: "Spoken by VoiceOver at the end of the watch's Now Playing label: '<title>, <show>, playing'. Lower case, mid-sentence — a state, not a command.")
            : String(localized: "a11y.playbackState.paused", defaultValue: "paused",
                     comment: "Spoken by VoiceOver at the end of the watch's Now Playing label: '<title>, <show>, paused'. Lower case, mid-sentence — a state, not a command.")
    }
    @EnvironmentObject var sessionManager: WatchSessionManager
    @EnvironmentObject var audioManager: WatchAudioManager
    // Observed so a queue row redraws as failures and phone transfers change.
    @ObservedObject private var downloadManager = WatchDownloadManager.shared

    var body: some View {
        TabView {
            NavigationStack {
            List {
                // MARK: - Now Playing on Watch (local playback)
                if let currentEpisode = audioManager.currentEpisode {
                    Section {
                        NavigationLink(destination: PlayerView(episode: currentEpisode)) {
                            HStack {
                                Image(systemName: audioManager.isPlaying ? "waveform" : "pause.fill")
                                    .foregroundColor(.accentColor)
                                    .font(.title3)
                                    .symbolEffect(.variableColor, isActive: audioManager.isPlaying)
                                
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Now Playing on Watch")
                                        .font(.caption)
                                        .foregroundColor(.accentColor)
                                    Text(currentEpisode.title)
                                        .font(.headline)
                                        .lineLimit(1)
                                    Text(currentEpisode.album)
                                        .font(.caption)
                                        .foregroundColor(.gray)
                                        .lineLimit(1)
                                }
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Now Playing on Watch, \(currentEpisode.title), \(currentEpisode.album), \(Self.spokenPlaybackState(isPlaying: audioManager.isPlaying))")
                        }
                    }
                }
                
                // MARK: - Now Playing on iPhone (if active)
                if sessionManager.remoteTitle != "Not Playing" && audioManager.currentEpisode == nil {
                    Section {
                        NavigationLink(destination: RemotePlayerView()) {
                            HStack {
                                Image(systemName: sessionManager.remoteIsPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                                    .foregroundColor(.green)
                                    .font(.title3)
                                
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Now Playing on iPhone")
                                        .font(.caption)
                                        .foregroundColor(.green)
                                    Text(sessionManager.remoteTitle)
                                        .font(.headline)
                                        .lineLimit(1)
                                    Text(sessionManager.remoteArtist)
                                        .font(.caption)
                                        .foregroundColor(.gray)
                                        .lineLimit(1)
                                }
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("Now Playing on iPhone, \(sessionManager.remoteTitle), \(sessionManager.remoteArtist), \(Self.spokenPlaybackState(isPlaying: sessionManager.remoteIsPlaying))")
                        }
                    }
                }

                // MARK: - Quick Actions
                Section {
                    Button(action: {
                        sessionManager.sendPlayQueue()
                    }) {
                        HStack {
                            Image(systemName: "play.circle.fill")
                                .foregroundColor(.purple)
                                .font(.title3)
                            Text("Play Queue")
                                .font(.headline)
                        }
                    }
                    .accessibilityLabel("Play queue on iPhone")
                }

                // MARK: - Library
                Section {
                    NavigationLink(destination: WatchLibraryView()) {
                        HStack {
                            Image(systemName: "books.vertical.fill")
                                .foregroundColor(.blue)
                                .font(.title3)
                            Text("Library")
                                .font(.headline)
                        }
                    }
                    .accessibilityLabel("Library, \(sessionManager.library.count) podcasts")
                }
                
                // MARK: - Recently Updated
                Section {
                    NavigationLink(destination: WatchRecentlyUpdatedView()) {
                        HStack {
                            Image(systemName: "sparkles")
                                .foregroundColor(.orange)
                                .font(.title3)
                            Text("Recently Updated")
                                .font(.headline)
                            
                            Spacer()
                            
                            if !sessionManager.recentEpisodes.isEmpty {
                                Text(sessionManager.recentEpisodes.count, format: .number)
                                    .font(.caption2.bold())
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.orange)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                    .accessibilityLabel("Recently Updated, \(sessionManager.recentEpisodes.count) episodes")
                }
                
                // MARK: - Episode Queue
                if sessionManager.episodes.isEmpty {
                    Section {
                        VStack(alignment: .center, spacing: 8) {
                            Image(systemName: "applewatch.radiowaves.left.and.right")
                                .font(.largeTitle)
                                .foregroundColor(.gray)
                            Text("No Episodes")
                                .font(.headline)
                            Text("Sync episodes from the iPhone app.")
                                .font(.caption2)
                                .foregroundColor(.gray)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                    }
                } else {
                    Section(header: Text("Queue")) {
                        ForEach(sessionManager.episodes) { episode in
                            NavigationLink(destination: PlayerView(episode: episode)) {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(episode.title)
                                            .font(.headline)
                                            .lineLimit(2)
                                        Text(episode.album)
                                            .font(.caption)
                                            .foregroundColor(.gray)
                                    }
                                    
                                    Spacer()

                                    episodeStatusView(for: episode)
                                }
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel(String(localized: "a11y.watch.queueRow",
                                                           defaultValue: "\(episode.title), \(episode.album), \(queueStatusDescription(for: episode))",
                                                           comment: "VoiceOver label for a queue row on the watch. Argument 1 is the episode title, 2 the show, 3 its download or playback state."))
                            }
                            .swipeActions(edge: .trailing) {
                                Button {
                                    sessionManager.sendPlayLatest(podcastName: episode.album)
                                } label: {
                                    Label("Play Latest", systemImage: "sparkles")
                                }
                                .tint(.purple)
                            }
                        }
                    }
                }
            }
            .navigationTitle("YourPods")
            }

            // System Now Playing page: crown volume, play/pause/skip, output route.
            // Apple: present full-screen in a non-scrolling container, nothing else on it.
            NowPlayingView()
        }
        .tabViewStyle(.verticalPage)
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
        case .fromPhone, .needsPhone, .failed:
            WatchDownloadStateGlyph(state: downloadState)
        case .notDownloaded:
            if episode.streamUrl != nil {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .foregroundColor(.orange)
            } else {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundColor(.gray)
            }
        }
    }

    private func queueStatusDescription(for episode: WatchEpisode) -> String {
        switch sessionManager.downloadRowState(for: episode) {
        case .downloaded:
            return String(localized: "a11y.episode.state.downloaded", defaultValue: "Downloaded",
                          comment: "VoiceOver: this episode is downloaded for offline playback.")
        case .downloading:
            return String(localized: "a11y.watch.queueRow.downloading", defaultValue: "downloading",
                          comment: "VoiceOver, spoken at the end of an Apple Watch queue row: the episode is being downloaded to the watch now. Lower case because it follows a comma inside a longer label. Heard, not read.")
        case .fromPhone:
            return String(localized: "a11y.watch.queueRow.fromPhone", defaultValue: "coming from your iPhone",
                          comment: "VoiceOver, end of a queue row; lower case after a comma, like `a11y.watch.queueRow.downloading`. The iPhone is sending this episode's file to the Watch. Heard, not read.")
        case .needsPhone:
            return String(localized: "a11y.watch.queueRow.needsPhone", defaultValue: "needs your iPhone",
                          comment: "VoiceOver, end of a queue row; same position and casing as `a11y.watch.queueRow.fromPhone`. The Watch can't download this episode itself: the feed needs a login the Watch doesn't have. Heard, not read.")
        case .failed:
            return String(localized: "a11y.watch.queueRow.failed", defaultValue: "couldn't download",
                          comment: "VoiceOver, end of a queue row; same position and casing as `a11y.watch.queueRow.fromPhone`. A download to the Watch failed. Heard, not read.")
        case .notDownloaded:
            if episode.streamUrl != nil {
                return String(localized: "a11y.watch.queueRow.willStream", defaultValue: "will stream",
                              comment: "VoiceOver, spoken at the end of an Apple Watch queue row: the episode is not downloaded and will play over the network. Lower case because it follows a comma inside a longer label. Heard, not read.")
            }
            return String(localized: "a11y.watch.queueRow.noAudio", defaultValue: "no audio source",
                          comment: "VoiceOver, spoken at the end of an Apple Watch queue row: the episode has neither a download nor a stream address, so it cannot play. Lower case because it follows a comma inside a longer label. Heard, not read.")
        }
    }
}
