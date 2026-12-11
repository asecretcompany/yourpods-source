import OSLog
import SwiftUI

// The Ultra episode map's picture: a pure drawing of values. Everything it says is built once, outside it, by
// `UltraEpisodeMapText`, because the lit map is redrawn on every playback tick and must format nothing.

extension Color {
    /// A palette colour from its `0xRRGGBB`. The only place a view makes a colour from numbers: every fill comes from
    /// `UltraEpisodeMapPalette` through here.
    init(ultraMapHex hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: opacity)
    }
}

/// Every word and clock the map shows, composed once. The view reads these strings; it never formats.
struct UltraEpisodeMapText: Equatable {
    /// One axis clock: where it sits (a fraction of the length) and how it reads.
    struct AxisLabel: Equatable {
        let fraction: Double
        let clock: String
    }

    /// The VoiceOver label and the Mac tooltip.
    let label: String
    let heading: String
    /// The episode's length in short words, beside the heading.
    let length: String
    /// The compact map's total line; "" for the full map.
    let total: String
    /// The sentence under the full map; "" for a compact map.
    let sentence: String
    let chaptersRow: String, topicsRow: String, momentsRow: String
    let chaptersCount: String, topicsCount: String, momentsCount: String
    /// `0:00`, the steps and the end, in order; the full map's axis.
    let axis: [AxisLabel]

    init(summary: UltraMapSummary, rows: UltraMapRows, chapterStarts: [Double], locale: Locale = .current) {
        let tickCount = UltraEpisodeMap.tickFractions(chapterStarts: chapterStarts, length: summary.length).count
        label = UltraEpisodeMapCopy.label(summary, rows: rows, chapterCount: chapterStarts.count, tickCount: tickCount,
                                          locale: locale)
        heading = UltraEpisodeMapCopy.heading
        length = UltraEpisodeMapCopy.length(summary.length, locale: locale)
        total = UltraEpisodeMapCopy.total(summary, rows: rows, locale: locale)
        sentence = rows == .all ? UltraEpisodeMapCopy.sentence(summary, locale: locale) : ""
        chaptersRow = UltraEpisodeMapCopy.chaptersRow
        topicsRow = UltraEpisodeMapCopy.topicsRow
        momentsRow = UltraEpisodeMapCopy.momentsRow
        chaptersCount = chapterStarts.count.formatted(.number.locale(locale))
        topicsCount = UltraEpisodeMapCopy.rowCount(summary.topicCount, seconds: summary.topicSeconds, locale: locale)
        momentsCount = UltraEpisodeMapCopy.rowCount(summary.momentCount, seconds: summary.momentSeconds, locale: locale)
        if rows == .all, summary.length.isFinite, summary.length > 0 {
            let steps = UltraEpisodeMap.axisTicks(length: summary.length)
            axis = ([0] + steps + [summary.length]).map { seconds in
                AxisLabel(fraction: min(max(seconds / summary.length, 0), 1),
                          clock: DurationFormatting.timestamp(TimeInterval(UltraResultsLayout.wholeSeconds(seconds))))
            }
        } else {
            axis = []
        }
    }
}

