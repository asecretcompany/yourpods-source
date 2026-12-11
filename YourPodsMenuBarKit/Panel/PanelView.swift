import SwiftUI
import AppKit

/// A second view of the app's player, with read-only Up Next and injected actions.
struct PanelView: View {
    static let width: CGFloat = 360
    static let artworkSide: CGFloat = 56
    nonisolated enum OpenContext: CaseIterable {
        case footer, emptyQueue, syncNotice
        var labelKey: String {
            switch self {
            case .footer: "Open YourPods main window"
            case .emptyQueue: "Open YourPods to manage Up Next"
            case .syncNotice: "Open YourPods for sync details"
            }
        }
        var hintKey: String {
            switch self {
            case .footer: "Opens the main app window"
            case .emptyQueue: "Opens the main window to add episodes to Up Next"
            case .syncNotice: "Opens the main window to review sync problems"
            }
        }
        var accessibilityLabel: String { KitLocalization.text(labelKey) }
        var accessibilityHint: String { KitLocalization.text(hintKey) }
    }

    let model: PanelModel

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            VStack(alignment: .leading, spacing: 12) {
                if let notice = model.content.notice { noticeView(notice) }
                if let card = model.content.nowPlaying { nowPlaying(card) }
                upNext
                Divider()
                HStack {
                    openButton(.footer)
                    Spacer()
                    if let shortcut = model.hotKeyDisplay {
                        Text(shortcut).font(.caption.monospaced()).accessibilityLabel(KitLocalization.text("Global shortcut") + " " + shortcut)
                    }
                    Button(KitLocalization.text("Settings…")) { model.onOpenSettings?() }.disabled(model.onOpenSettings == nil)
                    Button(KitLocalization.text("Quit YourPods")) { model.onQuit?() }.disabled(model.onQuit == nil)
                }
                .font(.caption)
            }
            .padding(14).frame(width: Self.width, alignment: .leading)
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
        .buttonStyle(.glass)
        .accessibilityLabel(KitLocalization.text("YourPods player"))
    }

    private func openButton(_ context: OpenContext) -> some View {
        Button(KitLocalization.text("Open YourPods")) { model.onOpenYourPods?() }
            .disabled(model.onOpenYourPods == nil)
            .accessibilityLabel(context.accessibilityLabel)
            .accessibilityHint(context.accessibilityHint)
    }

    private func noticeView(_ notice: PanelContent.Notice) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            switch notice {
            case .error(_, let copy): Text(copy).font(.headline).fixedSize(horizontal: false, vertical: true)
            }
            openButton(.syncNotice)
        }.accessibilityElement(children: .contain)
    }

    private func nowPlaying(_ card: PanelContent.NowPlayingCard) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(card.heading).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 10) {
                artwork(card.artworkData)
                VStack(alignment: .leading, spacing: 4) {
                    Text(card.title).font(.subheadline.weight(.medium)).lineLimit(2)
                    if !card.showName.isEmpty { Text(card.showName).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error = card.errorMessage {
                Text(error).font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(KitLocalization.text("Retry")) { model.retry() }.disabled(model.onRetry == nil)
                    Button(KitLocalization.text("Next Episode")) { model.skipEpisode() }.disabled(model.onSkipEpisode == nil)
                }
            } else {
                HStack(spacing: 8) {
                    skipButton(card.skipBackwardSec, .backward, enabled: card.canSkip)
                    Button { model.onTogglePlayPause?() } label: { Image(systemName: card.isPlaying ? "pause.fill" : "play.fill") }
                        .disabled(model.onTogglePlayPause == nil)
                        .accessibilityLabel(KitLocalization.text(card.isPlaying ? "Pause" : "Play"))
                    skipButton(card.skipForwardSec, .forward, enabled: card.canSkip)
                    Spacer()
                    Button { model.skipEpisode() } label: { Image(systemName: "forward.end.fill") }
                        .disabled(model.onSkipEpisode == nil)
                        .accessibilityLabel(KitLocalization.text("Next Episode"))
                }
                if card.hasDuration {
                    PanelPlaybackProgress(card: card, model: model)
                }
            }
        }.accessibilityElement(children: .contain)
    }

    private func artwork(_ data: Data?) -> some View {
        Group {
            if let data, let image = NSImage(data: data) {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 6).fill(.quaternary).overlay { Image(systemName: "music.note").foregroundStyle(.secondary) }
            }
        }
        .frame(width: Self.artworkSide, height: Self.artworkSide)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }

    private func skipButton(_ seconds: Int, _ direction: SkipInterval.Direction, enabled: Bool) -> some View {
        Button { model.skip(seconds, direction) } label: { Image(systemName: SkipInterval.symbolName(seconds, direction)) }
            .disabled(!enabled || model.onSkipBy == nil)
            .accessibilityLabel(SkipInterval.label(seconds, direction))
    }

    @ViewBuilder private var upNext: some View {
        Divider()
        Text(KitLocalization.text("Up Next")).font(.caption).foregroundStyle(.secondary)
        if let empty = model.content.emptyQueueMessage {
            Text(empty).font(.callout).foregroundStyle(.secondary)
            openButton(.emptyQueue)
        }
        if !model.content.rows.isEmpty {
            // The window takes the arrow keys, so the list never scrolls on its own: follow the
            // keyboard cursor, or Return would play a row nobody can see.
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(model.content.rows.enumerated()), id: \.element.id) { index, row in
                            Button { model.play(row.item) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.title).lineLimit(1)
                                    if !row.showName.isEmpty { Text(row.showName).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                                .background {
                                    RoundedRectangle(cornerRadius: 6).fill(model.selection.isActive && model.selection.index == index ? AnyShapeStyle(.selection) : AnyShapeStyle(.clear))
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(row.showName.isEmpty ? row.title : row.title + ", " + row.showName)
                            .accessibilityHint(KitLocalization.text("Plays this episode"))
                            .accessibilityAddTraits(model.selection.isActive && model.selection.index == index ? [.isSelected] : [])
                        }
                    }
                }.frame(maxHeight: 280).scrollBounceBehavior(.basedOnSize)
                .onChange(of: model.selectedRowID) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
    }
}

