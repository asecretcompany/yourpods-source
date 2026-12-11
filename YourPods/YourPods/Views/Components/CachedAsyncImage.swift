import SwiftUI
#if canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
typealias PlatformImage = NSImage
#endif
import os

/// A drop-in replacement for `AsyncImage` that caches images in memory via `NSCache`.
///
/// SwiftUI's built-in `AsyncImage` has no persistent or reliable in-memory caching —
/// images can flicker or reload when scrolling, when sheets are dismissed, or when
/// view hierarchies rebuild. This wrapper uses a shared `NSCache` so identical URLs
/// only download once per app session.
///
/// Usage mirrors `AsyncImage`:
/// ```swift
/// CachedAsyncImage(url: URL(string: urlString)) { image in
///     image.resizable().aspectRatio(contentMode: .fill)
/// } placeholder: {
///     ProgressView()
/// }
/// ```
struct CachedAsyncImage<Content: View, Placeholder: View>: View {
    let url: URL?
    let content: (Image) -> Content
    let placeholder: () -> Placeholder

    @State private var loadedImage: PlatformImage?
    /// The url `loadedImage` was loaded for. The view outlives its url (the Now Playing row and the mini player keep
    /// one instance across episodes), so `body` shows `loadedImage` only while this matches `url`: a new url that is
    /// nil, fails or doesn't decode must not leave the previous episode's artwork up. See
    /// `CachedAsyncImageLoadGate.displayedImage`.
    @State private var loadedForUrl: URL?
    /// The url the most recent `loadImage()` invocation started for. `url`
    /// itself is a `let` on this (value-type) View — a struct instance whose
    /// `.task(id:)` is being torn down still has its OWN fixed `url`, so it
    /// can never observe that a newer url superseded it. This `@State`
    /// persists across the struct recreations SwiftUI does on every url
    /// change, so it's the one thing every in-flight `loadImage()` call can
    /// consult to find out whether it's still the latest. See
    /// `CachedAsyncImageLoadGate`.
    @State private var latestRequestedUrl: URL?

    init(
        url: URL?,
        @ViewBuilder content: @escaping (Image) -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.url = url
        self.content = content
        self.placeholder = placeholder
    }
    
