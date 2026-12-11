import SwiftUI

/// The key points of an unlocked episode when the response carries details (as on the web): a row per point with its
/// text, a WHY line when the server gave one, and a source card when the point names a moment or a topic of this response. "See all N"
/// shows when All draws only the first few. `moments` and `topics` are the drawable lists, in order.
///
/// A point's text is the translation by position while it lines up with the details (`UltraResultsLayout.keyPointText`); its why is
/// drawn as sent.
struct UltraKeyPointsView: View {
    let episode: Episode
    let details: [UltraKeyPointDetail]
    /// The response's own `keyPoints`, which the translation is matched against by position.
    let keyPoints: [String]?
    let moments: [UltraMoment]
    let topics: [UltraTopic]
    var limit: Int?
    var onSeeAll: (() -> Void)?
    /// The length Ultra measured for the episode, handed to the cards' run sources so a run can say its times are approximate.
    var measuredDurationSec: Int? = nil
    @Environment(\.ultraTextOverlay) private var overlay

    var body: some View {
        let shown = limit.map { Array(details.prefix($0)) } ?? details
        VStack(alignment: .leading, spacing: 16) {
            ForEach(Array(shown.enumerated()), id: \.offset) { index, detail in
                UltraKeyPointRow(episode: episode,
                                 text: UltraResultsLayout.keyPointText(at: index, details: details, keyPoints: keyPoints, overlay: overlay),
                                 why: detail.why,
                                 clip: UltraResultsLayout.sourceClip(for: detail, moments: moments, topics: topics),
                                 measuredDurationSec: measuredDurationSec)
            }
            if shown.count < details.count, let onSeeAll {
                Button(UltraResultsCopy.seeAll(count: details.count), action: onSeeAll)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }
}

/// One key point: its text and the server's why as one VoiceOver element, then the card of the clip it came from, if it has one.
struct UltraKeyPointRow: View {
    let episode: Episode
    let text: String
    let why: String?
    let clip: UltraSourceClip?
    /// The length Ultra measured for the episode: the card's run source carries it to the run block.
    var measuredDurationSec: Int? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(text)
                    .textSelection(.enabled)
                if let why { UltraWhyLine(text: why) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if let clip {
                UltraSourceCard(episode: episode, clip: clip, measuredDurationSec: measuredDurationSec)
            }
        }
    }
}

/// The clip a key point came from, in a box of its own: the head of a moment row or a topic row (web `SourceCard`). It plays and adds
/// exactly as that row does, and a moment inside a drawable topic offers "Hear the whole topic". It has no Share and no live block
/// (progress, Keep listening): the clip's own row carries those. A clip or a whole topic that cannot play says so, with "Play the
/// episode from this point".
///
/// It reads only the optional run key and the translation overlay, never the store or the player. Its clip's run keeps iOS's one-engine
/// lifecycle: nothing here stops a run, so a run started from a card survives a tab change, a refresh and closing the sheet.
/// The title is the translated one for display only; the run, the "+" and the run source are built from the original model.
struct UltraSourceCard: View {
    let episode: Episode
    let clip: UltraSourceClip
    /// The length Ultra measured for the episode: the run source carries it to the run block.
    var measuredDurationSec: Int? = nil
    @Environment(\.ultraRun) private var ultraRun
    @Environment(\.ultraTextOverlay) private var overlay
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var clipId: String {
        switch clip {
        case .moment(let moment, _): moment.id
        case .topic(let topic, _): topic.id
        }
    }

    private var kind: UltraRun.Kind {
        switch clip {
        case .moment: .moment
        case .topic: .topic
        }
    }

    private var run: UltraRun? {
        switch clip {
        case .moment(let moment, _): UltraRun(moment: moment)
        case .topic(let topic, _): UltraRun(topic: topic)
        }
    }

    /// The topic a moment can play whole; a topic's own card has none.
    private var wholeTopic: UltraTopic? {
        if case .moment(_, let topic) = clip { return topic }
        return nil
    }

    private var meta: String {
        switch clip {
        case .moment(let moment, _):
            UltraResultsLayout.momentMeta(startSec: moment.startSec, endSec: moment.endSec)
        case .topic(let topic, _):
            UltraResultsLayout.topicMeta(totalSec: UltraResultsLayout.topicLength(topic.parts), parts: topic.parts.count)
        }
    }

    var body: some View {
        let title = switch clip {
        case .moment(let moment, _): overlay?.momentTitles[moment.id] ?? moment.title
        case .topic(let topic, _): overlay?.topicTitles[topic.id] ?? topic.title
        }
        let runClipId = ultraRun?.screenRunClipId
        let status = ultraRun?.status ?? .idle
        let mine = UltraResultsLayout.rowRun(clipId: clipId, runClipId: runClipId, status: status)
        let topicMine = wholeTopic.map { UltraResultsLayout.rowRun(clipId: $0.id, runClipId: runClipId, status: status) } ?? .idle
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if case .topic(_, let number) = clip {
                            UltraTopicBadge(number: number)
                        }
                        Text(UltraResultsCopy.clipKind(kind))
                            .textCase(.uppercase)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Text(meta)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // One element for the text, so VoiceOver reads the kind, the title and the times together.
                .accessibilityElement(children: .combine)
                if ultraRun != nil, run != nil, UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec) != nil {
                    UltraRowPlayButton(state: mine, kind: kind, title: title) {
                        ultraRun?.press(mine, run: run, source: UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec))
                    }
                }
                UltraClipQueueMenu(run: run, source: UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec))
            }
            if let topic = wholeTopic, ultraRun != nil, UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec) != nil {
                let topicTitle = overlay?.topicTitles[topic.id] ?? topic.title
                Button(UltraResultsCopy.hearWholeText(state: topicMine)) {
                    // The same button starts the topic and, once it is on, pauses and resumes it.
                    ultraRun?.press(topicMine, run: UltraRun(topic: topic), source: UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(UltraResultsCopy.hearWholeLabel(state: topicMine, title: topicTitle))
            }
            if mine == .failed {
                UltraRunFailureBlock(episode: episode, kind: kind)
            }
            if topicMine == .failed {
                UltraRunFailureBlock(episode: episode, kind: .topic)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(ultraMapHex: UltraEpisodeMapPalette.card(dark: colorScheme == .dark))))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(contrast == .increased ? Color.secondary : Color.primary.opacity(0.06), lineWidth: 1))
    }
}
