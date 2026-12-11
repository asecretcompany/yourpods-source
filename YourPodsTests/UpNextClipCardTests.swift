import XCTest
@testable import YourPods

/// Details on an Up Next clip opens the episode sheet led by the clip (C1, web `ClipCardSection`): what the clip section says, whose run
/// its button reflects, which row the mini player hands the sheet, and what tapping the playing row does.
///
/// The words and decisions are pure helpers read here directly. The views (the section, the sheet's composition line, the row and the
/// mini player's three Details paths) cannot be built in a test, so their wiring is pinned by source scans, as the other Ultra surfaces are.
@MainActor
final class UpNextClipCardTests: XCTestCase {

    // MARK: - Fixtures

    private let source = UltraRunSource(
        episodeGuid: "ep-guid", podcastUrl: "https://feed.example.com/rss",
        audioUrl: "https://cdn.example.com/ep.mp3",
        episodeTitle: "The Episode", podcastTitle: "The Show", artworkUrl: nil,
        durationSeconds: 7200)

    private func topicClip(id: String = "ultra-topic:t1") throws -> QueueClip {
        try XCTUnwrap(QueueClip(id: id, title: "The whole topic", startSec: 100, endSec: 420,
                                parts: [QueueClipPart(startSec: 100, endSec: 160), QueueClipPart(startSec: 300, endSec: 420)],
                                episodeGuid: "ep-guid"))
    }

    private func momentClip(id: String = "ultra-moment:m1") throws -> QueueClip {
        try XCTUnwrap(QueueClip(id: id, title: "A moment", startSec: 110, endSec: 2100, parts: nil, episodeGuid: "ep-guid"))
    }

    private func row(_ clip: QueueClip) -> QueueItem { QueueItem.clipRow(clip, source: source) }

    private func episodeRow(id: String = "ultra-topic:t1") -> QueueItem {
        QueueItem(id: id, title: "An episode", podcastTitle: "The Show", audioUrl: "https://x/\(id).mp3", artworkUrl: nil,
                  durationSeconds: nil, podcastUrl: "https://x/feed", pubDate: nil)
    }

    /// `UltraEpisodeState` has eighteen fields and no defaulted initializer; the tests vary these.
    private func results(topics: [UltraTopic]? = nil, moments: [UltraMoment]? = nil) -> UltraEpisodeState {
        UltraEpisodeState(guid: "ep-guid", enclosureUrl: nil, state: .ready, stage: nil, delayed: nil, estimatedCredits: nil,
                          reason: nil, generation: 3, language: nil, measuredDurationSec: nil, contentLength: nil,
                          summary: nil, keyPoints: nil, moments: moments, transcriptUrl: nil, chaptersUrl: nil,
                          charged: nil, cacheHit: nil, topics: topics)
    }

    private func topic(summary: String?) -> UltraTopic {
        UltraTopic(id: "ultra-topic:t1", title: "The whole topic", summary: summary,
                   parts: [UltraPart(startSec: 100, endSec: 160), UltraPart(startSec: 300, endSec: 420)], totalSec: nil, played: false)
    }

    private func moment(id: String = "ultra-moment:m1", quote: String?) -> UltraMoment {
        UltraMoment(id: id, startSec: 110, endSec: 2100, title: "A moment", quote: quote)
    }

    // MARK: - The model

    func test_model_table() throws {
        let topicRow = row(try topicClip())
        let momentRow = row(try momentClip())
        // The words are literal: a regression in the badge or meta producers must fail here, not follow them.
        let topicMeta = "3 min \u{00B7} 2 parts"
        let momentMeta = UltraResultsLayout.momentMeta(startSec: 110, endSec: 2100)
        let rows: [(name: String, row: QueueItem, results: UltraEpisodeState?, expected: UpNextClipCard.Model?)] = [
            ("a topic with its summary", topicRow, results(topics: [topic(summary: "Why it matters")]),
             UpNextClipCard.Model(kind: .topic, badge: "Topic", title: "The whole topic",
                                  meta: topicMeta, detail: "Why it matters")),
            ("a topic while the results are not loaded", topicRow, nil,
             UpNextClipCard.Model(kind: .topic, badge: "Topic", title: "The whole topic",
                                  meta: topicMeta, detail: nil)),
            ("a moment with its quote", momentRow, results(moments: [moment(quote: "A quote")]),
             UpNextClipCard.Model(kind: .moment, badge: "Moment", title: "A moment",
                                  meta: momentMeta, detail: "A quote")),
            ("a moment whose id is not in the results", momentRow, results(moments: [moment(id: "ultra-moment:other", quote: "Not mine")]),
             UpNextClipCard.Model(kind: .moment, badge: "Moment", title: "A moment",
                                  meta: momentMeta, detail: nil)),
            ("an episode row has no clip section", episodeRow(), results(topics: [topic(summary: "Why it matters")]), nil),
        ]
        for entry in rows {
            XCTAssertEqual(UpNextClipCard.model(row: entry.row, results: entry.results), entry.expected, entry.name)
        }
    }