    var body: some View {
        Group {
            if let image = displayedImage {
                #if canImport(UIKit)
                content(Image(uiImage: image))
                #elseif canImport(AppKit)
                content(Image(nsImage: image))
                #endif
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            await loadImage()
        }
    }
    
    /// The image for the current `url`, never one left over from a previous url. An in-memory cache hit shows at
    /// once on a url change, so cached artwork doesn't flash the placeholder; the lookup only runs on a mismatch.
    private var displayedImage: PlatformImage? {
        let cached = (loadedForUrl == url || url == nil) ? nil
            : url.flatMap { ImageCacheStore.shared.cache.object(forKey: $0.absoluteString as NSString) }
        return CachedAsyncImageLoadGate.displayedImage(
            loaded: loadedImage, loadedFor: loadedForUrl, currentUrl: url, cachedForCurrentUrl: cached)
    }

    /// `CachedAsyncImage` conforms to `View`, whose `body` requirement SwiftUI
    /// declares `@MainActor` — Swift infers the whole conforming type,
    /// including this method, onto the main actor from that. That is why the
    /// original version of this method could assign `loadedImage`/`isLoading`
    /// directly with no `await`: it was already running on the main actor.
    /// It's also the bug — every disk read, ImageIO decode, and JPEG
    /// re-encode below used to run inline on that same actor, once per row,
    /// on every in-memory cache miss (a 3000×3000 source is a ~36 MB
    /// decode). `Task.detached` (mirroring
    /// `CarPlayService.loadAndDownsampleArtwork`, the equivalent fix for
    /// CarPlay's artwork loader) is what actually leaves the main actor for
    /// that work; an un-detached `Task { }` here would just inherit this
    /// method's inferred MainActor isolation and block it exactly as before.
    /// The two `await MainActor.run { }` wrappers this replaced were already
    /// no-ops for the same reason — assigning state that's already on the
    /// actor you're on doesn't need a hop.
    ///
    /// **Cancellation:** `Task.detached` is
    /// correct for getting the decode off the main actor, but it is also the
    /// bug's other half — a detached task does not inherit `.task(id: url)`'s
    /// cancellation, so when `url` changes mid-fetch, SwiftUI cancels the
    /// *ambient* task (this method's own), not the detached disk/network work
    /// underneath it, which keeps running to completion regardless. `await
    /// someDetachedTask.value` does not itself observe that ambient
    /// cancellation either — it just waits. So every state write below is
    /// guarded by `CachedAsyncImageLoadGate.shouldApply`, checked *after*
    /// each `await` resumes: it compares the url this call started for
    /// against `latestRequestedUrl` (the one thing that reliably reflects
    /// "what the view currently wants" — `self.url` cannot, because this is a
    /// value-type View and an old call's `self.url` is fixed forever to the
    /// url it was created with) and also checks `Task.isCancelled`, which
    /// *does* correctly reflect this ambient task's own cancellation once
    /// resumed. This closes two failure modes: (a) a stale fetch overwriting
    /// newer artwork that already landed, and (b) the old `isLoading` bool
    /// being shared across *different* urls, which made a brand-new url's
    /// load bail out at `guard !isLoading` until the abandoned fetch
    /// finished — removed outright below, since `.task(id:)` already
    /// prevents re-entrant calls for the *same* url and a per-url dedupe
    /// gate was never the point.
    private func loadImage() async {
        guard let url, !url.absoluteString.isEmpty else { return }

        let requestedUrl = url
        latestRequestedUrl = requestedUrl

        func shouldApply() -> Bool {
            CachedAsyncImageLoadGate.shouldApply(
                requestedUrl: requestedUrl,
                latestRequestedUrl: latestRequestedUrl,
                isCancelled: Task.isCancelled)
        }

        let keyString = url.absoluteString
        let key = keyString as NSString

        // 1. Check in-memory cache first (fastest). A `NSCache` lookup is a
        // cheap pointer read, not the blocking work this task exists to move
        // — no need to leave the main actor for it.
        if let cached = ImageCacheStore.shared.cache.object(forKey: key) {
            guard shouldApply() else { return }
            loadedImage = cached
            loadedForUrl = requestedUrl
            return
        }

        // 2. Check disk cache (survives app restarts and memory pressure),
        // off the main actor: `loadFromDisk` does real file IO and an ImageIO
        // decode, bounded to `ImageCacheStore.maxPixelSize` regardless of
        // whether the file on disk was written by `saveToDisk` (already
        // downsampled below) or by CarPlay's `saveDataToDisk` (raw,
        // un-downsampled network bytes — see that method's doc comment: the
        // two share one key→file mapping).
        let diskLoadTask = Task.detached {
            ImageCacheStore.shared.loadFromDisk(key: keyString)
        }
        let diskCached = await diskLoadTask.value
        guard shouldApply() else { return }
        if let diskCached {
            // Promote back into NSCache for fast subsequent access, with a
            // real byte cost so `totalCostLimit` can weigh it.
            ImageCacheStore.shared.cache.setObject(
                diskCached, forKey: key,
                cost: ImageCacheStore.decodedByteCost(of: diskCached))
            loadedImage = diskCached
            loadedForUrl = requestedUrl
            return
        }

        // 3. Fetch from network, off the main actor. The download, the
        // ImageIO downsample, and the disk write all happen inside the
        // detached task — `ImageCacheStore.downsampledImage` decodes straight
        // to a bounded bitmap via ImageIO's own thumbnail decoder, so the
        // full-resolution source is never fully decoded at all (mirrors
        // `ChapterArtworkStore.store()`'s "downsample before caching").
        let networkFetchTask = Task.detached {
            () -> PlatformImage? in
            do {
                var uaRequest = URLRequest(url: url)
                uaRequest.applyYourPodsUserAgent()
                let (data, _) = try await URLSession.shared.data(for: uaRequest)
                guard let image = ImageCacheStore.downsampledImage(
                    from: data, maxPixelSize: ImageCacheStore.maxPixelSize
                ) else {
                    ImageCacheStore.logger.debug("Failed to decode image from: \(url.absoluteString)")
                    return nil
                }
                ImageCacheStore.shared.saveToDisk(image: image, key: keyString)
                return image
            } catch {
                ImageCacheStore.logger.debug("Image download failed for \(url.absoluteString): \(error.localizedDescription)")
                return nil
            }
        }
        let fetchedImage = await networkFetchTask.value

        guard shouldApply() else { return }
        guard let fetchedImage else { return }

        // Store in memory, with cost — disk write already happened above,
        // off the main actor.
        ImageCacheStore.shared.cache.setObject(
            fetchedImage, forKey: key,
            cost: ImageCacheStore.decodedByteCost(of: fetchedImage))
        loadedImage = fetchedImage
        loadedForUrl = requestedUrl
    }
}

// MARK: - Cancellation-safety decision

/// Pure decision logic for `CachedAsyncImage.loadImage()`'s cancellation
/// guard, extracted so it's independently unit-testable — everything else
/// about a `Task.detached` fetch's timing depends on real async scheduling,
/// but "should this completed load still be applied" does not.
///
/// A load should be applied only when both hold: no newer url has become the
/// view's current request (`latestRequestedUrl == requestedUrl`), and this
/// call's own ambient task was never cancelled. Either failing means a stale
/// fetch — for a url the view has since moved on from — is about to write
/// state nobody asked for anymore.
enum CachedAsyncImageLoadGate {
    static func shouldApply(requestedUrl: URL, latestRequestedUrl: URL?, isCancelled: Bool) -> Bool {
        !isCancelled && latestRequestedUrl == requestedUrl
    }

