import UIKit
import XCTest
@testable import YourPods

/// The rows and words of the "Listen everywhere" sheet and visual. Assertions are against the English a listener
/// reads; the catalog guards check the five translations.
final class EverywhereRowsTests: XCTestCase {

    private typealias Expected = (kind: EverywhereRow.Kind, name: String, line: String, symbol: String)

    // MARK: - Rows

    func test_rows_byDeviceAndMacListing() throws {
        let appStore = try XCTUnwrap(GetStartedLinks.appStore, "the App Store link is a fixed, valid URL")
        let phoneWatch: Expected = (.watch, "Apple Watch", "Plays on its own, or controls your iPhone.", "applewatch")
        let otherWatch: Expected = (.watch, "Apple Watch", "With YourPods on your iPhone: plays on its own, or controls the iPhone.", "applewatch")
        let phoneCar: Expected = (.carPlay, "CarPlay", "Plug in or connect. Nothing to set up.", "car.fill")
        let otherCar: Expected = (.carPlay, "CarPlay", "With YourPods on your iPhone. Nothing to set up.", "car.fill")
        func platforms(_ name: String) -> Expected { (.otherPlatforms, name, "The same app, on the App Store.", "ipad.and.iphone") }
        let lockPhone: Expected = (.lockScreen, "Lock Screen and widgets",
                                   "Controls on your Lock Screen, in the Dynamic Island and on your Home Screen.", "lock.iphone")
        let lockPad: Expected = (.lockScreen, "Lock Screen and widgets", "Controls on your Lock Screen and Home Screen.", "lock.iphone")

        let table: [(device: SyncChoiceDevice, macListed: Bool, expected: [Expected])] = [
            (.iPhone, false, [phoneWatch, phoneCar, platforms("iPad"), lockPhone]),
            (.iPhone, true, [phoneWatch, phoneCar, platforms("iPad and Mac"), lockPhone]),
            (.iPad, false, [otherWatch, otherCar, platforms("iPhone"), lockPad]),
            (.iPad, true, [otherWatch, otherCar, platforms("iPhone and Mac"), lockPad]),
            // The Mac has no lock screen row, and its own wording never names itself, so the listing flag changes nothing.
            (.mac, false, [otherWatch, otherCar, platforms("iPhone and iPad")]),
            (.mac, true, [otherWatch, otherCar, platforms("iPhone and iPad")]),
        ]
        for row in table {
            let context = "\(row.device), Mac listed: \(row.macListed)"
            let rows = EverywhereRows.rows(device: row.device, macIsOnTheAppStore: row.macListed)
            XCTAssertEqual(rows.count, row.expected.count, context)
            for (actual, expected) in zip(rows, row.expected) {
                XCTAssertEqual(actual.kind, expected.kind, context)
                XCTAssertEqual(actual.name, expected.name, "\(context), \(expected.kind)")
                XCTAssertEqual(actual.line, expected.line, "\(context), \(expected.kind)")
                XCTAssertEqual(actual.systemImage, expected.symbol, "\(context), \(expected.kind)")
                // The App Store link rides on the other-platforms row and nowhere else.
                XCTAssertEqual(actual.link, expected.kind == .otherPlatforms ? appStore : nil, "\(context), \(expected.kind)")
            }
        }
    }

    // MARK: - Closing line

    func test_closingLine_bySyncMode() {
        let table: [(mode: GetStartedSyncMode, expected: String)] = [
            (.vault, "In Vault Mode each device keeps its own library. To share your place between devices, connect sync in Settings."),
            (.ownServer, "Your other devices follow along through your server."),
            (.yourPods, "Your place follows you between devices."),
        ]
        for row in table {
            XCTAssertEqual(EverywhereRows.closingLine(syncMode: row.mode), row.expected, "\(row.mode)")
        }
    }

    // MARK: - Visual label

    func test_visualLabel_dropsMacUntilListed() {
        XCTAssertEqual(EverywhereRows.visualLabel(macIsOnTheAppStore: false), "YourPods on iPhone, the Lock Screen, CarPlay and Apple Watch")
        XCTAssertEqual(EverywhereRows.visualLabel(macIsOnTheAppStore: true),
                       "YourPods on iPhone, the Lock Screen, CarPlay, Apple Watch and Mac")
    }

    /// The label names what the picture draws, device by device (the switch over `EverywhereVisual.Device` stops compiling when
    /// the picture gains one), names nothing it doesn't draw, and names no Mac or laptop until the Mac build is listed.
    func test_visualLabel_namesWhatThePictureDraws() {
        for listed in [false, true] {
            let label = EverywhereRows.visualLabel(macIsOnTheAppStore: listed)
            for device in EverywhereVisual.Device.allCases {
                switch device {
                case .phone: XCTAssertTrue(label.contains("iPhone"), "\(label): the phone")
                case .lockScreen: XCTAssertTrue(label.contains("Lock Screen"), "\(label): the Lock Screen")
                case .car: XCTAssertTrue(label.contains("CarPlay"), "\(label): the car")
                case .watch: XCTAssertTrue(label.contains("Apple Watch"), "\(label): the watch")
                case .laptop:
                    XCTAssertEqual(label.contains("Mac"), listed, "\(label): the Mac only once it is listed")
                    XCTAssertFalse(label.localizedCaseInsensitiveContains("laptop"), "\(label): never 'laptop'")
                }
            }
            XCTAssertFalse(label.contains("iPad"), "\(label): the picture draws no iPad")
        }
    }

    // MARK: - Welcome line

    func test_welcomeLine() {
        XCTAssertEqual(EverywhereRows.welcomeLine, "Your podcasts, everywhere you listen.")
    }

    // MARK: - Other-platforms hint

    func test_platformsHint() {
        XCTAssertEqual(EverywhereRows.platformsHint, "Opens the App Store")
    }

    /// A misspelt or missing SF Symbol draws nothing and fails silently: the sheet showed the CarPlay row with an empty icon
    /// column. Every row's icon must be a symbol this OS has.
    func test_everyRowIcon_isARealSymbol() {
        for device in [SyncChoiceDevice.iPhone, .iPad, .mac] {
            for row in EverywhereRows.rows(device: device, macIsOnTheAppStore: false) {
                XCTAssertNotNil(UIImage(systemName: row.systemImage), "\(device) \(row.kind): `\(row.systemImage)` is not an SF Symbol")
            }
        }
    }
}
