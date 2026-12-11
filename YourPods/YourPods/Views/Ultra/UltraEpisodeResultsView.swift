import SwiftUI

/// An unlocked episode's results in the episode sheet, in place of the show notes (the web's
/// `UltraEpisodeTabs`): a segmented control with All, Summary, Topics, Moments and Show notes, the last three only when there is
/// something to show.
///
/// All is every section at once, as on the web: who is on the episode (when the response names them), the summary with its key
/// points, Ultra's chapters (when its file has any), the first three topics, the first three moments and the notes, each AI-made
/// section ending with the caveat; "See all N"
/// selects the tab. Where the topics would be and the service gave up on them, All says so, with Try again. A jump shows its one
/// line below the tabs, not one per row. Each AI-made section ends with its caveat and, while the server says ratings are open,
/// the thumbs that rate it.
///
/// The show notes come in as a closure that draws exactly what the sheet drew before. Ultra's own text (summary, key points,
/// titles, quotes) is drawn from plain strings, never through `htmlAttributedString()`. The view reads only the optional
/// `\.ultraRun` key; the sheet draws it only for an enabled store.
struct UltraEpisodeResultsView<Notes: View>: View {
    let episode: Episode
    let subject: UltraSubject
    let result: UltraEpisodeState
    let hasNotes: Bool
    /// Ultra's own chapters for this episode, as the sheet holds them (its `ultraChapterList`): the All tab lists them whatever the
    /// Chapters switch says. Declared before `shownLanguages`, `approximate` and `notes`, so the trailing-closure call still compiles.
    var ultraChapters: [Chapter] = []
    /// The translated chapter titles by start; empty unless a translation is shown.
    var chapterTitles: [Double: String] = [:]
    /// The language of the translated chapter titles on screen, for the chapters thumbs (`shownLanguage`); nil for the originals.
    /// It is the sheet's own value, apart from `shownLanguages`: the titles and the Ultra overlay are translated independently, so a
    /// translation made before an Ultra result existed shows translated titles and no Ultra text.
    var chapterShownLanguage: String? = nil
    /// Whether a press on a chapter starts this episode (it is not loaded) rather than moves the loaded one: it only picks the VoiceOver hint.
    var chapterStartsEpisode = true
    /// Plays the episode from a chapter (the sheet decides how).
    var onPlayChapter: (Chapter) -> Void = { _ in }
    /// The language each section's Ultra text is shown in, for its thumbs (`shownLanguage`); nil for a section in the original.
    var shownLanguages = UltraShownLanguages()
    /// Whether the copy the listener has loaded runs a different length from the one Ultra measured, so the times under Topics and Moments
    /// are approximate. Declared before `notes` so the trailing-closure call still compiles.
    var approximate = false
    @ViewBuilder let notes: () -> Notes

    @Environment(\.ultraRun) private var ultraRun
    /// The translated summary and key points when the page shows a translation; nil shows the originals.
    @Environment(\.ultraTextOverlay) private var overlay
    @State private var tab: UltraResultsTab = .all

    private var topics: [UltraTopic] { UltraResultsLayout.drawableTopics(result.topics ?? []) }
    private var moments: [UltraMoment] { UltraResultsLayout.drawableMoments(result.moments ?? []) }
    /// The clips of this result: a jump note is shown only for a run that is one of them.
    private var ownClipIds: Set<String> { Set(topics.map(\.id) + moments.map(\.id)) }
    private var tabs: [UltraResultsTab] {
        UltraResultsLayout.tabs(topics: topics.count, moments: moments.count, hasNotes: hasNotes)
    }

    /// The tab on screen: the choice, or All once the chosen tab has gone (the `onChange` below also makes that the choice).
    private var current: UltraResultsTab { tabs.contains(tab) ? tab : .all }

