import XCTest
@testable import YourPods

final class MacSpeechLocalePolicyTests: XCTestCase {
    func test_feedLanguage_selectsExactThenEquivalentSupportedLocale() {
        let supported = [Locale(identifier: "de-DE"), Locale(identifier: "en-US"), Locale(identifier: "en-GB")]
        let rows: [(String?, String?)] = [("en-GB", "en-GB"), ("en_US", "en-US"),
            ("  de  ", "de-DE"), ("en-AU", "en-US"), (nil, nil), ("", nil), ("  ", nil), ("ja", nil)]
        for (feed, expected) in rows {
            XCTAssertEqual(MacSpeechLocalePolicy.locale(feedLanguage: feed, supported: supported)?.identifier,
                           expected, "Feed language: \(String(describing: feed))")
        }
    }

    func test_scriptDifferences_areNotTreatedAsEquivalent() {
        XCTAssertNil(MacSpeechLocalePolicy.locale(feedLanguage: "zh-Hant", supported: [Locale(identifier: "zh-Hans-CN")]))
        XCTAssertEqual(MacSpeechLocalePolicy.locale(feedLanguage: "zh-Hant-TW", supported: [Locale(identifier: "zh-Hant-HK")])?.identifier, "zh-Hant-HK")
        XCTAssertNil(MacSpeechLocalePolicy.locale(feedLanguage: "en", supported: []))
    }
}