/// The episode map: a card with a chapters row, a lane per topic, a moments row and (full) a time axis, with a playhead on the
/// lit item. Pure drawing from values; the run player's state arrives as `live`. One image for VoiceOver.
struct UltraEpisodeMapView: View {
    let rows: UltraMapRows
    let summary: UltraMapSummary
    /// Lane `i` is drawable topic `i`: its parts.
    let topicSpans: [[UltraMapSpan]]
    let momentSpans: [UltraMapSpan]
    /// The starts of the visible chapters; the ticks are the ones strictly inside the episode.
    let chapterStarts: [Double]
    let live: UltraMapLive
    let text: UltraEpisodeMapText

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .caption2) private var labelColumn: CGFloat = 76

    private static let trackHeight: CGFloat = 8
    private static let tickHeight: CGFloat = 6
    private static let numberWidth: CGFloat = 12
    private static let numberGap: CGFloat = 4

    private var dark: Bool { colorScheme == .dark }
    private var isFull: Bool { rows == .all }
    private var lanes: UltraMapLaneStyle { UltraEpisodeMap.laneStyle(topicCount: topicSpans.count) }
    private var showsTopics: Bool { summary.showTopics && !topicSpans.isEmpty }
    private var showsMoments: Bool { summary.showMoments && !momentSpans.isEmpty }
    private var ticks: [Double] { UltraEpisodeMap.tickFractions(chapterStarts: chapterStarts, length: summary.length) }
    /// Labels sit in a column beside the track; at an accessibility size they stack above it, so the track keeps the card's width.
    private var stacksLabels: Bool { dynamicTypeSize.isAccessibilitySize }
    /// The numbered lanes push the chapters row, the moments row and the axis in by the number's width and its gap.
    private var inset: CGFloat { showsTopics && lanes.numbered ? UltraEpisodeMap.laneInset : 0 }

    /// The lit topic, only when this map draws that topic row and has that lane.
    private var litTopic: Int? {
        guard case .topic(let index, _) = live, rows != .moments, showsTopics, topicSpans.indices.contains(index) else { return nil }
        return index
    }

    private var litMoment: Int? {
        guard case .moment(let index, _) = live, rows != .topics, showsMoments, momentSpans.indices.contains(index) else { return nil }
        return index
    }

    private var playheadSec: Double {
        switch live {
        case .rest: return 0
        case .topic(_, let seconds), .moment(_, let seconds): return seconds
        }
    }

    private var isLit: Bool { litTopic != nil || litMoment != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            card
            if isFull, !text.sentence.isEmpty {
                Text(verbatim: text.sentence)
                    .textSelection(.enabled)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - The card

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            topLine
            VStack(alignment: .leading, spacing: 6) {
                if !ticks.isEmpty { chaptersRow }
                if showsTopics { topicsRow }
                if showsMoments { momentsRow }
                if isFull, !text.axis.isEmpty { axisRow }
            }
            // Only the picture's own text (row names and counts, axis clocks) stops at .xxxLarge. The heading, the
            // total line and the sentence sit outside this cap and scale fully; they carry the same facts for a large-text reader.
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(ultraMapHex: UltraEpisodeMapPalette.card(dark: dark))))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(contrast == .increased ? Color.secondary : Color.primary.opacity(0.06), lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text.label)
        .accessibilityAddTraits(.isImage)
        .macTooltip(text.label)
    }

    @ViewBuilder
    private var topLine: some View {
        if isFull {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: text.heading).font(.footnote.weight(.semibold))
                Spacer(minLength: 8)
                Text(verbatim: text.length).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.bottom, 8)
        } else if !text.total.isEmpty {
            Text(verbatim: text.total).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .padding(.bottom, 8)
        }
    }

    // MARK: - Rows

    /// A row: its label cell (full map only) and its track, side by side or stacked.
    @ViewBuilder
    private func row<Track: View>(label: String, count: String, @ViewBuilder track: () -> Track) -> some View {
        if !isFull {
            track()
        } else if stacksLabels {
            VStack(alignment: .leading, spacing: 2) {
                labelCell(label, count)
                track()
            }
        } else {
            HStack(spacing: 8) {
                labelCell(label, count).frame(width: labelColumn, alignment: .leading)
                track()
            }
        }
    }

    private func labelCell(_ label: String, _ count: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: label).foregroundStyle(.primary)
            Text(verbatim: count).monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.caption2)
    }

    private var chaptersRow: some View {
        row(label: text.chaptersRow, count: text.chaptersCount) {
            chapterTicks.padding(.leading, inset)
        }
    }

    private var topicsRow: some View {
        row(label: text.topicsRow, count: text.topicsCount) {
            VStack(spacing: 4) {
                ForEach(Array(topicSpans.enumerated()), id: \.offset) { index, spans in
                    lane(index, spans)
                }
            }
        }
    }

    private var momentsRow: some View {
        row(label: text.momentsRow, count: text.momentsCount) {
            momentsTrack.padding(.leading, inset)
                .opacity(litTopic != nil ? UltraEpisodeMap.dimOpacity : 1)
        }
    }

    private var axisRow: some View {
        HStack(spacing: 8) {
            if !stacksLabels { Color.clear.frame(width: labelColumn, height: 0) }
            axis.padding(.leading, inset)
        }
    }

    private func lane(_ index: Int, _ spans: [UltraMapSpan]) -> some View {
        HStack(spacing: Self.numberGap) {
            if lanes.numbered {
                Text(verbatim: String(index + 1))
                    .font(.system(size: 9, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: Self.numberWidth, alignment: .trailing)
            }
            laneTrack(index, spans)
        }
        .opacity(isLit && litTopic != index ? UltraEpisodeMap.dimOpacity : 1)
    }

    // MARK: - Tracks (one Canvas each)

    private var chapterTicks: some View {
        let fractions = ticks
        return Canvas { context, size in
            guard size.width > 0 else { return }
            for fraction in fractions {
                context.fill(Path(CGRect(x: fraction * size.width - 1, y: 0, width: 2, height: size.height)),
                             with: .color(Color.secondary))
            }
        }
        .frame(height: Self.tickHeight)
    }

    private func laneTrack(_ index: Int, _ spans: [UltraMapSpan]) -> some View {
        let isLitLane = litTopic == index
        let playhead = playheadSec
        let length = summary.length
        let fill = Color(ultraMapHex: UltraEpisodeMapPalette.lane(dark: dark))
        let colour = Color(ultraMapHex: UltraEpisodeMapPalette.fill(slot: UltraEpisodeMap.colourSlot(index: index), dark: dark))
        return Canvas { context, size in
            guard size.width > 0, length.isFinite, length > 0 else { return }
            context.clip(to: Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 2))
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(fill))
            if isLitLane {
                for piece in spans.flatMap({ UltraEpisodeMap.split($0, at: playhead) }) {
                    Self.block(piece.span, in: &context, size: size, length: length, colour: colour,
                               opacity: piece.heard ? 1 : UltraEpisodeMap.unheardOpacity)
                }
                Self.playhead(in: &context, size: size, seconds: playhead, length: length)
            } else {
                for span in spans { Self.block(span, in: &context, size: size, length: length, colour: colour, opacity: 1) }
            }
        }
        .frame(height: CGFloat(lanes.height))
    }

    private var momentsTrack: some View {
        let lit = litMoment
        let playhead = playheadSec
        let length = summary.length
        let spans = momentSpans
        let fill = Color(ultraMapHex: UltraEpisodeMapPalette.lane(dark: dark))
        let colour = Color(ultraMapHex: UltraEpisodeMapPalette.moment(dark: dark))
        return Canvas { context, size in
            guard size.width > 0, length.isFinite, length > 0 else { return }
            context.clip(to: Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 2))
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(fill))
            for (index, span) in spans.enumerated() {
                Self.block(span, in: &context, size: size, length: length, colour: colour,
                           opacity: lit == nil || lit == index ? 1 : UltraEpisodeMap.dimOpacity)
            }
            if lit != nil { Self.playhead(in: &context, size: size, seconds: playhead, length: length) }
        }
        .frame(height: Self.trackHeight)
    }

    private static func block(_ span: UltraMapSpan, in context: inout GraphicsContext, size: CGSize, length: Double,
                              colour: Color, opacity: Double) {
        guard let box = UltraEpisodeMap.box(span, length: length) else { return }
        let frame = UltraEpisodeMap.frame(box, pin: UltraEpisodeMap.pin(box), trackWidth: size.width,
                                          minWidth: UltraEpisodeMap.blockMinWidth)
        context.opacity = opacity
        context.fill(Path(roundedRect: CGRect(x: frame.x, y: 0, width: frame.width, height: size.height), cornerRadius: 1),
                     with: .color(colour))
        context.opacity = 1
    }

    /// 2 pt, `Color.primary`, centred on its position; the track's clip keeps it inside.
    private static func playhead(in context: inout GraphicsContext, size: CGSize, seconds: Double, length: Double) {
        let x = UltraEpisodeMap.playhead(seconds, length: length) * size.width - UltraEpisodeMap.playheadWidth / 2
        context.fill(Path(CGRect(x: x, y: 0, width: UltraEpisodeMap.playheadWidth, height: size.height)), with: .color(Color.primary))
    }

    // MARK: - Axis

    private var axis: some View {
        let labels = text.axis
        return GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .topLeading) {
                ForEach(Array(labels.enumerated()), id: \.offset) { index, label in
                    let isFirst = index == 0, isLast = index == labels.count - 1
                    Text(verbatim: label.clock)
                        .fixedSize()
                        .frame(width: isFirst || isLast ? width : nil, alignment: isFirst ? .leading : .trailing)
                        .position(x: isFirst || isLast ? width / 2 : label.fraction * width, y: 8)
                }
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .frame(height: 16)
    }
}

