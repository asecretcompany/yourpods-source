import XCTest
@testable import YourPods

/// TDD tests for an issue an audit found: `CachedAsyncImage.loadImage()`'s
/// disk/network fetches run inside `Task.detached`, which does not inherit
/// `.task(id: url)`'s cancellation — SwiftUI cancels the *outer* task when
/// `url` changes, but that cancellation never reaches the detached child, so
/// an old fetch keeps running to completion. Two live consequences on rapid
/// url changes (NowPlayingBar during track switches):
///
///   (a) a stale fetch can overwrite the newer image after it lands, and
///   (b) the shared `isLoading` flag made a *new* url's load bail out at
///       `guard !isLoading` until the abandoned fetch finished, leaving a
///       stuck placeholder with no retry.
///
/// What's covered here vs. by inspection: whether a detached task's *work*
/// runs off the main thread is not independently observable from an XCTest
/// unit test (see `ImageCacheStoreTests`'s own note) — that half is verified
/// by reading the code. What IS testable, and covered below: the pure
/// decision of whether a completed load should still be applied — the exact
/// logic `CachedAsyncImage.loadImage()` now consults before every
/// `loadedImage`/`isLoading`-adjacent state write.
final class CachedAsyncImageLoadGateTests: XCTestCase {

    private let urlA = URL(string: "https://example.com/a.jpg")!
    private let urlB = URL(string: "https://example.com/b.jpg")!

    // MARK: - shouldApplyLoadResult(requestedUrl:latestRequestedUrl:isCancelled:)

    /// The ordinary case: nothing else has started, nothing was cancelled —
    /// a completed load should be applied.
    func test_shouldApply_whenLatestRequestStillMatchesAndNotCancelled() {
        XCTAssertTrue(CachedAsyncImageLoadGate.shouldApply(
            requestedUrl: urlA, latestRequestedUrl: urlA, isCancelled: false))
    }

    /// Failure mode (a): url A's fetch is still in flight (its `Task.detached`
    /// doesn't know it's stale) when url B starts and becomes the view's
    /// latest request. When A's fetch finally resolves, it must not overwrite
    /// B's already-applied (or still-loading) image.
    func test_doesNotApply_whenANewerUrlHasSupersededThisRequest() {
        XCTAssertFalse(CachedAsyncImageLoadGate.shouldApply(
            requestedUrl: urlA, latestRequestedUrl: urlB, isCancelled: false))
    }

    /// Even if no newer url has landed yet, `.task(id:)` cancelling the
    /// ambient task (because SwiftUI tore this view instance down) is its own
    /// independent reason not to write state.
    func test_doesNotApply_whenTaskIsCancelled_evenIfNoNewerUrlSupersededIt() {
        XCTAssertFalse(CachedAsyncImageLoadGate.shouldApply(
            requestedUrl: urlA, latestRequestedUrl: urlA, isCancelled: true))
    }

    /// Both conditions failing simultaneously is still just "don't apply" —
    /// not a crash, not a special case.
    func test_doesNotApply_whenBothSupersededAndCancelled() {
        XCTAssertFalse(CachedAsyncImageLoadGate.shouldApply(
            requestedUrl: urlA, latestRequestedUrl: urlB, isCancelled: true))
    }

    /// `latestRequestedUrl == nil` (no load has ever run, or state was reset)
    /// never matches a real requested url — there is nothing to apply to.
    func test_doesNotApply_whenLatestRequestedUrlIsNil() {
        XCTAssertFalse(CachedAsyncImageLoadGate.shouldApply(
            requestedUrl: urlA, latestRequestedUrl: nil, isCancelled: false))
    }

    // MARK: - Mutation-proof pin (failure mode a, end to end through the real state shape)
    //
    // Simulates the exact race without needing real async scheduling: A's
    // `loadImage()` call captures `requestedUrl = urlA` and marks itself the
    // latest request; B's call starts afterward (as it would once `.task(id:)`
    // restarts for the new url), marking itself latest. A's (stale, still
    // "in-flight") result must be rejected; B's (current) result must be
    // accepted.
    func test_scenario_staleFetchRejectedNewerFetchAccepted() {
        var latestRequestedUrl: URL?
        var appliedImageMarker: String?

        // A starts.
        let requestedByA = urlA
        latestRequestedUrl = requestedByA

        // B starts before A's (slow) fetch resolves.
        let requestedByB = urlB
        latestRequestedUrl = requestedByB

        // B's fetch resolves first (fast network).
        if CachedAsyncImageLoadGate.shouldApply(
            requestedUrl: requestedByB, latestRequestedUrl: latestRequestedUrl, isCancelled: false) {
            appliedImageMarker = "B"
        }

        // A's stale fetch finally resolves.
        if CachedAsyncImageLoadGate.shouldApply(
            requestedUrl: requestedByA, latestRequestedUrl: latestRequestedUrl, isCancelled: false) {
            appliedImageMarker = "A"
        }

        XCTAssertEqual(appliedImageMarker, "B",
            "the stale A fetch must not overwrite B's already-applied result")
    }

