import XCTest
import UIKit
@testable import YourPods

/// The text colours the map leaves to the system (chapter ticks and lane numbers are `Color.secondary`, the
/// playhead is `Color.primary`), resolved in the four appearances and laid over the lane and card fills the
/// map paints. The held floor is 3:1 for the small secondary text, as on the web.
/// iOS only: it reads `UIColor`. The Mac twin is `MacUltraEpisodeMapColourTests`.
final class UltraEpisodeMapSystemColourTests: XCTestCase {

    private typealias Palette = UltraEpisodeMapPalette

    private struct Appearance {
        let name: String
        let dark: Bool
        let style: UIUserInterfaceStyle
        let contrast: UIAccessibilityContrast
    }

    private let appearances = [
        Appearance(name: "light, normal", dark: false, style: .light, contrast: .normal),
        Appearance(name: "light, high", dark: false, style: .light, contrast: .high),
        Appearance(name: "dark, normal", dark: true, style: .dark, contrast: .normal),
        Appearance(name: "dark, high", dark: true, style: .dark, contrast: .high),
    ]

    /// `color` resolved under `appearance`, as sRGB bytes plus its alpha.
    private func resolve(_ color: UIColor, _ appearance: Appearance) -> (rgb: UInt32, alpha: Double)? {
        let traits = UITraitCollection { mutable in
            mutable.userInterfaceStyle = appearance.style
            mutable.accessibilityContrast = appearance.contrast
        }
        let resolved = color.resolvedColor(with: traits)
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let converted = resolved.cgColor.converted(to: srgb, intent: .defaultIntent, options: nil),
              let c = converted.components, c.count >= 4 else { return nil }
        func byte(_ v: CGFloat) -> UInt32 { UInt32((min(max(v, 0), 1) * 255).rounded()) }
        return ((byte(c[0]) << 16) | (byte(c[1]) << 8) | byte(c[2]), Double(c[3]))
    }

    /// The colour's contrast ratio over `background`, after the alpha is composited onto it.
    private func ratio(_ color: UIColor, _ appearance: Appearance, over background: UInt32) -> Double? {
        guard let resolved = resolve(color, appearance) else { return nil }
        let flat = Palette.composite(resolved.rgb, alpha: resolved.alpha, over: background)
        return Palette.contrastRatio(flat, background)
    }

    func test_secondaryLabel_isAtLeast3To1_onTheLaneAndTheCard_inFourAppearances() {
        for appearance in appearances {
            for (surface, fill) in [("lane", Palette.lane(dark: appearance.dark)), ("card", Palette.card(dark: appearance.dark))] {
                guard let got = ratio(.secondaryLabel, appearance, over: fill) else {
                    XCTFail("secondaryLabel did not resolve in \(appearance.name)"); continue
                }
                XCTAssertGreaterThanOrEqual(got, 3, "secondaryLabel on the \(surface), \(appearance.name): \(got)")
            }
        }
    }

    func test_label_isAtLeast3To1_onTheLane_inFourAppearances() {
        for appearance in appearances {
            guard let got = ratio(.label, appearance, over: Palette.lane(dark: appearance.dark)) else {
                XCTFail("label did not resolve in \(appearance.name)"); continue
            }
            XCTAssertGreaterThanOrEqual(got, 3, "label on the lane, \(appearance.name): \(got)")
        }
    }

    func test_theTrait_changesTheResolvedColour() {
        // Without this, a resolver that ignored its traits would pass every row above on one appearance.
        guard let light = resolve(.label, appearances[0]), let dark = resolve(.label, appearances[2]) else {
            return XCTFail("label did not resolve")
        }
        XCTAssertNotEqual(light.rgb, dark.rgb)
    }
}