// MARK: - The section and the live host

/// The map heading a results tab: the episode's own spans, its chapter ticks and, while a run of this screen plays one of its clips,
/// the lit lane or moment. It reads the run player's state (rare changes) and never a position: the one view that reads the position
/// is `UltraEpisodeMapLiveHost`, built only while a clip of this result is lit. It names no store (the dark gate is the results view's).
struct UltraEpisodeMapSection: View {
    let episode: Episode
    // The data inputs are `nonisolated` (all Sendable) so `==` below can read them off the main actor, as `Equatable` requires.
    nonisolated let result: UltraEpisodeState
    /// The drawable topics, in list order: lane `i` is topic `i`.
    nonisolated let topics: [UltraTopic]
    /// The drawable moments.
    nonisolated let moments: [UltraMoment]
    nonisolated let rows: UltraMapRows
    /// Which episode this is, by identity (`Episode` is a class and not `Sendable`, so `==` compares this).
    nonisolated private let episodeIdentity: ObjectIdentifier

    init(episode: Episode, result: UltraEpisodeState, topics: [UltraTopic], moments: [UltraMoment], rows: UltraMapRows) {
        self.episode = episode
        self.result = result
        self.topics = topics
        self.moments = moments
        self.rows = rows
        episodeIdentity = ObjectIdentifier(episode)
    }