    // MARK: - Source-shape pin: `loadImage()` must actually CONSULT the gate
    //
    // Every test above pins `CachedAsyncImageLoadGate.shouldApply` in complete
    // isolation from `CachedAsyncImage`. Nothing above would notice if a future
    // edit deleted all three `guard shouldApply() else { return }` call sites
    // from `loadImage()` — the pure-gate tests would stay green while the
    // cancellation defect (a stale fetch overwriting newer artwork, or a stuck
    // placeholder) silently regressed. This file's own header claims the tests
    // cover "the exact logic `CachedAsyncImage.loadImage()` now consults before
    // every state write" — this test is what actually enforces that claim,
    // mirroring the established `PodcastDetailViewLayoutTests`/
    // `QueueViewLayoutTests` pattern of pinning a call-site SHAPE and COUNT in
    // source, not just a pure helper's behavior in isolation.
    func test_loadImage_stillConsultsTheGateBeforeEveryStateWrite() throws {
        let source = try Self.codeOnlyLoadImageSource()

        let guardCount = Self.countWholeOccurrences(of: "guard shouldApply() else { return }", in: source)
        XCTAssertGreaterThanOrEqual(
            guardCount, 3,
            "loadImage() must call `guard shouldApply() else { return }` at least 3 times " +
            "(memory-cache hit, disk-cache hit, network-fetch result) — found \(guardCount). " +
            "Deleting any of these silently regresses the cancellation defect this file exists to close, " +
            "with every other test in this class still green."
        )

        XCTAssertFalse(
            Self.stripWholeLineComments(from: Self.fullFileSource()).contains("isLoading"),
            "`isLoading` must not reappear in CachedAsyncImage.swift's CODE — it was removed outright " +
            "because it shared a single flag across different urls, making a brand-new url's load bail out " +
            "at `guard !isLoading` until an abandoned, different-url fetch finished. Reintroducing it " +
            "(even under a different name reusing this literal) regresses failure mode (b)."
        )
    }

    // MARK: - Source helpers

    private static func fullFileSource() -> String {
        (try? String(contentsOf: sourceFileURL(), encoding: .utf8)) ?? ""
    }

    private static func sourceFileURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/Components/CachedAsyncImage.swift")
    }

    /// `loadImage()`'s own body, isolated via brace matching from its `private
    /// func loadImage() async {` declaration, with whole-line `//` comments
    /// stripped first — this file's own doc comment above `loadImage()` names
    /// `shouldApply` and `isLoading` repeatedly in prose, so scanning raw text
    /// (or the whole file) would be satisfied by the comments alone even if
    /// every real call site were deleted.
    private static func codeOnlyLoadImageSource() throws -> String {
        let source = fullFileSource()
        let stripped = stripWholeLineComments(from: source)
        guard let markerRange = stripped.range(of: "private func loadImage() async {") else {
            throw SourceError.markerNotFound("private func loadImage() async {")
        }
        var depth = 1
        var index = markerRange.upperBound
        let bodyStart = index
        while depth > 0, index < stripped.endIndex {
            let ch = stripped[index]
            if ch == "{" { depth += 1 }
            if ch == "}" { depth -= 1 }
            index = stripped.index(after: index)
        }
        guard depth == 0 else { throw SourceError.unbalancedBraces }
        return String(stripped[bodyStart..<index])
    }

    private static func stripWholeLineComments(from source: String) -> String {
        source
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    private static func countWholeOccurrences(of snippet: String, in text: String) -> Int {
        let pattern = NSRegularExpression.escapedPattern(for: snippet)
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 0 }
        let range = NSRange(text.startIndex..., in: text)
        return regex.numberOfMatches(in: text, range: range)
    }

    private enum SourceError: Error {
        case markerNotFound(String)
        case unbalancedBraces
    }
}

/// Field report (26.10): the Now Playing row in Up Next and the mini player kept the PREVIOUS podcast's artwork after
/// the episode changed. Both are one long-lived `CachedAsyncImage` whose `url` changes per episode, and the loaded image
/// was never tied to the url it was loaded for — so a new url that is nil, fails to fetch, or doesn't decode left the
/// old picture up for good. The view must show an image only for the url it currently has.
final class CachedAsyncImageDisplayedImageTests: XCTestCase {

    private let urlA = URL(string: "https://example.com/a.jpg")!
    private let urlB = URL(string: "https://example.com/b.jpg")!

    func test_displayedImage_showsOnlyTheImageLoadedForTheCurrentUrl() {
        // (loaded image, loaded for, current url, in-memory cache hit for current url, expected)
        let cases: [(String?, URL?, URL?, String?, String?, line: UInt)] = [
            ("A", urlA, urlA, nil, "A", #line),       // ordinary: loaded for this url
            ("A", urlA, urlB, nil, nil, #line),       // episode changed, B not loaded yet / failed: placeholder, not A
            ("A", urlA, urlB, "B", "B", #line),       // episode changed, B already in memory: show B at once, no flash
            ("A", urlA, nil, nil, nil, #line),        // new episode has no artwork: placeholder, not A
            (nil, nil, urlA, "A", "A", #line),        // first render with a cache hit
            (nil, nil, urlA, nil, nil, #line),        // first render, nothing yet
        ]
        for (loaded, loadedFor, current, cached, expected, line) in cases {
            XCTAssertEqual(
                CachedAsyncImageLoadGate.displayedImage(
                    loaded: loaded, loadedFor: loadedFor, currentUrl: current, cachedForCurrentUrl: cached),
                expected, line: line)
        }
    }
}
