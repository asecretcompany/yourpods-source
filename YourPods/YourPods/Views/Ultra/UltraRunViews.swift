import SwiftUI

// The pieces a moment or topic row shows while its run is on: the play control, the joined time line, the
// live block under the row, the failure block, the one jump line of the screen, and the caveat that ends an AI-made section; and the
// banner the two players draw over their controls while a run owns them.
// Everything is drawn from values, or from the optional `\.ultraRun` key; nothing here touches AVPlayer or reads a timer. The
// position comes from `PlayerManager.currentPosition`, the observation the sheet's own seek bar already reads.

// MARK: - The play control of a row

/// The icon-only Play/Pause button of a moment or topic row. It stays enabled while the audio loads (a disabled control drops
/// VoiceOver and keyboard focus, and the press that started the run is the one that needs Pause next); the row decides what a
/// press does and passes it in.
struct UltraRowPlayButton: View {
    let state: UltraRowRun
    let kind: UltraRun.Kind
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: state == .playing ? "pause.fill" : "play.fill")
                .font(.body)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        // A custom label: without `.plain` macOS draws its button bezel around it.
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
        .accessibilityLabel(UltraResultsCopy.rowLabel(state: state, kind: kind, title: title))
        .macTooltip(UltraResultsCopy.rowLabel(state: state, kind: kind, title: title))
    }
}

extension UltraRunPlayer {
    /// A press on a row's control, by what the control showed: play `run` from its first part, pause, or resume. Loading does
    /// nothing. A run that cannot be built (a range that is empty, an episode with no audio address) plays nothing.
    func press(_ state: UltraRowRun, run: UltraRun?, source: UltraRunSource?) {
        switch UltraResultsLayout.action(for: state) {
        case .play:
            guard let run, let source else { return }
            play(run, source: source)
        case .pause:
            pause()
        case .resume:
            resume()
        case .nothing:
            break
        }
    }
}

extension UltraRunPlayer {
    /// "Part 2 of 3" for a run of more than one part (web: `partCount > 1`), else nil: what the banner carries beside its caption.
    var partText: String? {
        guard let run, run.parts.count > 1 else { return nil }
        return UltraResultsCopy.partOf(partIndex + 1, of: run.parts.count)
    }
}

// MARK: - The joined time line

/// The time line over a run's length with its parts joined, a tick where each jump falls, scrubbable by touch, pointer and
/// keyboard, and one adjustable element for VoiceOver: its value reads "{elapsed} of {total}" in the listener's locale and an
/// increment or decrement steps 15 s. It reads no manager: the caller passes the joined position and what a seek does.
struct UltraRunTimeline: View {
    let elapsed: TimeInterval
    let total: TimeInterval
    /// Joined seconds at which each part after the first begins (`UltraRun.jumpTicks`).
    let ticks: [Int]
    let kind: UltraRun.Kind
    let onSeek: (TimeInterval) -> Void
    @State private var scrubber = SeekScrubber()

    /// Half the slider thumb: the track starts and ends this far inside the view, so a tick is placed inside it.
    private static let thumbInset: CGFloat = 14

