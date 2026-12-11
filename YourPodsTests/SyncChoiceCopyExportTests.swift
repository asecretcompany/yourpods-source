import XCTest
import UIKit
@testable import YourPods

/// `YourPodsTests/ContractFixtures/sync-choices.en.json` is the English of the app's sync choices, and the web's account-types page and
/// sign-up copy from it. This keeps the file equal to what the app shows, and keeps every
/// entry translated.
@MainActor
final class SyncChoiceCopyExportTests: XCTestCase {
    private typealias C = SyncChoiceCopy
    private static let languages = ["de", "es", "fr", "it", "nl"]

    private func english(_ resource: LocalizedStringResource) -> String {
        var resource = resource
        resource.locale = Locale(identifier: "en")
        return String(localized: resource)
    }

    /// Every resource the copy defines, for the catalog check.
    private var allResources: [LocalizedStringResource] {
        var all: [LocalizedStringResource] = [
            C.chooseTitle, C.chooseSubtitleIPhone, C.chooseSubtitleIPad, C.chooseSubtitleMac,
            C.localTitleIPhone, C.localTitleIPad, C.localTitleMac, C.localLine, C.localTag,
            C.syncTitle, C.syncLine, C.chooseSyncTitle, C.chooseSyncSubtitle,
            C.yourPodsTitle, C.yourPodsLine, C.ownServerTitle, C.ownServerLine, C.syncUnlockTag, C.alreadyAdded,
            C.unlockWithPrice(price: "{price}"), C.unlockWithoutPrice, C.unlockIncluded,
            C.yourPodsCardTitle, C.yourPodsCardLine, C.yourPodsSignIn, C.yourPodsNeedsUnlockOrPro,
            C.syncTierName, C.syncTierPriceOnce(price: "{price}"), C.syncTierPriceUnknown, C.syncTierIncluded,
            C.syncTierBody, C.syncTierButton,
            C.proTierName, C.proPricePerYear(price: "{price}"), C.proTrialThenPrice(trial: "{trial}", price: "{price}"),
            C.proTierPriceUnknown, C.proEarlyAdopter, C.proHeadline, C.proBody, C.proTryFree, C.proSubscribe,
            C.ownServerScreenTitle, C.ownServerScreenLine,
        ]
        for kind in OwnServerKind.allCases { all += [C.serverTitle(kind), C.serverLine(kind)] }
        for feature in C.proFeatures { all += [feature.title, feature.line] }
        return all
    }

    /// The export as the app's copy says it should read.
    private func expectedExport() -> [String: Any] {
        func e(_ r: LocalizedStringResource) -> String { english(r) }
        var serverTypes: [String: Any] = [:]
        for kind in OwnServerKind.allCases {
            serverTypes[kind.rawValue] = ["title": e(C.serverTitle(kind)), "line": e(C.serverLine(kind))]
        }
        return [
            "choose": [
                "title": e(C.chooseTitle), "subtitle": e(C.chooseSubtitleIPhone),
                "subtitleIPad": e(C.chooseSubtitleIPad), "subtitleMac": e(C.chooseSubtitleMac),
            ],
            "choices": [
                "local": ["title": e(C.localTitleIPhone), "titleIPad": e(C.localTitleIPad), "titleMac": e(C.localTitleMac),
                          "line": e(C.localLine), "tag": e(C.localTag)],
                "sync": ["title": e(C.syncTitle), "line": e(C.syncLine), "tag": e(C.syncUnlockTag)],
                "yourpods": ["title": e(C.yourPodsTitle), "line": e(C.yourPodsLine), "tag": e(C.syncUnlockTag)],
                "ownServer": ["title": e(C.ownServerTitle), "line": e(C.ownServerLine), "tag": e(C.syncUnlockTag)],
            ],
            "chooseSync": ["title": e(C.chooseSyncTitle), "subtitle": e(C.chooseSyncSubtitle)],
            "unlockLine": [
                "withPrice": e(C.unlockWithPrice(price: "{price}")),
                "withoutPrice": e(C.unlockWithoutPrice),
                "included": e(C.unlockIncluded),
            ],
            "yourpods": [
                "title": e(C.yourPodsCardTitle), "line": e(C.yourPodsCardLine),
                "signIn": e(C.yourPodsSignIn), "needsUnlockOrPro": e(C.yourPodsNeedsUnlockOrPro),
            ],
            "tiers": [
                "sync": [
                    "name": e(C.syncTierName), "priceOnce": e(C.syncTierPriceOnce(price: "{price}")),
                    "priceUnknown": e(C.syncTierPriceUnknown), "included": e(C.syncTierIncluded),
                    "body": e(C.syncTierBody), "button": e(C.syncTierButton),
                ],
                "pro": [
                    "name": e(C.proTierName), "pricePerYear": e(C.proPricePerYear(price: "{price}")),
                    "trialThenPrice": e(C.proTrialThenPrice(trial: "{trial}", price: "{price}")),
                    "priceUnknown": e(C.proTierPriceUnknown), "earlyAdopter": e(C.proEarlyAdopter),
                    "headline": e(C.proHeadline), "body": e(C.proBody),
                    "buttonTrial": e(C.proTryFree), "buttonSubscribe": e(C.proSubscribe),
                    "features": C.proFeatures.map {
                        ["id": $0.id, "title": e($0.title), "line": e($0.line), "onCard": $0.onCard] as [String: Any]
                    },
                ],
            ],
            "ownServer": ["title": e(C.ownServerScreenTitle), "line": e(C.ownServerScreenLine)],
            "serverTypes": serverTypes,
        ]
    }