    private func shows(_ section: UltraResultsTab) -> Bool { current == .all || current == section }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker(UltraResultsCopy.tabsLabel, selection: Binding(get: { current }, set: { tab = $0 })) {
                ForEach(tabs, id: \.self) { item in
                    Text(UltraResultsCopy.tabTitle(item)).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            UltraJumpNoteLine(line: UltraResultsLayout.jumpLine(status: ultraRun?.status ?? .idle,
                                                                 showsJumpNote: ultraRun?.showsJumpNote ?? false,
                                                                 runClipId: ultraRun?.screenRunClipId, ownClipIds: ownClipIds))
            panel
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // The chosen tab went (its section is empty now): show All and make that the choice, so a tab that comes back later
        // does not select itself without the listener asking.
        .onChange(of: tabs) { _, now in
            if !now.contains(tab) { tab = .all }
        }
    }

    // MARK: Sections

    private var panel: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let rows = UltraResultsLayout.mapRows(for: current) {
                UltraEpisodeMapSection(episode: episode, result: result, topics: topics, moments: moments, rows: rows).equatable()
            }
            if UltraResultsLayout.showsRoster(tab: current, roster: result.roster) { rosterSection }
            if shows(.summary) { summarySection }
            if UltraResultsLayout.showsChapters(tab: current, rows: chapterRows.rows) { chaptersSection }
            if shows(.topics), !topics.isEmpty { topicsSection }
            if current == .all, notice != .none { UltraTopicsNoticeView(subject: subject, notice: notice) }
            if shows(.moments), !moments.isEmpty { momentsSection }
            if shows(.notes), hasNotes { notes() }
        }
        // Why no map is drawn, once per episode and tab. Here and not in the section, because a section that draws nothing
        // has no view to hold a task. The key is cheap (no spans) and the line is written only when it changes.
        .task(id: mapNotDrawn) { mapNotDrawn?.reason.log() }
    }

    /// Why the map is not drawn on the tab on show, with the tab and the episode; nil when it is drawn or the tab has no map.
    private var mapNotDrawn: UltraEpisodeMap.NotDrawnKey? {
        guard let rows = UltraResultsLayout.mapRows(for: current),
              let reason = UltraEpisodeMap.notDrawn(
                  rows: rows, hasTopics: !topics.isEmpty, hasMoments: !moments.isEmpty,
                  length: UltraEpisodeMap.firstLength([result.measuredDurationSec.map(Double.init), episode.durationSeconds.map(Double.init)]))
        else { return nil }
        return UltraEpisodeMap.NotDrawnKey(reason: reason, guid: result.guid, rows: rows)
    }

    private func heading(_ text: String) -> some View {
        Text(text)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }

    /// "In this episode": who is on it, one chip per person. Drawn on All only, and only when the response had a roster.
    private var rosterSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading(UltraResultsCopy.inThisEpisodeHeading)
            UltraRosterChips(people: result.roster ?? [])
        }
    }

    /// A heading one step down from `heading`: "Summary" under a bottom line, and "Key points".
    private func subheading(_ text: String) -> some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
            .padding(.top, 4)
    }

    /// The summary area: the bottom line when one is shown, else the summary, then the key points and the caveat. The headings are
    /// the layout's decision (`summaryBlock`). The bottom line is drawn as sent: a translation does not cover it, so the layout hides it
    /// while the summary is shown translated.
    @ViewBuilder
    private var summarySection: some View {
        let block = UltraResultsLayout.summaryBlock(tab: current, bottomLine: result.bottomLine, hasSummary: !(result.summary ?? "").isEmpty, summaryTranslated: overlay?.summary != nil)
        VStack(alignment: .leading, spacing: 8) {
            if let bottomLine = block.bottomLine {
                heading(UltraResultsCopy.bottomLineHeading)
                Text(bottomLine)
                    .textSelection(.enabled)
                    .font(.body)
                if block.summarySubheading {
                    subheading(UltraResultsCopy.summaryHeading)
                }
            } else {
                heading(UltraResultsCopy.summaryHeading)
            }
            if block.showsSummary, let summary = result.summary, !summary.isEmpty {
                Text(overlay?.summary ?? summary)
                    .textSelection(.enabled)
                    .font(.body)
            }
            switch UltraResultsLayout.keyPointsMode(details: result.keyPointDetails, tab: current) {
            case .detailed(let details, let limit):
                subheading(UltraResultsCopy.keyPointsHeading)
                UltraKeyPointsView(episode: episode, details: details, keyPoints: result.keyPoints, moments: moments, topics: topics,
                                   limit: limit, onSeeAll: { tab = .summary }, measuredDurationSec: result.measuredDurationSec)
            case .plain:
                let keyPoints = result.keyPoints ?? []
                if !keyPoints.isEmpty {
                    subheading(UltraResultsCopy.keyPointsHeading)
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(keyPoints.enumerated()), id: \.offset) { index, point in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(verbatim: "•")
                                    .accessibilityHidden(true)
                                Text(overlay?.keyPoint(at: index, of: keyPoints.count) ?? point)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            UltraCaveatView(times: false)
            ratingRow(.summary, shownLanguage: shownLanguages.summary)
            // Last, after the thumbs: between the summary and its thumbs the thumbs would seem to rate the sponsor list. It takes the
            // names alone (this body runs on every playback tick) and draws nothing for none: no header and no gap, so no `.equatable()`.
            UltraSponsorsSection(names: UltraSponsorsLayout.names(result.sponsors))
                .padding(.top, 8)
        }
    }

    /// Ultra's chapters, on All only: a row per visible chapter of its file, with the claims under those that have them, then the
    /// caveat with times and the chapters thumbs. The rows are the layout's decision; the section draws them. The thumbs carry the
    /// language of the translated titles on screen (`chapterShownLanguage`), as the Chapters sheet's do.
    private var chaptersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading(UltraResultsCopy.chaptersHeading)
            UltraChaptersSection(rows: chapterRows, titles: chapterTitles, startsEpisode: chapterStartsEpisode, onPlay: onPlayChapter)
            UltraCaveatView(times: true, approximate: approximate)
            ratingRow(.chapters, shownLanguage: chapterShownLanguage)
        }
    }

    private var topicsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading(UltraResultsCopy.topicsHeading)
            UltraTopicsView(episode: episode, topics: topics,
                            limit: current == .all ? UltraResultsLayout.shownOnAll : nil,
                            onSeeAll: { tab = .topics },
                            measuredDurationSec: result.measuredDurationSec)
            UltraCaveatView(times: true, approximate: approximate)
            ratingRow(.topics, shownLanguage: shownLanguages.topics)
        }
    }

    private var momentsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading(UltraResultsCopy.momentsHeading)
            UltraMomentsView(episode: episode, moments: moments, topics: UltraResultsLayout.topicLookup(topics),
                             limit: current == .all ? UltraResultsLayout.shownOnAll : nil,
                             onSeeAll: { tab = .moments },
                             measuredDurationSec: result.measuredDurationSec)
            UltraCaveatView(times: true, approximate: approximate)
            ratingRow(.moments, shownLanguage: shownLanguages.moments)
        }
    }

    /// The thumbs that rate `kind`'s section, drawn only for an answer that can be rated now: ready, with ratings open and a
    /// generation (`UltraVoteTarget.forRating`). The book comes through the `\.ultraVotes` key, and the row draws nothing without one.
    /// `shownLanguage` is the language of the text the section shows: its own Ultra text's for most, the chapter titles' for the chapters.
    @ViewBuilder
    private func ratingRow(_ kind: UltraRatingKind, shownLanguage: String?) -> some View {
        if let target = UltraVoteTarget.forRating(subject: subject, result: result, kind: kind) {
            UltraRatingRow(target: target, shownLanguage: shownLanguage)
        }
    }

    /// Ultra's visible chapters with the claims that match them. O(chapters + claims) and silent: the body runs on every playback tick.
    private var chapterRows: UltraChapterRows {
        UltraResultsLayout.chapterRows(ultraChapters, notes: result.chapterNotes)
    }

    private var notice: UltraTopicsNotice {
        UltraResultsLayout.topicsNotice(hasTopics: !topics.isEmpty, omitted: result.topicsOmitted, retrying: result.topicsRetrying)
    }
}
