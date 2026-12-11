// YourPodsTests/DownloadCallSiteGuardTests.swift
import XCTest

/// Every production download goes through `DownloadManager.download(_:)` / `redownload(_:)`, which write the record, and every
/// tapped first download through `requestDownload`, which asks the cellular question.
final class DownloadCallSiteGuardTests: XCTestCase {

    private static let appRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("YourPods/YourPods")

    /// `source` without whole-line `//` comments, so a doc comment may name the method it warns about. A trailing
    /// comment on a code line is not stripped: if one ever trips this guard, borrow the string-aware stripper in
    /// `RawSaveGuardTests.code(in:)`.
    static func code(_ source: String) -> String {
        source.components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    /// The needles that occur in the code of `source`.
    static func hits(in source: String, needles: [String]) -> [String] {
        let text = code(source)
        return needles.filter { text.contains($0) }
    }

    private func swiftFiles(under directory: URL) throws -> [URL] {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
        return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    /// `.redownloadEpisode(` does not contain `.downloadEpisode(`, so both shapes are named.
    func test_onlyDownloadManagerStartsATransferByName() throws {
        let files = try swiftFiles(under: Self.appRoot)
        XCTAssertGreaterThan(files.count, 200, "only \(files.count) app sources found: the scanner is misrooted")
        for file in files where file.lastPathComponent != "DownloadManager.swift" {
            let found = Self.hits(in: try String(contentsOf: file, encoding: .utf8),
                                  needles: [".downloadEpisode(", ".redownloadEpisode("])
            XCTAssertTrue(found.isEmpty,
                          "\(file.lastPathComponent) calls \(found) and so starts a download without a record. Build a DownloadRequest and call download(_:) or redownload(_:)")
        }
    }

    /// A view's first download goes through `requestDownload`. Only the action's own default handler and the
    /// network prompt that replaces it (`DownloadNetworkPrompt.swift`) may call `download(` on a manager.
    /// (`redownload(` is allowed: the action covers first downloads only.) The exemption is by file, not by
    /// construct, so both files stay tiny.
    func test_viewsNeverStartAFirstDownloadDirectly() throws {
        let files = try swiftFiles(under: Self.appRoot.appendingPathComponent("Views"))
        XCTAssertGreaterThan(files.count, 50, "only \(files.count) view sources found: the scanner is misrooted")
        let allowed: Set<String> = ["DownloadRequestAction.swift", "DownloadNetworkPrompt.swift"]
        for file in files where !allowed.contains(file.lastPathComponent) {
            let found = Self.hits(in: try String(contentsOf: file, encoding: .utf8), needles: [".download("])
            XCTAssertTrue(found.isEmpty,
                          "\(file.lastPathComponent) starts a tapped download directly. Use requestDownload(_:using:)")
        }
    }

    /// The download owner says WHICH episode a source mutation concerns; the app's hook must pass
    /// that GUID on, or an unrelated download ends live captions on the playing episode again (the unscoped call
    /// clears every verified path).
    func test_theAppHookForwardsTheMutatedGuidToThePlayer() throws {
        let app = Self.code(try String(contentsOf: Self.appRoot.appendingPathComponent("YourPodsApp.swift"), encoding: .utf8))
        let squeezed = app.components(separatedBy: .whitespacesAndNewlines).joined()
        XCTAssertTrue(squeezed.contains("onSourceMutationWillBegin={[weakcheckedSources,weakaudio]guidin"),
                      "the hook must receive the episode's GUID")
        XCTAssertTrue(squeezed.contains("audio?.invalidateLocalAudioAuthorization(forGuid:guid)"),
                      "and hand it to the player so only that episode's path is withdrawn")
    }

    func test_scanner_findsTheShapesItGuards_andIgnoresComments() {
        let both = [".downloadEpisode(", ".redownloadEpisode("]
        XCTAssertEqual(Self.hits(in: "downloadManager.downloadEpisode(guid: g)", needles: both), [".downloadEpisode("])
        XCTAssertEqual(Self.hits(in: "dm.redownloadEpisode(guid: g)", needles: both), [".redownloadEpisode("])
        XCTAssertEqual(Self.hits(in: "    // dm.downloadEpisode(guid: g)", needles: both), [], "a comment may name it")
        XCTAssertEqual(Self.hits(in: "manager.download(request)", needles: [".download("]), [".download("])
    }
}