    // MARK: - The export

    func test_theWebExport_matchesTheAppCopy() throws {
        let url = LocalizationCatalogFixture.repositoryRoot.appendingPathComponent("YourPodsTests/ContractFixtures/sync-choices.en.json")
        let data = try XCTUnwrap(try? Data(contentsOf: url), "missing \(url.path)")
        var actual = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(actual.removeValue(forKey: "_about"), "the file explains itself to the web team")
        let expected = expectedExport()
        let pretty = try JSONSerialization.data(withJSONObject: expected, options: [.prettyPrinted, .sortedKeys])
        XCTAssertEqual(NSDictionary(dictionary: actual), NSDictionary(dictionary: expected),
                       "YourPodsTests/ContractFixtures/sync-choices.en.json drifted from SyncChoiceCopy. Expected (plus \"_about\"):\n"
                       + String(decoding: pretty, as: UTF8.self))
    }

    // MARK: - The catalog

    func test_everyEntry_isInTheCatalog_inEveryLanguage() throws {
        let url = LocalizationCatalogFixture.repositoryRoot.appendingPathComponent("YourPods/YourPods/Localizable.xcstrings")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try XCTUnwrap(json["strings"] as? [String: Any])
        let keys = Set(allResources.map(\.key))
        XCTAssertGreaterThan(keys.count, 50, "sanity: the whole copy set")
        for key in keys.sorted() {
            guard let entry = strings[key] as? [String: Any] else {
                XCTFail("\(key) is not in the catalog")
                continue
            }
            XCTAssertNotNil(entry["comment"], "\(key) has no translator comment")
            let localizations = (entry["localizations"] as? [String: Any]) ?? [:]
            for language in ["en"] + Self.languages {
                XCTAssertNotNil(localizations[language], "\(key) has no \(language)")
            }
        }
    }

    /// The purchase has one name per language, the form the existing strings
    /// already use ("Sync-Freischaltung", not "Sync Unlock"). Every English entry that names it must carry that form
    /// in each language, and no translation may leave the English name in.
    func test_syncUnlock_isTranslated_withThePlan1Glossary() throws {
        let url = LocalizationCatalogFixture.repositoryRoot.appendingPathComponent("YourPods/YourPods/Localizable.xcstrings")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try XCTUnwrap(json["strings"] as? [String: Any])
        let glossary = [
            "de": "sync-freischaltung", "es": "desbloqueo de sincronización", "fr": "déblocage de la synchronisation",
            "it": "sblocco della sincronizzazione", "nl": "syncontgrendeling",
        ]
        func value(_ key: String, _ language: String) -> String? {
            let localizations = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
            let unit = (localizations?[language] as? [String: Any])?["stringUnit"] as? [String: Any]
            return unit?["value"] as? String
        }
        let keys = strings.keys.filter { $0.hasPrefix("syncChoice.") }.sorted()
        let naming = keys.filter { value($0, "en")?.contains("Sync Unlock") == true }
        XCTAssertGreaterThanOrEqual(naming.count, 4, "sanity: the tag, the Sync body, the Pro body and the sign-in note")
        for key in keys {
            for language in Self.languages {
                let text = value(key, language) ?? ""
                XCTAssertFalse(text.contains("Sync Unlock"), "\(key) \(language) leaves the English name: \(text)")
            }
        }
        for key in naming {
            for (language, form) in glossary {
                XCTAssertTrue((value(key, language) ?? "").lowercased().contains(form),
                              "\(key) \(language) does not use \"\(form)\": \(value(key, language) ?? "")")
            }
        }
    }

