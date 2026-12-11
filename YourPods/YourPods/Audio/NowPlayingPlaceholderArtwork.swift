// YourPods/YourPods/Audio/NowPlayingPlaceholderArtwork.swift
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The Now Playing artwork shown while an episode's own art is missing or still loading: a mic
/// on a tinted square, at full-screen size. It mirrors CarPlayService's list
/// placeholder, so CarPlay never shows the system's grey music note, and a cold cache never
/// leaves the Mac with a blank tile. Drawn once and eagerly, because the system may ask
/// `MPMediaItemArtwork` for it on any thread.
@MainActor
enum NowPlayingPlaceholderArtwork {
    static let side: CGFloat = 600

    #if os(iOS)
    static let image: UIImage = {
        let size = CGSize(width: side, height: side)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            UIColor.secondarySystemBackground.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let iconConfig = UIImage.SymbolConfiguration(pointSize: 240, weight: .medium)
            if let icon = UIImage(systemName: "mic.fill", withConfiguration: iconConfig) {
                let origin = CGPoint(x: (size.width - icon.size.width) / 2,
                                     y: (size.height - icon.size.height) / 2)
                icon.withTintColor(.tertiaryLabel, renderingMode: .alwaysOriginal)
                    .draw(at: origin)
            }
        }
    }()
    #else
    static let image: NSImage = {
        let size = NSSize(width: side, height: side)
        let image = NSImage(size: size)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(side), pixelsHigh: Int(side),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return image }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.controlBackgroundColor.setFill()
        NSRect(origin: .zero, size: size).fill()
        let config = NSImage.SymbolConfiguration(pointSize: 240, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.tertiaryLabelColor]))
        if let icon = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(config) {
            let origin = NSPoint(x: (size.width - icon.size.width) / 2,
                                 y: (size.height - icon.size.height) / 2)
            icon.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
        }
        NSGraphicsContext.restoreGraphicsState()
        image.addRepresentation(bitmap)
        return image
    }()
    #endif
}
