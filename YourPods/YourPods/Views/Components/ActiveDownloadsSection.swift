import SwiftUI

/// The Downloading section of the Downloads screen: every download
/// that is in flight, waiting, paused or failed. It is its own view, so progress ticks redraw only
/// this section.
struct ActiveDownloadsSection: View {
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(NetworkMonitor.self) private var networkMonitor: NetworkMonitor?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// One place that turns a task into what its row says, so the header and the rows agree.
    private func state(for task: DownloadTask) -> DownloadDisplayState {
        DownloadDisplayState.make(task: task,
                                  isExpensive: networkMonitor?.isExpensive ?? false,
                                  isConnected: networkMonitor?.isConnected ?? true,
                                  platform: .current,
                                  hasRecord: downloadManager.record(for: task.guid) != nil)
    }

    /// Oldest request first. The GUID breaks a tie, so rows don't swap places between progress ticks.
    private func isOrderedBefore(_ lhs: DownloadTask, _ rhs: DownloadTask) -> Bool {
        let left = downloadManager.record(for: lhs.guid)?.createdAt ?? .distantPast
        let right = downloadManager.record(for: rhs.guid)?.createdAt ?? .distantPast
        return left == right ? lhs.guid < rhs.guid : left < right
    }

    private var headerTitle: some View {
        Text("Downloading")
            .accessibilityAddTraits(.isHeader)
    }

    /// Pause All, Resume All and Download All Now, each only when it would do something.
    @ViewBuilder
    private func headerActions(tasks: [DownloadTask], waiting: [DownloadTask]) -> some View {
        if tasks.count >= 2 {
            if tasks.contains(where: { downloadManager.canPause(guid: $0.guid) }) {
                Button("Pause All") {
                    Task {
                        for task in tasks where downloadManager.canPause(guid: task.guid) {
                            await downloadManager.pause(guid: task.guid)
                        }
                    }
                }
                .font(.caption)
            }
            if tasks.contains(where: { $0.status == .paused }) {
                Button("Resume All") {
                    for task in tasks where task.status == .paused { downloadManager.resume(guid: task.guid) }
                }
                .font(.caption)
            }
            if !waiting.isEmpty {
                Button("Download All Now") {
                    Task { for task in waiting { await downloadManager.downloadNow(guid: task.guid) } }
                }
                .font(.caption)
            }
        }
    }

    var body: some View {
        let tasks = downloadManager.activeDownloads.values.sorted(by: isOrderedBefore)
        if !tasks.isEmpty {
            Section {
                ForEach(tasks, id: \.guid) { task in
                    ActiveDownloadRow(task: task, record: downloadManager.record(for: task.guid),
                                      state: state(for: task))
                }
            } header: {
                // The rows that read Waiting for Wi-Fi, from the same derived state the rows show, so the header
                // and the rows cannot disagree. A row with no record has no Download Now (`controls`), so it is
                // not in this count either.
                let waiting = tasks.filter {
                    state(for: $0) == .waitingForWiFi && downloadManager.record(for: $0.guid) != nil
                }
                // At accessibility sizes the title and the buttons would share one line, and an `HStack` squeezed past
                // its content wraps between characters: the title takes its own line and the buttons stack under it.
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        headerTitle
                        headerActions(tasks: tasks, waiting: waiting)
                    }
                } else {
                    HStack {
                        headerTitle
                        Spacer()
                        headerActions(tasks: tasks, waiting: waiting)
                    }
                }
            }
        }
    }
}

/// One download in the Downloading section.
private struct ActiveDownloadRow: View {
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let task: DownloadTask
    let record: DownloadRecord?
    let state: DownloadDisplayState