    /// What `CachedAsyncImage` shows: the loaded image only when it was loaded for the current url, else the
    /// in-memory cache's image for the current url, else nothing (the placeholder). Never an image for another url.
    static func displayedImage<Image>(loaded: Image?, loadedFor: URL?, currentUrl: URL?,
                                      cachedForCurrentUrl: Image?) -> Image? {
        guard let currentUrl else { return nil }
        if let loaded, loadedFor == currentUrl { return loaded }
        return cachedForCurrentUrl
    }
}

// MARK: - Phase-based initializer (AsyncImage compatibility)

extension CachedAsyncImage where Placeholder == EmptyView {
    init(
        url: URL?,
        @ViewBuilder content: @escaping (Image) -> Content
    ) {
        self.init(url: url, content: content) {
            EmptyView()
        }
    }
}

// MARK: - Shared Image Cache

/// Singleton holding the shared `NSCache` for artwork images.
/// Separate from `CachedAsyncImage` so CarPlay or other subsystems can
/// also access the cache if needed.
// Concurrency-safety: every stored property is a `let`: `cache` (NSCache, documented as safe for
// concurrent use) and `diskCacheDirectory` (a URL). Disk access uses FileManager with atomic
// writes and `try?` reads, so a race between callers is a cache miss, never corrupt state.
final class ImageCacheStore: @unchecked Sendable {
    static let shared = ImageCacheStore()
    static let logger = Logger(subsystem: "com.yourpods", category: "imageCache")
    
    let cache: NSCache<NSString, PlatformImage>
    
    /// Disk cache directory: Caches/ImageCache/
    /// iOS automatically manages Caches/ under storage pressure.
    private let diskCacheDirectory: URL
    
    /// Maximum disk cache size in bytes (100 MB)
    private static let maxDiskCacheBytes: UInt64 = 100 * 1024 * 1024

    /// Upper bound (longest side, in pixels) for every image this store ever
    /// hands back — from `loadFromDisk`, `downsampledImage`, and therefore
    /// everything `CachedAsyncImage` displays. Derived from the largest real
    /// on-screen consumer: `PlayerView.episodeArtwork` renders at
    /// `.frame(maxWidth: 300, maxHeight: 300)` (`PlayerView.swift`), which is
    /// 900 px on a 3x device — the next-largest consumer,
    /// `PodcastDetailView`'s header artwork, is 100 pt. 1024 is a round
    /// number a little above that 900 px floor, matching
    /// `ChapterArtworkStore.maxPixelSize` (900) with headroom rather than
    /// landing just under it. Never lower this without checking every
    /// `CachedAsyncImage` call site's frame size first — this bounds the
    /// entire shared cache, not one call site.
    static let maxPixelSize = 1024