    // MARK: - Wording rules

    /// The Sync tier comes with the one-time Sync Unlock and is never called a free account.
    func test_theSyncTier_isNeverCalledFree() {
        for resource in [C.yourPodsTitle, C.yourPodsLine, C.yourPodsCardTitle, C.yourPodsCardLine, C.syncTierName,
                         C.syncTierBody, C.syncTierButton, C.syncTierIncluded, C.syncUnlockTag] {
            XCTAssertFalse(english(resource).lowercased().contains("free"), english(resource))
        }
        for resource in allResources {
            XCTAssertFalse(english(resource).lowercased().contains("free account"), english(resource))
        }
    }

    /// P3 is a privacy tool; nothing here may sound like it removes ads.
    func test_noLine_claimsToBlockAds() {
        for resource in allResources {
            let text = english(resource).lowercased()
            XCTAssertFalse(text.contains("block") || text.contains("ad-free") || text.contains("remove ads"), text)
        }
    }

    /// Mac wording guard: each device variant names its own device, so a Mac never reads "iPhone".
    func test_eachDeviceVariant_namesItsOwnDevice() {
        let cases: [(name: String, text: String, device: String, others: [String])] = [
            ("subtitle iPhone", english(C.chooseSubtitleIPhone), "iPhone", ["iPad", "Mac"]),
            ("subtitle iPad", english(C.chooseSubtitleIPad), "iPad", ["iPhone", "Mac"]),
            ("subtitle Mac", english(C.chooseSubtitleMac), "Mac", ["iPhone", "iPad"]),
            ("local iPhone", english(C.localTitleIPhone), "iPhone", ["iPad", "Mac"]),
            ("local iPad", english(C.localTitleIPad), "iPad", ["iPhone", "Mac"]),
            ("local Mac", english(C.localTitleMac), "Mac", ["iPhone", "iPad"]),
        ]
        for c in cases {
            XCTAssertTrue(c.text.contains(c.device), "\(c.name): \(c.text)")
            for other in c.others {
                XCTAssertFalse(c.text.contains(other), "\(c.name) names \(other): \(c.text)")
            }
        }
    }

    /// The test host is an iPhone or an iPad, never a Mac; `current` picks the copy by idiom.
    func test_theDeviceCopy_followsTheDevice() {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        XCTAssertEqual(SyncChoiceDevice.current, isPad ? .iPad : .iPhone)
        XCTAssertEqual(C.chooseSubtitle.key, isPad ? C.chooseSubtitleIPad.key : C.chooseSubtitleIPhone.key)
        XCTAssertEqual(C.localTitle.key, isPad ? C.localTitleIPad.key : C.localTitleIPhone.key)
    }

    // MARK: - Label selection

    func test_labelSelection_table() {
        let freeWeek = ProductIntroOffer(unit: .week, value: 1, isFreeTrial: true, isEligible: true)
        let cases: [(name: String, actual: LocalizedStringResource, expected: String)] = [
            ("footer, unlocked", C.unlockLine(price: "$0.50", unlocked: true), "syncChoice.unlock.included"),
            ("footer, price", C.unlockLine(price: "$0.50", unlocked: false), "syncChoice.unlock.withPrice"),
            ("EDGE footer, no price", C.unlockLine(price: nil, unlocked: false), "syncChoice.unlock.withoutPrice"),
            ("sync tier, unlocked", C.syncTierPrice(price: "$0.50", unlocked: true), "syncChoice.tier.sync.included"),
            ("sync tier, price", C.syncTierPrice(price: "$0.50", unlocked: false), "syncChoice.tier.sync.priceOnce"),
            ("EDGE sync tier, no price", C.syncTierPrice(price: nil, unlocked: false), "syncChoice.tier.sync.priceUnknown"),
            ("pro, trial", C.proTierPrice(price: "$2.00", trial: freeWeek), "syncChoice.tier.pro.trialThenPrice"),
            ("pro, no trial", C.proTierPrice(price: "$2.00", trial: nil), "syncChoice.tier.pro.pricePerYear"),
            ("EDGE pro, no price", C.proTierPrice(price: nil, trial: freeWeek), "syncChoice.tier.pro.priceUnknown"),
            ("button, trial", C.proButton(price: "$2.00", trial: freeWeek), "syncChoice.tier.pro.tryFree"),
            ("button, no trial", C.proButton(price: "$2.00", trial: nil), "syncChoice.tier.pro.subscribe"),
            ("EDGE button, no price", C.proButton(price: nil, trial: freeWeek), "syncChoice.tier.pro.subscribe"),
        ]
        for c in cases {
            XCTAssertEqual(c.actual.key, c.expected, c.name)
        }
    }

