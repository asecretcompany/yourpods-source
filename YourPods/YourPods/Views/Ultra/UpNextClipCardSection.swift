import SwiftUI

// The clip section an Up Next clip's episode sheet leads with (C1, web `ClipCardSection`). Details on a clip row, and the mini player's
// title and Details items while an Up Next clip owns the player, open the clip's episode with this section above the episode's own page:
// the clip's tag and title, its length and parts, its summary or quote, one button that plays, pauses or resumes only that clip, and then
// the "Full episode" heading that starts the whole episode's page.
//
// The words and decisions are `UpNextClipCard`'s pure functions; the view only draws them. The view reads the player and the optional
// `\.ultraRun` key, never the Ultra store: the results arrive as an argument from the sheet, which already reads them behind the flag.

/// What the clip section says and whose run its button reflects, apart from the view so they can be tested.
enum UpNextClipCard {
    /// One clip section, as drawn. `kind` maps `clip.kind` (`.topic` → `.topic`, `.moment` → `.moment`): the button's words and label
    /// take `UltraRun.Kind`.
    struct Model: Equatable {
        let kind: UltraRun.Kind
        /// The pill's word, "Topic" or "Moment": the Up Next row's own.
        let badge: String
        let title: String
        /// A topic's length and parts, or a moment's range and length.
        let meta: String
        /// The topic's summary or the moment's quote; nil while the results are not loaded or do not hold this clip.
        let detail: String?
    }

    /// The section for `row`, or nil for an episode row. `results` is what the sheet holds for the clip's episode: the detail is the
    /// summary of the topic or the quote of the moment with the clip's id, and nil without them.
    static func model(row: QueueItem, results: UltraEpisodeState?) -> Model? {
        guard let clip = row.queueClip else { return nil }
        switch clip.kind {
        case .topic:
            return Model(kind: .topic, badge: UpNextClipRowText.badge(.topic), title: clip.title,
                         meta: UltraResultsLayout.topicMeta(totalSec: clip.listenSeconds, parts: clip.parts?.count ?? 1),
                         detail: results?.topics?.first { $0.id == clip.id }?.summary)
        case .moment:
            return Model(kind: .moment, badge: UpNextClipRowText.badge(.moment), title: clip.title,
                         meta: UltraResultsLayout.momentMeta(startSec: clip.startSec, endSec: clip.endSec),
                         detail: results?.moments?.first { $0.id == clip.id }?.quote)
        }
    }

    /// What the button shows: the run player's state when the run on now is THIS row's Up Next run, else idle. A screen run, or the
    /// run of another row, is not this clip's: its state must never make this button read Pause.
    static func runState(rowId: String, origin: UltraRunOrigin, status: UltraRunPlayer.Status) -> UltraRowRun {
        UltraResultsLayout.rowRun(clipId: rowId, runClipId: origin == .upNext(rowId: rowId) ? rowId : nil, status: status)
    }

    /// The heading that starts the episode's own page under the clip section.
    static var fullEpisodeHeading: String {
        String(localized: "ultra.clipCard.fullEpisode", defaultValue: "Full episode",
               comment: "Heading on an episode's page when it was opened from a topic or moment in Up Next: the topic or moment is shown first, and this heading starts the whole episode's page below it. Short.")
    }
}

/// The clip section itself. It reads `PlayerManager` (to start the clip) and the optional `\.ultraRun` key (for the run's state, its part
/// text, and Pause and Resume); the presenters' environment chains seed both. Pressing the button leaves the sheet open: it flips to
/// Pause, as the web card does.
struct UpNextClipCardSection: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(\.ultraRun) private var ultraRun
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let row: QueueItem
    let results: UltraEpisodeState?

    init(row: QueueItem, results: UltraEpisodeState?) {
        self.row = row
        self.results = results
    }

    /// Plays this clip from its start. The press is a tapped entry (`preserveCurrent: true`), which parks what was playing; the clip
    /// router decides the rest (`AudioManager.playEpisode`), exactly as the row's own tap does.
    private func playClip() {
        Task { await playerManager.audioManager.playEpisode(row, initialPosition: 0, preserveCurrent: true) }
    }

    private func press(_ state: UltraRowRun) {
        switch UltraResultsLayout.action(for: state) {
        case .play: playClip()
        case .pause: ultraRun?.pause()
        case .resume: ultraRun?.resume()
        case .nothing: break
        }
    }

    /// The tag and the title: side by side, and stacked (the tag over the title) at accessibility sizes, where the title needs the
    /// width and the tag is a fixed-size pill. The idiom of `UpNextClipRow.titleLayout`.
    private var titleLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
    }

    var body: some View {
        if let model = UpNextClipCard.model(row: row, results: results) {
            let state = UpNextClipCard.runState(rowId: row.id, origin: ultraRun?.origin ?? .screen, status: ultraRun?.status ?? .idle)
            VStack(alignment: .leading, spacing: 10) {
                // The tag and the title are one element, a heading, so VoiceOver reads "Topic, The whole topic" and can jump to it.
                titleLayout {
                    UpNextClipBadge(text: model.badge)
                    Text(model.title)
                        .font(.title3.bold())
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)

                Text(model.meta)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if state.isLive, let partText = ultraRun?.partText {
                    Text(partText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let detail = model.detail {
                    Text(detail)
                        .textSelection(.enabled)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                // Stays enabled while loading (a disabled control drops VoiceOver and keyboard focus); loading presses do nothing.
                Button {
                    press(state)
                } label: {
                    Text(UltraResultsCopy.rowVerb(state: state, kind: model.kind))
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                // A custom label: without `.plain` macOS draws its button bezel around it.
                .buttonStyle(.plain)
                .accessibilityLabel(UltraResultsCopy.rowLabel(state: state, kind: model.kind, title: model.title))
                .macTooltip(UltraResultsCopy.rowLabel(state: state, kind: model.kind, title: model.title))

                Divider()
                Text(UpNextClipCard.fullEpisodeHeading)
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }
}
