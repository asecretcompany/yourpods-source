import XCTest
import CoreGraphics
@testable import YourPods

/// TDD tests for the image-cache fix: `CachedAsyncImage.loadImage()` ran disk IO,
/// a full-resolution ImageIO decode, and a JPEG re-encode inline on the
/// (compiler-inferred) main actor, and `ImageCacheStore`'s in-memory
/// `NSCache` held up to 50 full-resolution images with no `totalCostLimit`.
///
/// What's covered here vs. by inspection: whether work runs *off the main
/// thread* is not independently observable from an `XCTest` unit test — the
/// fix for that (`Task.detached` in `CachedAsyncImage.loadImage()`) is
/// verified by reading the code, not by a passing assertion here. What IS
/// testable, and covered below: the pure downsample helper actually bounds
/// output size (not just "doesn't crash"), cost accounting produces a real
/// non-zero value NSCache can use, and the disk round trip through the
/// public async-safe API is bounded regardless of which write path produced
/// the file on disk.
final class ImageCacheStoreTests: XCTestCase {

    private var keysToCleanUp: [String] = []

    override func tearDown() {
        for key in keysToCleanUp {
            ImageCacheStore.shared.removeFromDisk(key: key)
        }
        keysToCleanUp = []
        super.tearDown()
    }

    // MARK: - Step 1: downsampledImage(from:maxPixelSize:)

    /// The spec for this test: feed a synthetic 3000×3000 image,
    /// assert output ≤ 600 px and non-nil. Asserts on the decoded
    /// `CGImage`'s pixel dimensions, not `UIImage.size` — `.size` is in
    /// POINTS, and `makeImage(from:)` always builds at `scale: 1`, so a test
    /// that only checked `.size` would pass even if downsampling silently did
    /// nothing, as long as nobody later changed that scale. Reading
    /// `cgImage.width`/`.height` is scale-independent by construction.
    func test_downsampledImage_boundsLargeSourceToRequestedMaxPixelSize() throws {
        let large = TestImageFactory.makePNG(size: 3000)

        let image = try XCTUnwrap(ImageCacheStore.downsampledImage(from: large, maxPixelSize: 600))
        let cgImage = try XCTUnwrap(image.cgImage, "expected a real decoded bitmap")

        XCTAssertLessThanOrEqual(cgImage.width, 600)
        XCTAssertLessThanOrEqual(cgImage.height, 600)
    }

    /// A source already smaller than the target must not be upscaled —
    /// ImageIO's thumbnail decode never enlarges, only shrinks.
    func test_downsampledImage_doesNotUpscaleASmallerSource() throws {
        let small = TestImageFactory.makePNG(size: 40)

        let image = try XCTUnwrap(ImageCacheStore.downsampledImage(from: small, maxPixelSize: 600))
        let cgImage = try XCTUnwrap(image.cgImage)

        XCTAssertEqual(cgImage.width, 40)
        XCTAssertEqual(cgImage.height, 40)
    }

    func test_downsampledImage_returnsNil_forUndecodableData() {
        XCTAssertNil(ImageCacheStore.downsampledImage(from: Data([0x00, 0x01, 0x02]), maxPixelSize: 600))
    }

    // MARK: - Cost accounting (NSCache totalCostLimit)

    /// Verifies the actual formula (`bytesPerRow * height`), not a
    /// hard-coded literal — ImageIO's decoded row layout isn't guaranteed to
    /// be exactly `width * 4`, so pinning to a computed literal would be
    /// fragile. A mutation that dropped the `bytesPerRow` factor (e.g.
    /// `width * height` alone, which silently ignores color-channel/row-
    /// padding size) would fail this for any image where `bytesPerRow !=
    /// width` — which is every real RGBA decode.
    func test_decodedByteCost_matchesBytesPerRowTimesHeight() throws {
        let data = TestImageFactory.makePNG(size: 100)
        let image = try XCTUnwrap(ImageCacheStore.downsampledImage(from: data, maxPixelSize: 1024))
        let cgImage = try XCTUnwrap(image.cgImage)

        let cost = ImageCacheStore.decodedByteCost(of: image)

        XCTAssertGreaterThan(cost, 0)
        XCTAssertEqual(cost, cgImage.bytesPerRow * cgImage.height)
    }

