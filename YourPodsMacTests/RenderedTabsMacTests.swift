// YourPodsMacTests/RenderedTabsMacTests.swift
import XCTest
@testable import YourPods

/// The Mac arms of `RenderedTabs`. The iOS test run compiles the iOS arms, so only
/// these tests run the rules the Mac draws. Pure rules: nothing here names a writer.
final class RenderedTabsMacTests: XCTestCase {
    /// Settings opens in its own window with ⌘, so the sidebar leaves it out. The stored layout
    /// keeps it, which is why the default layout is the input.
    @MainActor func test_initialDestinations_hasTabs_butNotSettings() {
        for ultra in [false, true] {
            let tabs = RenderedTabs.initialDestinations(from: LayoutCatalog.navItems, context: .init(ultra: ultra))
            XCTAssertFalse(tabs.isEmpty, "the sidebar has something to show")
            XCTAssertFalse(tabs.contains(.settings), "Settings is not in the sidebar")
            XCTAssertEqual(tabs.contains(.ultra), ultra, "initial destinations preserve the account's flag")
        }
        XCTAssertEqual(RenderedTabs.initialDestinations(from: [], context: .init(ultra: false)), [.home])
    }

    /// The sidebar always shows an icon and a title, whatever the iPhone's tab bar style is.
    func test_labelMode_isTextAndIcon_forEveryStoredStyleAndPresentation() {
        for presentation in [NavigationPresentation.compactTabs, .sidebar] {
            for stored in TabBarDisplayMode.allCases {
                XCTAssertEqual(RenderedTabs.labelMode(stored, presentation: presentation),
                               .textAndIcon, "\(stored), \(presentation)")
            }
        }
    }
}
