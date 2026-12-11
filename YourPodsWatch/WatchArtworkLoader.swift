import Foundation
import UIKit
import os

/// Fetches and decodes artwork for the watch at a bounded pixel size.
///
/// Every artwork read on the watch goes through here — the Now Playing slot
/// and the SwiftUI views alike — because a full-resolution decode of a
/// 3000px cover (`UIImage(data:)`, or `AsyncImage`, which offers no size
/// control) is the widget-extension OOM crash class, and the watch app has
/// the same memory constraint. Decoding is ImageIO thumbnailing
/// (`WatchArtworkDownsampler`), the request carries the app's User-Agent
/// like every other fetch, and decoded thumbnails sit in a small bounded
/// cache so a list row scrolled back into view doesn't decode again.
enum WatchArtworkLoader {
    private static let logger = Logger(subsystem: "com.yourpods", category: "WatchArtwork")

    /// Decoded thumbnails keyed by pixel size and URL. `countLimit` bounds
    /// the resident set: 40 × 256² × 4 bytes ≈ 10 MB in the worst case.
    // Concurrency-safety: NSCache is documented thread-safe, and this reference is
    // never reassigned.
    nonisolated(unsafe) private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 40
        return cache
    }()

    /// The first candidate that loads, best first; nil once none has, or
    /// when the task was cancelled.
    static func firstImage(from urls: [URL], maxPixelSize: Int) async -> UIImage? {
        for url in urls {
            guard !Task.isCancelled else { return nil }
            if let image = await load(from: url, maxPixelSize: maxPixelSize) { return image }
        }
        return nil
    }

    /// Fetch and decode one URL; nil if it won't load. A cancelled load also
    /// returns nil, so a caller that records failures checks `Task.isCancelled`
    /// first.
    static func load(from url: URL, maxPixelSize: Int) async -> UIImage? {
        let key = "\(maxPixelSize)|\(url.absoluteString)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        do {
            var request = URLRequest(url: url)
            request.applyYourPodsUserAgent()
            let (data, _) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled else { return nil }
            guard let cg = WatchArtworkDownsampler.downsample(data: data, maxPixelSize: maxPixelSize) else {
                logger.debug("Artwork downsample returned nil for \(url.absoluteString)")
                return nil
            }
            let image = UIImage(cgImage: cg)
            cache.setObject(image, forKey: key)
            return image
        } catch {
            if !Task.isCancelled {
                logger.debug("Failed to load artwork \(url.absoluteString): \(error.localizedDescription)")
            }
            return nil
        }
    }
}