    func test_decodedByteCost_returnsZero_whenNoCGImageBacksTheInstance() {
        XCTAssertEqual(ImageCacheStore.decodedByteCost(of: PlatformImage()), 0)
    }

    /// Pinned to the literal derived byte value, not merely `> 0`. A `> 0`
    /// assertion is satisfied by `totalCostLimit = 1` — a catastrophic value
    /// that would evict nearly every insert immediately — so it cannot tell
    /// a sane limit from a broken one. `209_715_200` is
    /// `countLimit (50) * maxPixelSize (1024) * 4 bytes/pixel * maxPixelSize
    /// (1024)` — the derivation lives in `ImageCacheStore.init()`'s comment;
    /// this is the independently-computed literal, not a re-run of that same
    /// multiplication, so a mutation that drops a factor (e.g. forgets the
    /// bytes-per-pixel term, or sets the limit to some other small constant)
    /// fails this rather than trivially matching itself.
    func test_cache_totalCostLimit_isDerivedFromCountLimitTimesOneMaxSizeImage() {
        XCTAssertEqual(ImageCacheStore.shared.cache.totalCostLimit, 209_715_200)
    }

    // MARK: - Read path is bounded regardless of which writer touched the file

    /// `saveDataToDisk` (CarPlay) writes RAW, un-downsampled network
    /// bytes to the SAME on-disk key space `saveToDisk` uses — both resolve
    /// through `diskFileUrl(for:)`. If `loadFromDisk` ever decoded with a
    /// plain full-resolution `PlatformImage(data:)` again, a large image
    /// written through the raw-bytes path would still come back at full
    /// resolution here, landing the exact main-thread decode this task
    /// removes one call away. This is the regression test for that: it
    /// writes through the OTHER accessor and reads through this one.
    func test_loadFromDisk_boundsAnOversizedImage_writtenThroughTheRawDataPath() throws {
        let key = "imagecache-oversized-raw-\(UUID().uuidString)"
        keysToCleanUp.append(key)
        let large = TestImageFactory.makePNG(size: 3000)

        ImageCacheStore.shared.saveDataToDisk(large, key: key)
        let image = try XCTUnwrap(ImageCacheStore.shared.loadFromDisk(key: key))
        let cgImage = try XCTUnwrap(image.cgImage)

        XCTAssertLessThanOrEqual(cgImage.width, ImageCacheStore.maxPixelSize)
        XCTAssertLessThanOrEqual(cgImage.height, ImageCacheStore.maxPixelSize)
    }

    /// The ordinary round trip: an already-downsampled image saved via
    /// `saveToDisk` reads back through `loadFromDisk` at the same
    /// dimensions — bounding the read path must not clip a normal-sized
    /// image that was never oversized to begin with.
    func test_saveToDisk_thenLoadFromDisk_roundTripsAnOrdinarySizeUnclipped() throws {
        let key = "imagecache-roundtrip-\(UUID().uuidString)"
        keysToCleanUp.append(key)
        let data = TestImageFactory.makePNG(size: 50)
        let image = try XCTUnwrap(ImageCacheStore.downsampledImage(from: data, maxPixelSize: 1024))

        ImageCacheStore.shared.saveToDisk(image: image, key: key)
        let loaded = try XCTUnwrap(ImageCacheStore.shared.loadFromDisk(key: key))
        let cgImage = try XCTUnwrap(loaded.cgImage)

        XCTAssertEqual(cgImage.width, 50)
        XCTAssertEqual(cgImage.height, 50)
    }
}
