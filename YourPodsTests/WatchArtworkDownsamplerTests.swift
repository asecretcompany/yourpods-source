import XCTest
import UIKit
@testable import YourPods

final class WatchArtworkDownsamplerTests: XCTestCase {

    private func pngData(side: Int) -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
        let image = renderer.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
        return image.pngData()!
    }

    func test_downsample_capsLongestSide() {
        let data = pngData(side: 1200)
        let cg = WatchArtworkDownsampler.downsample(data: data, maxPixelSize: 256)
        XCTAssertNotNil(cg)
        XCTAssertLessThanOrEqual(max(cg!.width, cg!.height), 256)
    }

    func test_downsample_smallImagePassesThrough() {
        let data = pngData(side: 100)
        let cg = WatchArtworkDownsampler.downsample(data: data, maxPixelSize: 256)
        XCTAssertNotNil(cg)
        XCTAssertLessThanOrEqual(max(cg!.width, cg!.height), 256)
    }

    func test_downsample_garbageData_returnsNil() {
        XCTAssertNil(WatchArtworkDownsampler.downsample(data: Data([0x00, 0x01]), maxPixelSize: 256))
    }

    // MARK: - Now Playing artwork plan

    /// Regression: the watch cached only the artwork URL, and auto-advance plays
    /// the next episode without resetting it. The next episode from the same
    /// podcast has the same artwork URL, so nothing was fetched — and Now
    /// Playing was republished with no artwork at all.
    func test_nowPlayingPlan_reusesCachedArtwork_andFetchesOnlyBetterCandidates() {
        let ep = URL(string: "https://example.com/ep.jpg")!
        let logo = URL(string: "https://example.com/logo.jpg")!
        let other = URL(string: "https://example.com/other.jpg")!
        typealias Plan = WatchNowPlayingArtworkPlan.Plan

        let cases: [(name: String, candidates: [URL], cached: URL?, failed: Set<URL>, expected: Plan)] = [
            ("same artwork as the last episode", [logo], logo, [], Plan(useCached: true, fetch: [])),
            ("nothing cached", [ep, logo], nil, [], Plan(useCached: false, fetch: [ep, logo])),
            ("cached art is a different show's", [ep, logo], other, [], Plan(useCached: false, fetch: [ep, logo])),
            ("cached logo shows while the episode art loads", [ep, logo], logo, [], Plan(useCached: true, fetch: [ep])),
            ("EDGE: no artwork at all", [], logo, [], Plan(useCached: false, fetch: [])),
            // The old code cached the URL before fetching, so a dead URL was
            // requested once per show. Caching only on success would re-request
            // it on every play and every auto-advance — a known failure is
            // skipped, and the next candidate is tried.
            ("a URL that already failed is not requested again", [ep, logo], nil, [ep],
             Plan(useCached: false, fetch: [logo])),
            ("EDGE: every candidate has failed", [ep, logo], nil, [ep, logo],
             Plan(useCached: false, fetch: [])),
            ("EDGE: a cached URL is trusted even if it once failed", [ep, logo], logo, [ep, logo],
             Plan(useCached: true, fetch: [])),
        ]
        for c in cases {
            XCTAssertEqual(WatchNowPlayingArtworkPlan.plan(candidates: c.candidates, cachedURL: c.cached,
                                                           failedURLs: c.failed),
                           c.expected, c.name)
        }
    }

    // MARK: - No full-resolution decode on the watch

    func test_noWatchViewDecodesArtworkWithAsyncImage() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let dir = root.appendingPathComponent("YourPodsWatch")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 10, "scan is misrooted")
        let offenders = try files.filter { file in
            let code = MainActorLibraryTraversalGuardTests.squeezedCode(of: try String(contentsOf: file, encoding: .utf8))
            return code.contains("AsyncImage(")
        }.map(\.lastPathComponent)
        XCTAssertEqual(offenders, [], "AsyncImage decodes at full resolution — use WatchArtworkImage / WatchArtworkLoader")
    }
}
