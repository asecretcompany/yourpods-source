import SwiftUI

// The episode strip under an Up Next clip's time line in the full player: a pure drawing of values on its own dark plate,
// in the same colours in both appearances. Every word it says is composed once by `UltraStripText`, inside a child view that SwiftUI skips
// while its inputs are equal (R-04), because the player builds this strip on every playback tick.

/// The strip's words: the label, the "run of episode" line and the VoiceOver label, composed together.
struct UltraStripText: Equatable {
    let label: String
    /// The "clip of episode" line in short words ("6 min of 3 hr 1 min").
    let progress: String
    /// The long-word description VoiceOver speaks for the whole strip.
    let accessibility: String

    init(kind: UltraRun.Kind, partCount: Int, runSec: Double, lengthSec: Double, locale: Locale = .current) {
        label = UltraEpisodeMapCopy.stripLabel
        progress = UltraEpisodeMapCopy.stripOf(runSec: runSec, lengthSec: lengthSec, locale: locale)
        accessibility = UltraEpisodeMapCopy.stripAccessibilityLabel(kind: kind, partCount: partCount, runSec: runSec,
                                                                    lengthSec: lengthSec, locale: locale)
    }
}

/// The strip's label line and its one VoiceOver element. Its inputs are the four facts the words depend on (the two lengths by whole
/// second), so the tick-driven strip mounts it `.equatable()` and its body (which formats) runs again only when one of them changes, or
/// the locale does.
struct UltraStripLabelLine: View, Equatable {
    nonisolated let kind: UltraRun.Kind
    nonisolated let partCount: Int
    nonisolated let runSec: Double
    nonisolated let lengthSec: Double

    @Environment(\.locale) private var locale

    nonisolated static func == (lhs: UltraStripLabelLine, rhs: UltraStripLabelLine) -> Bool {
        // The words are composed from whole seconds (`UltraEpisodeMapCopy` reads both lengths through `wholeSeconds`), so a sub-second
        // refinement of a streamed duration cannot change them and must not re-run the formatting body.
        lhs.kind == rhs.kind && lhs.partCount == rhs.partCount
            && UltraResultsLayout.wholeSeconds(lhs.runSec) == UltraResultsLayout.wholeSeconds(rhs.runSec)
            && UltraResultsLayout.wholeSeconds(lhs.lengthSec) == UltraResultsLayout.wholeSeconds(rhs.lengthSec)
    }

    var body: some View {
        let text = UltraStripText(kind: kind, partCount: partCount, runSec: runSec, lengthSec: lengthSec, locale: locale)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: text.label)
            Spacer(minLength: 8)
            Text(verbatim: text.progress).monospacedDigit()
        }
        .font(.caption2)
        .foregroundStyle(Color(ultraMapHex: UltraEpisodeMapPalette.Strip.label))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text.accessibility)
        .accessibilityAddTraits(.isImage)
    }
}

/// Where the playing topic or moment sits in the whole episode: a track across the episode's length, the clip's parts on it, the heard
/// part bright and the rest dim, and a playhead. No tap, no scrub. Takes values only; the mount builds them from the run player.
struct UltraEpisodeStrip: View {
    let model: UltraStripModel

    private static let trackHeight: CGFloat = 6
    /// The playhead stands this far above and below the track.
    private static let playheadOverhang: CGFloat = 3

    var body: some View {
        let model = model
        VStack(alignment: .leading, spacing: 3) {
            UltraStripLabelLine(kind: model.kind, partCount: model.spans.count, runSec: model.runSec, lengthSec: model.lengthSec)
                .equatable()
            track(model)
                .accessibilityHidden(true)
        }
        .padding(.top, 4)
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(ultraMapHex: UltraEpisodeMapPalette.Strip.plate))
        .overlay(alignment: .top) {
            Rectangle().fill(Color(ultraMapHex: UltraEpisodeMapPalette.Strip.playhead, opacity: UltraEpisodeMapPalette.Strip.borderAlpha))
                .frame(height: 1)
        }
        // The strip is one picture and its facts are in its label, like the map's in-picture text.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityElement(children: .combine)
    }

    private func track(_ model: UltraStripModel) -> some View {
        let isMoment = model.kind == .moment
        let colour = Color(ultraMapHex: isMoment ? UltraEpisodeMapPalette.Strip.moment : UltraEpisodeMapPalette.Strip.topic)
        let minWidth = isMoment ? UltraEpisodeMap.stripMomentMinWidth : UltraEpisodeMap.blockMinWidth
        let trackFill = Color(ultraMapHex: UltraEpisodeMapPalette.Strip.playhead, opacity: UltraEpisodeMapPalette.Strip.trackAlpha)
        let playheadFill = Color(ultraMapHex: UltraEpisodeMapPalette.Strip.playhead)
        let length = model.lengthSec
        let position = model.positionSec
        let pieces = model.spans.flatMap { UltraEpisodeMap.split($0, at: position) }
        let overhang = Self.playheadOverhang
        let height = Self.trackHeight
        return Canvas { context, size in
            guard size.width > 0, length.isFinite, length > 0 else { return }
            let trackRect = CGRect(x: 0, y: overhang, width: size.width, height: height)
            var inner = context
            inner.clip(to: Path(roundedRect: trackRect, cornerRadius: 3))
            inner.fill(Path(trackRect), with: .color(trackFill))
            for piece in pieces {
                guard let box = UltraEpisodeMap.box(piece.span, length: length) else { continue }
                let frame = UltraEpisodeMap.frame(box, pin: UltraEpisodeMap.pin(box), trackWidth: size.width, minWidth: minWidth)
                inner.opacity = piece.heard ? 1 : UltraEpisodeMap.unheardOpacity
                inner.fill(Path(roundedRect: CGRect(x: frame.x, y: overhang, width: frame.width, height: height), cornerRadius: 1),
                           with: .color(colour))
            }
            let x = UltraEpisodeMap.playhead(position, length: length) * size.width - UltraEpisodeMap.playheadWidth / 2
            context.fill(Path(CGRect(x: x, y: 0, width: UltraEpisodeMap.playheadWidth, height: height + overhang * 2)),
                         with: .color(playheadFill))
        }
        .frame(height: height + overhang * 2)
        .padding(.vertical, -overhang)
    }
}
