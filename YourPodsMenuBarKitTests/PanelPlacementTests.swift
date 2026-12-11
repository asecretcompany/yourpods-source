import Foundation
import XCTest

@testable import YourPodsMenuBarKit

/// Panel placement. Screen geometry is where menu bar apps land on the wrong display,
/// under the notch, or half off the right edge, so the arithmetic is pure and tested
/// rather than eyeballed once on one monitor.
///
/// AppKit screen coordinates: origin bottom-left, `y` increases upward, and the
/// returned point is the panel's **bottom-left** corner.
@MainActor final class PanelPlacementTests: XCTestCase {

    /// A 1440×900 display with a 30 pt menu bar already subtracted, which is what
    /// `NSScreen.visibleFrame` hands us.
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 870)
    private let size = CGSize(width: 360, height: 420)

    // MARK: anchored

    func test_theAnchoredPanelHangsBeneathTheButton() {
        let button = CGRect(x: 1000, y: 870, width: 40, height: 24)
        let origin = PanelPlacement.origin(size: size, anchor: button, visibleFrame: screen)

        // Top edge sits one gap below the button's bottom edge.
        XCTAssertTrue(origin.y + size.height == button.minY - PanelPlacement.gap)
    }

    func test_theAnchoredPanelIsCentredUnderTheButton() {
        let button = CGRect(x: 1000, y: 870, width: 40, height: 24)
        let origin = PanelPlacement.origin(size: size, anchor: button, visibleFrame: screen)

        XCTAssertTrue(origin.x + size.width / 2 == button.midX)
    }

    func test_aButtonNearTheRightEdgeDoesNotPushThePanelOffScreen() {
        // The status item is at the far right of the bar; centring naively would put
        // 160 pt of panel past the edge of the display.
        let button = CGRect(x: 1400, y: 870, width: 30, height: 24)
        let origin = PanelPlacement.origin(size: size, anchor: button, visibleFrame: screen)

        XCTAssertTrue(origin.x + size.width <= screen.maxX - PanelPlacement.edgeInset)
        XCTAssertTrue(origin.x >= screen.minX + PanelPlacement.edgeInset)
    }

    func test_aButtonNearTheLeftEdgeDoesNotPushThePanelOffScreen() {
        let button = CGRect(x: 4, y: 870, width: 30, height: 24)
        let origin = PanelPlacement.origin(size: size, anchor: button, visibleFrame: screen)

        XCTAssertTrue(origin.x >= screen.minX + PanelPlacement.edgeInset)
    }

    func test_aTallPanelIsLiftedOffTheBottomOfTheScreen() {
        let button = CGRect(x: 700, y: 870, width: 30, height: 24)
        let tall = CGSize(width: 360, height: 860)
        let origin = PanelPlacement.origin(size: tall, anchor: button, visibleFrame: screen)

        XCTAssertTrue(origin.y >= screen.minY + PanelPlacement.edgeInset)
    }

    func test_placementIsRelativeToTheScreenNotTheGlobalOrigin() {
        // A second display to the left of the main one: negative x, and a y origin
        // that is not zero. Arithmetic that assumed (0, 0) lands nowhere.
        let secondary = CGRect(x: -1920, y: 200, width: 1920, height: 1050)
        let button = CGRect(x: -400, y: 1250, width: 30, height: 24)
        let origin = PanelPlacement.origin(size: size, anchor: button, visibleFrame: secondary)

        XCTAssertTrue(origin.x >= secondary.minX + PanelPlacement.edgeInset)
        XCTAssertTrue(origin.x + size.width <= secondary.maxX - PanelPlacement.edgeInset)
        XCTAssertTrue(origin.y >= secondary.minY + PanelPlacement.edgeInset)
        XCTAssertTrue(origin.y + size.height <= secondary.maxY)
    }

    // MARK: the fallback

    func test_withNoAnchorThePanelLandsTopRight() {
        // This is the case the panel exists to rescue — the hotkey opened it
        // because the status item was silently dropped from a crowded menu bar.
        let origin = PanelPlacement.origin(size: size, anchor: nil, visibleFrame: screen)

        XCTAssertTrue(origin.x + size.width == screen.maxX - PanelPlacement.edgeInset)
        XCTAssertTrue(origin.y + size.height == screen.maxY - PanelPlacement.edgeInset)
    }

    func test_theFallbackNeverReachesUnderTheMenuBar() {
        // `visibleFrame` already subtracts the menu bar; the panel must stay inside it.
        let origin = PanelPlacement.origin(size: size, anchor: nil, visibleFrame: screen)

        XCTAssertTrue(origin.y + size.height <= screen.maxY)
    }

    func test_anAnchorThatIsNotInTheMenuBarIsIgnored() {
        // The status item's window is not laid out yet during
        // applicationDidFinishLaunching, and reading it there yields a rect near the
        // bottom of the screen. Anchoring to it drops the panel on the floor, so an
        // anchor that does not reach into the menu bar strip is treated as no anchor.
        let bogus = CGRect(x: 225, y: 0, width: 30, height: 24)
        let anchored = PanelPlacement.origin(size: size, anchor: bogus, visibleFrame: screen)
        let fallback = PanelPlacement.origin(size: size, anchor: nil, visibleFrame: screen)

        XCTAssertTrue(anchored == fallback)
    }

    func test_aRealMenuBarAnchorIsStillHonoured() {
        // The status item sits above visibleFrame.maxY, which is where the menu bar is.
        let real = CGRect(x: 1000, y: screen.maxY + 2, width: 30, height: 22)
        let origin = PanelPlacement.origin(size: size, anchor: real, visibleFrame: screen)

        XCTAssertTrue(origin.x + size.width / 2 == real.midX)
    }

    // MARK: degradation

    func test_aPanelWiderThanTheScreenPinsToTheVisibleCorner() {
        // Nonsense input must not produce an off-screen window with no way back.
        let huge = CGSize(width: 2000, height: 2000)
        let origin = PanelPlacement.origin(size: huge, anchor: nil, visibleFrame: screen)

        XCTAssertTrue(origin.x == screen.minX + PanelPlacement.edgeInset)
        XCTAssertTrue(origin.y == screen.minY + PanelPlacement.edgeInset)
    }

    // MARK: choosing a screen

    func test_thePanelFollowsTheScreenHoldingTheStatusItem() {
        let main = CGRect(x: 0, y: 0, width: 1440, height: 870)
        let secondary = CGRect(x: 1440, y: 0, width: 1920, height: 1050)
        let button = CGRect(x: 2000, y: 1020, width: 30, height: 24)

        let chosen = PanelPlacement.screenIndex(anchor: button, mouse: CGPoint(x: 10, y: 10),
                                                frames: [main, secondary])
        XCTAssertTrue(chosen == 1)
    }

    func test_withNoAnchorThePanelFollowsTheMouse() {
        let main = CGRect(x: 0, y: 0, width: 1440, height: 870)
        let secondary = CGRect(x: 1440, y: 0, width: 1920, height: 1050)

        let chosen = PanelPlacement.screenIndex(anchor: nil, mouse: CGPoint(x: 2000, y: 500),
                                                frames: [main, secondary])
        XCTAssertTrue(chosen == 1)
    }

    func test_aMouseOnNoScreenAtAllFallsBackToTheFirst() {
        // Displays can be unplugged between the click and the read.
        let main = CGRect(x: 0, y: 0, width: 1440, height: 870)
        let chosen = PanelPlacement.screenIndex(anchor: nil, mouse: CGPoint(x: 9999, y: 9999),
                                                frames: [main])
        XCTAssertTrue(chosen == 0)
    }

    // menubarkit-2: the menu bar is outside `visibleFrame`, so the screen has to be
    // chosen from the full frames, and only then clamped to that screen's visible one.
    func test_theMenuBarAnchorSelectsItsDisplayEvenThoughItSitsAboveEveryVisibleFrame() {
        let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let mainVisible = CGRect(x: 0, y: 0, width: 1440, height: 870)
        let secondary = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let secondaryVisible = CGRect(x: 1440, y: 0, width: 1920, height: 1050)
        let icon = CGRect(x: 2000, y: secondaryVisible.maxY + 2, width: 30, height: 22)

        for mouse in [CGPoint(x: icon.midX, y: icon.midY), CGPoint(x: 10, y: 10)] {
            let origin = PanelPlacement.origin(size: size, anchor: icon, mouse: mouse,
                                               frames: [main, secondary],
                                               visibleFrames: [mainVisible, secondaryVisible])
            XCTAssertEqual(origin?.x ?? -1, icon.midX - size.width / 2,
                           "centred under the icon on the display that holds it, mouse \(mouse)")
            XCTAssertEqual(origin?.y ?? -1, icon.minY - PanelPlacement.gap - size.height,
                           "hangs beneath the icon, mouse \(mouse)")
        }
    }

    func test_theHotKeyWithNoAnchorOpensOnTheDisplayUnderThePointer() {
        let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let mainVisible = CGRect(x: 0, y: 0, width: 1440, height: 870)
        let secondary = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let secondaryVisible = CGRect(x: 1440, y: 0, width: 1920, height: 1050)
        // The pointer is in the menu bar strip, above the visible frame.
        let origin = PanelPlacement.origin(size: size, anchor: nil, mouse: CGPoint(x: 2500, y: 1065),
                                           frames: [main, secondary],
                                           visibleFrames: [mainVisible, secondaryVisible])
        XCTAssertEqual(origin?.x ?? -1, secondaryVisible.maxX - size.width - PanelPlacement.edgeInset)
        XCTAssertEqual(origin?.y ?? -1, secondaryVisible.maxY - size.height - PanelPlacement.edgeInset)
        XCTAssertNil(PanelPlacement.origin(size: size, anchor: nil, mouse: .zero, frames: [], visibleFrames: []))
    }

    func test_noScreensAtAllIsNotACrash() {
        XCTAssertTrue(PanelPlacement.screenIndex(anchor: nil, mouse: .zero, frames: []) == nil)
    }
}
