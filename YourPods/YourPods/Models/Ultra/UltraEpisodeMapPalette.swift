import Foundation

/// The episode map's colours and the contrast formula that pins them, ported from the web player's
/// dark and light themes, where its own tests pin the same values. The hexes are the cross-platform contract: a topic is
/// the same colour on every screen, so never change one here without changing the web's. Values are sRGB
/// `0xRRGGBB`; Foundation only, so the same table pins on iOS and the Mac.
///
/// Views draw every fill from here through `Color(ultraMapHex:)`; the system text colours (chapter ticks,
/// lane numbers, the map's playhead) stay `Color.secondary` and `Color.primary`.
enum UltraEpisodeMapPalette {

    // MARK: - Topics and moments

    /// Slot 1...6 (`index % 6 + 1`), as `--topic-N`.
    private static let fillsDark: [UInt32] = [0xE69F00, 0x56B4E9, 0x009E73, 0xF0E442, 0xD55E00, 0xCC79A7]
    private static let fillsLight: [UInt32] = [0xB86E00, 0x2C86C4, 0x00805C, 0x8C7D00, 0xC24E00, 0xA8558A]
    /// `--topic-N-text`: the badge number on its fill.
    private static let badgeDark: [UInt32] = [0x0A0A0B, 0x0A0A0B, 0x0A0A0B, 0x0A0A0B, 0x0A0A0B, 0x0A0A0B]
    private static let badgeLight: [UInt32] = [0x0A0A0B, 0x0A0A0B, 0xFFFFFF, 0x0A0A0B, 0xFFFFFF, 0xFFFFFF]

    /// A slot outside 1...6 is a caller's bug; it wraps into range rather than trap (the app never crashes
    /// for a colour). `UltraEpisodeMap.colourSlot` is what callers pass.
    private static func index(_ slot: Int) -> Int { ((slot - 1) % 6 + 6) % 6 }

    /// A topic's fill (`--topic-N`).
    static func fill(slot: Int, dark: Bool) -> UInt32 {
        (dark ? fillsDark : fillsLight)[index(slot)]
    }

    /// The number on a topic badge, readable on `fill(slot:dark:)` (`--topic-N-text`).
    static func badgeText(slot: Int, dark: Bool) -> UInt32 {
        (dark ? badgeDark : badgeLight)[index(slot)]
    }

    /// A moment's fill (`--map-moment`).
    static func moment(dark: Bool) -> UInt32 { dark ? 0xECECF1 : 0x3A3A40 }

    // MARK: - The surfaces the picture paints

    /// The lane (track) fill: the picture paints its own opaque surfaces, so the contrast it pins is the
    /// contrast it draws. Equal to UIKit's `systemBackground` and `secondarySystemBackground` on a sheet.
    static func lane(dark: Bool) -> UInt32 { dark ? 0x1C1C1E : 0xFFFFFF }

    /// The card fill around the lanes.
    static func card(dark: Bool) -> UInt32 { dark ? 0x2C2C2E : 0xF2F2F7 }

    // MARK: - The strip

    /// The clip bar's episode strip: the same in both appearances, on its own opaque plate (the web's player
    /// bar is dark in both themes; iOS player surfaces are not).
    enum Strip {
        static let topic: UInt32 = 0x2997FF
        static let moment: UInt32 = 0xECECF1
        static let label: UInt32 = 0xA1A1A6
        static let plate: UInt32 = 0x1C1C1E
        static let playhead: UInt32 = 0xFFFFFF
        /// White at this alpha: the top border (`--strip-border`) and the track, over the plate.
        static let borderAlpha = 0.06, trackAlpha = 0.12
    }

    // MARK: - Contrast

    /// WCAG 2.x relative luminance of an sRGB colour, as the web player computes it.
    private static func luminance(_ hex: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let c = Double((hex >> shift) & 0xFF) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    /// The WCAG 2.x contrast ratio of two colours, 1 to 21, in either order, as the web
    /// player computes it.
    static func contrastRatio(_ a: UInt32, _ b: UInt32) -> Double {
        let (hi, lo) = (max(luminance(a), luminance(b)), min(luminance(a), luminance(b)))
        return (hi + 0.05) / (lo + 0.05)
    }

    /// `foreground` at `alpha` over the opaque `background`, rounded per channel (the strip's track and the system colours).
    static func composite(_ foreground: UInt32, alpha: Double, over background: UInt32) -> UInt32 {
        let a = min(max(alpha, 0), 1)
        func channel(_ shift: UInt32) -> UInt32 {
            let f = Double((foreground >> shift) & 0xFF), b = Double((background >> shift) & 0xFF)
            return UInt32((f * a + b * (1 - a)).rounded())
        }
        return (channel(16) << 16) | (channel(8) << 8) | channel(0)
    }
}