    /// `ProductIntroOffer.localizedDuration` is "" when the formatter fails. A trial that cannot be
    /// written out is no trial line, and the button then reads Subscribe too (never "Try It Free" over a price line
    /// that does not mention a trial).
    func test_EDGE_aTrialWithNoWrittenLength_isNoTrialLine() {
        let cases: [(name: String, length: String?, line: String, button: String)] = [
            ("written", "7 days", "syncChoice.tier.pro.trialThenPrice", "syncChoice.tier.pro.tryFree"),
            ("EDGE empty", "", "syncChoice.tier.pro.pricePerYear", "syncChoice.tier.pro.subscribe"),
            ("EDGE absent", nil, "syncChoice.tier.pro.pricePerYear", "syncChoice.tier.pro.subscribe"),
        ]
        for c in cases {
            XCTAssertEqual(C.proTierPrice(price: "$2.00", trialLength: c.length).key, c.line, c.name)
            XCTAssertEqual(C.proButton(price: "$2.00", trialLength: c.length).key, c.button, c.name)
        }
        XCTAssertEqual(C.proTierPrice(price: nil, trialLength: "7 days").key, "syncChoice.tier.pro.priceUnknown",
                       "EDGE: no price is no price line, trial or not")
        XCTAssertEqual(C.proButton(price: nil, trialLength: "7 days").key, "syncChoice.tier.pro.subscribe",
                       "EDGE: no price is Subscribe, trial or not")
    }

    func test_thePriceLines_carryThePrice() {
        XCTAssertTrue(english(C.unlockWithPrice(price: "$0.50")).contains("$0.50"))
        XCTAssertTrue(english(C.proTrialThenPrice(trial: "7 days", price: "$2.00")).contains("7 days"))
        XCTAssertTrue(english(C.proTrialThenPrice(trial: "7 days", price: "$2.00")).contains("$2.00"))
    }

    /// A paid Pro term unlocks sync for good; a trial, or a refunded charge, grants nothing. The row is
    /// off the card; the Pro sheet still lists it, so its title keeps saying "after you've paid".
    func test_theSyncForGoodRow_carriesItsPaidCondition_andIsOffTheCard() throws {
        let feature = try XCTUnwrap(C.proFeatures.first { $0.id == "syncForGood" })
        XCTAssertFalse(feature.onCard, "not on the Pro card")
        let title = english(feature.title)
        XCTAssertNotEqual(title, "Sync included for good", "the old title promised sync with no condition")
        XCTAssertTrue(title.contains("paid"), "the title carries the condition: \(title)")
        let line = english(feature.line)
        XCTAssertTrue(line.contains("payment"), "the line says a payment went through, not a trial: \(line)")
        XCTAssertTrue(line.contains("cancel"), "cancelling the subscription is what it survives: \(line)")
        XCTAssertFalse(title.lowercased().contains("free") || line.lowercased().contains("free"), "the Sync tier is never called free")
    }

    func test_proFeatures_haveUniqueIDs_andThreeOnTheCard() {
        XCTAssertEqual(Set(C.proFeatures.map(\.id)).count, C.proFeatures.count)
        XCTAssertEqual(C.proFeatures.filter(\.onCard).map(\.id), ["queue", "web", "stats"])
    }

    /// The card shows a feature's title alone, so "listen on any device" rides on the web player's title.
    func test_theWebPlayerTitle_saysListenOnAnyDevice() throws {
        let feature = try XCTUnwrap(C.proFeatures.first { $0.id == "web" })
        XCTAssertTrue(feature.onCard)
        XCTAssertEqual(english(feature.title), "Web player — listen on any device")
    }
}
