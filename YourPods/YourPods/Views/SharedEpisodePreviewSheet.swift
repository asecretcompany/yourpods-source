import SwiftUI
import os

/// Preview of a shared episode the user doesn't follow. Actions: Play,
/// Play from M:SS (timestamp shares), Add to Queue, Follow. Dependencies are
/// passed explicitly (macOS sheets don't inherit @Observable environments).
///
/// The append button said "Add to Up Next" while the identical action said
/// "Add to Queue" in every context menu in the app (and in the VoiceOver action
/// on episode rows). "Up Next" is the queue's *screen* name; the action is
/// "Add to Queue" everywhere, so this sheet no longer disagrees with it.
struct SharedEpisodePreviewSheet: View {
    let shared: SharedEpisode
    let audioManager: AudioManager
    let podcastManager: PodcastManager
    let downloadManager: DownloadManager
    let player: PlayerManager
    let settingsManager: SettingsManager
    @Environment(\.dismiss) private var dismiss
    @State private var isFollowing = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    CachedAsyncImage(url: shared.artworkUrl.flatMap(URL.init)) { image in
                        image.resizable().aspectRatio(contentMode: .fit)
                    } placeholder: {
                        RoundedRectangle(cornerRadius: 12).fill(Color.gray.opacity(0.2))
                    }
                    .frame(width: 160, height: 160)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)

                    Text(shared.title).font(.title3.bold()).multilineTextAlignment(.center)
                    Text(shared.podcastTitle).font(.subheadline).foregroundStyle(.secondary)

                    VStack(spacing: 12) {
                        // A clip share leads with the clip: it is what was shared.
                        if let clip = shared.clipRange {
                            Button { playClip(clip) } label: {
                                Label(ClipCopy.playClipTitle(clip), systemImage: "scissors")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .accessibilityLabel(ClipCopy.playClipAccessibilityLabel(clip, episodeTitle: shared.title))
                        }

                        // Demoted to a secondary button when the clip leads.
                        if shared.clipRange == nil {
                            playFromStartButton.buttonStyle(.borderedProminent)
                        } else {
                            playFromStartButton.buttonStyle(.bordered)
                        }

                        if shared.clipRange == nil, let t = shared.startSec, t > 0 {
                            Button { play(from: t) } label: {
                                Label("Play from \(PlayerManager.formatTimestamp(TimeInterval(t)))", systemImage: "clock")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("Play \(shared.title) from \(PlayerManager.formatTimestamp(TimeInterval(t)))")
                        }

                        Button {
                            let item = player.preparedExternalItem(shared.toQueueItem())
                            player.enqueueExternalItem(item, playNext: false)
                            dismiss()
                        } label: {
                            Label("Add to Queue", systemImage: "text.append").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Add \(shared.title) to Queue")

                        // No dismiss() after Download: when the answer is "ask", the cellular question
                        // lives in this sheet, and dismissing would dismiss it too, leaving the episode
                        // queued and never downloaded. The button shows the download's state instead.
                        SharedDownloadButton(title: shared.title, guid: shared.guid, downloadManager: downloadManager) { requestDownload in
                            Task { @MainActor in
                                do {
                                    _ = try await QueueAndDownload.perform(player.preparedExternalItem(shared.toQueueItem()), privacyMode: settingsManager.p3Enabled,
                                                                          player: player, podcastManager: podcastManager,
                                                                          downloadManager: downloadManager, requestDownload: requestDownload)
                                } catch {
                                    Logger(subsystem: "com.yourpods", category: "Queue").error("Queue/download failed: \(String(describing: error), privacy: .public)")
                                }
                            }
                        }

                        Button { Task { @MainActor in await follow() } } label: {
                            Label(isFollowing ? "Following" : "Follow Show",
                                  systemImage: isFollowing ? "checkmark" : "plus").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isFollowing)
                        .accessibilityLabel(isFollowing ? "Following \(shared.podcastTitle)" : "Follow \(shared.podcastTitle)")
                    }
                    .padding(.horizontal)

                    if let desc = shared.episodeDescription, !desc.isEmpty {
                        Text(desc.strippingHTML()).font(.footnote).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
                    }
                }
                .padding(.vertical)
            }
            .navigationTitle("Shared Episode")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { dismiss() } } }
        }
        // A sheet is its own presentation root: a question raised behind it never appears.
        .downloadNetworkPrompt()
    }

    private var playFromStartButton: some View {
        Button { play(from: 0) } label: {
            Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
        }
        .accessibilityLabel("Play \(shared.title)")
    }

    private func play(from seconds: Int) {
        let item = player.preparedExternalItem(shared.toQueueItem(positionSeconds: seconds))
        guard let playback = player.playExplicitQueueItem(item, explicitPosition: TimeInterval(seconds),
            preserveCurrent: false) else { return }
        Task { @MainActor in
            if await playback.value { dismiss() }
        }
    }

    /// Seek to `t`, play, and pause by itself at `tEnd`.
    private func playClip(_ clip: PlaybackClipRange) {
        Task { @MainActor in
            await audioManager.playEpisode(player.preparedExternalItem(shared.toQueueItem(positionSeconds: clip.startSec)),
                                           initialPosition: TimeInterval(clip.startSec),
                                           clip: clip)
            dismiss()
        }
    }

    private func follow() async {
        do {
            try await podcastManager.addSubscription(url: shared.feedUrl)
            isFollowing = true
        } catch {
            // Subscription failed — leave the button actionable so the user can retry.
        }
    }
}

/// The Download button on the shared-episode sheet. It reads `requestDownload` below the sheet's own
/// `.downloadNetworkPrompt()`, so the cellular question opens in front of this sheet, and it shows the
/// download's state because the sheet stays open after the tap.
private struct SharedDownloadButton: View {
    @Environment(\.requestDownload) private var requestDownload
    let title: String
    let guid: String
    let downloadManager: DownloadManager
    let perform: (DownloadRequestAction) -> Void

    var body: some View {
        let isDownloaded = downloadManager.isDownloaded(guid)
        let isBusy = EpisodeDownloadHelper.isDownloadInProgress(downloadManager.activeDownloads[guid])
        Button { perform(requestDownload) } label: {
            Label(isDownloaded ? "Downloaded" : (isBusy ? "Downloading" : "Download"),
                  systemImage: isDownloaded ? "checkmark.circle.fill" : "arrow.down.circle")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .disabled(isDownloaded || isBusy)
        .accessibilityLabel("Download \(title)")
        .accessibilityValue(isDownloaded ? "Downloaded" : (isBusy ? "Downloading" : ""))
        .accessibilityHint("Adds the episode to the queue and downloads it.")
    }
}
