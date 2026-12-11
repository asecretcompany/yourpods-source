import XCTest
import UIKit
@testable import YourPods

#if canImport(CarPlay)

/// CarPlay's per-list-item artwork decode must never materialize a
/// full-resolution bitmap before shrinking it down for the list row. Covers
/// in the wild are 1400–3000px and multi-MB; the code this replaced decoded
/// them full-resolution (`UIImage(data:)`) on the disk-cache and network
/// paths, on the main actor, and only THEN redrew them to 44×44 — the decode
/// cost and peak memory were already paid before the shrink, which is the
/// same crash class as the widget-artwork OOM bug (`WidgetArtworkLoaderTests`).
///
/// `CarPlayService.downsampledThumbnail(from:maxPixelSize:)` is the one piece
/// of the artwork fix that is a genuinely pure, synchronous function — decode
/// straight to the target size via ImageIO, never materializing the source
/// resolution. This mirrors `WidgetArtworkLoaderTests`, the house pattern for
/// exactly this kind of test, including its use of `TestImageFactory` for a
/// genuinely decodable source image.
///
/// What this file deliberately does NOT attempt to test: the in-flight dedup
/// dictionary, the `Task.detached` off-main-actor hop, and the main-actor hop
/// back for `item.setImage`. `CPListItem` cannot be meaningfully constructed
/// in this test harness (no CarPlay scene, no interface controller), so there
/// is no way to drive `loadArtwork` end-to-end and observe those three
/// properties — a test that appeared to exercise them would not actually be
/// able to fail if they regressed. Those are verified by inspection only
/// and by `CarPlayArtworkLoadingWiringTests` below,
/// which scans the source for the shapes those fixes require.
final class CarPlayArtworkDownsampleTests: XCTestCase {

    func test_downsampledThumbnail_capsPixelSizeForLargeSource() throws {
        // Given a 2000×2000 PNG (typical full-res podcast cover)
        let data = TestImageFactory.makePNG(size: 2000)

        // When decoded for CarPlay's 88px (44pt @2x) target
        let thumbnail = try XCTUnwrap(
            CarPlayService.downsampledThumbnail(from: data, maxPixelSize: CarPlayService.thumbnailMaxPixelSize)
        )

        // Then the decoded bitmap is capped at 88px on its longest side — the
        // 2000px source is never materialized in memory.
        let pixelWidth = thumbnail.size.width * thumbnail.scale
        let pixelHeight = thumbnail.size.height * thumbnail.scale
        let largestSide = Int(max(pixelWidth, pixelHeight).rounded())
        XCTAssertGreaterThan(largestSide, 0)
        XCTAssertLessThanOrEqual(largestSide, CarPlayService.thumbnailMaxPixelSize)
    }

    /// Confirms the "88 ≈ 44pt @2x" design decision: an 88px
    /// decode must be wrapped at a FIXED scale of 2 (never the phone's own
    /// `UIScreen.main.scale`, which the old `UIGraphicsImageRenderer` redraw
    /// this replaced implicitly used) so it reports as a 44×44pt image — the
    /// same slot size this file has always targeted for a CPListItem.
    func test_downsampledThumbnail_encodesFixedScale2_soPointSizeIsCarPlayTarget() throws {
        let data = TestImageFactory.makePNG(size: 2000)

        let thumbnail = try XCTUnwrap(
            CarPlayService.downsampledThumbnail(from: data, maxPixelSize: 88)
        )

        XCTAssertEqual(thumbnail.scale, 2, "must be pinned to 2x regardless of the device's own screen scale")
        XCTAssertEqual(thumbnail.size.width, 44, accuracy: 0.5)
        XCTAssertEqual(thumbnail.size.height, 44, accuracy: 0.5)
    }

    func test_downsampledThumbnail_doesNotUpscaleSmallSource() throws {
        // A source already smaller than the requested cap must not be scaled up.
        let data = TestImageFactory.makePNG(size: 40)

        let thumbnail = try XCTUnwrap(
            CarPlayService.downsampledThumbnail(from: data, maxPixelSize: 88)
        )

        let largestSide = (max(thumbnail.size.width, thumbnail.size.height) * thumbnail.scale).rounded()
        XCTAssertLessThanOrEqual(largestSide, 40)
    }

