import SwiftUI

/// The key moments of an unlocked episode (adapted to the run player from the web's `UltraMoments.tsx`): a row per moment,
/// with "See all N" when the All section shows only the first few. `topics` is the drawable topics by id
/// (`UltraResultsLayout.topicLookup`): a moment whose `topicId` names one of them can play that topic whole.
struct UltraMomentsView: View {
    let episode: Episode
    let moments: [UltraMoment]
    let topics: [String: UltraTopic]
    var limit: Int?
    var onSeeAll: (() -> Void)?
    /// The length Ultra measured for the episode, handed to the rows' run sources so a run can say its times are approximate.
    var measuredDurationSec: Int? = nil

    var body: some View {
        let shown = limit.map { Array(moments.prefix($0)) } ?? moments
        VStack(alignment: .leading, spacing: 16) {
            ForEach(shown, id: \.id) { moment in
                UltraMomentRow(episode: episode, moment: moment,
                               topic: UltraResultsLayout.wholeTopic(for: moment, in: topics),
                               measuredDurationSec: measuredDurationSec)
            }
            if shown.count < moments.count, let onSeeAll {
                Button(UltraResultsCopy.seeAll(count: moments.count), action: onSeeAll)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }
}

/// One moment: the title (a check mark once it is done), where it starts and stops and how long it is, the quote, an icon-only
/// Play/Pause, and "Hear the whole topic" when its topic can be played. While the moment or its topic is the run the live block
/// shows under the row; a failure of either draws its block. A failed run is spoken by the run player, once, not by the row.
struct UltraMomentRow: View {
    let episode: Episode
    let moment: UltraMoment
    /// The topic this moment lies inside one part of, when it is one a player can run.
    let topic: UltraTopic?
    /// The length Ultra measured for the episode: the run source carries it to the run block.
    var measuredDurationSec: Int? = nil
    @Environment(\.ultraRun) private var ultraRun
    /// The translated titles when the page shows a translation; nil shows the originals. A quote is the speaker's own words and stays as
    /// it is, and the run, the Up Next clip and the share are built from the original moment and topic.
    @Environment(\.ultraTextOverlay) private var overlay

    var body: some View {
        let title = overlay?.momentTitles[moment.id] ?? moment.title
        let runClipId = ultraRun?.screenRunClipId
        let status = ultraRun?.status ?? .idle
        let mine = UltraResultsLayout.rowRun(clipId: moment.id, runClipId: runClipId, status: status)
        let topicMine = topic.map { UltraResultsLayout.rowRun(clipId: $0.id, runClipId: runClipId, status: status) } ?? .idle
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(title)
                            .font(.headline)
                        if moment.played {
                            Image(systemName: "checkmark")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(UltraResultsCopy.played)
                        }
                    }
                    Text(UltraResultsLayout.momentMeta(startSec: moment.startSec, endSec: moment.endSec))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let quote = moment.quote {
                        Text(quote)
                            .textSelection(.enabled)
                            .font(.subheadline.italic())
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // One element for the text, so VoiceOver reads the title, "Played", the times and the quote together.
                .accessibilityElement(children: .combine)
                if ultraRun != nil, UltraRun(moment: moment) != nil, UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec) != nil {
                    UltraRowPlayButton(state: mine, kind: .moment, title: title) {
                        ultraRun?.press(mine, run: UltraRun(moment: moment), source: UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec))
                    }
                }
                UltraClipQueueMenu(run: UltraRun(moment: moment), source: UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec))
                UltraClipShareButton(run: UltraRun(moment: moment), source: UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec),
                                     episodeLink: episode.link)
            }
            if let topic, ultraRun != nil, UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec) != nil {
                let topicTitle = overlay?.topicTitles[topic.id] ?? topic.title
                Button(UltraResultsCopy.hearWholeText(state: topicMine)) {
                    // The same button starts the topic and, once it is on, pauses and resumes it.
                    ultraRun?.press(topicMine, run: UltraRun(topic: topic), source: UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(UltraResultsCopy.hearWholeLabel(state: topicMine, title: topicTitle))
            }
            if mine.isLive {
                UltraRunLiveBlock(episode: episode)
            }
            if mine == .failed {
                UltraRunFailureBlock(episode: episode, kind: .moment)
            }
            if topicMine == .failed {
                UltraRunFailureBlock(episode: episode, kind: .topic)
            }
        }
    }
}
