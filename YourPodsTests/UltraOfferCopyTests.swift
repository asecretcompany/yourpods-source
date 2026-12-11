import XCTest
@testable import YourPods

/// The Ultra offer sheet: its words in six languages, the rules its buttons follow, and the source rules that keep
/// it honest. `UltraOfferCopy` is the words, `UltraOfferSection` reads the model and `UltraOfferContent` draws plain values, and
/// `UltraOfferSheet` is the chrome that closes itself once the account has a plan.
final class UltraOfferCopyTests: XCTestCase {

    private let english = Locale(identifier: "en_US")

    private static let sectionPath = "YourPods/YourPods/Views/Ultra/UltraOfferSection.swift"
    private static let sheetPath = "YourPods/YourPods/Views/Ultra/UltraOfferSheet.swift"
    private static let copyPath = "YourPods/YourPods/Views/Ultra/UltraOfferCopy.swift"

    // MARK: - The words

    private func allKeys() -> Set<String> {
        var keys = Set<String>([
            UltraOfferCopy.title, UltraOfferCopy.pointSummaries, UltraOfferCopy.pointChapters, UltraOfferCopy.pointMoments,
            UltraOfferCopy.pointAllowance, UltraOfferCopy.pointIncludesPro, UltraOfferCopy.renewal, UltraOfferCopy.buy,
            UltraOfferCopy.restore, UltraOfferCopy.confirming, UltraOfferCopy.waitingForApproval, UltraOfferCopy.otherAccount,
            UltraOfferCopy.purchaseFailed, UltraOfferCopy.nothingToRestore, UltraOfferCopy.webBilled, UltraOfferCopy.webBilledAdd,
            UltraOfferCopy.webBilledLink, UltraOfferCopy.doNotShowAgain, UltraOfferCopy.rowTitle, UltraOfferCopy.rowSubtitle,
            UltraOfferCopy.restoreFailed, UltraOfferCopy.confirmed, UltraOfferCopy.hideRowHint, UltraOfferCopy.confirmingOverdue,
            UltraOfferCopy.confirmingSandbox,
        ].map(\.key))
        keys.insert(UltraOfferCopy.price("$1").key)
        keys.insert(UltraOfferCopy.buyLabel(price: "$1").key)
        // The yearly plan.
        keys.insert(UltraOfferCopy.price("$1", plan: .yearly).key)
        keys.insert(UltraOfferCopy.buyLabel(price: "$1", plan: .yearly).key)
        keys.insert(UltraOfferCopy.renewal(for: .yearly).key)
        keys.insert(UltraOfferCopy.planName(.yearly).key)
        keys.insert(UltraOfferCopy.planName(.monthly).key)
        keys.insert(UltraOfferCopy.planChoose.key)
        keys.insert(UltraOfferCopy.saving(33).key)
        return keys
    }

    func test_theKeys_areTheBriefs() {
        let expected: Set<String> = [
            "ultra.offer.title", "ultra.offer.point.summaries", "ultra.offer.point.chapters", "ultra.offer.point.moments",
            "ultra.offer.point.allowance", "ultra.offer.point.includesPro", "ultra.offer.price", "ultra.offer.renewal",
            "ultra.offer.buy", "ultra.offer.buy.a11y", "ultra.offer.restore", "ultra.offer.confirming",
            "ultra.offer.waitingForApproval", "ultra.offer.otherAccount", "ultra.offer.purchaseFailed",
            "ultra.offer.nothingToRestore", "ultra.offer.webBilled", "ultra.offer.webBilled.add", "ultra.offer.webBilled.link",
            "ultra.offer.doNotShowAgain", "ultra.offer.row.title", "ultra.offer.row.subtitle",
            "ultra.offer.restoreFailed", "ultra.offer.confirmed", "ultra.offer.doNotShowAgain.hint",
            "ultra.offer.confirmingOverdue", "ultra.offer.confirmingSandbox",
            "ultra.offer.price.yearly", "ultra.offer.buy.a11y.yearly", "ultra.offer.renewal.yearly", "ultra.offer.plan.yearly",
            "ultra.offer.plan.monthly", "ultra.offer.plan.choose", "ultra.offer.saving",
        ]
        XCTAssertEqual(allKeys(), expected)
    }

    func test_thePoints_areTheFiveInReadingOrder() {
        XCTAssertEqual(UltraOfferCopy.points.map(\.key), [
            "ultra.offer.point.summaries", "ultra.offer.point.chapters", "ultra.offer.point.moments",
            "ultra.offer.point.allowance", "ultra.offer.point.includesPro",
        ])
    }

    func test_eachMessage_hasItsOwnKey() {
        let rows: [(message: UltraOfferModel.Message, key: String)] = [
            (.otherAccount, "ultra.offer.otherAccount"),
            (.purchaseFailed, "ultra.offer.purchaseFailed"),
            (.nothingToRestore, "ultra.offer.nothingToRestore"),
            (.restoreFailed, "ultra.offer.restoreFailed"),
        ]
        for row in rows {
            XCTAssertEqual(UltraOfferCopy.message(row.message).key, row.key, "\(row.message)")
        }
    }

    /// The price is StoreKit's already-localized text and the only figure on the sheet; it is never a number of ours.
    func test_thePriceLine_isTheStoreKitPrice_perMonth() {
        let rows: [(price: String, line: String)] = [("$1.00", "$1.00 per month"), ("1,00 €", "1,00 € per month")]
        for row in rows {
            XCTAssertEqual(String(localized: UltraOfferCopy.price(row.price, locale: english)), row.line)
        }
    }

    /// Subscribe is spoken with the product, the price and the period; with no price it is the button's own word.
    func test_theSubscribeLabel_carriesProductPriceAndPeriod() {
        XCTAssertEqual(UltraOfferCopy.buyAccessibilityLabel(price: "$1.00", locale: english),
                       "Subscribe to YourPods Ultra, $1.00 per month")
        XCTAssertEqual(UltraOfferCopy.buyAccessibilityLabel(price: nil, locale: english), String(localized: UltraOfferCopy.buy))
    }

    // MARK: - The yearly plan

    /// Each plan has its own price line, renewal sentence and Subscribe label. Monthly is exactly today's words and keys (the functions
    /// default to it, so every surface that does not offer yearly draws what it drew before); yearly is the same words a year apart.
    func test_thePlanCopy_followsThePlan_andMonthlyIsTodays() {
        let rows: [(plan: UltraPlan, price: String, line: String, renewalKey: String, label: String)] = [
            (.monthly, "$1.00", "$1.00 per month", "ultra.offer.renewal", "Subscribe to YourPods Ultra, $1.00 per month"),
            (.yearly, "$8.50", "$8.50 per year", "ultra.offer.renewal.yearly", "Subscribe to YourPods Ultra, $8.50 per year"),
            (.yearly, "8,50 €", "8,50 € per year", "ultra.offer.renewal.yearly", "Subscribe to YourPods Ultra, 8,50 € per year"),
        ]
        for row in rows {
            XCTAssertEqual(String(localized: UltraOfferCopy.price(row.price, plan: row.plan, locale: english)), row.line, "\(row.plan)")
            XCTAssertEqual(UltraOfferCopy.renewal(for: row.plan).key, row.renewalKey, "\(row.plan)")
            XCTAssertEqual(UltraOfferCopy.buyAccessibilityLabel(price: row.price, plan: row.plan, locale: english), row.label, "\(row.plan)")
            XCTAssertEqual(UltraOfferCopy.buyAccessibilityLabel(price: nil, plan: row.plan, locale: english),
                           String(localized: UltraOfferCopy.buy), "\(row.plan): no price, the button's own word")
        }
        XCTAssertEqual(UltraOfferCopy.price("$1.00", locale: english).key, UltraOfferCopy.price("$1.00", plan: .monthly, locale: english).key,
                       "monthly is the default")
        XCTAssertEqual(UltraOfferCopy.buyLabel(price: "$1.00").key, "ultra.offer.buy.a11y")
        XCTAssertEqual(UltraOfferCopy.renewal(for: .monthly).key, UltraOfferCopy.renewal.key)
        XCTAssertEqual(String(localized: UltraOfferCopy.planName(.yearly, locale: english)), "Yearly")
        XCTAssertEqual(String(localized: UltraOfferCopy.planName(.monthly, locale: english)), "Monthly")
    }

