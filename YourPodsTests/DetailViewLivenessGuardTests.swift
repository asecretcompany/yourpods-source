import XCTest

/// A sync that deletes the show or episode a detail view is showing must close that view before its body reads the
/// deleted model again (VIEWA-32, VIEWB-30): the check runs first in `body`, against provenance captured at open.
final class DetailViewLivenessGuardTests: XCTestCase {
    /// A file under YourPods/YourPods, read from disk.
    private func appSource(_ relative: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/\(relative)"),
                   encoding: .utf8)
    }

    func test_detailViews_checkLivenessBeforeAnyPersistedRead() throws {
        for (path, flag) in [("Views/EpisodeDetailSheet.swift", "episodeIsGone"), ("Views/PodcastDetailView.swift", "podcastIsGone")] {
            let source = try appSource(path)
            XCTAssertTrue(source.contains("EpisodeExportLiveness.isGone("), "\(path) never asks whether its model was deleted")
            let body = try XCTUnwrap(source.range(of: "var body: some View {"), path)
            let first = source[body.upperBound...].split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty && !$0.hasPrefix("//") }
            XCTAssertEqual(first, "if \(flag) {", "\(path): the check must precede every read of the model")
        }
    }
}
