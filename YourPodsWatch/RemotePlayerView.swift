import SwiftUI

struct RemotePlayerView: View {
    @EnvironmentObject var sessionManager: WatchSessionManager
    @ObservedObject private var downloadManager = WatchDownloadManager.shared
    
    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                Spacer()
                
                Text(sessionManager.remoteTitle)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                
                Text(sessionManager.remoteArtist)
                    .font(.body)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                
                Spacer()
                
                // Playback Controls. The skips run on the iPhone, so they show the iPhone's distances for the show it
                // has loaded, or the synced globals from an iPhone build that does not send them.
                let skipBack = sessionManager.phoneSkipBackwardSeconds ?? sessionManager.skipBackwardSeconds
                let skipForward = sessionManager.phoneSkipForwardSeconds ?? sessionManager.skipForwardSeconds
                HStack(spacing: 30) {
                    Button(action: {
                        sessionManager.sendRemoteCommand("skipBackward")
                    }) {
                        Image(systemName: WatchSkipIntervals.symbolName(for: skipBack, direction: .backward))
                            .font(.title2)
                    }
                    .accessibilityLabel("Skip back \(skipBack) seconds on iPhone")

                    Button(action: {
                        sessionManager.sendRemoteCommand(sessionManager.remoteIsPlaying ? "pause" : "play")
                    }) {
                        Image(systemName: sessionManager.remoteIsPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 50))
                            .foregroundColor(.green)
                    }
                    .accessibilityLabel(sessionManager.remoteIsPlaying ? "Pause on iPhone" : "Play on iPhone")

                    Button(action: {
                        sessionManager.sendRemoteCommand("skipForward")
                    }) {
                        Image(systemName: WatchSkipIntervals.symbolName(for: skipForward, direction: .forward))
                            .font(.title2)
                    }
                    .accessibilityLabel("Skip forward \(skipForward) seconds on iPhone")
                }
                .padding(.bottom, 8)
                
                Divider()
                    .padding(.vertical, 4)
                
                // MARK: - Episode Actions
                if let episode = sessionManager.currentEpisode {
                    VStack(spacing: 8) {
                        let hasStream = episode.streamUrl.flatMap { $0.isEmpty ? nil : URL(string: $0) } != nil
                        if episode.localPath != nil || hasStream {
                            NavigationLink {
                                PlayerView(episode: episode)
                            } label: {
                                Label("Open Watch Player", systemImage: "applewatch")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }

                        // Download / Delete Download
                        let downloadState = sessionManager.downloadRowState(for: episode)
                        switch downloadState {
                        case .downloaded:
                            Button(action: {
                                sessionManager.deleteLocalFile(for: episode)
                            }) {
                                Label("Delete Download", systemImage: "trash")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .tint(.red)
                        case .downloading(let progress):
                            VStack(spacing: 4) {
                                ProgressView(value: progress)
                                    .progressViewStyle(LinearProgressViewStyle())
                                Button(action: {
                                    sessionManager.cancelOnWatchDownload(episodeId: episode.id)
                                }) {
                                    Label("Cancel", systemImage: "xmark.circle")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                            }
                        case .fromPhone, .needsPhone, .failed:
                            WatchDownloadStateControl(state: downloadState,
                                                      retry: { sessionManager.downloadOnWatch(episode: episode) },
                                                      cancel: { sessionManager.cancelOnWatchDownload(episodeId: episode.id) })
                        case .notDownloaded:
                            if episode.streamUrl != nil {
                                Button(action: {
                                    sessionManager.downloadOnWatch(episode: episode)
                                }) {
                                    Label("Download to Watch", systemImage: "arrow.down.circle")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .tint(.blue)
                            }
                        }
                    }
                    .font(.caption)
                }
                
                Spacer()
            }
            .padding(.horizontal)
        }
        .navigationTitle("Now Playing")
    }
}
