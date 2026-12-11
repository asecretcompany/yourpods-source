import XCTest
import AppKit
@testable import YourPods

/// The text colours the map leaves to the system (chapter ticks and lane numbers are `Color.secondary`, the
/// playhead is `Color.primary`), resolved through AppKit in the four appearances and laid over the lane and
/// card fills the map paints. The held floor is 3:1 for the small secondary text, as on
/// the web. This runs inside the real Mac app and reads colours only: it names no writer.
final class MacUltraEpisodeMapColourTests: XCTestCase {

    private typealias Palette = UltraEpisodeMapPalette

    private struct Appearance {
        let label: String
        let dark: Bool
        let name: NSAppearance.Name
    }

    private let appearances = [
        Appearance(label: "aqua", dark: false, name: .aqua),
        Appearance(label: "high-contrast aqua", dark: false, name: .accessibilityHighContrastAqua),
        Appearance(label: "darkAqua", dark: true, name: .darkAqua),
        Appearance(label: "high-contrast darkAqua", dark: true, name: .accessibilityHighContrastDarkAqua),
    ]

    /// `color` resolved under `appearance`, as sRGB bytes plus its alpha.
    private func resolve(_ color: NSColor, _ appearance: Appearance) -> (rgb: UInt32, alpha: Double)? {
        guard let named = NSAppearance(named: appearance.name) else { return nil }
        var result: (rgb: UInt32, alpha: Double)?
        named.performAsCurrentDrawingAppearance {
            guard let srgb = color.usingColorSpace(.sRGB) else { return }
            func byte(_ v: CGFloat) -> UInt32 { UInt32((min(max(v, 0), 1) * 255).rounded()) }
            result = ((byte(srgb.redComponent) << 16) | (byte(srgb.greenComponent) << 8) | byte(srgb.blueComponent),
                      Double(srgb.alphaComponent))
        }
        return result
    }

    /// The colour's contrast ratio over `background`, after the alpha is composited onto it.
    private func ratio(_ color: NSColor, _ appearance: Appearance, over background: UInt32) -> Double? {
        guard let resolved = resolve(color, appearance) else { return nil }
        let flat = Palette.composite(resolved.rgb, alpha: resolved.alpha, over: background)
        return Palette.contrastRatio(flat, background)
    }

    func test_secondaryLabelColor_isAtLeast3To1_onTheLaneAndTheCard_inFourAppearances() {
        for appearance in appearances {
            for (surface, fill) in [("lane", Palette.lane(dark: appearance.dark)), ("card", Palette.card(dark: appearance.dark))] {
                guard let got = ratio(.secondaryLabelColor, appearance, over: fill) else {
                    XCTFail("secondaryLabelColor did not resolve under \(appearance.label)"); continue
                }
                XCTAssertGreaterThanOrEqual(got, 3, "secondaryLabelColor on the \(surface), \(appearance.label): \(got)")
            }
        }
    }

    func test_labelColor_isAtLeast3To1_onTheLane_inFourAppearances() {
        for appearance in appearances {
            guard let got = ratio(.labelColor, appearance, over: Palette.lane(dark: appearance.dark)) else {
                XCTFail("labelColor did not resolve under \(appearance.label)"); continue
            }
            XCTAssertGreaterThanOrEqual(got, 3, "labelColor on the lane, \(appearance.label): \(got)")
        }
    }

    func test_theAppearance_changesTheResolvedColour() {
        // Without this, a resolver that ignored its appearance would pass every row above on one appearance.
        guard let light = resolve(.labelColor, appearances[0]), let dark = resolve(.labelColor, appearances[2]) else {
            return XCTFail("labelColor did not resolve")
        }
        XCTAssertNotEqual(light.rgb, dark.rgb)
    }
}