    func test_downsampledThumbnail_returnsNilForUndecodableData() {
        XCTAssertNil(CarPlayService.downsampledThumbnail(from: Data([0x00, 0x01]), maxPixelSize: 88))
    }
}

/// Round-trip coverage for the two `ImageCacheStore` accessors the fix adds
/// (`loadDataFromDisk` / `saveDataToDisk`). These exist so a caller that only
/// needs a bounded ImageIO decode (CarPlay) can read/write the shared disk
/// cache without going through `loadFromDisk`/`saveToDisk`'s full-resolution
/// `PlatformImage` decode/encode — see the doc comments on those two methods
/// in `CachedAsyncImage.swift` for the full rationale.
final class ImageCacheStoreRawDataTests: XCTestCase {

    private var keysToClean: [String] = []

    override func tearDown() {
        for key in keysToClean {
            ImageCacheStore.shared.removeFromDisk(key: key)
        }
        keysToClean = []
        super.tearDown()
    }

    func test_saveDataToDisk_thenLoadDataFromDisk_returnsTheSameBytes() {
        let key = "carplay-raw-\(UUID().uuidString)"
        keysToClean.append(key)
        let bytes = TestImageFactory.makePNG(size: 12)

        ImageCacheStore.shared.saveDataToDisk(bytes, key: key)
        let loaded = ImageCacheStore.shared.loadDataFromDisk(key: key)

        XCTAssertEqual(loaded, bytes, "round-tripped bytes must match exactly — no re-encode should happen")
    }

    func test_loadDataFromDisk_returnsNil_whenNothingWasEverSaved() {
        let key = "carplay-raw-absent-\(UUID().uuidString)"
        XCTAssertNil(ImageCacheStore.shared.loadDataFromDisk(key: key))
    }

    /// The raw-data disk cache and the `PlatformImage` disk cache
    /// (`saveToDisk`/`loadFromDisk`) share one key→file mapping — writing
    /// through one accessor must be visible through the other, since CarPlay
    /// (raw bytes) and the phone UI (`PlatformImage`) both need to see
    /// artwork the other cached.
    func test_saveDataToDisk_isVisibleThrough_loadFromDisk() throws {
        let key = "carplay-raw-crosscache-\(UUID().uuidString)"
        keysToClean.append(key)
        let bytes = TestImageFactory.makePNG(size: 9)

        ImageCacheStore.shared.saveDataToDisk(bytes, key: key)
        let image = try XCTUnwrap(ImageCacheStore.shared.loadFromDisk(key: key))

        XCTAssertEqual(image.size, CGSize(width: 9, height: 9))
    }
}

// MARK: - Source-scan guard: dedup + bounded fetch + off-main decode

/// `CPListTemplate`/`CPListItem` cannot be meaningfully constructed in a unit
/// test (no CarPlay scene, no interface controller), so the in-flight dedup
/// dictionary, the `Task.detached` off-main-actor hop, and bounding the
/// network fetch to `AudioManager.artworkRequest`'s 8s timeout cannot be
/// exercised behaviourally here. Rather than manufacture a test that appears
/// to cover them but structurally cannot, this scans the source for the
/// shapes those fixes require — the same technique
/// `CarPlayResumePositionWiringTests` / `CarPlayQueueTapWiringTests` already
/// use for the neighboring resume-position and Up Next tap fixes in this same
/// file. It catches a regression where the fetch reverts to the unbounded
/// `URLSession.shared.data(from:)` call this fix removed, or where the dedup
/// dictionary is deleted; it does not, and cannot, prove the dedup or the
/// main-actor hop behave correctly at runtime. That last mile is verified by
/// inspection only.
final class CarPlayArtworkLoadingWiringTests: XCTestCase {

