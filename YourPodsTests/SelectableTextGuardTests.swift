import XCTest

/// Ultra's prose can be selected and copied: summaries, key points, why lines, topic summaries, quotes, claims, the sponsors line,
/// the map's sentence and the Up Next clip's detail. Titles and anything inside a
/// button stay unselectable, which the exact total pins.
final class SelectableTextGuardTests: XCTestCase {

    private static let ultraFolder = "YourPods/YourPods/Views/Ultra"

    /// Each prose `Text` call, as written, in the file that draws it.
    private static let proseBlocks: [(file: String, text: String)] = [
        ("UltraEpisodeResultsView.swift", "Text(bottomLine)"),
        ("UltraEpisodeResultsView.swift", "Text(overlay?.summary ?? summary)"),
        ("UltraEpisodeResultsView.swift", "Text(overlay?.keyPoint(at: index, of: keyPoints.count) ?? point)"),
        ("UltraKeyPointsView.swift", "Text(text)"),
        ("UltraWhyLine.swift", "Text(text)"),
        ("UltraTopicsView.swift", "Text(overlay?.topicSummaries[topic.id] ?? summary)"),
        ("UltraMomentsView.swift", "Text(quote)"),
        ("UltraChaptersSection.swift", "Text(note.claim)"),
        ("UltraSponsorsSection.swift", "Text(UltraSponsorsLayout.line(names))"),
        ("UltraEpisodeMapView.swift", "Text(verbatim: text.sentence)"),
        ("UpNextClipCardSection.swift", "Text(detail)"),
    ]

    private func source(_ file: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent("\(Self.ultraFolder)/\(file)"), encoding: .utf8)
    }

    /// The modifier lines that follow the line holding `text`: every following line that starts with `.` once trimmed.
    private func modifierChain(of text: String, in source: String) -> [String]? {
        let lines = source.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let start = lines.firstIndex(of: text) else { return nil }
        return Array(lines[(start + 1)...].prefix { $0.hasPrefix(".") })
    }

    func test_ultraProseBlocks_areSelectable() throws {
        for block in Self.proseBlocks {
            let chain = try XCTUnwrap(modifierChain(of: block.text, in: source(block.file)),
                                      "\(block.file): \(block.text) is no longer written on a line of its own")
            XCTAssertTrue(chain.contains(".textSelection(.enabled)"), "\(block.file): \(block.text) is not selectable")
        }
        let folder = SourceScanning.repoRoot().appendingPathComponent(Self.ultraFolder)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        let total = try files.reduce(0) { count, file in
            count + (try String(contentsOf: file, encoding: .utf8)).components(separatedBy: ".textSelection(.enabled)").count - 1
        }
        XCTAssertEqual(total, Self.proseBlocks.count, "only Ultra's prose is selectable: never a title, and never text inside a button")
    }
}
