#if os(macOS)
import SwiftUI

/// A saved-transcript utility using the app's existing playback clock and services.
struct LiveCaptionsWindow: View {
    let composition: MacTranscriptUIComposition

    @Environment(AudioManager.self) private var audioManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(MacFeatureGate.self) private var featureGate
    @Environment(MacUnlockPresenter.self) private var unlockPresenter
    @Environment(\.transcriptTools) private var transcriptTools
    @State private var controller: LiveCaptionsController?
    @State private var isVisible = false
    @State private var visibilityRevision: UInt64 = 0

    private var context: LiveCaptionsContext {
        Self.context(composition: composition, audio: audioManager, downloads: downloadManager,
            isVisible: isVisible, visibilityRevision: visibilityRevision,
            isUnlocked: transcriptTools?.isMacUnlocked ?? featureGate.isMacUnlocked,
            gateRevision: transcriptTools?.macUnlockRevision ?? featureGate.macUnlockRevision)
    }

    var body: some View {
        VStack(spacing: 16) {
            switch controller?.presentation ?? .hidden {
            case .hidden:
                Color.clear
            case .locked:
                Text(String(localized: "captions.title", defaultValue: "Live Captions"))
                    .font(.title2)
                Button(String(localized: "macUnlock.title", defaultValue: "Mac Extras")) {
                    if let transcriptTools { transcriptTools.requestMacUnlock() }
                    else { unlockPresenter.requestMacUnlock(from: .liveCaptionsWindow) }
                }
                .accessibilityLabel(String(localized: "macUnlock.title", defaultValue: "Mac Extras"))
                .accessibilityHint(String(localized: "captions.unlock.hint", defaultValue: "Unlock Mac features to use live captions."))
            case .loading:
                ProgressView(String(localized: "captions.loading", defaultValue: "Loading captions…"))
            case .failed:
                Text(String(localized: "captions.failed", defaultValue: "Captions could not be loaded."))
                Button(String(localized: "Try Again")) {
                    Task {
                        await controller?.refresh()
                        projectClock()
                    }
                }
                .accessibilityLabel(String(localized: "Try Again"))
                .accessibilityHint(String(localized: "captions.retry.hint", defaultValue: "Try loading this episode’s captions again."))
            case .ready(let state):
                captionContent(state)
            }
        }
        .padding(24)
        .frame(minWidth: 360, minHeight: 160)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            visibilityRevision &+= 1
            isVisible = true
        }
        .onDisappear {
            isVisible = false
            visibilityRevision &+= 1
            controller?.invalidate()
        }
        .onChange(of: context) { _, _ in controller?.contextDidChange() }
        .task(id: context) {
            if controller == nil { controller = makeController() }
            await controller?.refresh()
            guard !Task.isCancelled else { return }
            projectClock()
        }
        .onChange(of: audioManager.currentPosition) { _, _ in projectClock() }
        .onChange(of: audioManager.isPlaying) { _, _ in projectClock() }
        .onChange(of: audioManager.playbackRate) { _, _ in projectClock() }
    }

    @ViewBuilder private func captionContent(_ state: LiveCaptionState) -> some View {
        switch state {
        case .noEpisode:
            Text(String(localized: "captions.noEpisode", defaultValue: "Play an episode to see captions."))
        case .noTimedTranscript:
            Text(String(localized: "captions.noTimedTranscript", defaultValue: "A compatible timed transcript is not available for this episode."))
        case .gap:
            Text(String(localized: "captions.gap", defaultValue: "No caption at this position."))
        case .caption(let cue):
            VStack(spacing: 8) {
                Text(String(localized: "captions.current", defaultValue: "Current caption"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(verbatim: cue.text)
                    .font(.title2)
                    .textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
            .focusable()
        }
    }

    private func projectClock() {
        controller?.tick(position: audioManager.currentPosition, isPlaying: audioManager.isPlaying,
                         playbackRate: audioManager.playbackRate)
    }

    private func makeController() -> LiveCaptionsController {
        let visible = $isVisible
        let lifetime = $visibilityRevision
        let composition = self.composition
        let audio = audioManager
        let downloads = downloadManager
        let gate = featureGate
        let tools = transcriptTools
        return LiveCaptionsController(currentContext: {
            Self.context(composition: composition, audio: audio, downloads: downloads,
                isVisible: visible.wrappedValue, visibilityRevision: lifetime.wrappedValue,
                isUnlocked: tools?.isMacUnlocked ?? gate.isMacUnlocked,
                gateRevision: tools?.macUnlockRevision ?? gate.macUnlockRevision)
        }, load: { request in
            try Task.checkCancellation()
            await composition.bootstrapIfNeeded()
            try Task.checkCancellation()
            guard let files = composition.localFiles else { throw CaptionLoadError.unavailable }
            return try await Self.loadSavedRecord(request, files: files)
        })
    }

    private static func context(composition: MacTranscriptUIComposition, audio: AudioManager,
                                downloads: DownloadManager, isVisible: Bool, visibilityRevision: UInt64,
                                isUnlocked: Bool, gateRevision: UInt64) -> LiveCaptionsContext {
        var request: LiveCaptionsSourceRequest?
        if let item = audio.currentItem, !item.isPlaylistSegment,
           let episode = TranscriptEpisodeDescriptor(queueItem: item) {
            request = LiveCaptionsSourceRequest(sourceKey: .init(episode: episode,
                preferenceRevision: composition.preferenceRevision,
                transcriptRevision: composition.transcriptGenerator?.transcriptRevision ?? 0,
                generatorAvailable: composition.transcriptGenerator != nil),
                preferGenerated: composition.preferGeneratedOnThisMac,
                sourceRequestRevision: downloads.settledSourceRevision,
                storeRevision: composition.publisherIndexer?.transcriptRevision ?? 0,
                currentInputSource: composition.checkedInputSource(for: episode, currentItem: audio.currentItem))
        }
        return .init(request: request, isVisible: isVisible, isUnlocked: isUnlocked,
                     visibilityRevision: visibilityRevision, gateRevision: gateRevision)
    }

    private static func loadSavedRecord(_ request: LiveCaptionsSourceRequest,
                                       files: TranscriptLocalFileStore) async throws -> TranscriptRecord? {
        let primary = request.sourceKey.selectedSource ?? (request.preferGenerated ? .generatedOnThisMac : .publisher)
        let fallback: TranscriptRecordSource = primary == .publisher ? .generatedOnThisMac : .publisher
        while true {
            try Task.checkCancellation()
            let before = await files.revision
            try Task.checkCancellation()
            var record = try await files.record(for: request.sourceKey.episodeID, source: primary)
            try Task.checkCancellation()
            if record == nil, request.sourceKey.selectedSource == nil {
                record = try await files.record(for: request.sourceKey.episodeID, source: fallback)
                try Task.checkCancellation()
            }
            let after = await files.revision
            try Task.checkCancellation()
            if before == after { return record }
        }
    }

    private enum CaptionLoadError: Error { case unavailable }
}
#endif
