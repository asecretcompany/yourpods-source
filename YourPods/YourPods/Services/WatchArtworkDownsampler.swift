import Foundation
import ImageIO
import CoreGraphics

/// Which Now Playing artwork to show and fetch for an episode.
enum WatchNowPlayingArtworkPlan {
    struct Plan: Equatable {
        /// Show the already-decoded artwork right away.
        let useCached: Bool
        /// Try these in order; the first that loads replaces what's shown.
        let fetch: [URL]
    }

    /// - Parameters:
    ///   - candidates: the episode's artwork, best first.
    ///   - cachedURL: where the artwork already decoded for Now Playing came from.
    ///     It survives an auto-advance, and the next episode of the same show
    ///     usually has the same artwork, so reusing it is the common case.
    ///   - failedURLs: artwork that would not load earlier this session. A
    ///     dead URL is otherwise requested again on every play and every
    ///     auto-advance, since the cache only records successes.
    static func plan(candidates: [URL], cachedURL: URL?, failedURLs: Set<URL> = []) -> Plan {
        guard let cachedURL, let index = candidates.firstIndex(of: cachedURL) else {
            return Plan(useCached: false, fetch: candidates.filter { !failedURLs.contains($0) })
        }
        // Show the cached art now; only something better is worth fetching.
        return Plan(useCached: true, fetch: candidates[..<index].filter { !failedURLs.contains($0) })
    }
}

/// ImageIO thumbnail decoding with bounded memory — full-resolution UIImage(data:)
/// decodes of podcast covers are the widget-extension OOM crash class; the watch
/// app has the same constraint. Mirrors WidgetArtworkLoader (iOS).
enum WatchArtworkDownsampler {
    static func downsample(data: Data, maxPixelSize: Int) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions)
    }
}