    // MARK: - Whose run the button shows (Review Focus 5)

    func test_runState_isThisRowsRunOnly_table() {
        let rows: [(origin: UltraRunOrigin, status: UltraRunPlayer.Status, expected: UltraRowRun)] = [
            (.upNext(rowId: "r"), .playing, .playing),
            (.upNext(rowId: "r"), .jumping, .playing),
            (.upNext(rowId: "r"), .paused, .paused),
            (.upNext(rowId: "r"), .loading, .loading),
            (.upNext(rowId: "r"), .idle, .idle),
            (.upNext(rowId: "other"), .playing, .idle),
            (.screen, .playing, .idle),
        ]
        for entry in rows {
            XCTAssertEqual(UpNextClipCard.runState(rowId: "r", origin: entry.origin, status: entry.status), entry.expected,
                           "origin \(entry.origin), status \(entry.status)")
        }
    }

    // MARK: - The mini player's row

    func test_upNextClipRow_isTheListedRowOfAnUpNextRunOnly() throws {
        let clip = row(try topicClip())
        let other = episodeRow(id: "other-episode")
        XCTAssertEqual(UltraResultsLayout.upNextClipRow(origin: .upNext(rowId: clip.id), queue: [other, clip])?.id, clip.id,
                       "the listed clip row of an Up Next run")
        XCTAssertNil(UltraResultsLayout.upNextClipRow(origin: .upNext(rowId: clip.id), queue: [other]), "not listed")
        XCTAssertNil(UltraResultsLayout.upNextClipRow(origin: .screen, queue: [other, clip]), "a screen run is no Up Next row")
        XCTAssertNil(UltraResultsLayout.upNextClipRow(origin: .upNext(rowId: clip.id), queue: [episodeRow(id: clip.id)]),
                     "an episode row with the same id is not a clip row")
    }

    // MARK: - Tapping the row

    func test_activation_ofThePlayingRow_isDetails_otherwisePlay() {
        XCTAssertEqual(UpNextClipRowText.activation(isPlaying: true), .details)
        XCTAssertEqual(UpNextClipRowText.activation(isPlaying: false), .play)
    }

    // MARK: - The views

    private func fileText(_ path: String) throws -> [Character] {
        let url = SourceScanning.repoRoot().appendingPathComponent(path)
        let text = try XCTUnwrap(try? String(contentsOf: url, encoding: .utf8), "cannot read \(path)")
        return SourceScanning.masked(text, keepStrings: true)
    }

    /// The text with every space and newline taken out, so a needle matches however the line is wrapped.
    private func squeezed(_ text: [Character]) -> String {
        String(text.filter { !$0.isWhitespace })
    }

