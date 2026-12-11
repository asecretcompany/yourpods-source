import XCTest

/// `EpisodeRow` sends its ⋯ menu Download item and the VoiceOver Download action as `.download` (VIEWA-1): every host
/// of the row must act on it, not only on the visible glyph's `onDownloadTap`.
final class EpisodeMenuDownloadRoutingGuardTests: XCTestCase {
    /// A file under YourPods/YourPods, read from disk.
    private func appSource(_ relative: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/\(relative)"),
                   encoding: .utf8)
    }

    func test_everyEpisodeListHost_actsOnTheMenuDownload() throws {
        for path in ["Views/AllRecentEpisodesView.swift", "Views/LibraryEpisodeListView.swift",
                     "Views/PodcastDetailView.swift", "Views/DownloadsView.swift", "Views/Home/EpisodePreviewSection.swift"] {
            let text = String(SourceScanning.prepared(try appSource(path)))      // comments blanked
            guard let arm = text.range(of: "case .download:") else { XCTFail("\(path): no .download arm"); continue }
            let rest = text[arm.upperBound...]
            let body = rest[..<(rest.range(of: "case .")?.lowerBound ?? rest.endIndex)]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertNotEqual(body, "break", "\(path): the menu item and the VoiceOver action both arrive as .download")
        }
    }
}
