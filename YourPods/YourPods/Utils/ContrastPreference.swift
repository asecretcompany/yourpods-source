import SwiftUI

/// What Increase Contrast does to text this app draws at reduced strength. Pure, like
/// `MotionPreference`; the views read `\.colorSchemeContrast` and pass it in.
enum ContrastPreference {
    /// Opacity for secondary text drawn over a solid fill: the designed value, or fully opaque under
    /// Increase Contrast.
    static func textOpacity(_ designed: Double, contrast: ColorSchemeContrast) -> Double {
        contrast == .increased ? 1 : designed
    }

    /// The colour of text inside a pill tinted at low opacity: the tint normally, `.primary` under
    /// Increase Contrast, where tint on a faint tint of itself is the weak pair.
    static func chipText(_ tint: Color, contrast: ColorSchemeContrast) -> Color {
        contrast == .increased ? .primary : tint
    }
}
