import XCTest
import AppKit
@testable import YourPodsMenuBarKit

@MainActor final class BarPreviewTests: XCTestCase {
    func test_previewRendererNeverRunsClockButLiveRendererRetainsDefault() {
        let preview = BarContentView(animationEnabled: false)
        let live = BarContentView()
        var state = BarState(status: .playing, title: String(repeating: "Long title ", count: 10))
        state.settings = AppSettings().applying(.everything)
        preview.state = state; live.state = state
        XCTAssertFalse(preview.shouldRunClock(isWindowVisible: true))
        XCTAssertTrue(live.shouldRunClock(isWindowVisible: true))
        XCTAssertEqual(preview.state, live.state)
    }
    func test_everyKitCatalogKeyResolvesFromPackagedFrameworkInAllSixLocales() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("YourPodsMenuBarKit/Localizable.xcstrings"))
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: [String: Any]])
        XCTAssertGreaterThan(strings.count, 20)
        for locale in ["en", "de", "es", "fr", "it", "nl"] {
            let path = try XCTUnwrap(KitLocalization.bundle.path(forResource: locale, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            for (key, entry) in strings {
                let translations = try XCTUnwrap(entry["localizations"] as? [String: [String: Any]], key)
                if let unit = translations[locale]?["stringUnit"] as? [String: String] {
                    XCTAssertEqual(unit["state"], "translated")
                    XCTAssertEqual(bundle.localizedString(forKey: key, value: nil, table: "Localizable"), unit["value"])
                } else {
                    let variations = try XCTUnwrap(translations[locale]?["variations"] as? [String: Any])
                    let plural = try XCTUnwrap(variations["plural"] as? [String: [String: Any]])
                    XCTAssertEqual(Set(plural.keys), ["one", "other"])
                    for category in plural.values {
                        let unit = try XCTUnwrap(category["stringUnit"] as? [String: String])
                        XCTAssertEqual(unit["state"], "translated")
                        XCTAssertFalse(try XCTUnwrap(unit["value"]).isEmpty)
                    }
                    let resource = try XCTUnwrap(bundle.url(forResource: "Localizable", withExtension: "stringsdict"))
                    let compiled = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: resource), format: nil) as? [String: Any])
                    XCTAssertNotNil(compiled[key])
                }
            }
        }
    }
    func test_compiledSkipPluralsFormatSingularPluralAndLocaleSpecificZero() throws {
        let texts: [String: [(String, String)]] = [
            "en": [("Skip forward %lld second", "Skip forward %lld seconds"), ("Skip back %lld second", "Skip back %lld seconds")],
            "de": [("%lld Sekunde vorspulen", "%lld Sekunden vorspulen"), ("%lld Sekunde zurückspulen", "%lld Sekunden zurückspulen")],
            "es": [("Avanzar %lld segundo", "Avanzar %lld segundos"), ("Retroceder %lld segundo", "Retroceder %lld segundos")],
            "fr": [("Avancer de %lld seconde", "Avancer de %lld secondes"), ("Reculer de %lld seconde", "Reculer de %lld secondes")],
            "it": [("Avanza di %lld secondo", "Avanza di %lld secondi"), ("Torna indietro di %lld secondo", "Torna indietro di %lld secondi")],
            "nl": [("Spoel %lld seconde vooruit", "Spoel %lld seconden vooruit"), ("Spoel %lld seconde terug", "Spoel %lld seconden terug")]
        ]
        for locale in ["en", "de", "es", "fr", "it", "nl"] {
            let path = try XCTUnwrap(KitLocalization.bundle.path(forResource: locale, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            let resource = try XCTUnwrap(bundle.url(forResource: "Localizable", withExtension: "stringsdict"), locale)
            let compiled = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: resource), format: nil) as? [String: Any])
            for (index, direction) in ["forward", "back"].enumerated() {
                for ending in ["second", "seconds"] {
                    let key = "Skip \(direction) %lld \(ending)"
                    XCTAssertNotNil(compiled[key], "\(locale):\(key)")
                    let format = bundle.localizedString(forKey: key, value: nil, table: "Localizable")
                    for count: Int64 in [0, 1, 2] {
                        let one = count == 1 || (locale == "fr" && count == 0)
                        let pair = try XCTUnwrap(texts[locale])[index]
                        let expected = (one ? pair.0 : pair.1).replacingOccurrences(of: "%lld", with: String(count))
                        XCTAssertEqual(String(format: format, locale: Locale(identifier: locale), count), expected,
                                       "\(locale):\(key):\(count)")
                    }
                }
            }
        }
        XCTAssertEqual(SkipInterval.label(1, .forward), "Skip forward 1 second")
        XCTAssertEqual(SkipInterval.label(2, .forward), "Skip forward 2 seconds")
        XCTAssertEqual(SkipInterval.label(0, .backward), "Skip back 0 seconds")
    }
}