    var body: some View {
        let length = total.isFinite ? max(total, 0) : 0
        let span = max(length, 1)
        let held = scrubber.displayed(current: elapsed.isFinite ? elapsed : 0)
        let shown = min(max(held, 0), length)
        VStack(spacing: 2) {
            Slider(
                value: Binding(
                    get: { shown },
                    set: { value in
                        if case .seek(let target) = scrubber.valueChanged(value) { onSeek(target) }
                    }),
                in: 0...span,
                onEditingChanged: { editing in
                    if case .seek(let target) = scrubber.editingChanged(editing, current: elapsed) { onSeek(target) }
                })
                .overlay { tickMarks(span: span) }
                .accessibilityLabel(UltraResultsCopy.progressLabel(kind))
                .accessibilityValue(EpisodeAccessibility.progressValue(position: UltraResultsLayout.wholeSeconds(shown),
                                                                       duration: UltraResultsLayout.wholeSeconds(length)))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment:
                        onSeek(UltraResultsLayout.adjustedSeek(elapsed: shown, total: length, direction: .increment))
                    case .decrement:
                        onSeek(UltraResultsLayout.adjustedSeek(elapsed: shown, total: length, direction: .decrement))
                    @unknown default:
                        break
                    }
                }
            HStack {
                // A part's end has no upper bound on the wire: the labels format clamped whole seconds, as the VoiceOver value does.
                Text(DurationFormatting.timestamp(TimeInterval(UltraResultsLayout.wholeSeconds(shown))))
                Spacer()
                Text(DurationFormatting.timestamp(TimeInterval(UltraResultsLayout.wholeSeconds(length))))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)   // the slider's value says both
        }
    }

    /// A short mark at each jump, behind no gesture and invisible to VoiceOver (the part text and the value carry it).
    private func tickMarks(span: Double) -> some View {
        GeometryReader { proxy in
            ForEach(ticks, id: \.self) { tick in
                Capsule()
                    .fill(.secondary)
                    .frame(width: 2, height: 12)
                    .position(x: Self.thumbInset + (proxy.size.width - 2 * Self.thumbInset) * CGFloat(Double(tick) / span),
                              y: proxy.size.height / 2)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Under a row while its run is on

/// What a moment or topic row shows while the run on now is its own (or, on a moment's row, its topic's): the joined time line,
/// "Part n of N" for a run of more than one part, and "Keep listening from here". Draws nothing when no run is live.
struct UltraRunLiveBlock: View {
    let episode: Episode
    @Environment(\.ultraRun) private var ultraRun
    @Environment(PlayerManager.self) private var playerManager

    var body: some View {
        if let ultraRun, let run = ultraRun.run,
           let progress = ultraRun.joinedProgress(filePosition: playerManager.currentPosition) {
            VStack(alignment: .leading, spacing: 8) {
                UltraRunTimeline(elapsed: progress.elapsed, total: progress.total, ticks: run.jumpTicks, kind: run.kind,
                                 onSeek: { ultraRun.seek(toJoined: $0) })
                if run.parts.count > 1 {
                    Text(UltraResultsCopy.partOf(ultraRun.partIndex + 1, of: run.parts.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button(UltraResultsCopy.keepListening) {
                    // The done mark, then the episode from where the run stood: the run player stops without the resume rule.
                    let at = ultraRun.keepListening()
                    playerManager.playEpisode(episode, position: at)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.top, 4)
        }
    }
}

/// "This topic/moment can't be played here." with "Play the episode from this point", at the start of the part that failed.
/// The run player speaks the message once, when the run fails (the sheet may be closed by then); this block speaks
/// nothing, so a block drawn again (a tab switch) or drawn twice (a moment row also draws its topic's) is never announced twice. The
/// run that failed is cleared once the episode plays.
struct UltraRunFailureBlock: View {
    let episode: Episode
    let kind: UltraRun.Kind
    @Environment(\.ultraRun) private var ultraRun
    @Environment(PlayerManager.self) private var playerManager

    private var message: String {
        kind == .topic ? UltraResultsCopy.topicCannotPlay : UltraResultsCopy.momentCannotPlay
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message)
                .font(.subheadline)
            Button(UltraResultsCopy.playEpisodeFromHere) {
                var start = 0
                if let ultraRun {
                    if let run = ultraRun.run, run.parts.indices.contains(ultraRun.partIndex) {
                        start = run.parts[ultraRun.partIndex].startSec
                    }
                    ultraRun.stop()
                }
                playerManager.playEpisode(episode, position: Double(start))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.top, 4)
    }
}

// MARK: - The jump

/// The one line a jump shows on the results screen, below the tabs: the note, or the neutral line. A screen has one, not one per
/// row (web: "a note per row would be announced per row"). The run player speaks the note, so this view posts nothing.
struct UltraJumpNoteLine: View {
    let line: UltraJumpLine?
    /// Where the line sits in its row: the results' note starts at the leading edge; the player centres it over its time line.
    var alignment: Alignment = .leading

    var body: some View {
        if let line {
            Text(line == .laterInEpisode ? UltraRunCopy.laterInEpisode : UltraRunCopy.jumpingAhead)
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: alignment)
        }
    }
}

// MARK: - The banner

/// The banner over a player's controls while a moment or topic owns the player: "Topic · {title}" or "Moment · {title}", "Part n of N"
/// for a topic of more than one part, and Stop. It takes values only and reads no manager, so the full player and the mini player
/// (`compact`) draw the same view and each decides what Stop does. Nothing in it moves or loops, so Reduce Motion has nothing to hold.
struct UltraRunBanner: View {
    let kind: UltraRun.Kind
    let title: String
    let partText: String?
    var compact = false
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .accessibilityHidden(true)   // the caption says what it is
                .foregroundStyle(.tint)
            // One element: VoiceOver reads the caption and the part together.
            HStack(spacing: 6) {
                Text(UltraResultsCopy.bannerCaption(kind: kind, title: title))
                    .lineLimit(compact ? 1 : 2)
                if let partText {
                    Text(partText)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            stopButton
        }
        .font(compact ? .caption : .subheadline)
    }

    /// Stop is a text button in the full player and an icon in the mini player's one short row; the icon carries a name, a hint and
    /// a Mac tooltip (`.macTooltip`: a direct `.help` replaces iPhone hints). A custom label needs `.plain`, or macOS draws a bezel.
    @ViewBuilder
    private var stopButton: some View {
        if compact {
            Button(action: onStop) {
                Image(systemName: "stop.circle")
                    .font(.body)
                    .frame(width: 44, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .accessibilityLabel(UltraResultsCopy.stopLabel)
            .accessibilityHint(UltraResultsCopy.stopHint)
            .macTooltip(UltraResultsCopy.stopLabel)
        } else {
            Button(action: onStop) {
                Label(UltraResultsCopy.stopLabel, systemImage: "stop.circle")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityHint(UltraResultsCopy.stopHint)
        }
    }
}

// MARK: - The caveat

/// The paragraph that ends every section Ultra made: not human reviewed; with `speakers`, the speaker labels can be wrong; with
/// `times`, the times can be a few seconds off where ads are inserted, or, with `approximate`, approximate for the copy the listener has
/// loaded (its length differs from the one Ultra measured). `approximate` says nothing without `times`. One text element.
struct UltraCaveatView: View {
    var times = false
    var speakers = false
    var approximate = false

    var body: some View {
        Text(UltraResultsCopy.caveat(times: times, speakers: speakers, approximate: approximate))
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