    private func carPlayServiceSource() throws -> [String] {
        var repoRoot = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/CarPlayArtworkLoadingTests.swift
        repoRoot.deleteLastPathComponent()                // …/YourPodsTests
        repoRoot.deleteLastPathComponent()                // repo root
        let file = repoRoot.appendingPathComponent("YourPods/YourPods/Services/CarPlayService.swift")

        // Non-optional `try`: a file that cannot be read must error this test
        // rather than be silently skipped — a guard that scans nothing passes
        // exactly like one that scans everything and finds nothing wrong.
        let source = try String(contentsOf: file, encoding: .utf8)
        let lines = source.components(separatedBy: .newlines)
        XCTAssertGreaterThan(lines.count, 300,
                             "CarPlayService.swift scanned as only \(lines.count) lines — the path in carPlayServiceSource() is likely wrong")
        return lines
    }

    /// The unbounded (60s default) `URLSession.shared.data(from:)` call the fix
    /// removed must not come back for artwork — every fetch must go through
    /// the bounded `artworkRequest(for:)` pattern instead.
    func test_artworkNetworkFetch_isBounded_notUnboundedDataFrom() throws {
        let code = try carPlayServiceSource()

        XCTAssertFalse(code.contains { $0.contains("URLSession.shared.data(from:") },
                       "an unbounded URLSession.shared.data(from:) call reappeared — artwork fetches must go through AudioManager.artworkRequest(for:)'s 8s-bounded request instead")

        let boundedCall = code.firstIndex { $0.contains("URLSession.shared.data(for: AudioManager.artworkRequest(for:") }
        XCTAssertNotNil(boundedCall,
                        "the bounded artworkRequest(for:) fetch is missing — re-point this guard before assuming the fix still holds")
    }

    /// The in-flight-per-URL dictionary that lets a burst of template
    /// rebuilds (Up Next change detection made these more frequent) join one
    /// fetch instead of each spawning their own.
    func test_inFlightArtworkFetches_dictionaryExists_andIsJoinedBeforeStartingANewFetch() throws {
        let code = try carPlayServiceSource()

        XCTAssertTrue(code.contains { $0.contains("var inFlightArtworkFetches: [String: Task<UIImage?, Never>]") },
                     "the in-flight artwork-fetch dedup dictionary is missing")

        let joinLine = code.firstIndex { $0.contains("if let existing = inFlightArtworkFetches[urlString]") }
        XCTAssertNotNil(joinLine,
                        "loadArtwork no longer checks for an in-flight fetch before starting a new one — Up Next change detection made rebuilds more frequent, so this dedup matters more, not less")
    }

    /// The disk read + ImageIO decode (and the network fetch) must run inside
    /// `Task.detached`, not a plain `Task { }` — a plain `Task { }` created
    /// from `loadArtwork` (a `@MainActor` method) inherits the main-actor
    /// context and would run the "off main" work back on the main actor,
    /// silently undoing the fix.
    func test_artworkDecodeOrchestration_runsInsideDetachedTask() throws {
        let code = try carPlayServiceSource()

        let detachedLine = code.firstIndex { $0.contains("Task.detached {") }
        let detachedIdx = try XCTUnwrap(detachedLine,
            "loadArtwork no longer dispatches the disk/network decode via Task.detached — it would run on the main actor again")

        let callsLoadAndDownsample = code[detachedIdx...].prefix(5).contains { $0.contains("loadAndDownsampleArtwork(") }
        XCTAssertTrue(callsLoadAndDownsample,
                     "Task.detached no longer calls loadAndDownsampleArtwork — re-point this guard before assuming the fix still holds")
    }

    /// The disk-cache and network-fetch decode paths must call
    /// `downsampledThumbnail`/`WatchArtworkDownsampler`, not `UIImage(data:)`
    /// — a direct `UIImage(data:)` decode is exactly the full-resolution
    /// decode this fix removes.
    func test_artworkDecodePaths_useImageIODownsampler_notUIImageData() throws {
        let code = try carPlayServiceSource()
        let nonComment = code.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }

        XCTAssertFalse(nonComment.contains { $0.contains("UIImage(data: data)") },
                       "a full-resolution UIImage(data:) decode reappeared in the artwork path — this is the exact OOM-class bug this guard exists for")

        XCTAssertTrue(nonComment.contains { $0.contains("downsampledThumbnail(from: data") },
                     "the disk/network paths no longer decode through downsampledThumbnail — re-point this guard before assuming the fix still holds")
    }
}

#endif