    private init() {
        cache = NSCache()
        // Limit: ~50 images in memory (auto-evicted under memory pressure)
        cache.countLimit = 50
        // A decoded `maxPixelSize`×`maxPixelSize` RGBA bitmap is
        // maxPixelSize * 4 bytes/row * maxPixelSize rows — at 1024, exactly
        // 4 MB. `countLimit` alone (added before this task) let a
        // worst-case cache of 50 full-res images grow unbounded in bytes;
        // this multiplies the same 50-entry ceiling by that per-image
        // worst case (~200 MB) so `NSCache` can also evict by size — via the
        // `cost:` every `setObject` call below now passes — rather than
        // solely by entry count. Both limits stay in effect; this is a
        // second, independent backstop, not a replacement for `countLimit`.
        cache.totalCostLimit = 50 * Self.maxPixelSize * 4 * Self.maxPixelSize

        // Create disk cache directory
        diskCacheDirectory = URL.cachesDirectory.appendingPathComponent("ImageCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskCacheDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Downsampling

    /// Decode `data` bounded to `maxPixelSize` on its longest side via
    /// ImageIO (`WatchArtworkDownsampler`), returning a `PlatformImage` built
    /// from the resulting `CGImage` at `scale: 1` — so `.size` reads in
    /// pixels, matching what callers here need to reason about (mirrors
    /// `ChapterArtworkStore.store()`'s inline construction of the same
    /// shape). Returns nil when `data` isn't decodable image data. This is
    /// ImageIO's own bounded thumbnail decode, not a full decode-then-shrink
    /// — a 3000×3000 source is never resident in memory at full resolution
    /// on the way to a 1024 px result. `nonisolated` so it's callable
    /// directly from inside a `Task.detached` closure (see
    /// `CachedAsyncImage.loadImage()`) without an implicit actor hop; this
    /// class has no actor annotation of its own, so this is documentation of
    /// intent more than a required keyword.
    nonisolated static func downsampledImage(from data: Data, maxPixelSize: Int) -> PlatformImage? {
        guard let cgImage = WatchArtworkDownsampler.downsample(data: data, maxPixelSize: maxPixelSize) else {
            return nil
        }
        return makeImage(from: cgImage)
    }

    /// Decoded byte footprint of `image`'s backing `CGImage`. The single
    /// `bytesPerRow * height` formula for this cache: every writer into this
    /// cache passes its `cost:` through here (`CachedAsyncImage`,
    /// `ChapterArtworkStore`, `AudioManager`'s Now Playing artwork load and
    /// `WidgetArtworkPipeline`'s cache seeding), and every one of them inserts
    /// an ImageIO-bounded decode, never a full-resolution `UIImage(data:)`, so
    /// `totalCostLimit` weighs what is actually resident. An entry inserted at
    /// the default cost 0 can never be evicted by size.
    ///
    /// A nil `cgImage` (never expected for an image this store just built or
    /// just loaded) falls back to 0 — the pre-cost behavior, never a crash.
    static func decodedByteCost(of image: PlatformImage) -> Int {
        #if canImport(UIKit)
        guard let cg = image.cgImage else { return 0 }
        #elseif canImport(AppKit)
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return 0 }
        #endif
        return cg.bytesPerRow * cg.height
    }

    /// Cross-platform `CGImage` → `PlatformImage` wrap at `scale: 1`.
    private static func makeImage(from cgImage: CGImage) -> PlatformImage {
        #if canImport(UIKit)
        return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
        #elseif canImport(AppKit)
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #endif
    }

    // MARK: - Disk Cache
    
    /// Save an image to the disk cache as JPEG data.
    func saveToDisk(image: PlatformImage, key: String) {
        let fileUrl = diskFileUrl(for: key)
        #if canImport(UIKit)
        guard let data = image.jpegData(compressionQuality: 0.85) else {
            Self.logger.debug("Failed to encode image for disk cache: \(key)")
            return
        }
        #elseif canImport(AppKit)
        guard let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else {
            Self.logger.debug("Failed to encode image for disk cache: \(key)")
            return
        }
        #endif
        
        do {
            try data.write(to: fileUrl, options: .atomic)
        } catch {
            Self.logger.debug("Failed to write image to disk cache: \(error.localizedDescription)")
        }
    }
    
    /// Load an image from the disk cache.
    /// - Parameter maxAgeHours: Maximum age in hours before the cached image is considered stale.
    ///   When nil, images are loaded regardless of age (offline-friendly).
    ///   When 0, images are always considered stale (force refresh).
    ///
    /// Decodes via `downsampledImage(from:maxPixelSize:)`, bounded to
    /// `maxPixelSize`, rather than a full-resolution `PlatformImage(data:)`
    /// decode. This matters because this file and `saveDataToDisk` share one
    /// key→file mapping (`diskFileUrl(for:)`): `saveToDisk` below always
    /// writes an already-downsampled image, but `saveDataToDisk` (CarPlay)
    /// writes raw, un-downsampled network bytes to the same path. A
    /// full decode here would happily return whatever resolution the last
    /// writer left on disk — including a 3000×3000 source CarPlay cached —
    /// which would land the exact main-thread decode this task removes, just
    /// one call away. Bounding the decode here, unconditionally, is the
    /// actual enforcement point: it holds regardless of which write path
    /// touched the file last.
    func loadFromDisk(key: String, maxAgeHours: Int? = nil) -> PlatformImage? {
        let fileUrl = diskFileUrl(for: key)

        guard FileManager.default.fileExists(atPath: fileUrl.path) else { return nil }

        // Check TTL if specified
        if let maxAge = maxAgeHours {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileUrl.path),
                  let modDate = attrs[.modificationDate] as? Date else {
                return nil
            }
            let ageHours = Date().timeIntervalSince(modDate) / 3600
            if ageHours > Double(maxAge) {
                return nil // Stale — caller should re-fetch from network
            }
        }

        guard let data = try? Data(contentsOf: fileUrl),
              let image = Self.downsampledImage(from: data, maxPixelSize: Self.maxPixelSize) else {
            return nil
        }

        // Touch the file to update modification date (LRU tracking)
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: fileUrl.path
        )
        
