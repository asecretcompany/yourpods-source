import XCTest
@testable import YourPods

/// The episode map's palette, row for row from the web player's own palette tests: the
/// pinned hexes, the 3:1 and 4.5:1 floors, the WCAG formula, and the strip on its plate. The web reads
/// lanes from `--bg-base` and the card from `--bg-elevated`; the picture here paints its own opaque lane and
/// card fills, so these tests pin the contrast it draws.
/// Pure: functions of their arguments. `YourPodsMacTests` compiles this file too (it runs inside the real Mac
/// app), so it names no writer.
final class UltraEpisodeMapPaletteTests: XCTestCase {

    private typealias Palette = UltraEpisodeMapPalette
    private let slots = Array(1...6)
    private let appearances = [false, true]    // light, dark

    private func name(_ dark: Bool) -> String { dark ? "dark" : "light" }
    private func hex(_ value: UInt32) -> String { String(format: "#%06x", value) }

    // MARK: - The pinned hexes

    func test_theHexes_areThePinnedWebValues() {
        // The web's `PINNED`: a topic is the same colour on every screen, so a drifting value fails here even
        // when it still passes the contrast floors.
        let pinned: [Bool: (fills: [UInt32], texts: [UInt32], moment: UInt32)] = [
            true: (
                fills: [0xE69F00, 0x56B4E9, 0x009E73, 0xF0E442, 0xD55E00, 0xCC79A7],
                texts: [0x0A0A0B, 0x0A0A0B, 0x0A0A0B, 0x0A0A0B, 0x0A0A0B, 0x0A0A0B],
                moment: 0xECECF1
            ),
            false: (
                fills: [0xB86E00, 0x2C86C4, 0x00805C, 0x8C7D00, 0xC24E00, 0xA8558A],
                texts: [0x0A0A0B, 0x0A0A0B, 0xFFFFFF, 0x0A0A0B, 0xFFFFFF, 0xFFFFFF],
                moment: 0x3A3A40
            ),
        ]
        for dark in appearances {
            guard let want = pinned[dark] else { return XCTFail("no pinned row for \(name(dark))") }
            for slot in slots {
                XCTAssertEqual(hex(Palette.fill(slot: slot, dark: dark)), hex(want.fills[slot - 1]),
                               "\(name(dark)) topic \(slot) fill")
                XCTAssertEqual(hex(Palette.badgeText(slot: slot, dark: dark)), hex(want.texts[slot - 1]),
                               "\(name(dark)) topic \(slot) badge text")
            }
            XCTAssertEqual(hex(Palette.moment(dark: dark)), hex(want.moment), "\(name(dark)) moment")
        }
    }

    func test_theSurfaces_areTheOpaqueLaneAndCardFills() {
        XCTAssertEqual(hex(Palette.lane(dark: false)), "#ffffff")
        XCTAssertEqual(hex(Palette.card(dark: false)), "#f2f2f7")
        XCTAssertEqual(hex(Palette.lane(dark: true)), "#1c1c1e")
        XCTAssertEqual(hex(Palette.card(dark: true)), "#2c2c2e")
    }

    func test_theStripColours_areThePinnedValues() {
        XCTAssertEqual(hex(Palette.Strip.topic), "#2997ff")
        XCTAssertEqual(hex(Palette.Strip.moment), "#ececf1")
        XCTAssertEqual(hex(Palette.Strip.label), "#a1a1a6")
        XCTAssertEqual(hex(Palette.Strip.plate), "#1c1c1e")
        XCTAssertEqual(hex(Palette.Strip.playhead), "#ffffff")
        XCTAssertEqual(Palette.Strip.borderAlpha, 0.06, accuracy: 1e-9)
        XCTAssertEqual(Palette.Strip.trackAlpha, 0.12, accuracy: 1e-9)
    }

    // MARK: - Floors on the lane and the card

    func test_everyFill_isAtLeast3To1_onLaneAndCard_inBothAppearances() {
        for dark in appearances {
            for slot in slots {
                let fill = Palette.fill(slot: slot, dark: dark)
                XCTAssertGreaterThanOrEqual(Palette.contrastRatio(fill, Palette.lane(dark: dark)), 3,
                                            "\(name(dark)) topic \(slot) on the lane")
                XCTAssertGreaterThanOrEqual(Palette.contrastRatio(fill, Palette.card(dark: dark)), 3,
                                            "\(name(dark)) topic \(slot) on the card")
            }
        }
    }

