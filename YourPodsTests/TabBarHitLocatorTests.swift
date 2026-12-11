import XCTest
import CoreGraphics
@testable import YourPods

/// Long press on the Home tab: which tab a point lands on, from the bar's button frames.
///
/// The frames are the ones an iOS 27 iPhone 17 simulator draws for a five-tab bar, read from the live `UITabBar` on
/// 2026-11-08. iOS 26 and later draw each button twice (a plain and a selected layer) at one frame, and neighboring buttons
/// overlap by about 20 points.
final class TabBarHitLocatorTests: XCTestCase {

    private static let row: [CGRect] = [
        CGRect(x: 25, y: 4, width: 81, height: 54), CGRect(x: 85, y: 4, width: 82, height: 54),
        CGRect(x: 146, y: 4, width: 81, height: 54), CGRect(x: 206, y: 4, width: 111, height: 54),
        CGRect(x: 296, y: 4, width: 82, height: 54),
    ]
    /// Both layers, as UIKit hands them back.
    private static let doubled = row + row
    /// iPhone Duo's side bar: the same buttons stacked top to bottom.
    private static let column: [CGRect] = (0..<5).map { CGRect(x: 4, y: 20 + CGFloat($0) * 70, width: 54, height: 64) }

    func test_index_isTheTabUnderThePoint_table() {
        let cases: [(String, CGPoint, [CGRect], Int, Bool, Int?)] = [
            ("Home, the first tab", CGPoint(x: 65, y: 31), Self.doubled, 5, false, 0),
            ("the fourth, wider tab", CGPoint(x: 250, y: 31), Self.doubled, 5, false, 3),
            ("the last tab", CGPoint(x: 360, y: 31), Self.doubled, 5, false, 4),
            ("EDGE: in the overlap, the nearer center wins (first)", CGPoint(x: 92, y: 31), Self.doubled, 5, false, 0),
            ("EDGE: in the overlap, the nearer center wins (second)", CGPoint(x: 102, y: 31), Self.doubled, 5, false, 1),
            ("right to left: the rightmost button is the first item", CGPoint(x: 360, y: 31), Self.doubled, 5, true, 0),
            ("right to left: the leftmost button is the last item", CGPoint(x: 40, y: 31), Self.doubled, 5, true, 4),
            ("a side bar orders top to bottom", CGPoint(x: 30, y: 120), Self.column + Self.column, 5, false, 1),
            ("EDGE: left of every button", CGPoint(x: 5, y: 31), Self.doubled, 5, false, nil),
            ("EDGE: below every button", CGPoint(x: 200, y: 70), Self.doubled, 5, false, nil),
            ("EDGE: one frame short of the items", CGPoint(x: 65, y: 31), Array(Self.row.prefix(4)), 5, false, nil),
            ("EDGE: one frame more than the items", CGPoint(x: 65, y: 31), Self.doubled, 4, false, nil),
            ("EDGE: no items", CGPoint(x: 65, y: 31), [], 0, false, nil),
        ]
        for (name, point, frames, count, rtl, expected) in cases {
            XCTAssertEqual(TabBarHitLocator.index(at: point, buttonFrames: frames, itemCount: count, rightToLeft: rtl),
                           expected, name)
        }
    }

    /// On a live simulator the press found 10 controls whose frames no longer paired up: while a finger is down, iOS animates
    /// one layer (the pressed button grows) and not the other. Each layer is read on its own, and the first that maps the point
    /// to a single item answers.
    func test_index_overLayers_survivesOneLayerMidAnimation_table() {
        let grown = Self.row.enumerated().map { $0.offset == 0 ? $0.element.insetBy(dx: -8, dy: -6) : $0.element }
        let cases: [(String, CGPoint, [[CGRect]], Int?)] = [
            ("the plain layer answers when the pressed one grew", CGPoint(x: 65, y: 31), [Self.row, grown], 0),
            ("the grown layer first still maps Home", CGPoint(x: 65, y: 31), [grown, Self.row], 0),
            ("the grown layer first still maps Library", CGPoint(x: 126, y: 31), [grown, Self.row], 1),
            ("EDGE: no layer has one frame per item", CGPoint(x: 65, y: 31), [Array(Self.row.prefix(3)), Array(Self.row.prefix(2))], nil),
            ("EDGE: no layers", CGPoint(x: 65, y: 31), [], nil),
        ]
        for (name, point, layers, expected) in cases {
            XCTAssertEqual(TabBarHitLocator.index(at: point, buttonLayers: layers, itemCount: 5, rightToLeft: false), expected, name)
        }
    }
}