        return image
    }

    /// Raw on-disk cache bytes for `key`, without decoding to a `PlatformImage`.
    /// `loadFromDisk` above now bounds its own decode to `maxPixelSize`
    /// rather than fully decoding — but it still decodes to
    /// `maxPixelSize` (1024, the phone UI's own ceiling), which is still
    /// wasteful for a caller (CarPlay) that only ever wants a much smaller
    /// (88 px) ImageIO thumbnail: decoding at 1024 px first and shrinking
    /// again afterward pays a larger peak-memory cost than decoding straight
    /// to the target size (the widget-artwork-OOM crash class writ small).
    /// This lets such a caller run its own bounded
    /// `CGImageSourceCreateThumbnailAtIndex` decode directly against the
    /// bytes, at whatever size it actually needs. Touches the file's
    /// modification date like `loadFromDisk` does, so LRU trimming still
    /// sees this as a live entry.
    func loadDataFromDisk(key: String) -> Data? {
        let fileUrl = diskFileUrl(for: key)
        guard FileManager.default.fileExists(atPath: fileUrl.path),
              let data = try? Data(contentsOf: fileUrl) else {
            return nil
        }
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: fileUrl.path
        )
        return data
    }

    /// Write already-encoded image bytes (e.g. a network response) straight to
    /// the disk cache, bypassing `saveToDisk(image:key:)`'s decode/re-encode.
    /// Lets a caller that only needs a bounded ImageIO thumbnail (never a
    /// full-resolution `PlatformImage`) still warm the shared disk cache for
    /// other subsystems — e.g. the phone UI's `CachedAsyncImage` benefits from
    /// artwork CarPlay fetched first, without CarPlay paying for a full-res
    /// decode it doesn't need.
    func saveDataToDisk(_ data: Data, key: String) {
        let fileUrl = diskFileUrl(for: key)
        do {
            try data.write(to: fileUrl, options: .atomic)
        } catch {
            Self.logger.debug("Failed to write raw image data to disk cache: \(error.localizedDescription)")
        }
    }

    /// Remove an image from the disk cache.
    func removeFromDisk(key: String) {
        let fileUrl = diskFileUrl(for: key)
        try? FileManager.default.removeItem(at: fileUrl)
    }
    
    /// Evict oldest files when disk cache exceeds the size limit.
    /// Called periodically (e.g., on app foreground) to prevent unbounded growth.
    func trimDiskCacheIfNeeded() {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: diskCacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else { return }
        
        // Calculate total size
        var totalSize: UInt64 = 0
        var fileInfos: [(url: URL, size: UInt64, modDate: Date)] = []
        
        for fileUrl in contents {
            guard let values = try? fileUrl.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize,
                  let modDate = values.contentModificationDate else { continue }
            totalSize += UInt64(size)
            fileInfos.append((url: fileUrl, size: UInt64(size), modDate: modDate))
        }
        
        guard totalSize > Self.maxDiskCacheBytes else { return }
        
        // Sort by modification date (oldest first) for LRU eviction
        fileInfos.sort { $0.modDate < $1.modDate }
        
        var bytesToRemove = totalSize - Self.maxDiskCacheBytes
        for info in fileInfos where bytesToRemove > 0 {
            try? fm.removeItem(at: info.url)
            bytesToRemove -= min(bytesToRemove, info.size)
        }
        
        Self.logger.info("Disk cache trimmed: removed \(totalSize - bytesToRemove) bytes")
    }
    
    // MARK: - Private
    
    /// Map a URL string to a fixed-length filename using SHA256.
    private func diskFileUrl(for key: String) -> URL {
        let hash = key.data(using: .utf8)
            .map { data in
                var hasher = CryptoHasher()
                hasher.update(data: data)
                return hasher.finalize()
            } ?? key
        return diskCacheDirectory.appendingPathComponent("\(hash).jpg")
    }
}

/// Simple SHA256-like hash using built-in CommonCrypto.
/// Produces a hex string suitable for filenames.
private struct CryptoHasher {
    private var bytes = Data()
    
    mutating func update(data: Data) {
        bytes.append(data)
    }
    
    func finalize() -> String {
        // Use a simple deterministic hash for filename safety
        var hash: UInt64 = 5381
        for byte in bytes {
            hash = ((hash << 5) &+ hash) &+ UInt64(byte)
        }
        return String(format: "%016llx", hash)
    }
}
