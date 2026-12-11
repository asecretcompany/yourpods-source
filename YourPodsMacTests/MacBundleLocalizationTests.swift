import XCTest

/// The built Mac app carries English and the five translations. Mac-hosted tests run inside the
/// Mac app, so `Bundle.main` is the app under test. This reads only.
final class MacBundleLocalizationTests: XCTestCase {

    func test_theMacAppShipsEnglishAndTheFiveTranslations() {
        let shipped = Set(Bundle.main.localizations)
        for language in ["en", "de", "es", "fr", "it", "nl"] {
            XCTAssertTrue(shipped.contains(language), "\(language).lproj is not in the Mac app bundle: \(shipped.sorted())")
        }
    }

    /// "Faster" is a Mac-only string (the Controls menu and the Dock menu). Finding it in the German
    /// strings table proves the menu bar can be localized, not only that a folder exists.
    func test_aMacOnlyStringResolvesInGerman() throws {
        let path = try XCTUnwrap(Bundle.main.path(forResource: "de", ofType: "lproj"), "no de.lproj in the Mac app")
        let german = try XCTUnwrap(Bundle(path: path), "de.lproj is not a bundle")
        XCTAssertEqual(german.localizedString(forKey: "Faster", value: "MISSING", table: nil), "Schneller")
    }
}