    @Environment(\.ultraRun) private var ultraRun
    @Environment(\.locale) private var locale
    @State private var chapterStarts: [Double] = []

    private static let log = Logger(subsystem: "com.yourpods", category: "ultra")

    var body: some View {
        let topicSpans = topics.map { UltraEpisodeMap.spans($0.parts) }
        let momentSpans = moments.map(UltraEpisodeMap.span)
        // The length enters only through `firstLength` (Ultra's measured length first, then the episode's own).
        let length = UltraEpisodeMap.firstLength([result.measuredDurationSec.map(Double.init), episode.durationSeconds.map(Double.init)])
        if let summary = UltraEpisodeMap.summary(rows: rows, topics: topicSpans, moments: momentSpans, length: length) {
            // Composed here, on a change of the run's state, the tab or the chapters: never on a playback tick.
            let text = UltraEpisodeMapText(summary: summary, rows: rows, chapterStarts: chapterStarts, locale: locale)
            let topicIds = topics.map(\.id)
            let momentIds = moments.map(\.id)
            let run = ultraRun.flatMap {
                UltraEpisodeMap.mapRun(status: $0.status, origin: $0.origin, run: $0.run, partIndex: $0.partIndex)
            }
            // A single container, so the chapters task keeps its identity when the map swaps between rest and lit.
            VStack(alignment: .leading, spacing: 0) {
                if let run, UltraEpisodeMap.live(rows: rows, topicIds: topicIds, momentIds: momentIds, run: run, filePosition: 0) != .rest {
                    UltraEpisodeMapLiveHost(rows: rows, summary: summary, topicSpans: topicSpans, momentSpans: momentSpans,
                                            chapterStarts: chapterStarts, topicIds: topicIds, momentIds: momentIds, run: run, text: text)
                } else {
                    UltraEpisodeMapView(rows: rows, summary: summary, topicSpans: topicSpans, momentSpans: momentSpans,
                                        chapterStarts: chapterStarts, live: .rest, text: text)
                }
            }
            .task(id: result.chaptersUrl) { await loadChapters(url: result.chaptersUrl) }
        }
    }

