import XCTest
import SwiftUI
@testable import YourPods

/// Unit tests for the pure glass-style resolution logic extracted from
/// `YourPodsGlassModifier` / `YourPodsGlassFillModifier`.
///
/// This locks the exact decision precedence (Reduce Transparency / Increase
/// Contrast / user Glass Style / OS availability) plus the per-role legibility
/// escalation, with no SwiftUI host required. It is the regression guard for
/// the "tint vs non-tinted" accessibility behavior (glass environment-trap follow-up).
///
/// The cases that pass `followsSystemTint: false` are the iOS 26 rules. On iOS 27
/// Apple's Liquid Glass slider owns translucency, and those rules live in the
/// `followsSystemTint` sections at the bottom.
final class GlassStyleResolutionTests: XCTestCase {

    // MARK: - Reduce Transparency wins over everything (highest priority)

    func test_reduceTransparency_forcesClassicMaterial_regardlessOfAppearance() {
        for appearance in GlassAppearance.allCases {
            let style = resolveGlassStyle(
                appearance: appearance,
                reduceTransparency: true,
                contrast: .increased,
                isOS26Available: true,
                followsSystemTint: false,
                role: .card
            )
            XCTAssertEqual(style, .classicMaterial,
                           "Reduce Transparency must force opaque material for \(appearance)")
        }
    }

    // MARK: - Classic user setting

    func test_classicAppearance_resolvesToClassicMaterial() {
        let style = resolveGlassStyle(
            appearance: .classic, reduceTransparency: false,
            contrast: .standard, isOS26Available: true, followsSystemTint: false, role: .card
        )
        XCTAssertEqual(style, .classicMaterial)
    }

    // MARK: - OS availability fallback

    func test_preOS26_resolvesToClassicMaterial_evenWhenGlassRequested() {
        let style = resolveGlassStyle(
            appearance: .regular, reduceTransparency: false,
            contrast: .standard, isOS26Available: false, followsSystemTint: false, role: .card
        )
        XCTAssertEqual(style, .classicMaterial)
    }

    // MARK: - High contrast (system Increase Contrast OR user High Contrast Glass)

    func test_increaseContrast_resolvesToHighContrastGlass() {
        let style = resolveGlassStyle(
            appearance: .regular, reduceTransparency: false,
            contrast: .increased, isOS26Available: true, followsSystemTint: false, role: .card
        )
        XCTAssertEqual(style, .highContrastGlass)
    }

    func test_highContrastAppearance_resolvesToHighContrastGlass() {
        let style = resolveGlassStyle(
            appearance: .highContrast, reduceTransparency: false,
            contrast: .standard, isOS26Available: true, followsSystemTint: false, role: .card
        )
        XCTAssertEqual(style, .highContrastGlass)
    }

    // MARK: - Standard glass variants

    func test_clearAppearance_contentRole_resolvesToClearGlass() {
        let style = resolveGlassStyle(
            appearance: .clear, reduceTransparency: false,
            contrast: .standard, isOS26Available: true, followsSystemTint: false, role: .card
        )
        XCTAssertEqual(style, .clearGlass)
    }

    func test_regularAppearance_resolvesToRegularGlass() {
        let style = resolveGlassStyle(
            appearance: .regular, reduceTransparency: false,
            contrast: .standard, isOS26Available: true, followsSystemTint: false, role: .card
        )
        XCTAssertEqual(style, .regularGlass)
    }

    // MARK: - Per-role legibility escalation (over-artwork surfaces)

    func test_clearAppearance_playerRole_escalatesToRegularGlass() {
        let style = resolveGlassStyle(
            appearance: .clear, reduceTransparency: false,
            contrast: .standard, isOS26Available: true, followsSystemTint: false, role: .player
        )
        XCTAssertEqual(style, .regularGlass,
                       "Player surfaces sit over artwork — clear glass must escalate to regular for legibility")
    }

    func test_clearAppearance_floatingChromeRole_escalatesToRegularGlass() {
        let style = resolveGlassStyle(
            appearance: .clear, reduceTransparency: false,
            contrast: .standard, isOS26Available: true, followsSystemTint: false, role: .floatingChrome
        )
        XCTAssertEqual(style, .regularGlass)
    }

    func test_clearAppearance_controlAndOverlayRoles_stayClearGlass() {
        for role in [GlassRole.control, .overlay, .card] {
            let style = resolveGlassStyle(
                appearance: .clear, reduceTransparency: false,
                contrast: .standard, isOS26Available: true, followsSystemTint: false, role: role
            )
            XCTAssertEqual(style, .clearGlass,
                           "\(role) is not over artwork — clear glass should be preserved")
        }
    }

    func test_perRoleEscalation_doesNotOverrideHighContrast() {
        let style = resolveGlassStyle(
            appearance: .highContrast, reduceTransparency: false,
            contrast: .standard, isOS26Available: true, followsSystemTint: false, role: .player
        )
        XCTAssertEqual(style, .highContrastGlass)
    }

    // MARK: - Precedence ordering

    func test_reduceTransparency_winsOver_clear() {
        let style = resolveGlassStyle(
            appearance: .clear, reduceTransparency: true,
            contrast: .standard, isOS26Available: true, followsSystemTint: false, role: .player
        )
        XCTAssertEqual(style, .classicMaterial)
    }