private struct PanelPlaybackProgress: View {
    let card: PanelContent.NowPlayingCard
    let model: PanelModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let timeline = card.seekTimeline, let position = model.seekPosition, model.onSeek != nil {
                PanelSeekControl(timeline: timeline, position: position, model: model)
                readout(elapsed: "\(Model.formatTime(position)) / \(Model.formatTime(timeline.duration))",
                        remaining: Model.remainingLabel(position: position, duration: timeline.duration))
            } else {
                ProgressView(value: card.progress)
                    .accessibilityLabel(KitLocalization.text("Progress"))
                    .accessibilityValue(card.remaining)
                readout(elapsed: card.elapsed, remaining: card.remaining)
            }
        }
    }

    private func readout(elapsed: String, remaining: String) -> some View {
        Text(elapsed + " · " + remaining)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }
}

private struct PanelSeekControl: NSViewRepresentable {
    let timeline: PanelContent.SeekTimeline
    let position: Double
    let model: PanelModel

    func makeNSView(context: Context) -> PanelSeekSlider { PanelSeekSlider() }

    func updateNSView(_ slider: PanelSeekSlider, context: Context) {
        slider.display(timeline, position: position, model: model)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PanelSeekSlider, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return CGSize(width: width, height: nsView.intrinsicContentSize.height)
    }
}

/// AppKit keeps pointer tracking local. Its native keyboard and accessibility actions seek immediately.
final class PanelSeekSlider: NSSlider {
    private weak var model: PanelModel?
    private var episode: NowPlaying?
    private var trackingEpisode: NowPlaying?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        controlSize = .small
        minValue = 0
        isContinuous = true
        target = self
        action = #selector(valueChanged)
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(KitLocalization.text("Playback position"))
    }

    required init?(coder: NSCoder) { nil }

    func display(_ timeline: PanelContent.SeekTimeline, position: Double, model: PanelModel) {
        guard trackingEpisode == nil else { return }
        self.model = model
        episode = timeline.episode
        isEnabled = true
        maxValue = timeline.duration
        doubleValue = position
    }

    override func mouseDown(with event: NSEvent) {
        beginPointerTracking()
        defer { endPointerTracking() }
        super.mouseDown(with: event)
    }

    func beginPointerTracking() {
        guard let model, let episode else { return }
        model.beginSeek(for: episode)
        trackingEpisode = episode
    }

    func endPointerTracking() {
        guard let trackingEpisode else { return }
        self.trackingEpisode = nil
        let requested = model?.finishSeek(for: trackingEpisode)
        // The representable skips display updates during tracking. Refresh immediately, even if
        // a stale drag was canceled before mouse-up and no observation change is pending.
        guard let model, let timeline = model.content.nowPlaying?.seekTimeline, model.onSeek != nil else {
            episode = nil
            isEnabled = false
            return
        }
        let position = timeline.episode == trackingEpisode ? requested ?? timeline.position : timeline.position
        display(timeline, position: position, model: model)
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        // NSSlider implements these native actions but does not map keyDown to them.
        switch event.keyCode {
        case 123: moveLeft(self)
        case 124: moveRight(self)
        default: super.keyDown(with: event)
        }
    }

    override func accessibilityValueDescription() -> String? {
        Model.formatTime(doubleValue)
    }

    @objc private func valueChanged() {
        if let trackingEpisode {
            model?.previewSeek(to: doubleValue, for: trackingEpisode)
        } else if let episode {
            model?.seek(to: doubleValue, for: episode)
        }
    }
}