    /// What Subscribe buys and the price its label speaks: the selected plan while the yearly plan is offered (the view is given a yearly
    /// price), otherwise monthly at the monthly price whatever was selected, so a sheet without yearly is today's sheet.
    func test_subscribe_buysTheSelectedPlan_onlyWhileYearlyIsOffered() {
        let yearly = UltraYearlyPrice(display: "$8.50", savingPercent: 29)
        let rows: [(name: String, price: String?, yearly: UltraYearlyPrice?, selected: UltraPlan, plan: UltraPlan, spoken: String?)] = [
            ("yearly offered, yearly selected", "$1.00", yearly, .yearly, .yearly, "$8.50"),
            ("yearly offered, monthly selected", "$1.00", yearly, .monthly, .monthly, "$1.00"),
            ("yearly not offered, yearly selected (the model's default)", "$1.00", nil, .yearly, .monthly, "$1.00"),
            ("yearly not offered, monthly selected", "$1.00", nil, .monthly, .monthly, "$1.00"),
            ("no price at all", nil, nil, .yearly, .monthly, nil),
        ]
        for row in rows {
            let subscribe = UltraOfferContent.subscribe(price: row.price, yearlyPrice: row.yearly, selectedPlan: row.selected)
            XCTAssertEqual(subscribe.plan, row.plan, row.name)
            XCTAssertEqual(subscribe.price, row.spoken, row.name)
        }
    }

    /// The plan choice is part of the offer (Buy) alone, built once inside `purchase` where it replaces the single price line; the
    /// renewal sentence and Subscribe's spoken label follow the plan Subscribe buys. The section hands the model's yearly price, the plan
    /// it will buy and its `select(_:)` to the content, and preselects yearly every time the offer appears (the model keeps one selection
    /// for every surface).
    func test_thePlanChoice_isPartOfThePurchase_andFollowsTheModel() throws {
        let code = try compact(Self.sectionPath)
        XCTAssertEqual(code.components(separatedBy: "UltraPlanPicker(").count - 1, 1, "one plan choice")
        let purchase = try XCTUnwrap(braced("privatevarpurchase:someView{", in: code), "the purchase part")
        for needle in ["UltraPlanPicker(monthlyPrice:price,yearly:yearlyPrice,selected:subscription.plan,onSelect:onSelectPlan)"
                        + ".disabled(!Self.pickerIsEnabled(isBuying:isBuying,isRestoring:isRestoring))",
                       "Text(UltraOfferCopy.price(price))", "Text(UltraOfferCopy.renewal(for:subscription.plan))",
                       ".accessibilityLabel(UltraOfferCopy.buyAccessibilityLabel(price:subscription.price,plan:subscription.plan))",
                       "Self.subscribe(price:price,yearlyPrice:yearlyPrice,selectedPlan:selectedPlan)"] {
            XCTAssertTrue(purchase.inside.contains(needle), "the purchase part must contain \(needle)")
        }
        let section = try XCTUnwrap(braced("structUltraOfferSection:View{", in: code), "the section")
        for needle in ["yearlyPrice:model.yearlyPrice", "selectedPlan:model.planToBuy", "onSelectPlan:{model.select($0)}",
                       ".onAppear{model.select(.yearly)}"] {
            XCTAssertTrue(section.inside.contains(needle), "the section must contain \(needle)")
        }
    }

    /// "Save N%" reads the whole percent in the listener's own number format (French and German put a space before the sign), from the
    /// saving the device's two App Store prices give; the app never writes the figure itself.
    func test_theSaving_isALocaleFormattedPercent() {
        XCTAssertEqual(UltraOfferCopy.percentText(33, locale: english), "33%")
        XCTAssertEqual(String(localized: UltraOfferCopy.saving(33, locale: english)), "Save 33%")
        XCTAssertEqual(String(localized: UltraOfferCopy.saving(5, locale: english)), "Save 5%")
        for identifier in ["fr_FR", "de_DE"] {
            let text = UltraOfferCopy.percentText(33, locale: Locale(identifier: identifier))
            XCTAssertTrue(text.contains("33") && text.contains("%"), "\(identifier): \(text)")
            XCTAssertGreaterThan(text.count, 3, "\(identifier): a space before the sign: \(text)")
        }
    }

    // MARK: - The catalog