    func test_reduceTransparency_winsOver_increaseContrast() {
        let style = resolveGlassStyle(
            appearance: .regular, reduceTransparency: true,
            contrast: .increased, isOS26Available: true, followsSystemTint: false, role: .card
        )
        XCTAssertEqual(style, .classicMaterial)
    }

    func test_increaseContrast_winsOver_clear() {
        let style = resolveGlassStyle(
            appearance: .clear, reduceTransparency: false,
            contrast: .increased, isOS26Available: true, followsSystemTint: false, role: .card
        )
        XCTAssertEqual(style, .highContrastGlass)
    }

    // MARK: - followsSystemTint (iOS 27): Clear renders as Glass

    func test_followsSystemTint_clearAppearance_resolvesToRegularGlass_forEveryRole() {
        for role in [GlassRole.floatingChrome, .player, .card, .control, .overlay] {
            let style = resolveGlassStyle(
                appearance: .clear, reduceTransparency: false,
                contrast: .standard, isOS26Available: true, followsSystemTint: true, role: role
            )
            XCTAssertEqual(style, .regularGlass,
                           "Apple's slider owns translucency on iOS 27, so Clear must render as Glass for \(role)")
        }
    }

    func test_followsSystemTint_keepsEveryOtherDecision() {
        let cases: [(appearance: GlassAppearance, reduceTransparency: Bool, contrast: ColorSchemeContrast,
                     isOS26Available: Bool, expected: ResolvedGlassStyle)] = [
            (.clear, true, .standard, true, .classicMaterial),
            (.regular, true, .increased, true, .classicMaterial),
            (.classic, false, .standard, true, .classicMaterial),
            (.regular, false, .standard, false, .classicMaterial),
            (.highContrast, false, .standard, true, .highContrastGlass),
            (.regular, false, .increased, true, .highContrastGlass),
            (.clear, false, .increased, true, .highContrastGlass),
            (.regular, false, .standard, true, .regularGlass),
        ]
        for c in cases {
            let style = resolveGlassStyle(
                appearance: c.appearance, reduceTransparency: c.reduceTransparency,
                contrast: c.contrast, isOS26Available: c.isOS26Available,
                followsSystemTint: true, role: .card
            )
            XCTAssertEqual(style, c.expected, "\(c)")
        }
    }

    // MARK: - Legibility scrim behind over-artwork glass

    func test_legibilityScrimOpacity() {
        let cases: [(role: GlassRole, style: ResolvedGlassStyle, followsSystemTint: Bool, expected: Double)] = [
            // iOS 26: over-artwork roles get the scrim on every glass style.
            (.floatingChrome, .regularGlass, false, 0.22),
            (.player, .regularGlass, false, 0.22),
            (.floatingChrome, .highContrastGlass, false, 0.22),
            // Cards, controls and overlays never do.
            (.card, .regularGlass, false, 0),
            (.control, .clearGlass, false, 0),
            (.overlay, .highContrastGlass, true, 0),
            // iOS 27: plain glass drops it, so the mini player matches the tab bar and follows the slider…
            (.floatingChrome, .regularGlass, true, 0),
            (.player, .regularGlass, true, 0),
            // …but High Contrast keeps it — that is the setting for people who want more separation.
            (.floatingChrome, .highContrastGlass, true, 0.22),
            // Classic material never draws a scrim.
            (.floatingChrome, .classicMaterial, false, 0),
            (.floatingChrome, .classicMaterial, true, 0),
        ]
        for c in cases {
            XCTAssertEqual(
                legibilityScrimOpacity(role: c.role, style: c.style, followsSystemTint: c.followsSystemTint),
                c.expected, accuracy: 0.0001, "\(c)"
            )
        }
    }

    // MARK: - Glass Style picker rows

    func test_glassStyleOptions_offersAllFourStyles_onIOS26() {
        XCTAssertEqual(glassStyleOptions(followsSystemTint: false), [.classic, .clear, .regular, .highContrast])
    }

    func test_glassStyleOptions_dropsClearGlass_onIOS27() {
        XCTAssertEqual(glassStyleOptions(followsSystemTint: true), [.classic, .regular, .highContrast])
    }

    func test_EDGE_glassStyleSelection_showsGlassForAStoredClear_onlyOnIOS27() {
        let cases: [(stored: GlassAppearance, followsSystemTint: Bool, expected: GlassAppearance)] = [
            // A Clear synced from an iOS 26 device shows Glass selected on iOS 27…
            (.clear, true, .regular),
            // …and stays Clear where Clear is still a row.
            (.clear, false, .clear),
            (.classic, true, .classic),
            (.regular, true, .regular),
            (.highContrast, true, .highContrast),
        ]
        for c in cases {
            XCTAssertEqual(glassStyleSelection(stored: c.stored, followsSystemTint: c.followsSystemTint),
                           c.expected, "\(c)")
        }
    }

    func test_glassStyleSelection_isAlwaysOneOfTheOfferedRows() {
        for followsSystemTint in [false, true] {
            let options = glassStyleOptions(followsSystemTint: followsSystemTint)
            for stored in GlassAppearance.allCases {
                let selection = glassStyleSelection(stored: stored, followsSystemTint: followsSystemTint)
                XCTAssertTrue(options.contains(selection),
                              "Stored \(stored) must show a selected row (followsSystemTint: \(followsSystemTint)), got \(selection)")
            }
        }
    }
}