    func test_everyBadgeNumber_isAtLeast4_5To1_onItsFill() {
        for dark in appearances {
            for slot in slots {
                XCTAssertGreaterThanOrEqual(
                    Palette.contrastRatio(Palette.badgeText(slot: slot, dark: dark), Palette.fill(slot: slot, dark: dark)),
                    4.5, "\(name(dark)) badge \(slot)")
            }
        }
    }

    func test_moments_areAtLeast3To1_onLaneAndCard() {
        for dark in appearances {
            let moment = Palette.moment(dark: dark)
            XCTAssertGreaterThanOrEqual(Palette.contrastRatio(moment, Palette.lane(dark: dark)), 3, "\(name(dark)) on the lane")
            XCTAssertGreaterThanOrEqual(Palette.contrastRatio(moment, Palette.card(dark: dark)), 3, "\(name(dark)) on the card")
        }
    }

    // MARK: - The strip

    func test_theStripColours_holdOnBothWebBarsAndThePlate() {
        // The web's two bars (`#000000`, and about `#262626` on the light page) plus the plate iOS draws.
        for bar in [UInt32(0x000000), 0x262626, Palette.Strip.plate] {
            XCTAssertGreaterThanOrEqual(Palette.contrastRatio(Palette.Strip.topic, bar), 3, "topic span on \(hex(bar))")
            XCTAssertGreaterThanOrEqual(Palette.contrastRatio(Palette.Strip.moment, bar), 3, "moment span on \(hex(bar))")
            XCTAssertGreaterThanOrEqual(Palette.contrastRatio(Palette.Strip.label, bar), 4.5, "label on \(hex(bar))")
        }
        // The spans lie on the track: white at 0.12 over the plate, which is 0x373739.
        let track = Palette.composite(0xFFFFFF, alpha: Palette.Strip.trackAlpha, over: Palette.Strip.plate)
        XCTAssertEqual(hex(track), "#373739")
        XCTAssertEqual(Palette.contrastRatio(Palette.Strip.topic, track), 3.94, accuracy: 0.005)
        XCTAssertEqual(Palette.contrastRatio(Palette.Strip.moment, track), 10.09, accuracy: 0.005)
        XCTAssertGreaterThanOrEqual(Palette.contrastRatio(Palette.Strip.topic, track), 3)
        XCTAssertGreaterThanOrEqual(Palette.contrastRatio(Palette.Strip.moment, track), 3)
    }

    // MARK: - The formula

    func test_contrastRatio_isTheWCAGFormula() {
        XCTAssertEqual(Palette.contrastRatio(0x000000, 0xFFFFFF), 21, accuracy: 1e-5)
        XCTAssertEqual(Palette.contrastRatio(0xFFFFFF, 0x000000), 21, accuracy: 1e-5, "order does not matter")
        XCTAssertEqual(Palette.contrastRatio(0x56B4E9, 0x56B4E9), 1, accuracy: 1e-5)
    }

    func test_composite_blendsPerChannelAndRounds() {
        XCTAssertEqual(hex(Palette.composite(0xFFFFFF, alpha: 0, over: 0x1C1C1E)), "#1c1c1e")
        XCTAssertEqual(hex(Palette.composite(0xFFFFFF, alpha: 1, over: 0x1C1C1E)), "#ffffff")
        XCTAssertEqual(hex(Palette.composite(0x000000, alpha: 0.5, over: 0xFFFFFF)), "#808080", "127.5 rounds up")
        XCTAssertEqual(hex(Palette.composite(0xFF0000, alpha: 0.5, over: 0x0000FF)), "#800080", "channels blend apart")
    }

    // MARK: - Negative control

    func test_theNegativeControl_failsWhereTheUnlockCardFillWould() {
        // `UltraUnlockCard`'s `.quaternary` resolves to about `#DCDCDD` over a white sheet. Light topic 2 is
        // 2.88 there, so the 3:1 assertions above can fail: they are not vacuous.
        XCTAssertLessThan(Palette.contrastRatio(Palette.fill(slot: 2, dark: false), 0xDCDCDD), 3)
    }
}