    private func catalogStrings() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Localizable.xcstrings")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        return try XCTUnwrap((object as? [String: Any])?["strings"] as? [String: Any])
    }

    private func unit(_ key: String, _ locale: String, in strings: [String: Any]) -> [String: Any]? {
        let entry = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?[locale] as? [String: Any]
        return entry?["stringUnit"] as? [String: Any]
    }

    private func englishValues(_ strings: [String: Any]) -> [(key: String, value: String)] {
        strings.keys.filter { $0.hasPrefix("ultra.offer.") }.sorted().compactMap { key in
            (unit(key, "en", in: strings)?["value"] as? String).map { (key, $0) }
        }
    }

    /// Every key the code can return, and no other `ultra.offer.*` key, is in the catalog in English, German, Spanish, French, Italian and
    /// Dutch with every translation marked translated, and each translation keeps the English's format specifiers (a dropped `%@` is a
    /// crash in that language alone).
    func test_everyKey_existsInSixLanguages() throws {
        let strings = try catalogStrings()
        let used = allKeys()
        XCTAssertEqual(Set(strings.keys.filter { $0.hasPrefix("ultra.offer.") }), used,
                       "an ultra.offer.* key the code never returns, or one the catalog lacks")

        let specifier = try NSRegularExpression(pattern: #"%(?:\d+\$)?[@dlsf]+"#)
        func specifiers(_ text: String) -> [String] {
            specifier.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
                Range($0.range, in: text).map { String(text[$0]) }
            }
        }
        for key in used.sorted() {
            let en = try XCTUnwrap(unit(key, "en", in: strings)?["value"] as? String, "\(key): no English")
            XCTAssertFalse(en.isEmpty, "\(key): empty English")
            for locale in ["de", "es", "fr", "it", "nl"] {
                let text = unit(key, locale, in: strings)?["value"] as? String
                XCTAssertFalse(text?.isEmpty ?? true, "\(key): no \(locale)")
                XCTAssertEqual(specifiers(text ?? ""), specifiers(en), "\(key) (\(locale)): format specifiers")
                XCTAssertEqual(unit(key, locale, in: strings)?["state"] as? String, "translated", "\(key) (\(locale))")
            }
        }
        for key in ["ultra.offer.price", "ultra.offer.buy.a11y", "ultra.offer.price.yearly", "ultra.offer.buy.a11y.yearly"] {
            XCTAssertEqual(specifiers(try XCTUnwrap(unit(key, "en", in: strings)?["value"] as? String)), ["%@"],
                           "\(key): the price is the one argument")
        }
        XCTAssertEqual(specifiers(try XCTUnwrap(unit("ultra.offer.saving", "en", in: strings)?["value"] as? String)), ["%@"],
                       "the formatted percent is the one argument")
    }

    /// The offer carries no episode figure and no trial: no digit anywhere in the English (the price is the `%@` StoreKit fills in), and
    /// none of the words for a trial, a free period or credits.
    func test_copy_hasNoFigureAndNoTrial() throws {
        let values = englishValues(try catalogStrings())
        XCTAssertEqual(values.count, allKeys().count, "the scan lost a key")
        for (key, value) in values {
            XCTAssertNil(value.range(of: #"[0-9]"#, options: .regularExpression), "\(key) has a figure: \(value)")
            XCTAssertNil(value.range(of: #"(?i)trial|free|credit"#, options: .regularExpression), "\(key) names a trial or credits: \(value)")
        }
    }

    func test_theFigureAndTrialPattern_catchesThePlantedWords_andNotTheRightOnes() {
        for planted in ["50 episodes", "Try it free", "A free week", "Your credits", "Start your trial"] {
            XCTAssertTrue(planted.range(of: #"[0-9]"#, options: .regularExpression) != nil
                          || planted.range(of: #"(?i)trial|free|credit"#, options: .regularExpression) != nil, planted)
        }
        for fine in ["%@ per month", "Works on a monthly allowance of episodes", "Renews every month until you cancel."] {
            XCTAssertNil(fine.range(of: #"[0-9]"#, options: .regularExpression), fine)
            XCTAssertNil(fine.range(of: #"(?i)trial|free|credit"#, options: .regularExpression), fine)
        }
    }

    /// The English is the brief's copy, word for word.
    func test_theEnglish_isTheBriefsCopy() throws {
        let expected: [String: String] = [
            "ultra.offer.title": "YourPods Ultra",
            "ultra.offer.point.summaries": "Summaries and key points, so you can decide what to hear",
            "ultra.offer.point.chapters": "Chapters and topics you can jump to",
            "ultra.offer.point.moments": "Moments worth hearing, ready for Up Next",
            "ultra.offer.point.allowance": "Works on a monthly allowance of episodes",
            "ultra.offer.point.includesPro": "Includes everything in YourPods Pro",
            "ultra.offer.price": "%@ per month",
            "ultra.offer.renewal": "Renews every month until you cancel. Cancel any time in the App Store.",
            "ultra.offer.buy": "Subscribe",
            "ultra.offer.buy.a11y": "Subscribe to YourPods Ultra, %@ per month",
            "ultra.offer.restore": "Restore Purchases",
            "ultra.offer.confirming": "Your purchase is being confirmed. This can take a minute.",
            "ultra.offer.waitingForApproval": "Waiting for approval",
            "ultra.offer.otherAccount": "This purchase belongs to another YourPods account. Sign in to that account to use it.",
            "ultra.offer.purchaseFailed": "Something went wrong with the purchase. If you were charged, Ultra will appear shortly. Otherwise, try again.",
            "ultra.offer.nothingToRestore": "No Ultra purchase was found for this account.",
            "ultra.offer.webBilled": "Your Pro is billed on the web.",
            "ultra.offer.webBilled.add": "Add Ultra in your YourPods account.",
            "ultra.offer.webBilled.link": "Open your YourPods account",
            "ultra.offer.doNotShowAgain": "Don't show again",
            "ultra.offer.row.title": "YourPods Ultra",
            "ultra.offer.row.subtitle": "Summaries, chapters and key moments for your episodes",
            "ultra.offer.restoreFailed": "Couldn't check your purchases. Try again.",
            "ultra.offer.confirmed": "YourPods Ultra is on.",
            "ultra.offer.doNotShowAgain.hint": "Hides the YourPods Ultra row in Settings on this device.",
            "ultra.offer.confirmingOverdue": "This is taking longer than expected. If Ultra doesn't appear, contact support.",
            "ultra.offer.confirmingSandbox": "Test purchases unlock Ultra only on accounts enabled for testing.",
            "ultra.offer.price.yearly": "%@ per year",
            "ultra.offer.buy.a11y.yearly": "Subscribe to YourPods Ultra, %@ per year",
            "ultra.offer.renewal.yearly": "Renews every year until you cancel. Cancel any time in the App Store.",
            "ultra.offer.plan.yearly": "Yearly",
            "ultra.offer.plan.monthly": "Monthly",
            "ultra.offer.plan.choose": "Choose your plan",
            "ultra.offer.saving": "Save %@",
        ]
        let strings = try catalogStrings()
        for (key, english) in expected {
            XCTAssertEqual(unit(key, "en", in: strings)?["value"] as? String, english, key)
        }
        XCTAssertEqual(Set(expected.keys), allKeys())
    }

    /// The words the offer reuses from elsewhere in the app are the exact translations those keys already carry.
    func test_theReusedWords_areTheAppsOwn() throws {
        let strings = try catalogStrings()
        let reused: [(key: String, from: String)] = [
            ("ultra.offer.buy", "syncChoice.tier.pro.subscribe"),
            ("ultra.offer.restore", "Restore Purchases"),
            ("ultra.offer.doNotShowAgain", "Don't show this again"),
            ("ultra.offer.title", "ultra.name"),
            ("ultra.offer.row.title", "ultra.name"),
        ]
        for row in reused {
            for locale in ["de", "es", "fr", "it", "nl"] {
                XCTAssertEqual(unit(row.key, locale, in: strings)?["value"] as? String,
                               unit(row.from, locale, in: strings)?["value"] as? String, "\(row.key) (\(locale)) vs \(row.from)")
            }
        }
    }

    /// The yearly words are the monthly ones a year apart, in each language: the renewal's second sentence (cancel in the App Store) is
    /// the monthly one's, the Subscribe label is the monthly one's up to the price, and "Monthly" is the word the allowance ring already
    /// uses ("Monthly · 40% left").
    func test_theYearlyWords_areTheMonthlyOnesAYearApart() throws {
        let strings = try catalogStrings()
        func value(_ key: String, _ locale: String) throws -> String {
            try XCTUnwrap(unit(key, locale, in: strings)?["value"] as? String, "\(key) (\(locale))")
        }
        for locale in ["en", "de", "es", "fr", "it", "nl"] {
            let monthlyRenewal = try value("ultra.offer.renewal", locale)
            let yearlyRenewal = try value("ultra.offer.renewal.yearly", locale)
            let cancel = try XCTUnwrap(monthlyRenewal.components(separatedBy: ". ").last, locale)
            XCTAssertTrue(yearlyRenewal.hasSuffix(". " + cancel), "\(locale): the yearly renewal ends with '\(cancel)': \(yearlyRenewal)")
            XCTAssertNotEqual(yearlyRenewal, monthlyRenewal, locale)

            let monthlyLabel = try value("ultra.offer.buy.a11y", locale)
            let yearlyLabel = try value("ultra.offer.buy.a11y.yearly", locale)
            let upToPrice = try XCTUnwrap(monthlyLabel.components(separatedBy: "%@").first, locale)
            XCTAssertTrue(yearlyLabel.hasPrefix(upToPrice + "%@"), "\(locale): the yearly label starts '\(upToPrice)%@': \(yearlyLabel)")

            let gauge = try value("ultra.gauge.month", locale)
            XCTAssertEqual(try value("ultra.offer.plan.monthly", locale), gauge.components(separatedBy: " · ").first, locale)
        }
    }

    /// The two lines of an overdue confirmation, in six languages: "contact support" in each language's words for it in the app's other
    /// support line (`syncUnlock.proof.limitReached`, "… Contact support for help."), and no figure, no address, no link, no banned word.
    func test_theOverdueLines_useTheAppsContactSupport_andNameNoAddress() throws {
        let strings = try catalogStrings()
        /// Lower-cased, with the typographic apostrophe the offer sheet writes read as the plain one.
        func plain(_ text: String?) -> String { (text ?? "").lowercased().replacingOccurrences(of: "’", with: "'") }
        let contactSupport = ["en": "contact support", "de": "wende dich an den support", "es": "ponte en contacto con el soporte",
                              "fr": "contactez l'assistance", "it": "contatta l'assistenza", "nl": "neem contact op met de support"]
        for (locale, phrase) in contactSupport.sorted(by: { $0.key < $1.key }) {
            XCTAssertTrue(plain(unit("syncUnlock.proof.limitReached", locale, in: strings)?["value"] as? String).contains(phrase),
                          "\(locale): the app's own words are '\(phrase)'")
            XCTAssertTrue(plain(unit("ultra.offer.confirmingOverdue", locale, in: strings)?["value"] as? String).contains(phrase),
                          "\(locale): the overdue line reuses '\(phrase)'")
        }
        for key in ["ultra.offer.confirmingOverdue", "ultra.offer.confirmingSandbox"] {
            for locale in ["en", "de", "es", "fr", "it", "nl"] {
                let text = try XCTUnwrap(unit(key, locale, in: strings)?["value"] as? String, "\(key) (\(locale))")
                XCTAssertNil(text.range(of: #"[0-9]"#, options: .regularExpression), "\(key) (\(locale)): a figure: \(text)")
                XCTAssertNil(text.range(of: #"(?i)@|https?:|www\.|\.com|\.app"#, options: .regularExpression),
                             "\(key) (\(locale)): an address or a link: \(text)")
            }
            let english = try XCTUnwrap(unit(key, "en", in: strings)?["value"] as? String)
            XCTAssertNil(english.range(of: #"(?i)credit|beta|hold|expire|refill|top.?up|trial|free|ad.?block"#, options: .regularExpression),
                         "\(key): \(english)")
        }
    }

    func test_subscribeRestoreAndThePlanChoice_followWhatIsInFlight() {
        let subscribe: [(price: String?, buying: Bool, restoring: Bool, enabled: Bool)] = [
            ("$1.00", false, false, true),
            ("$1.00", true, false, false),   // buying: disabled, and the button shows its spinner
            ("$1.00", false, true, false),   // a restore is not interrupted by a second purchase
            (nil, false, false, false),      // no price (the policy requires one): no price line and no way to buy
            (nil, true, true, false),
        ]
        for row in subscribe {
            XCTAssertEqual(UltraOfferContent.subscribeIsEnabled(price: row.price, isBuying: row.buying, isRestoring: row.restoring),
                           row.enabled, "subscribe: price \(row.price ?? "nil"), buying \(row.buying), restoring \(row.restoring)")
        }
        let restore: [(buying: Bool, restoring: Bool, enabled: Bool)] = [
            (false, false, true), (true, false, false), (false, true, false), (true, true, false),
        ]
        for row in restore {
            XCTAssertEqual(UltraOfferContent.restoreIsEnabled(isBuying: row.buying, isRestoring: row.restoring), row.enabled,
                           "restore: buying \(row.buying), restoring \(row.restoring)")
            // The plan choice waits as Restore does: a pick mid-purchase would relabel Subscribe while the other plan is bought.
            XCTAssertEqual(UltraOfferContent.pickerIsEnabled(isBuying: row.buying, isRestoring: row.restoring), row.enabled,
                           "plan choice: buying \(row.buying), restoring \(row.restoring)")
        }
    }

    private static let someURL = URL(string: "https://account.yourpods.app/#ultra")
    private static let plan = UltraOfferState.plan(place: .appStore, date: .none, manage: .none)

    /// The sheet closes itself when the account has a plan (Ultra is on) or nothing to show; it never closes while a purchase is being
    /// confirmed, because the listener is waiting on exactly that screen.
    func test_theSheet_closesForAPlanOrNothing_andNeverWhileConfirming() {
        let rows: [(name: String, state: UltraOfferState?, closes: Bool)] = [
            ("buy", .buy, false),
            ("confirming", .confirming(waitingForApproval: false), false),
            ("waiting for approval", .confirming(waitingForApproval: true), false),
            ("web-billed Pro, no link", .webBilledPro(link: nil), false),
            ("web-billed Pro, link", .webBilledPro(link: Self.someURL), false),
            ("plan", Self.plan, true),
            ("plan, renewing on the web", .plan(place: .web, date: .renews(Date(timeIntervalSince1970: 1_800_000_000)), manage: .appleSheet), true),
            ("nothing", UltraOfferState.nothing, true),
            ("no model (a Mac sheet inherits no environment)", nil, true),
        ]
        for row in rows {
            XCTAssertEqual(UltraOfferSheet.shouldDismiss(for: row.state), row.closes, row.name)
        }
    }

    /// "YourPods Ultra is on." is announced only when confirming ends because the session says Ultra. The sheet usually sees confirming
    /// turn into nothing first (the session flips before the plan's reload lands), and an account switch or a sign-out makes that same
    /// change with Ultra off, so the state alone cannot decide.
    func test_theSheet_announcesUltraIsOn_onlyWhenTheSessionEndsConfirming() {
        let confirming = UltraOfferState.confirming(waitingForApproval: false)
        let approval = UltraOfferState.confirming(waitingForApproval: true)
        let rows: [(name: String, old: UltraOfferState?, new: UltraOfferState?, ultraIsOn: Bool, announces: Bool)] = [
            ("confirming, then nothing, Ultra on: the reload has not landed", confirming, .nothing, true, true),
            ("confirming, then the plan, Ultra on", confirming, Self.plan, true, true),
            ("waiting for approval, then nothing, Ultra on", approval, .nothing, true, true),
            ("confirming, then nothing, Ultra off: an account switch", confirming, .nothing, false, false),
            ("confirming, then the plan, Ultra off: RevenueCat's snapshot cleared", confirming, Self.plan, false, false),
            ("confirming, then no model", confirming, nil, false, false),
            ("the first look at a confirming sheet", confirming, confirming, false, false),
            ("waiting for approval, then being confirmed", approval, confirming, false, false),
            ("buy, then the plan: not a purchase this sheet was confirming", .buy, Self.plan, true, false),
            ("nothing, then nothing", .nothing, .nothing, true, false),
            ("no model, then the plan", nil, Self.plan, true, false),
        ]
        for row in rows {
            XCTAssertEqual(UltraOfferSheet.announcesUltraIsOn(from: row.old, to: row.new, ultraIsOn: row.ultraIsOn), row.announces, row.name)
        }
    }

    /// The sheet closes itself right after the announcement, and a closing screen cuts off an ordinary announcement: it goes out at high
    /// priority, in the confirmed words.
    @MainActor
    func test_theConfirmedAnnouncement_isHighPriority_andSaysUltraIsOn() {
        let spoken = UltraOfferSheet.confirmedAnnouncement()
        XCTAssertEqual(String(spoken.characters), String(localized: UltraOfferCopy.confirmed))
        XCTAssertEqual(spoken.runs.first?.accessibilitySpeechAnnouncementPriority, .high)
    }

    /// The announcement is posted where the sheet observes the state change, before it closes itself, and the model posts nothing.
    func test_theSheet_postsTheAnnouncement_whereItSeesTheChange_beforeItCloses() throws {
        let sheet = try compact(Self.sheetPath)
        let handler = try XCTUnwrap(braced(".onChange(of:model?.state,initial:true){", in: sheet), "the sheet's one state observer")
        XCTAssertEqual(sheet.components(separatedBy: ".onChange(of:model?.state").count - 1, 1)
        let rule = try XCTUnwrap(handler.inside.range(of: "Self.announcesUltraIsOn(from:old,to:new,ultraIsOn:model?.ultraIsOn??false)"),
                                 "the rule decides, from the change and the session")
        let post = try XCTUnwrap(handler.inside.range(of: "AccessibilityNotification.Announcement(Self.confirmedAnnouncement()).post()"))
        let close = try XCTUnwrap(handler.inside.range(of: "dismiss()"))
        XCTAssertLessThan(rule.lowerBound, post.lowerBound)
        XCTAssertLessThan(post.lowerBound, close.lowerBound, "announced before the sheet closes")
        XCTAssertEqual(sheet.components(separatedBy: "AccessibilityNotification.Announcement(").count - 1, 1, "the one post in the sheet")
        let model = try compact("YourPods/YourPods/State/UltraOfferModel.swift")
        XCTAssertFalse(model.contains("AccessibilityNotification"), "the model announces nothing")
    }

    /// What the confirming arm says, each line announced: Ask to Buy waits for approval whatever else holds; a confirmation that is not
    /// overdue is on its way; an overdue one says what to do, and on a development or TestFlight build adds why a test purchase may never
    /// unlock Ultra. The sandbox line never appears alone.
    func test_theConfirmingLines_followTheRule() {
        let rows: [(name: String, approval: Bool, overdue: Bool, sandbox: Bool, keys: [String])] = [
            ("being confirmed", false, false, false, ["ultra.offer.confirming"]),
            ("being confirmed, a test build", false, false, true, ["ultra.offer.confirming"]),
            ("overdue", false, true, false, ["ultra.offer.confirmingOverdue"]),
            ("overdue, a test build", false, true, true, ["ultra.offer.confirmingOverdue", "ultra.offer.confirmingSandbox"]),
            ("Ask to Buy", true, false, false, ["ultra.offer.waitingForApproval"]),
            ("Ask to Buy, a test build", true, false, true, ["ultra.offer.waitingForApproval"]),
            ("Ask to Buy is never overdue", true, true, true, ["ultra.offer.waitingForApproval"]),
        ]
        for row in rows {
            XCTAssertEqual(UltraOfferContent.confirmingLines(waitingForApproval: row.approval, isOverdue: row.overdue,
                                                             isSandboxBuild: row.sandbox).map(\.key), row.keys, row.name)
        }
    }

    /// While a purchase is being confirmed, Restore Purchases is offered only once the confirmation is overdue, so the listener has
    /// something to do; never for Ask to Buy. Where it is offered it is the offer's own Restore, enabled by `restoreIsEnabled`, with the
    /// offer's message line under it (`armViolations` holds both to the `.buy` arm and this branch).
    func test_restore_isOfferedWhileConfirming_onlyWhenOverdue() {
        let rows: [(name: String, approval: Bool, overdue: Bool, offered: Bool)] = [
            ("being confirmed", false, false, false),
            ("overdue", false, true, true),
            ("Ask to Buy", true, false, false),
            ("Ask to Buy is never overdue", true, true, false),
        ]
        for row in rows {
            XCTAssertEqual(UltraOfferContent.offersRestoreWhileConfirming(waitingForApproval: row.approval, isOverdue: row.overdue),
                           row.offered, row.name)
        }
    }

    /// What the sheet says beyond its fixed text, by state: the confirming lines, and the message under Restore. The offer (Buy) draws every
    /// message, as before. The overdue confirming arm draws only what a restore came to: a purchase's failure text points at a Subscribe that
    /// arm does not have, and promises Ultra "shortly" beside "taking longer than expected". Where Restore is not drawn there is no message.
    func test_theNews_followsTheRule() {
        typealias Message = UltraOfferModel.Message
        let all: [Message?] = [nil, .otherAccount, .restoreFailed, .nothingToRestore, .purchaseFailed]
        func key(_ message: Message?) -> String? { message.map { UltraOfferCopy.message($0).key } }
        let confirming = UltraOfferState.confirming(waitingForApproval: false)
        let approval = UltraOfferState.confirming(waitingForApproval: true)
        var rows: [(name: String, state: UltraOfferState, message: Message?, overdue: Bool, sandbox: Bool, lines: [String], shown: String?)] = []
        for message in all {
            let name = message.map { "\($0)" } ?? "no message"
            rows.append(("Buy, \(name): every message, as before", .buy, message, false, false, [], key(message)))
            rows.append(("being confirmed, \(name): no Restore, no message", confirming, message, false, false,
                         ["ultra.offer.confirming"], nil))
            let restoreResult: Message? = message == .purchaseFailed ? nil : message
            rows.append(("overdue, \(name): a restore's result only", confirming, message, true, false,
                         ["ultra.offer.confirmingOverdue"], key(restoreResult)))
            rows.append(("overdue on a test build, \(name)", confirming, message, true, true,
                         ["ultra.offer.confirmingOverdue", "ultra.offer.confirmingSandbox"], key(restoreResult)))
            rows.append(("Ask to Buy, \(name)", approval, message, false, false, ["ultra.offer.waitingForApproval"], nil))
            rows.append(("web-billed Pro, \(name)", .webBilledPro(link: Self.someURL), message, false, false, [], nil))
            rows.append(("plan, \(name)", Self.plan, message, false, false, [], nil))
            rows.append(("nothing, \(name)", .nothing, message, true, true, [], nil))
        }
        for row in rows {
            let news = UltraOfferContent.news(for: row.state, message: row.message, isOverdue: row.overdue, isSandboxBuild: row.sandbox)
            XCTAssertEqual(news.lines.map(\.key), row.lines, "\(row.name): lines")
            XCTAssertEqual(news.message?.key, row.shown, "\(row.name): message")
        }
        XCTAssertEqual(rows.count, 40)
    }

    /// One VoiceOver announcement per update, never two that can cut each other off: what appeared or changed, the lines first, then the
    /// message, joined. The first look (`onChange(initial:)` reports it with the old value equal to the new) says everything there is.
    func test_oneAnnouncementPerUpdate() {
        let overdue = [UltraOfferCopy.confirmingOverdue, UltraOfferCopy.confirmingSandbox]
        let confirming = [UltraOfferCopy.confirming]
        func news(_ lines: [LocalizedStringResource], _ message: LocalizedStringResource? = nil) -> UltraOfferNews {
            UltraOfferNews(lines: lines, message: message)
        }
        let failed = UltraOfferCopy.restoreFailed
        let other = UltraOfferCopy.otherAccount
        let rows: [(name: String, old: UltraOfferNews, new: UltraOfferNews, spoken: [String])] = [
            ("first look: the lines and a message together, in one announcement", news(overdue, other), news(overdue, other),
             ["ultra.offer.confirmingOverdue", "ultra.offer.confirmingSandbox", "ultra.offer.otherAccount"]),
            ("first look: lines only", news(confirming), news(confirming), ["ultra.offer.confirming"]),
            ("first look: a message only (Buy)", news([], failed), news([], failed), ["ultra.offer.restoreFailed"]),
            ("first look: nothing", news([]), news([]), []),
            ("the lines and a message change in the same update: one announcement", news(confirming), news(overdue, failed),
             ["ultra.offer.confirmingOverdue", "ultra.offer.confirmingSandbox", "ultra.offer.restoreFailed"]),
            ("a message appears under unchanged lines: the message alone", news(overdue), news(overdue, failed), ["ultra.offer.restoreFailed"]),
            ("the message changes: the new message alone", news(overdue, failed), news(overdue, other), ["ultra.offer.otherAccount"]),
            ("the message goes: nothing to say", news(overdue, failed), news(overdue), []),
            ("the lines change, the message stays: the lines alone", news(confirming, other), news(overdue, other),
             ["ultra.offer.confirmingOverdue", "ultra.offer.confirmingSandbox"]),
            ("the lines go and a message appears (confirming, then Buy): the message alone", news(confirming), news([], failed),
             ["ultra.offer.restoreFailed"]),
            ("everything goes (the sheet closes): nothing", news(overdue, other), news([]), []),
        ]
        for row in rows {
            XCTAssertEqual(UltraOfferContent.announcement(from: row.old, to: row.new).map(\.key), row.spoken, row.name)
        }
    }

    /// "Don't show again" hides the Settings row, so it is offered only where the row may go: never while a purchase is being confirmed (the
    /// row is how the listener comes back to it) and never for a plan. Where it is offered it waits, like Restore, while a purchase or a
    /// restore is in flight: hiding the row then would hide the way back to the answer.
    func test_doNotShowAgain_isOfferedOnlyWhereTheRowMayBeHidden_andWaitsWhileBuyingOrRestoring() {
        let rows: [(name: String, state: UltraOfferState, buying: Bool, restoring: Bool, expected: UltraOfferContent.DoNotShowAgain)] = [
            ("buy, idle", .buy, false, false, .enabled),
            ("buy, buying", .buy, true, false, .disabled),
            ("buy, restoring", .buy, false, true, .disabled),
            ("buy, both", .buy, true, true, .disabled),
            ("web-billed Pro, no link, idle", .webBilledPro(link: nil), false, false, .enabled),
            ("web-billed Pro, no link, buying", .webBilledPro(link: nil), true, false, .disabled),
            ("web-billed Pro, link, idle", .webBilledPro(link: Self.someURL), false, false, .enabled),
            ("web-billed Pro, link, restoring", .webBilledPro(link: Self.someURL), false, true, .disabled),
            ("confirming, idle", .confirming(waitingForApproval: false), false, false, .hidden),
            ("confirming, buying", .confirming(waitingForApproval: false), true, false, .hidden),
            ("waiting for approval, restoring", .confirming(waitingForApproval: true), false, true, .hidden),
            ("plan, idle", Self.plan, false, false, .hidden),
            ("nothing, both", .nothing, true, true, .hidden),
        ]
        for row in rows {
            XCTAssertEqual(UltraOfferContent.doNotShowAgain(for: row.state, isBuying: row.buying, isRestoring: row.restoring),
                           row.expected, row.name)
        }
    }

    /// The German and French lines that repeat words the app already says use them as the app does: "Waiting for approval" is the Mac Extras
    /// pending line's first sentence, without its full stop (a status line, like the other Ultra status lines), and the French Subscribe label
    /// starts with the button's own word, apostrophe included.
    func test_theStatusAndSubscribeWords_matchTheAppsOwn() throws {
        let strings = try catalogStrings()
        let pending = try XCTUnwrap(unit("macUnlock.pending", "de", in: strings)?["value"] as? String)
        let firstSentence = try XCTUnwrap(pending.components(separatedBy: ".").first)
        XCTAssertEqual(unit("ultra.offer.waitingForApproval", "de", in: strings)?["value"] as? String, firstSentence)
        XCTAssertEqual(firstSentence, "Warten auf Genehmigung")
        let subscribe = try XCTUnwrap(unit("ultra.offer.buy", "fr", in: strings)?["value"] as? String)
        let label = try XCTUnwrap(unit("ultra.offer.buy.a11y", "fr", in: strings)?["value"] as? String)
        XCTAssertTrue(label.hasPrefix(subscribe + " "), "the French label starts with the button's word as written: \(label)")
    }

    /// Each `LocalizedStringResource`'s `comment:` in the source is its catalog comment, word for word (the repo's convention): a source
    /// comment that differs is what Xcode's catalog rewrite "corrects", burying a real change in its diff. The scan must find every key.
    func test_sourceComments_matchTheCatalog() throws {
        let strings = try catalogStrings()
        let resource = try NSRegularExpression(pattern:
            #"LocalizedStringResource\(\s*"([A-Za-z0-9_.]+)"(?:[^"]|"(?:[^"\\]|\\.)*")*?comment:\s*"((?:[^"\\]|\\.)*)""#)
        let rows: [(path: String, keys: Int)] = [
            (Self.copyPath, allKeys().count),
            ("YourPods/YourPods/Views/Ultra/UltraPlanLine.swift", 6),
        ]
        for row in rows {
            let text = try source(row.path)
            let found = resource.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match -> (String, String)? in
                guard let key = Range(match.range(at: 1), in: text), let comment = Range(match.range(at: 2), in: text) else { return nil }
                return (String(text[key]), text[comment].replacingOccurrences(of: #"\""#, with: "\""))
            }
            XCTAssertEqual(Set(found.map(\.0)).count, row.keys, "\(row.path): the scan lost a key")
            for (key, comment) in found {
                XCTAssertEqual(comment, (strings[key] as? [String: Any])?["comment"] as? String, "\(row.path): \(key)")
            }
        }
    }

    /// "Don't show again" says what it does to VoiceOver (it hides the Settings row on this device), and is drawn exactly as the Pro sheet
    /// draws its own: the same caption in the same secondary colour, so neither is less legible than the other.
    func test_doNotShowAgain_hasAHint_andThePro_sheetsLook() throws {
        let section = try compact(Self.sectionPath)
        let button = try XCTUnwrap(braced("Button(action:onDoNotShowAgain){", in: section), "the button")
        XCTAssertTrue(button.inside.contains("Text(UltraOfferCopy.doNotShowAgain).font(.caption).foregroundStyle(.secondary)"))
        XCTAssertTrue(button.after.hasPrefix(".accessibilityHint(String(localized:UltraOfferCopy.hideRowHint))"),
                      "the hint is on the button")
        let pro = try compact("YourPods/YourPods/Views/ProPaywallView.swift")
        XCTAssertTrue(pro.contains("Button(action:onDoNotAskAgain){Text(\"\").font(.caption).foregroundStyle(.secondary)}"),
                      "the Pro sheet's control looks the same (strings are blanked in the scan)")
    }

    /// On the Mac the sheet is a window: it opens at least as large as the app's other account sheets (`SyncSetupView`, where the Pro
    /// offer sits, and the account form's privacy sheet), and the size is the Mac's alone.
    func test_theSheet_hasTheMacsMinimumSize() throws {
        let rows = conditions(in: try source(Self.sheetPath)).filter { $0.line.contains(".frame(minWidth:") }
        XCTAssertEqual(rows.map(\.line), [".frame(minWidth: 480, minHeight: 560)"])
        XCTAssertEqual(rows.first?.enclosing, ["os(macOS)"])
    }

    /// The interface: the sheet is built with one closure.
    @MainActor
    func test_theSheet_isBuiltWithOneClosure() {
        _ = UltraOfferSheet(onDoNotShowAgain: {})
    }

    // MARK: - Source

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// The code of `path` with comments and strings blanked and every space removed, so a layout change cannot pass or fail a scan.
    private func compact(_ path: String) throws -> String {
        String(SourceScanning.masked(try source(path))).filter { !$0.isWhitespace }
    }

    /// The text between the braces of the first `needle{` in `text` (`needle` includes the opening brace), or nil.
    private func braced(_ needle: String, in text: String) -> (before: String, inside: String, after: String)? {
        guard let range = text.range(of: needle) else { return nil }
        let chars = Array(text)
        let open = text.distance(from: text.startIndex, to: range.upperBound) - 1
        guard let close = SourceScanning.matching(chars, open: open) else { return nil }
        return (String(chars[..<open]), String(chars[(open + 1)..<close]), String(chars[(close + 1)...]))
    }

    func test_section_source_rules() throws {
        let code = try compact(Self.sectionPath)
        XCTAssertTrue(code.contains("model.buy()"), "Subscribe buys through the model")
        XCTAssertTrue(code.contains("model.restore()"), "Restore goes through the model")
        XCTAssertFalse(code.contains("purchasePro"), "this sheet never buys Pro")
        XCTAssertFalse(code.contains("proPurchaseAvailable"), "Pro's sales switch has nothing to say about Ultra")
        for word in ["StoreKit", "RevenueCat", "Purchases.", "SubscriptionManager", "EntitlementStore", "ultraAccountURL"] {
            XCTAssertFalse(code.contains(word), "the view reads the model and nothing behind it: \(word)")
        }

        // The account link is the state's own, drawn only where the state's link is unwrapped.
        XCTAssertEqual(code.components(separatedBy: "case.webBilledPro(letlink)").count - 1, 1, "the link comes from the state")
        let unwrapped = try XCTUnwrap(braced("ifletlink{", in: code), "the account link is behind `if let link`")
        XCTAssertEqual(code.components(separatedBy: "ifletlink{").count - 1, 1)
        for part in ["Link(destination:link)", "UltraOfferCopy.webBilledAdd", "UltraOfferCopy.webBilledLink"] {
            XCTAssertEqual(unwrapped.inside.components(separatedBy: part).count - 1, 1, "\(part) inside the unwrapped branch")
            XCTAssertFalse((unwrapped.before + unwrapped.after).contains(part), "\(part) outside the unwrapped branch")
        }
        // Every other link is the terms of service or the privacy policy.
        let others = (unwrapped.before + unwrapped.after).components(separatedBy: "Link(").dropFirst()
        XCTAssertEqual(others.count, 2, "terms and privacy")
        for link in others {
            XCTAssertTrue(link.contains("AppURLs.termsOfService") || link.contains("AppURLs.privacyPolicy"), String(link.prefix(60)))
        }
    }

    // MARK: - The arms of the offer

    /// The body switch of `UltraOfferContent` in `source`, cut at its arms: the code of the `.buy`, `.confirming` and `.webBilledPro`
    /// arms, and the rest of the file. Comments and strings are blanked first; spaces are kept so a word stays a word. Nil when an arm is
    /// missing or out of order.
    private static func arms(in source: String) -> (buy: String, confirming: String, webBilled: String, rest: String)? {
        let code = String(SourceScanning.masked(source))
        let marks = [#"case\s+\.buy\s*:"#, #"case\s+\.confirming\s*\(\s*let\s+waitingForApproval\s*\)\s*:"#,
                     #"case\s+\.webBilledPro\s*\(\s*let\s+link\s*\)\s*:"#, #"case\s+\.plan\s*,\s*\.nothing\s*:"#]
        var cuts: [Range<String.Index>] = []
        var from = code.startIndex
        for mark in marks {
            guard let found = code.range(of: mark, options: .regularExpression, range: from..<code.endIndex) else { return nil }
            cuts.append(found)
            from = found.upperBound
        }
        guard matches(marks[0], in: code) == 1 else { return nil }
        return (String(code[cuts[0].upperBound..<cuts[1].lowerBound]),
                String(code[cuts[1].upperBound..<cuts[2].lowerBound]),
                String(code[cuts[2].upperBound..<cuts[3].lowerBound]),
                String(code[..<cuts[0].lowerBound]) + String(code[cuts[3].lowerBound...]))
    }

    /// The matches of `pattern` in `text`; -1 for a pattern that does not compile, so an assertion on it fails.
    private static func matches(_ pattern: String, in text: String) -> Int {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return -1 }
        return regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    /// The times `word` is used in `text` as a whole word. Its declaration (`var word`, `let word`, `func word`) is not a use.
    private static func words(_ word: String, in text: String) -> Int {
        matches(#"(?<![A-Za-z0-9_.])(?<!var )(?<!let )(?<!func )"# + NSRegularExpression.escapedPattern(for: word) + #"(?![A-Za-z0-9_])"#,
                in: text)
    }

    /// The body of the declaration that `pattern` finds in `code` (the first brace after the match opens it), and the rest of `code`; nil
    /// when it is not declared or has no closing brace.
    private static func declaration(_ pattern: String, in code: String) -> (inside: String, outside: String)? {
        guard let found = code.range(of: pattern, options: .regularExpression),
              let brace = code[found.upperBound...].firstIndex(of: "{") else { return nil }
        let chars = Array(code)
        let open = code.distance(from: code.startIndex, to: brace)
        guard let close = SourceScanning.matching(chars, open: open) else { return nil }
        return (String(chars[(open + 1)..<close]), String(chars[..<open]) + String(chars[(close + 1)...]))
    }

    /// Where `source` (the offer section) lets one state draw another state's part, one sentence each.
    /// - Subscribe is built in `purchase` alone, and `purchase` is drawn in the `.buy` arm alone.
    /// - Restore, and the message under it (`news.message`), are built in `restoreControls` alone, which is drawn once in `purchase` and
    ///   once in the `.confirming` arm, there only behind `offersRestoreWhileConfirming` asked with the model's overdue flag. So the
    ///   message is drawn in exactly two arms: `.buy` and the overdue `.confirming`. Which message is the `news` rule's alone.
    /// - The confirming words are chosen in `confirmingLines` alone, which only the `news` rule asks; the `.confirming` arm alone draws
    ///   the news's lines, as one notice.
    /// - The header is drawn once in each arm that shows something, so a dismissing sheet never collapses to a bare header.
    private static func armViolations(in source: String) -> [String] {
        guard let arms = arms(in: source) else { return ["the body switch's four arms are not where the scan looks"] }
        var out: [String] = []
        let code = String(SourceScanning.masked(source))
        let compactConfirming = arms.confirming.filter { !$0.isWhitespace }
        if words("purchase", in: arms.buy) != 1 { out.append("`purchase` is not drawn once in the .buy arm") }
        for (name, text) in [("confirming", arms.confirming), ("webBilledPro", arms.webBilled), ("the rest of the file", arms.rest)]
        where words("purchase", in: text) > 0 {
            out.append("`purchase` is drawn in \(name)")
        }
        if let purchase = declaration(#"private\s+var\s+purchase\s*:\s*some\s+View\s*"#, in: code) {
            for part in ["onBuy()", "UltraOfferCopy.buy"] {
                if words(part, in: purchase.inside) != 1 { out.append("\(part) is not built once inside `purchase`") }
                if words(part, in: purchase.outside) > 0 { out.append("\(part) is built outside `purchase`") }
            }
            if words("restoreControls", in: purchase.inside) != 1 { out.append("`restoreControls` is not drawn once in `purchase`") }
        } else {
            out.append("`purchase` is not declared, or has no closing brace")
        }
        if let restore = declaration(#"private\s+var\s+restoreControls\s*:\s*some\s+View\s*"#, in: code) {
            for part in ["onRestore()", "UltraOfferCopy.restore", "news.message"] {
                if words(part, in: restore.inside) != 1 { out.append("\(part) is not built once inside `restoreControls`") }
                if words(part, in: restore.outside) > 0 { out.append("\(part) is built outside `restoreControls`") }
            }
        } else {
            out.append("`restoreControls` is not declared, or has no closing brace")
        }
        if words("restoreControls", in: code) != 2 { out.append("`restoreControls` is drawn outside `purchase` and the .confirming arm") }
        if words("restoreControls", in: arms.confirming) != 1 { out.append("`restoreControls` is not drawn once in the .confirming arm") }
        let rule = "Self.offersRestoreWhileConfirming(waitingForApproval:waitingForApproval,isOverdue:confirmingIsOverdue)"
        if let branch = declaration(#"if\s+Self\.offersRestoreWhileConfirming\s*\("#, in: arms.confirming) {
            if words("restoreControls", in: branch.inside) != 1 {
                out.append("`restoreControls` is not behind `offersRestoreWhileConfirming` in the .confirming arm")
            }
        } else {
            out.append("`restoreControls` is not behind `offersRestoreWhileConfirming` in the .confirming arm")
        }
        if !compactConfirming.contains(rule) { out.append("the Restore rule is not asked with the model's overdue flag") }
        if !compactConfirming.contains("UltraOfferNotice(lines:news.lines)") {
            out.append("the .confirming arm does not draw the news's lines as one notice")
        }
        if words("news.lines", in: code) != 1 { out.append("the news's lines are drawn outside the .confirming arm") }
        if let rule = declaration(#"static\s+func\s+news\s*\("#, in: code) {
            for part in ["Self.confirmingLines", "UltraOfferCopy.message"] {
                if words(part, in: rule.inside) != 1 { out.append("\(part) is not used once in the `news` rule") }
                if words(part, in: rule.outside) > 0 { out.append("\(part) is used outside the `news` rule") }
            }
        } else {
            out.append("the `news` rule is not declared, or has no closing brace")
        }
        if let lines = declaration(#"static\s+func\s+confirmingLines\s*\("#, in: code) {
            for part in ["UltraOfferCopy.confirming", "UltraOfferCopy.waitingForApproval", "UltraOfferCopy.confirmingOverdue",
                         "UltraOfferCopy.confirmingSandbox"] {
                if words(part, in: lines.inside) != 1 { out.append("\(part) is not chosen once in `confirmingLines`") }
                if words(part, in: lines.outside) > 0 { out.append("\(part) is used outside `confirmingLines`") }
            }
        } else {
            out.append("`confirmingLines` is not declared, or has no closing brace")
        }
        for (name, text) in [("buy", arms.buy), ("confirming", arms.confirming), ("webBilledPro", arms.webBilled)]
        where words("header", in: text) != 1 {
            out.append("the header is not drawn once in the .\(name) arm")
        }
        if words("header", in: arms.rest) > 0 { out.append("the header is drawn outside the arms that show something") }
        return out
    }

    func test_eachStateDrawsOnlyItsOwnParts() throws {
        XCTAssertEqual(Self.armViolations(in: try source(Self.sectionPath)), [])
    }

    func test_theArmScan_flagsAPartDrawnInTheWrongState() throws {
        let real = try source(Self.sectionPath)
        let confirmingArm = "case .confirming(let waitingForApproval):\n"
        let buyArm = "case .buy:\n"
        let webArm = "webBilledLines(link: link)\n"
        let overdueRestore = "                    restoreControls\n"
        let restoreRule = "Self.offersRestoreWhileConfirming(waitingForApproval: waitingForApproval, isOverdue: confirmingIsOverdue)"
        let restoreBranch = "if " + restoreRule + " {\n" + overdueRestore + "                }\n"
        for anchor in [confirmingArm, buyArm, webArm, overdueRestore, restoreRule, restoreBranch] {
            XCTAssertEqual(real.components(separatedBy: anchor).count - 1, 1, "the planted rows need `\(anchor)` once in the real file")
        }
        let rows: [(name: String, source: String, mentions: String)] = [
            ("PLANTED: Subscribe drawn with the confirming text",
             real.replacingOccurrences(of: confirmingArm, with: confirmingArm + "                purchase\n"), "`purchase` is drawn in confirming"),
            ("PLANTED: a Subscribe button beside the overdue Restore",
             real.replacingOccurrences(of: overdueRestore, with: overdueRestore + "                    Button { onBuy() } label: { Text(UltraOfferCopy.buy) }\n"),
             "onBuy() is built outside `purchase`"),
            ("PLANTED: the confirming text drawn with Subscribe",
             real.replacingOccurrences(of: buyArm, with: buyArm + "                UltraOfferNotice(text: UltraOfferCopy.confirming)\n"),
             "UltraOfferCopy.confirming is used outside"),
            ("PLANTED: the overdue text drawn with Subscribe",
             real.replacingOccurrences(of: buyArm, with: buyArm + "                UltraOfferNotice(text: UltraOfferCopy.confirmingOverdue)\n"),
             "UltraOfferCopy.confirmingOverdue is used outside"),
            ("PLANTED: a second Subscribe button on the web-billed line",
             real.replacingOccurrences(of: webArm, with: webArm + "                Button { onBuy() } label: { Text(UltraOfferCopy.buy) }\n"),
             "onBuy() is built outside `purchase`"),
            ("PLANTED: Restore on the web-billed line",
             real.replacingOccurrences(of: webArm, with: webArm + "                restoreControls\n"),
             "`restoreControls` is drawn outside `purchase` and the .confirming arm"),
            ("PLANTED: the message on the web-billed line",
             real.replacingOccurrences(of: webArm, with: webArm + "                if let message = news.message { UltraOfferNotice(text: message) }\n"),
             "news.message is built outside `restoreControls`"),
            ("PLANTED: the message in the confirming arm, outside the overdue rule",
             real.replacingOccurrences(of: confirmingArm, with: confirmingArm + "                if let message = news.message { UltraOfferNotice(text: message) }\n"),
             "news.message is built outside `restoreControls`"),
            ("PLANTED: a message's words chosen outside the rule",
             real.replacingOccurrences(of: webArm, with: webArm + "                Text(UltraOfferCopy.message(.purchaseFailed))\n"),
             "UltraOfferCopy.message is used outside the `news` rule"),
            ("PLANTED: the confirming lines drawn on the web-billed line",
             real.replacingOccurrences(of: webArm, with: webArm + "                UltraOfferNotice(lines: news.lines)\n"),
             "the news's lines are drawn outside the .confirming arm"),
            ("PLANTED: Restore while confirming, without the rule",
             real.replacingOccurrences(of: restoreBranch, with: "                restoreControls\n"),
             "`restoreControls` is not behind `offersRestoreWhileConfirming`"),
            ("PLANTED: the Restore rule asked with a literal",
             real.replacingOccurrences(of: restoreRule, with: "Self.offersRestoreWhileConfirming(waitingForApproval: waitingForApproval, isOverdue: true)"),
             "the Restore rule is not asked with the model's overdue flag"),
            ("PLANTED: a second Restore button built in the confirming arm",
             real.replacingOccurrences(of: confirmingArm, with: confirmingArm + "                Button { onRestore() } label: { Text(UltraOfferCopy.restore) }\n"),
             "onRestore() is built outside `restoreControls`"),
            ("PLANTED: the header drawn before the switch, for every state",
             real.replacingOccurrences(of: "switch state {\n            case .buy:", with: "header\n            switch state {\n            case .buy:"),
             "the header is drawn outside"),
            ("PLANTED: a comment naming purchase is not code",
             real.replacingOccurrences(of: webArm, with: webArm + "                // purchase\n"), ""),
        ]
        for row in rows {
            XCTAssertNotEqual(row.source, real, "\(row.name): the plant did not take")
            let found = Self.armViolations(in: row.source)
            if row.mentions.isEmpty {
                XCTAssertEqual(found, [], row.name)
            } else {
                XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
            }
        }
    }

    func test_theCopyFile_namesNoStore() throws {
        let code = try compact(Self.copyPath)
        for word in ["purchasePro", "proPurchaseAvailable", "StoreKit", "RevenueCat", "SubscriptionManager"] {
            XCTAssertFalse(code.contains(word), word)
        }
    }

    /// The conditional-compilation conditions that enclose each line of `source` (comments and strings blanked, so prose cannot pass or
    /// fail a line). The `#else` branch of a condition reads as `!condition`.
    private func conditions(in source: String) -> [(line: String, enclosing: [String])] {
        var stack: [String] = []
        var out: [(String, [String])] = []
        for line in String(SourceScanning.masked(source)).split(separator: "\n", omittingEmptySubsequences: false) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("#if ") {
                stack.append(String(text.dropFirst(4)))
            } else if text == "#else", let last = stack.popLast() {
                stack.append("!" + last)
            } else if text == "#endif" {
                _ = stack.popLast()
            }
            out.append((text, stack))
        }
        return out
    }

    func test_theConditionScan_readsNestingAndElse() {
        let planted = """
        import SwiftUI
        #if os(iOS)
        let buy = 1
        #else
        let mac = 1
        #endif
        let both = 2
        """
        let rows = conditions(in: planted)
        XCTAssertEqual(rows.first { $0.line == "let buy = 1" }?.enclosing, ["os(iOS)"])
        XCTAssertEqual(rows.first { $0.line == "let mac = 1" }?.enclosing, ["!os(iOS)"])
        XCTAssertEqual(rows.first { $0.line == "let both = 2" }?.enclosing, [])
    }

    /// Buy, Restore, their result messages and the offer announcements are shared by the native iOS and macOS surfaces. Only APIs that
    /// are genuinely app-store/UIKit-specific remain platform-gated.
    func test_buyAndRestore_andAnnouncements_areSharedAcrossNativePlatforms() throws {
        let rows = conditions(in: try source(Self.sectionPath))
        let buyingLines = rows.filter { row in
            ["onBuy()", "onRestore()", "UltraOfferCopy.buy", "UltraOfferCopy.restore", "UltraOfferCopy.price(", "UltraOfferCopy.renewal",
             "UltraOfferCopy.message", "news.message", "restoreControls"].contains { row.line.contains($0) }
        }
        // The overdue arm's rule and the controls it guards are shared by both platforms.
        XCTAssertGreaterThanOrEqual(buyingLines.count, 12, "the scan must see Subscribe and its label, Restore, the price and renewal lines, "
                                    + "the message's words and where they are drawn, and the Restore control's declaration and its two uses")
        for row in buyingLines {
            XCTAssertEqual(row.enclosing, [], "`\(row.line)` must be shared by both native platforms")
        }
        for path in [Self.sectionPath, Self.sheetPath, Self.copyPath] {
            for row in conditions(in: try source(path)) where ["UIKit", "UIApplication", "UIAccessibility", "StoreKit"].contains(where: row.line.contains) {
                XCTAssertTrue(row.enclosing.contains("os(iOS)"), "\(path): `\(row.line)` is outside #if os(iOS)")
            }
        }
    }

    // MARK: - VoiceOver

    /// The confirming text and every message under the buttons are announced when they appear, by one view that is the only place that
    /// posts; the title is a header; the points are a list of readable rows; nothing sets an accessibility value.
    func test_voiceOver_source_rules() throws {
        let code = try compact(Self.sectionPath)
        let notice = try XCTUnwrap(braced("structUltraOfferNotice:View{", in: code), "the drawing view")
        let content = try XCTUnwrap(braced("structUltraOfferContent:View{", in: code), "the offer")
        XCTAssertEqual(code.components(separatedBy: "AccessibilityNotification.Announcement(").count - 1, 1, "one place posts")
        XCTAssertFalse(notice.inside.contains("AccessibilityNotification"), "the notice draws and says nothing itself")
        let speaker = try XCTUnwrap(braced(".onChange(of:news,initial:true){", in: content.inside),
                                    "the offer speaks its news when it first appears and whenever it changes")
        XCTAssertEqual(content.inside.components(separatedBy: ".onChange(of:news").count - 1, 1, "one observer")
        XCTAssertTrue(speaker.inside.contains("Self.announcement(from:old,to:new)"), "the one-per-update rule decides what is said")
        XCTAssertTrue(speaker.inside.contains("AccessibilityNotification.Announcement(spoken.joined(separator:\"\")).post()"),
                      "what is said goes out as one announcement")

        XCTAssertTrue(content.inside.contains("privatevarnews:UltraOfferNews{Self.news(for:state,message:message,isOverdue:confirmingIsOverdue,isSandboxBuild:isSandboxBuild)}"),
                      "what is drawn and what is said are the one rule's news")
        XCTAssertTrue(code.contains("UltraOfferNotice(lines:news.lines)"), "every confirming line is drawn from the news")
        XCTAssertTrue(code.contains("ifletmessage=news.message{UltraOfferNotice(text:message)}"), "and the message under Restore")

        XCTAssertTrue(code.contains("Text(UltraOfferCopy.title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)"), "the title is a header")
        XCTAssertTrue(code.contains(".accessibilityElement(children:.contain)"), "the points are one list")
        XCTAssertTrue(code.contains(".accessibilityElement(children:.combine)"), "each point reads as one element")
        XCTAssertTrue(code.contains(".accessibilityLabel(UltraOfferCopy.buyAccessibilityLabel(price:subscription.price,plan:subscription.plan))"),
                      "Subscribe names the product, the price and the period of the plan it buys")
        XCTAssertFalse(code.contains(".accessibilityValue("), "no Text branches in an accessibility value: there is none")
    }
}
