import SwiftUI

/// A downloaded episode from a show the user doesn't subscribe to, drawn from its download
/// record.
///
/// Not an `EpisodeRow` on an un-inserted `Episode`: that row's star and hide need a library
/// episode, and a transient `Episode` rebuilt in `body` gets a new identity on every pass.
struct DownloadedRecordRow: View {
    let record: DownloadRecord
    let isPlaying: Bool
    let isPlayed: Bool
    let sizeLabel: String?
    var onPlay: () -> Void = {}
    var onPlayNext: () -> Void = {}
    var onAddToQueue: () -> Void = {}
    /// Opens Add to Playlist. Nil where the window holds no playlist library, which leaves the item out of the menu.
    var onAddToPlaylist: (() -> Void)?
    var onMarkPlayed: () -> Void = {}
    var onDetails: () -> Void = {}
    var onDelete: () -> Void = {}

    /// The date, duration and size. On one line each is a single line; stacked, each may wrap, but between words.
    @ViewBuilder
    private func metadata(lineLimit: Int?) -> some View {
        if let pubDate = record.pubDate {
            Text(pubDate, style: .date).lineLimit(lineLimit)
        }
        if let seconds = record.durationSeconds, seconds > 0 {
            Text(DurationFormatting.compact(TimeInterval(seconds))).lineLimit(lineLimit)
        }
        if let sizeLabel {
            Text(verbatim: sizeLabel).lineLimit(lineLimit)
        }
    }

    var body: some View {
        Button(action: onPlay) {
            HStack(spacing: 12) {
                CachedAsyncImage(url: URL(string: record.artworkUrl ?? "")) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                        .overlay { Image(systemName: "waveform").font(.caption).foregroundStyle(.secondary) }
                }
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: record.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isPlaying ? Color.accentColor : Color.primary)
                        .lineLimit(2)
                    Text(verbatim: record.podcastTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    // One line when the three fit, one under another when they don't. An `HStack` squeezed past its
                    // content wraps between characters at accessibility sizes ("No- / vember / 19, 2023"), so the
                    // choice is made on whole items, as `EpisodeRow`'s badge line does.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { metadata(lineLimit: 1) }
                        VStack(alignment: .leading, spacing: 2) { metadata(lineLimit: nil) }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)

                if isPlayed {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)   // the row's label speaks "Played"
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // One element with `EpisodeRow`'s label: the playing state, the spoken duration,
        // "Downloaded" and the size are spoken, none of it left to colour or to the visible text.
        // A record carries no listen position, so `listenedSeconds` is 0. Tapping the row plays it,
        // so there is no "show episode details" hint.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(EpisodeAccessibility.episodeLabel(
            title: record.title,
            podcastTitle: record.podcastTitle,
            pubDate: record.pubDate,
            durationSeconds: record.durationSeconds,
            listenedSeconds: 0,
            isPlayed: isPlayed,
            isPlaying: isPlaying,
            isDownloaded: true,
            sizeOnDisk: sizeLabel
        ))
        .accessibilityAddTraits(isPlaying ? [.isSelected, .startsMediaSession] : .startsMediaSession)
        .accessibilityAction(named: "Play Next", onPlayNext)
        .accessibilityAction(named: "Add to Queue", onAddToQueue)
        .accessibilityActions {
            if let onAddToPlaylist {
                Button("Add to Playlist", action: onAddToPlaylist)
            }
        }
        .accessibilityAction(named: "Mark as Played", onMarkPlayed)
        .accessibilityAction(named: "Episode Details", onDetails)
        .accessibilityAction(named: "Delete Download", onDelete)
        .contextMenu {
            Button(action: onPlay) { Label("Play", systemImage: "play.fill") }
            Button(action: onPlayNext) { Label("Play Next", systemImage: "text.insert") }
            Button(action: onAddToQueue) { Label("Add to Queue", systemImage: "text.append") }
            if let onAddToPlaylist {
                Button(action: onAddToPlaylist) { Label("Add to Playlist…", systemImage: "text.badge.plus") }
            }
            Button(action: onMarkPlayed) { Label("Mark as Played", systemImage: "checkmark.circle") }
            Button(action: onDetails) { Label("Episode Details", systemImage: "info.circle") }
            Button(role: .destructive, action: onDelete) { Label("Delete Download", systemImage: "trash") }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive, action: onDelete) { Label("Delete", systemImage: "trash") }
        }
    }
}

/// `DownloadedRecordRow` wired to the app: play, queue, mark played, delete.
///
/// Its own view, so the playback read (`currentEpisodeGuid`) stays out of the parent's tracked
/// scope. Home's preview section re-runs a full-library scan whenever its scope changes, and the
/// 5 s progress tick would otherwise trigger that.
struct DownloadedRecordListRow: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(DownloadManager.self) private var downloadManager

    let record: DownloadRecord
    /// Opens Add to Playlist for the record's queue item. Nil where the host holds no playlist library, which leaves the item out
    /// of the menu and the VoiceOver actions. The host presents the sheet, as it does Episode Details. Declared before `onDetails`
    /// so the hosts' trailing closure stays the Details one.
    var onAddToPlaylist: ((QueueItem) -> Void)?
    /// Opens Episode Details for the transient episode built from the record.
    var onDetails: (Episode) -> Void = { _ in }

    var body: some View {
        let item = record.queueItem()
        DownloadedRecordRow(
            record: record,
            isPlaying: record.guid == playerManager.currentEpisodeGuid,
            isPlayed: downloadManager.playedDates[record.guid] != nil,
            sizeLabel: ByteCountFormatter.string(fromByteCount: downloadManager.fileSize(for: record.guid),
                                                 countStyle: .file),
            onPlay: { playerManager.playExplicitQueueItem(item) },
            // Through enqueueExternalItem, like every surface that queues an episode built outside the library: it sends
            // the relisten (gPodder marker, Pro /queue/add) and Play Next moves an already-queued twin.
            onPlayNext: { playerManager.enqueueExternalItem(item, playNext: true) },
            onAddToQueue: { playerManager.enqueueExternalItem(item, playNext: false) },
            onAddToPlaylist: onAddToPlaylist.map { ask in { ask(item) } },
            onMarkPlayed: {
                // The playing episode goes through PlayerManager so Up Next advances, as QueueView and
                // DownloadsView.handleMenuAction do. Marking it through PodcastManager would record the play
                // and strand the player.
                if EpisodeDetailSheetHelper.shouldUsePlayerManager(episodeGuid: record.guid,
                                                                   currentEpisodeGuid: playerManager.currentEpisodeGuid) {
                    playerManager.markCurrentEpisodeAsPlayed()
                } else {
                    podcastManager.markEpisodeAsPlayed(podcastUrl: record.podcastUrl, episodeGuid: record.guid,
                                                       fallbackAudioUrl: record.audioUrl)
                }
            },
            onDetails: {
                if let episode = EpisodeDetailSheetHelper.transientEpisode(fromQueueItem: item, guid: record.guid) {
                    onDetails(episode)
                }
            },
            onDelete: { downloadManager.deleteDownload(guid: record.guid) })   // an async store transaction: the row leaves when it settles
    }
}