    /// Fetches Ultra's chapters file for the ticks. A missing address empties them; a failed or empty file leaves the row absent. The
    /// file is a plain read by its address (nothing is sent to Ultra), and this view is drawn for an enabled store or for a showcase
    /// podcast's results read without Ultra; the results view decides that, not this one.
    private func loadChapters(url: String?) async {
        guard let url, !url.isEmpty else {
            if !chapterStarts.isEmpty { chapterStarts = [] }
            return
        }
        let chapters = await ChapterService.shared.fetchUltraChapters(url: url)
        guard !Task.isCancelled else {
            Self.log.debug("⟦ULTRA⟧ map: chapters dropped (cancelled)")
            return
        }
        let starts = UltraEpisodeMap.visibleChapterStarts(chapters)
        chapterStarts = starts
        Self.log.debug("⟦ULTRA⟧ map: \(starts.count, privacy: .public) chapter mark(s)")
    }
}

/// The lit map: the same picture, with the lit lane or moment read from the player's position. The only view of the map that reads
/// the position, so a map at rest observes no playback tick.
struct UltraEpisodeMapLiveHost: View {
    let rows: UltraMapRows
    let summary: UltraMapSummary
    let topicSpans: [[UltraMapSpan]]
    let momentSpans: [UltraMapSpan]
    let chapterStarts: [Double]
    let topicIds: [String]
    let momentIds: [String]
    let run: UltraMapRun
    /// Composed by the section; the tick-driven body never builds a string.
    let text: UltraEpisodeMapText

    @Environment(PlayerManager.self) private var playerManager

    var body: some View {
        UltraEpisodeMapView(
            rows: rows, summary: summary, topicSpans: topicSpans, momentSpans: momentSpans, chapterStarts: chapterStarts,
            live: UltraEpisodeMap.live(rows: rows, topicIds: topicIds, momentIds: momentIds, run: run,
                                       filePosition: playerManager.currentPosition),
            text: text)
    }
}

/// Equal when the data it draws from is equal, so the results view can mount it with `.equatable()`. The sheet re-renders on every
/// tick while its episode plays, and the results view's notes closure cannot be compared, so without this SwiftUI decides by its own
/// field diff whether the body (which composes the map's text) runs again. Its `@State` (the chapters), the run player it observes and
/// the locale still redraw it from inside. The episode is compared by identity: its length is read in `body`, which the model's own
/// observation tracks.
extension UltraEpisodeMapSection: Equatable {
    nonisolated static func == (lhs: UltraEpisodeMapSection, rhs: UltraEpisodeMapSection) -> Bool {
        lhs.episodeIdentity == rhs.episodeIdentity && lhs.result == rhs.result && lhs.topics == rhs.topics && lhs.moments == rhs.moments
            && lhs.rows == rhs.rows
    }
}

extension UltraEpisodeMap.NotDrawn {
    private static let log = Logger(subsystem: "com.yourpods", category: "ultra")

    /// The "why no map" log line, written from a change-keyed task and never from a body.
    func log() {
        switch self {
        case .noLength: Self.log.debug("⟦ULTRA⟧ map: not drawn (no length)")
        case .nothingToDraw: Self.log.debug("⟦ULTRA⟧ map: not drawn (nothing to draw)")
        }
    }
}

/// A topic row's lane number: the same slot colour as that topic's lane on the map. The number is the row's place in
/// the full drawable list, 1-based. VoiceOver skips it: the row's text already speaks the topic.
struct UltraTopicBadge: View {
    let number: Int
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .caption2) private var minimumSide: CGFloat = 20

    var body: some View {
        let dark = colorScheme == .dark
        let slot = UltraEpisodeMap.colourSlot(index: number - 1)
        Text(verbatim: String(number))
            .font(.caption2.bold().monospacedDigit())
            .fixedSize()
            .foregroundStyle(Color(ultraMapHex: UltraEpisodeMapPalette.badgeText(slot: slot, dark: dark)))
            .padding(.horizontal, 4)
            .frame(minWidth: minimumSide, minHeight: minimumSide)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color(ultraMapHex: UltraEpisodeMapPalette.fill(slot: slot, dark: dark))))
            .accessibilityHidden(true)
    }
}
