import SwiftUI
import XCTest
@testable import YourPods

final class NavigationPresentationTests: XCTestCase {
    func test_resolve_tracksContainerWidthAndCapacity() {
        let rows: [(Bool, NavigationPresentation, Int?)] = [
            (false, .compactTabs, 5), (true, .sidebar, nil),
        ]
        for (regular, expected, capacity) in rows {
            let result = NavigationPresentation.resolve(isRegularWidth: regular)
            XCTAssertEqual(result, expected)
            XCTAssertEqual(result.capacity, capacity)
        }
    }

    func test_environment_defaultsToCompact_andAcceptsSidebar() {
        var values = EnvironmentValues()
        XCTAssertEqual(values.navigationPresentation, .compactTabs)
        values.navigationPresentation = .sidebar
        XCTAssertEqual(values.navigationPresentation, .sidebar)
    }
}