    var body: some View {
        // At accessibility sizes the artwork, the text and two 44 pt buttons cannot share a line: the text column
        // was left about 140 pt wide, with the title cut to "Slow Test E…" and the size wrapped. The buttons move
        // under the text instead, which gets the row's width.
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 12) {
                        artwork
                        textColumn
                    }
                    HStack(spacing: 8) { controls }
                }
            } else {
                HStack(spacing: 12) {
                    artwork
                    textColumn
                    Spacer(minLength: 8)
                    controls
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if case .failed = state {
                Button(role: .destructive) { downloadManager.removeFailed(guid: task.guid) } label: {
                    Label("Remove", systemImage: "trash")
                }
            } else {
                // `cancelDownload`, never `deleteDownload`: a delete keeps the record of a download in flight.
                Button(role: .destructive) { downloadManager.cancelDownload(guid: task.guid) } label: {
                    Label("Cancel", systemImage: "xmark")
                }
            }
        }
    }

    // The same artwork as a Not Subscribed row (`DownloadedRecordRow`). Decoration: the row's text names
    // the episode, so VoiceOver skips it. A download with no record has no artwork URL, so it gets
    // the placeholder.
    private var artwork: some View {
        CachedAsyncImage(url: URL(string: record?.artworkUrl ?? "")) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                .overlay { Image(systemName: "waveform").font(.caption).foregroundStyle(.secondary) }
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
    }

    // One VoiceOver element for the text: the title, the show and the state line (progress,
    // "Waiting for Wi-Fi", "Paused", "Failed: …") are read together, in the visible words. The line limits lift at
    // accessibility sizes, where the text has the row's width and a cut title cannot be told from its neighbours.
    private var textColumn: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let record {
                Text(verbatim: record.title).font(.subheadline.weight(.semibold))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                Text(verbatim: record.podcastTitle).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            } else {
                Text("Episode").font(.subheadline.weight(.semibold))
            }
            stateLine
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var stateLine: some View {
        switch state {
        case .starting:
            Text("Starting…").font(.caption).foregroundStyle(.secondary)
        case .downloading(let fraction, let written, let expected):
            VStack(alignment: .leading, spacing: 2) {
                // Without a total (a server that sends no length) a bar stuck at zero would say nothing is happening.
                if expected > 0 { ProgressView(value: fraction) } else { ProgressView() }
                if expected > 0 {
                    Text("\(Self.size(written)) of \(Self.size(expected))").font(.caption2).foregroundStyle(.secondary)
                }
            }
        case .waitingForWiFi:
            Text("Waiting for Wi-Fi").font(.caption).foregroundStyle(.secondary)
        case .paused:
            Text("Paused").font(.caption).foregroundStyle(.secondary)
        case .failed(let reason):
            Text("Failed: \(reason.message)").font(.caption).foregroundStyle(.red)
        }
    }

    /// The buttons `DownloadDisplayState.controls` allows. Pause and Resume swap with the row's state, so
    /// VoiceOver hears which one applies; a Pause that cannot act yet is disabled, which it announces as dimmed.
    /// Every icon-only button here has a name for VoiceOver and the same words as a Mac tooltip
    /// (`MacIconButtonGuardTests`).
    @ViewBuilder
    private var controls: some View {
        ForEach(state.controls(isProtected: task.isProtected, hasRecord: record != nil), id: \.self) { control in
            switch control {
            case .pause:
                Button { Task { await downloadManager.pause(guid: task.guid) } } label: {
                    Image(systemName: "pause.circle").iconHitTarget()
                }
                .buttonStyle(.borderless)
                // The row appears a turn before its background task exists (at launch, only after repair),
                // and a task that doesn't exist can't be cancelled for resume data.
                .disabled(!downloadManager.canPause(guid: task.guid))
                .accessibilityLabel("Pause")
                .macTooltip("Pause")
            case .resume:
                Button { downloadManager.resume(guid: task.guid) } label: { Image(systemName: "play.circle").iconHitTarget() }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Resume")
                    .macTooltip("Resume")
            case .retry:
                Button { downloadManager.retry(guid: task.guid) } label: { Image(systemName: "arrow.clockwise.circle").iconHitTarget() }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Retry")
                    .macTooltip("Retry")
            case .remove:
                Button { downloadManager.removeFailed(guid: task.guid) } label: { Image(systemName: "trash").iconHitTarget() }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove")
                    .macTooltip("Remove")
            case .downloadNow:
                // Text, so VoiceOver reads it as written and a Mac tooltip would only repeat it. It sits beside Cancel
                // and discards nothing itself, but a near miss on it must not land on Cancel, so it gets the same hit area.
                Button("Download Now") { Task { await downloadManager.downloadNow(guid: task.guid) } }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .iconHitTarget()
            case .cancel:
                Button { downloadManager.cancelDownload(guid: task.guid) } label: { Image(systemName: "xmark.circle").iconHitTarget() }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Cancel")
                    .macTooltip("Cancel")
            }
        }
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private extension View {
    /// A 44 x 44 pt hit area on iOS (the HIG minimum) around an icon that keeps its size. Cancel sits beside
    /// Pause and discards partial data, so a near miss must not land on it. On the Mac the layout stays as
    /// dense as a pointer needs and only the touchable area grows, for a touch display; 4 pt each side is
    /// half the 8 pt gap between these controls.
    @ViewBuilder
    func iconHitTarget() -> some View {
        #if os(iOS)
        self.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        #else
        self.macTouchTarget(horizontal: 4)
        #endif
    }
}
