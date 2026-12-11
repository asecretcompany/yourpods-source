import SwiftUI
import os

/// Ultra's own chapters on the All tab, with the claims under each (web `UltraChapters.tsx`).
///
/// A row plays the episode from its chapter: the sheet decides how (`startsEpisode` only picks the VoiceOver hint, the Chapters sheet's
/// own two). A chapter that has claims also has a separate "n claims" toggle that opens them: each is read-only text with its time, an
/// optional byline, the claim and, under a "WHY" label, its basis. A claim has no Play, no "+" and no Share, and it is never passed
/// through the translation; only a chapter's title is, by its start, as the Chapters sheet does.
///
/// Every `ForEach` is keyed by `\.offset`: two chapters can share a start. There is no animation, and the claims that match no chapter
/// are logged from a keyed task, never from a body (the sheet re-renders on every playback tick).
struct UltraChaptersSection: View {
    let rows: UltraChapterRows
    /// The translated chapter titles by start, empty unless a translation is shown.
    let titles: [Double: String]
    /// Whether a press starts this episode (it is not loaded) rather than moves the loaded one.
    let startsEpisode: Bool
    let onPlay: (Chapter) -> Void

    @State private var expanded: Set<Int> = []
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private static let log = Logger(subsystem: "com.yourpods", category: "ultra")

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(rows.rows.enumerated()), id: \.offset) { index, row in
                chapterRow(index: index, row: row)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: rows.unmatchedNotes) {
            let unmatched = rows.unmatchedNotes
            guard unmatched > 0, !rows.rows.isEmpty else { return }
            Self.log.notice("⟦ULTRA⟧ chapter notes: \(unmatched) match no chapter")
        }
    }

    /// Side by side, or stacked from the accessibility sizes up, where a time, a title and a toggle cannot share a line.
    private func adaptive<Content: View>(spacing: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: spacing))
        return layout { content() }
    }

    @ViewBuilder
    private func chapterRow(index: Int, row: UltraChapterRow) -> some View {
        let shownTitle = TranslationOverlay.chapterTitle(for: row.chapter, in: titles) ?? row.chapter.title
        let open = expanded.contains(index)
        VStack(alignment: .leading, spacing: 4) {
            adaptive(spacing: 12) {
                Button { onPlay(row.chapter) } label: {
                    adaptive(spacing: 8) {
                        Text(DurationFormatting.timestamp(row.chapter.startTime))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(shownTitle)
                            .font(.subheadline)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(startsEpisode ? "a11y.chapter.start.hint" : "a11y.chapter.seek.hint")
                if !row.notes.isEmpty {
                    Button { toggle(index) } label: {
                        HStack(spacing: 4) {
                            Text(UltraResultsCopy.chapterClaims(row.notes.count))
                            Image(systemName: "chevron.right")
                                .rotationEffect(.degrees(open ? 90 : 0))
                                .accessibilityHidden(true)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(UltraResultsCopy.chapterClaimsLabel(count: row.notes.count, chapter: shownTitle))
                    .accessibilityValue(open ? "Expanded" : "Collapsed")
                }
            }
            if open {
                ForEach(Array(row.notes.enumerated()), id: \.offset) { _, note in
                    noteView(note)
                }
            }
        }
    }

    private func toggle(_ index: Int) {
        if expanded.contains(index) { expanded.remove(index) } else { expanded.insert(index) }
    }

    /// One claim, one VoiceOver element: its time (whole seconds), the speaker when the server named one, the claim, and the basis under
    /// the "WHY" label. Plain text with no control, indented under the chapter's title. Nothing here reads the translation.
    @ViewBuilder
    private func noteView(_ note: UltraChapterNote) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            adaptive(spacing: 6) {
                Text(DurationFormatting.timestamp(TimeInterval(UltraResultsLayout.wholeSeconds(TimeInterval(note.startSec)))))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let speaker = note.speaker {
                    Text(speaker)
                        .font(.caption.weight(.semibold))
                }
            }
            Text(note.claim)
                .textSelection(.enabled)
                .font(.subheadline)
            if let basis = note.basis {
                UltraWhyLine(text: basis)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 16)
        .accessibilityElement(children: .combine)
    }
}