    /// `UpNextClipRow`'s own braces in `QueueView.swift`, found on the string-blanked text (so a brace in a string cannot fool the walk)
    /// and cut from the text that keeps the words. Masking keeps every index, so both texts line up.
    private func clipRowRegion() throws -> [Character] {
        let path = "YourPods/YourPods/Views/QueueView.swift"
        let words = try fileText(path)
        let blanked = SourceScanning.masked(String(words))
        let heads = SourceScanning.indices(of: "private struct UpNextClipRow: View {", in: blanked)
        XCTAssertEqual(heads.count, 1, "one UpNextClipRow in \(path)")
        let head = try XCTUnwrap(heads.first)
        let open = try XCTUnwrap(blanked[head...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(blanked, open: open))
        return Array(words[head...close])
    }

    /// `UpNextClipCardSection`'s own braces in `UpNextClipCardSection.swift`, found as `clipRowRegion` finds the row's: on the string-blanked
    /// text, cut from the text that keeps the words.
    private func clipSectionRegion() throws -> [Character] {
        let path = "YourPods/YourPods/Views/Ultra/UpNextClipCardSection.swift"
        let words = try fileText(path)
        let blanked = SourceScanning.masked(String(words))
        let heads = SourceScanning.indices(of: "struct UpNextClipCardSection: View {", in: blanked)
        XCTAssertEqual(heads.count, 1, "one UpNextClipCardSection in \(path)")
        let head = try XCTUnwrap(heads.first)
        let open = try XCTUnwrap(blanked[head...].firstIndex(of: "{"))
        let close = try XCTUnwrap(SourceScanning.matching(blanked, open: open))
        return Array(words[head...close])
    }

    /// The tag and the title lay out side by side, and stack at accessibility sizes: a fixed-size pill ("Argomento", "Onderwerp") at AX5
    /// would squeeze the title to a sliver beside it. The same idiom as `UpNextClipRow.titleLayout`, with the pill over the title.
    func test_theClipSection_stacksItsPillOverTheTitle_atAccessibilitySizes() throws {
        let region = squeezed(try clipSectionRegion())
        XCTAssertTrue(region.contains("@Environment(\\.dynamicTypeSize)privatevardynamicTypeSize"),
                      "the section reads the Dynamic Type size from the environment")
        XCTAssertTrue(region.contains("privatevartitleLayout:AnyLayout{dynamicTypeSize.isAccessibilitySize"
                                      + "?AnyLayout(VStackLayout(alignment:.leading,spacing:4))"
                                      + ":AnyLayout(HStackLayout(alignment:.firstTextBaseline,spacing:6))}"),
                      "a VStackLayout at accessibility sizes, today's HStackLayout (baseline-aligned, spacing 6) otherwise")
        XCTAssertTrue(region.contains("titleLayout{UpNextClipBadge(text:model.badge)Text(model.title).font(.title3.bold())"
                                      + ".frame(maxWidth:.infinity,alignment:.leading)}"
                                      + ".accessibilityElement(children:.combine).accessibilityAddTraits(.isHeader)"),
                      "the badge and the title, in that order, in the chosen layout, still one combined heading element for VoiceOver")
        XCTAssertFalse(region.contains("HStack(alignment:.firstTextBaseline"), "no fixed baseline HStack is left to squeeze the title")
    }

    func test_theSheetsAreWired() throws {
        let region = squeezed(try clipRowRegion())
        XCTAssertTrue(region.contains("EpisodeSheetItem(episode:episode,upNextClip:item)"),
                      "the clip row's Details opens the episode with the row as the clip")
        XCTAssertTrue(region.contains("Button{activate(isPlaying:marks.isPlaying)}"),
                      "the row's tap goes through activate(isPlaying:)")

        let queue = squeezed(try fileText("YourPods/YourPods/Views/QueueView.swift"))
        let barText = try fileText("YourPods/YourPods/Views/Components/NowPlayingBar.swift")
        let bar = squeezed(barText)
        let presenting = "EpisodeDetailSheet(episode:item.episode,upNextClip:item.upNextClip)"
        XCTAssertTrue(queue.contains(presenting), "QueueView's sheet passes the item's clip")
        XCTAssertTrue(bar.contains(presenting), "NowPlayingBar's sheet passes the item's clip")

        // The mini player's three Details paths pass the clip row of the run that owns the player. The helper is read only in button
        // actions: its definition plus the three calls, each the right-hand side of the assignment that opens the sheet.
        let call = "upNextClip:currentUpNextClipRow()"
        XCTAssertEqual(bar.components(separatedBy: call).count - 1, 3, "three Details paths pass `\(call)`")
        XCTAssertEqual(bar.components(separatedBy: "currentUpNextClipRow()").count - 1, 4,
                       "one definition and the three calls: no read from `body` or any other construct")
        XCTAssertEqual(bar.components(separatedBy: "episodeSheetItem=EpisodeSheetItem(episode:ep,\(call))").count - 1, 3,
                       "each call sits in the assignment that opens the sheet, inside a button action")

        let sheet = squeezed(try fileText("YourPods/YourPods/Views/EpisodeDetailSheet.swift"))
        XCTAssertTrue(sheet.contains("ifletupNextClip{UpNextClipCardSection("),
                      "the sheet leads with the clip section behind `if let upNextClip {`")
        XCTAssertTrue(sheet.contains("playFrom:Int?=nil,upNextClip:QueueItem?=nil"), "the sheet's init takes the clip row")
        let item = squeezed(try fileText("YourPods/YourPods/Views/EpisodeSheetItem.swift"))
        XCTAssertTrue(item.contains("letupNextClip:QueueItem?"), "the sheet item carries the clip row")
        XCTAssertTrue(item.contains("init(episode:Episode,upNextClip:QueueItem?=nil)"), "an episode item still needs no clip")
    }

    func test_thePlayingRowsHint_isThePlayingEpisodeRowsHint() throws {
        let region = try clipRowRegion()
        let hint = ".accessibilityHint(marks.isPlaying ? \"Double tap to show details\" : \"Double tap to play\")"
        let hits = SourceScanning.indices(of: hint, in: region)
        XCTAssertEqual(hits.count, 1, "one `\(hint)` in the clip row")
        guard let hit = hits.first else { return }
        // Walk the conditional-compilation lines above the hint: the innermost open arm must be `#if os(iOS)` itself.
        var stack: [(condition: String, inElse: Bool)] = []
        for line in String(region[..<hit]).components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#if ") {
                stack.append((String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces), false))
            } else if trimmed.hasPrefix("#elseif") {
                if !stack.isEmpty { stack[stack.count - 1] = ("elseif", false) }
            } else if trimmed.hasPrefix("#else") {
                if !stack.isEmpty { stack[stack.count - 1].inElse = true }
            } else if trimmed.hasPrefix("#endif") {
                if !stack.isEmpty { stack.removeLast() }
            }
        }
        XCTAssertEqual(stack.last?.condition, "os(iOS)", "the hint is inside an `#if os(iOS)` arm: the Mac keeps no hint on a clip row")
        XCTAssertEqual(stack.last?.inElse, false, "the hint is in the `#if os(iOS)` arm, not an `#else`")
    }
}
