import XCTest
@testable import YourPods

/// The welcome page's arithmetic (`WelcomeLayout`): the everywhere picture is the hero and gives way first when the page is
/// short, the words are never squeezed, the gaps above and below the group are equal, the words and button are capped in
/// width on iPad and Mac, the promise is quieter than the welcome line but still AA, and the page says when there is more
/// below.
final class WelcomePageLayoutTests: XCTestCase {

    // MARK: - What gives way

    func test_heroHeight_isNatural_whenThereIsRoom() {
        XCTAssertEqual(WelcomeLayout.heroHeight(viewport: 700, words: 150, natural: 140, minimum: 64), 140, accuracy: 0.001)
    }

    /// A short page shrinks the hero to fit, down to its minimum; the words keep their full height. Below that the page scrolls.
    func test_heroHeight_givesWayFirst_beforeTheWordsAreSqueezed() {
        let words: CGFloat = 200
        let viewport: CGFloat = 400
        let hero = WelcomeLayout.heroHeight(viewport: viewport, words: words, natural: 140, minimum: 64)
        XCTAssertLessThan(hero, 140, "the hero shrinks")
        XCTAssertGreaterThan(hero, 64)
        XCTAssertEqual(WelcomeLayout.contentHeight(viewport: viewport, hero: hero, words: words), viewport, accuracy: 0.001,
                       "the page still fits without scrolling")
        XCTAssertEqual(hero + words + WelcomeLayout.heroToWords + 2 * WelcomeLayout.minimumEdge, viewport, accuracy: 0.001,
                       "the hero takes exactly what the words leave")

        let tiny: CGFloat = 250
        let squeezed = WelcomeLayout.heroHeight(viewport: tiny, words: words, natural: 140, minimum: 64)
        XCTAssertEqual(squeezed, 64, accuracy: 0.001, "the hero stops at its minimum")
        XCTAssertGreaterThan(WelcomeLayout.contentHeight(viewport: tiny, hero: squeezed, words: words), tiny,
                             "then the page scrolls rather than squeeze the words")
    }

    /// The group (hero and words) sits with equal space above and below it, never less than the minimum edge.
    func test_group_hasEqualGapsAboveAndBelow() {
        for (viewport, hero, words) in [(700, 140, 150), (420, 120, 200), (250, 64, 200)] as [(CGFloat, CGFloat, CGFloat)] {
            let content = WelcomeLayout.contentHeight(viewport: viewport, hero: hero, words: words)
            let top = WelcomeLayout.groupTop(viewport: viewport, hero: hero, words: words)
            let bottom = content - top - (hero + WelcomeLayout.heroToWords + words)
            XCTAssertEqual(top, bottom, accuracy: 0.001, "\(viewport): equal gaps")
            XCTAssertGreaterThanOrEqual(top, WelcomeLayout.minimumEdge - 0.001)
        }
    }

    // MARK: - Width

    /// The cap the page applies: `.frame(maxWidth: WelcomeLayout.maxTextWidth)` inside the page inset, on the words and on the
    /// footer (`GetStartedWiringTests.test_welcomePage_heroWidthCapPromiseInset_andMoreBelowCue` pins those two call sites).
    func test_wordsAndButton_areCappedInWidth_onIPadAndMac() {
        XCTAssertEqual(WelcomeLayout.maxTextWidth, 420)
        XCTAssertEqual(WelcomeLayout.inset, 16)
    }

    // MARK: - Hierarchy and contrast

    /// The welcome line reads before the promise, and the promise, though quieter, meets 4.5:1 on the page in light and dark. On
    /// iOS `Color.primary` is opaque black or white over the system background. On the Mac it is `labelColor`, black or white at
    /// 0.847 alpha (measured with AppKit, macOS 27), over `windowBackgroundColor`: white and 0.118 measured, and 0.925 and 0.196
    /// kept as the greyer window backgrounds of earlier releases.
    func test_promise_isQuieterThanTheWelcomeLine_andStillMeetsAA() {
        XCTAssertLessThan(WelcomeLayout.promiseOpacity, WelcomeLayout.lineOpacity, "the promise is quieter")
        let pages: [(name: String, background: Double, ink: Double, inkAlpha: Double)] = [
            ("iOS light", 1, 0, 1), ("iOS dark", 0, 1, 1),
            ("Mac light", 1, 0, 0.847), ("Mac dark", 0.118, 1, 0.847),
            ("Mac light, greyer window", 0.925, 0, 0.847), ("Mac dark, greyer window", 0.196, 1, 0.847),
        ]
        for page in pages {
            for (what, opacity) in [("promise", WelcomeLayout.promiseOpacity), ("line", WelcomeLayout.lineOpacity)] {
                let alpha = opacity * page.inkAlpha
                let grey = page.ink * alpha + page.background * (1 - alpha)
                let (l1, l2) = (Self.luminance(grey), Self.luminance(page.background))
                let ratio = (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(what) on \(page.name): \(String(format: "%.2f", ratio)):1")
            }
        }
    }

    private static func luminance(_ value: Double) -> Double {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    // MARK: - More below

    func test_moreBelow_onlyWhenTheContentRunsPastTheBottom() {
        XCTAssertTrue(WelcomeLayout.hasMoreBelow(contentHeight: 1000, visibleMaxY: 600))
        XCTAssertFalse(WelcomeLayout.hasMoreBelow(contentHeight: 1000, visibleMaxY: 996), "scrolled to the end")
        XCTAssertFalse(WelcomeLayout.hasMoreBelow(contentHeight: 500, visibleMaxY: 600), "it all fits")
    }
}
