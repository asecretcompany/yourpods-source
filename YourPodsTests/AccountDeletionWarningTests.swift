import XCTest
@testable import YourPods

/// The Apple-billing warning inside the Delete My Account confirmation (the server's rule: "Deleting an
/// account does not cancel an App Store subscription. … Before deleting an account every client MUST warn when `subscription.via` is
/// `app_store` (Ultra) or `proVia` is `app_store` (Pro) … The delete itself is not refused.").
///
/// - `UltraOfferPolicy.deletionWarning(ultraVia:proVia:)` decides, a pure table.
/// - `UltraOfferModel.loadAccountDeletionWarning(remembered:api:show:)` finds the answer. It shows the model's remembered answer's line
///   at once, then always asks `GET /account/ultra` once. A fresh answer replaces the line, and a failed or cancelled ask keeps it, so a
///   stale answer cannot hide a warning. It is run here as a table, and against every server fixture through the real
///   `YourPodsProClient.accountUltra()`.
/// - The confirmation is a set of `Form` rows inside `EditProfileView`, with its state in `@State` and no view model, so its wiring is
///   pinned by a source scan (`wiringFindings`), proved against planted copies of the source that break it.
///
/// The model is read as an optional. An iOS sheet inherits it from Settings. A macOS sheet inherits no environment, and the profile sheet
/// does not pass the model, because `UltraDarkGuardTests` holds Settings to eleven forms that name Ultra. There the confirmation makes
/// its one fetch instead, which `test_withNoAnswerRemembered_oneFetchDecides_forEveryFixture` covers.
@MainActor
final class AccountDeletionWarningTests: XCTestCase {

    private static let ultraSentence =
        "Your Ultra subscription is billed by Apple and will keep renewing. Cancel it in the App Store first."
    private static let proSentence =
        "Your Pro subscription is billed by Apple and will keep renewing. Cancel it in the App Store first."
    private static let ultraKey = "account.delete.warning.appStoreUltra"
    private static let proKey = "account.delete.warning.appStorePro"

    private var client: YourPodsProClient!

    override func setUp() async throws {
        try await super.setUp()
        CapturingURLProtocol.reset()
        client = YourPodsProClient(baseUrl: "https://api.yourpods.app", authProvider: StubAuthProvider(),
                                   session: CapturingURLProtocol.session())
    }

    override func tearDown() async throws {
        CapturingURLProtocol.reset()
        client = nil
        try await super.tearDown()
    }

    // MARK: - The rule

    func test_deletionWarning_table() {
        let rows: [(ultraVia: String?, proVia: String?, expected: AccountDeletionWarning?, why: String)] = [
            ("app_store", nil, .ultra, "Ultra billed by Apple"),
            ("app_store", "app_store", .ultra, "Ultra carries Pro: one line, Ultra wins"),
            ("app_store", "stripe", .ultra, "Ultra billed by Apple, Pro on the web"),
            ("app_store", "other", .ultra, "Ultra billed by Apple, a kept Pro"),
            ("stripe", "app_store", .pro, "Ultra on the web, Pro billed by Apple"),
            (nil, "app_store", .pro, "Pro billed by Apple, no Ultra"),
            ("paypal", "app_store", .pro, "an unknown Ultra via, Pro billed by Apple"),
            ("stripe", "stripe", nil, "both on the web: the server cancels those on delete"),
            ("stripe", "other", nil, "web Ultra, kept Pro"),
            (nil, "stripe", nil, "web Pro"),
            (nil, "other", nil, "kept Pro"),
            (nil, nil, nil, "nothing billed"),
            ("paypal", "banana", nil, "values this build does not know are never guessed"),
            ("APP_STORE", "App_Store", nil, "the wire value is exact: another spelling is unknown"),
            (" app_store", "app_store ", nil, "padded values are unknown"),
            ("", "", nil, "empty values are unknown"),
        ]
        for row in rows {
            XCTAssertEqual(UltraOfferPolicy.deletionWarning(ultraVia: row.ultraVia, proVia: row.proVia), row.expected,
                           "\(row.ultraVia ?? "nil") / \(row.proVia ?? "nil"): \(row.why)")
        }
    }

    // MARK: - The words

    func test_theWarning_isTheContractsSentence_underItsKey() {
        let english = Locale(identifier: "en_US")
        let rows: [(warning: AccountDeletionWarning, key: String, sentence: String)] = [
            (.ultra, Self.ultraKey, Self.ultraSentence),
            (.pro, Self.proKey, Self.proSentence),
        ]
        for row in rows {
            let message = row.warning.message(locale: english)
            XCTAssertEqual(message.key, row.key, "\(row.warning)")
            XCTAssertEqual(String(localized: message), row.sentence, "\(row.warning)")
        }
    }

    /// Both keys are in the app catalog with the contract's English and a translation in each of the five languages. The catalog guard
    /// (`LocalizedKeyCatalogGuardTests`) reads only `String(localized: "…")` call sites, and these are `LocalizedStringResource`s, so
    /// this checks them itself. Each translation keeps the names untranslated and carries no figure.
    func test_bothKeys_areInTheCatalog_translatedIntoEveryLanguage() throws {
        let catalogURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Localizable.xcstrings")
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        let banned = ["credit", "beta", "hold", "expire", "refill", "top up", "$", "€"]
        let rows: [(key: String, english: String, product: String, other: String)] = [
            (Self.ultraKey, Self.ultraSentence, "Ultra", "Pro"),
            (Self.proKey, Self.proSentence, "Pro", "Ultra"),
        ]
        for row in rows {
            let entry = strings[row.key] as? [String: Any]
            XCTAssertNotNil(entry, "\(row.key) is not in the app catalog")
            let localizations = entry?["localizations"] as? [String: Any] ?? [:]
            func value(_ language: String) -> String? {
                ((localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
            }
            func state(_ language: String) -> String? {
                ((localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any])?["state"] as? String
            }
            XCTAssertEqual(value("en"), row.english, "\(row.key): English")
            for language in ["de", "es", "fr", "it", "nl"] {
                let text = value(language) ?? ""
                XCTAssertEqual(state(language), "translated", "\(row.key) [\(language)]: state")
                XCTAssertFalse(text.isEmpty, "\(row.key) [\(language)]: no translation")
                XCTAssertNotEqual(text, row.english, "\(row.key) [\(language)]: still English")
                for name in [row.product, "Apple", "App Store"] {
                    XCTAssertTrue(text.contains(name), "\(row.key) [\(language)]: '\(name)' is kept as written: \(text)")
                }
                XCTAssertFalse(text.contains(row.other), "\(row.key) [\(language)]: names the other plan: \(text)")
                XCTAssertNil(text.rangeOfCharacter(from: .decimalDigits), "\(row.key) [\(language)]: no figures: \(text)")
                for word in banned {
                    XCTAssertFalse(text.lowercased().contains(word), "\(row.key) [\(language)]: says '\(word)': \(text)")
                }
            }
            for word in banned {
                XCTAssertFalse(row.english.lowercased().contains(word), "\(row.key): says '\(word)'")
            }
        }
    }

    // MARK: - Where the answer comes from, against every server fixture

    /// Each `GET /account/ultra` fixture → the line the contract says its account sees before deleting. Expected values come from each
    /// file's `subscription.via` and `proVia` as the contract reads them, never from what the code returned.
    private static let fixtureRows: [(fixture: String, expected: AccountDeletionWarning?)] = [
        ("account-ultra-app-store-ultra-response", .ultra),
        ("account-ultra-app-store-ultra-cancelling-response", .ultra),
        ("account-ultra-app-store-ultra-past-due-response", .ultra),
        ("account-ultra-app-store-pro-response", .pro),
        ("account-ultra-web-ultra-response", nil),
        ("account-ultra-web-ultra-cancelling-response", nil),
        ("account-ultra-web-pro-response", nil),
        ("account-ultra-other-pro-response", nil),
        ("account-ultra-legacy-response", nil),
        ("account-ultra-response", nil),
        ("account-ultra-free-sales-open-response", nil),
        ("account-ultra-sales-closed-response", nil),
        ("account-ultra-sandbox-allowed-response", nil),
    ]

    /// The bytes fixture `name` answers with: the whole file for a bare body, else `responses[0].body`.
    private func answerBytes(_ name: String) throws -> Data {
        let whole = try ServerFixtures.object(name)
        guard let responses = whole["responses"] as? [[String: Any]] else { return try ServerFixtures.data(name) }
        let body = try XCTUnwrap(responses.first?["body"] as? [String: Any], "\(name): `responses[0].body`")
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// Every line `loadAccountDeletionWarning` shows, in order; the confirmation draws the last one.
    @MainActor private final class Shown {
        var values: [AccountDeletionWarning?] = []
        var displayed: AccountDeletionWarning? { values.last ?? nil }
    }

    /// Runs one open of the confirmation to the end and returns what it showed.
    private func open(remembered: AccountUltraOffer?, api: (any UltraAccountAPI)?) async -> Shown {
        let shown = Shown()
        await UltraOfferModel.loadAccountDeletionWarning(remembered: remembered, api: api) { shown.values.append($0) }
        return shown
    }

    /// With no answer remembered, opening the confirmation asks the server once, through the client the delete uses, and the answer
    /// decides the line.
    func test_withNoAnswerRemembered_oneFetchDecides_forEveryFixture() async throws {
        for row in Self.fixtureRows {
            CapturingURLProtocol.reset(responseBody: try answerBytes(row.fixture))
            let shown = await open(remembered: nil, api: client)
            XCTAssertEqual(shown.displayed, row.expected, "\(row.fixture): fetched")
            let sent = CapturingURLProtocol.requests
            XCTAssertEqual(sent.count, 1, "\(row.fixture): one request")
            XCTAssertEqual(sent.first?.method, "GET", "\(row.fixture): method")
            XCTAssertEqual(sent.first?.path, "/account/ultra", "\(row.fixture): path")
        }
    }

    /// With an answer remembered for the account, its line is shown at once and the server is still asked once; when that ask fails
    /// the remembered line stays.
    func test_aRememberedAnswer_isShownAtOnce_andKeptWhenTheFetchFails_forEveryFixture() async throws {
        for row in Self.fixtureRows {
            CapturingURLProtocol.reset(responseBody: try answerBytes(row.fixture))
            let remembered = try await client.accountUltra()
            CapturingURLProtocol.reset(responseBody: Data("{}".utf8), statusCode: 500)
            let shown = await open(remembered: remembered, api: client)
            XCTAssertEqual(shown.values, [row.expected], "\(row.fixture): the remembered line, shown once, kept after the failed ask")
            XCTAssertEqual(CapturingURLProtocol.requests.count, 1, "\(row.fixture): the server is still asked once")
        }
    }

    /// No answer means no line: a failed fetch, an answer that is not an object, or no client. Never a guess, never an error.
    func test_noAnswer_isNoWarning() async throws {
        let rows: [(name: String, body: Data, status: Int)] = [
            ("server error", Data("{}".utf8), 500),
            ("rate limited", Data("{}".utf8), 429),
            ("not an object", Data("[]".utf8), 200),
        ]
        for row in rows {
            CapturingURLProtocol.reset(responseBody: row.body, statusCode: row.status)
            let shown = await open(remembered: nil, api: client)
            XCTAssertNil(shown.displayed, row.name)
            XCTAssertEqual(CapturingURLProtocol.requests.count, 1, "\(row.name): asked once")
        }
        let none = await open(remembered: nil, api: nil)
        XCTAssertNil(none.displayed, "no client and nothing remembered")
    }

    // MARK: - A stale answer can't hide the warning

    /// A fetch that waits until the test opens it, so the test can see what is shown before the answer lands.
    // Concurrency-safety: test-only; every field is guarded by `lock`.
    private final class GatedOfferAPI: UltraAccountAPI, @unchecked Sendable {
        private let lock = NSLock()
        private let answer: Result<AccountUltraOffer, Error>
        private let entered: XCTestExpectation
        private var calls = 0
        private var isOpen = false
        private var waiter: CheckedContinuation<Void, Never>?

        init(_ answer: Result<AccountUltraOffer, Error>, entered: XCTestExpectation) {
            self.answer = answer
            self.entered = entered
        }

        var fetches: Int { lock.withLock { calls } }

        func open() {
            let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                isOpen = true
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume()
        }

        func accountUltra() async throws -> AccountUltraOffer {
            lock.withLock { calls += 1 }
            entered.fulfill()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if isOpen { return true }
                    waiter = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
            return try answer.get()
        }
    }

    /// The four kinds of answer, each a server fixture decoded through the real client: an account with nothing billed by Apple (web
    /// Pro), Pro billed by Apple, and Ultra billed by Apple.
    private func decoded(_ fixture: String) async throws -> AccountUltraOffer {
        CapturingURLProtocol.reset(responseBody: try answerBytes(fixture))
        defer { CapturingURLProtocol.reset() }
        return try await client.accountUltra()
    }

    /// remembered (none / no warning / Pro / Ultra) × fetch (fails / no warning / Pro / Ultra): the line is the remembered one at once,
    /// before the fetch lands; after it lands, the fresh answer's (none included), or the remembered one when the fetch failed. Each
    /// open asks exactly once.
    func test_opening_showsTheRememberedLineAtOnce_thenTheFreshAnswerReplacesIt() async throws {
        let noWarning = try await decoded("account-ultra-web-pro-response")
        let pro = try await decoded("account-ultra-app-store-pro-response")
        let ultra = try await decoded("account-ultra-app-store-ultra-response")
        let fails: Result<AccountUltraOffer, Error> = .failure(URLError(.notConnectedToInternet))

        let rows: [(name: String, remembered: AccountUltraOffer?, fetch: Result<AccountUltraOffer, Error>,
                    before: AccountDeletionWarning?, after: AccountDeletionWarning?)] = [
            ("none + fails", nil, fails, nil, nil),
            ("none + no warning", nil, .success(noWarning), nil, nil),
            ("none + Pro", nil, .success(pro), nil, .pro),
            ("none + Ultra", nil, .success(ultra), nil, .ultra),
            ("no warning + fails", noWarning, fails, nil, nil),
            ("no warning + no warning", noWarning, .success(noWarning), nil, nil),
            ("no warning + Pro: Pro bought since Settings fetched", noWarning, .success(pro), nil, .pro),
            ("no warning + Ultra", noWarning, .success(ultra), nil, .ultra),
            ("Pro + fails: the remembered line stays", pro, fails, .pro, .pro),
            ("Pro + no warning: the fresh answer clears it", pro, .success(noWarning), .pro, nil),
            ("Pro + Pro", pro, .success(pro), .pro, .pro),
            ("Pro + Ultra", pro, .success(ultra), .pro, .ultra),
            ("Ultra + fails: the remembered line stays", ultra, fails, .ultra, .ultra),
            ("Ultra + no warning: the fresh answer clears it", ultra, .success(noWarning), .ultra, nil),
            ("Ultra + Pro", ultra, .success(pro), .ultra, .pro),
            ("Ultra + Ultra", ultra, .success(ultra), .ultra, .ultra),
        ]
        for row in rows {
            let entered = expectation(description: "\(row.name): the fetch started")
            let api = GatedOfferAPI(row.fetch, entered: entered)
            let shown = Shown()
            let remembered = row.remembered
            let opening = Task { @MainActor in
                await UltraOfferModel.loadAccountDeletionWarning(remembered: remembered, api: api) { shown.values.append($0) }
            }
            await fulfillment(of: [entered], timeout: 5)
            XCTAssertEqual(shown.values, [row.before], "\(row.name): before the fetch lands, the remembered line, shown once")
            api.open()
            await opening.value
            XCTAssertEqual(shown.displayed, row.after, "\(row.name): after the fetch lands")
            XCTAssertEqual(api.fetches, 1, "\(row.name): one request per open")
        }
    }

    /// The confirmation closed while the fetch was out: whatever the fetch then answers is dropped, and the line it had stays.
    func test_aCancelledOpen_keepsTheLineItHad() async throws {
        let pro = try await decoded("account-ultra-app-store-pro-response")
        let ultra = try await decoded("account-ultra-app-store-ultra-response")
        let rows: [(name: String, remembered: AccountUltraOffer?, expected: AccountDeletionWarning?)] = [
            ("nothing remembered", nil, nil),
            ("Pro remembered", pro, .pro),
        ]
        for row in rows {
            let entered = expectation(description: "\(row.name): the fetch started")
            let api = GatedOfferAPI(.success(ultra), entered: entered)
            let shown = Shown()
            let remembered = row.remembered
            let opening = Task { @MainActor in
                await UltraOfferModel.loadAccountDeletionWarning(remembered: remembered, api: api) { shown.values.append($0) }
            }
            await fulfillment(of: [entered], timeout: 5)
            opening.cancel()
            api.open()
            await opening.value
            XCTAssertEqual(shown.values, [row.expected], "\(row.name): the Ultra answer of a cancelled open is never shown")
            XCTAssertEqual(api.fetches, 1, "\(row.name): one request")
        }
    }

    /// With no client there is nothing to ask: the remembered line is all there is.
    func test_noClient_showsTheRememberedLineOnly() async throws {
        let ultra = try await decoded("account-ultra-app-store-ultra-response")
        let shown = await open(remembered: ultra, api: nil)
        XCTAssertEqual(shown.values, [.ultra])
    }

    // MARK: - The model's answer for the active account

    private struct FixedOfferAPI: UltraAccountAPI {
        let offer: AccountUltraOffer
        func accountUltra() async throws -> AccountUltraOffer { offer }
    }

    @MainActor private final class ActiveAccount { var id: String? = "uid-a" }

    private func model(answering offer: AccountUltraOffer, active: ActiveAccount) -> UltraOfferModel {
        UltraOfferModel(dependencies: .init(
            offerAPI: { FixedOfferAPI(offer: offer) },
            sessionAPI: { nil },
            activeAccountID: { active.id },
            sessionSaysUltra: { false },
            rcHasUltraEntitlement: { false },
            channel: { .appStore },
            storefrontCountryCode: { "USA" },
            ultraDisplayPrice: { "$1.00" },
            ultraYearlyPrice: { nil },
            retryOfferingIfMissing: {},
            purchase: { _ in .unavailable },
            restore: { .unavailable },
            recordPurchase: { _ in },
            applySession: { _ in },
            sleep: { _ in },
            now: { Date(timeIntervalSince1970: 1_800_000_000) },
            isMac: false))
    }

    /// `activeAccountOffer` is the last answer the model holds for the active account, and only for it: none before a fetch, none for
    /// another account, the same answer back when that account is active again.
    func test_activeAccountOffer_isTheActiveAccountsLastAnswer() async throws {
        CapturingURLProtocol.reset(responseBody: try answerBytes("account-ultra-app-store-ultra-response"))
        let offer = try await client.accountUltra()
        let active = ActiveAccount()
        let model = model(answering: offer, active: active)

        XCTAssertNil(model.activeAccountOffer, "nothing before a fetch")
        await model.settingsAppeared()
        XCTAssertEqual(model.activeAccountOffer, offer, "the active account's answer")
        let shown = await open(remembered: model.activeAccountOffer, api: nil)
        XCTAssertEqual(shown.displayed, .ultra, "the model's answer gives the line without a client")

        active.id = "uid-b"
        XCTAssertNil(model.activeAccountOffer, "another account has no answer of its own yet")
        active.id = nil
        XCTAssertNil(model.activeAccountOffer, "no active YourPods account")
        active.id = "uid-a"
        XCTAssertEqual(model.activeAccountOffer, offer, "kept for the account")
    }

    // MARK: - The confirmation's wiring (source scan)

    private static func source(_ relative: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(relative)
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The text from `start` to the first `end` after it, or nil.
    private static func slice(_ text: String, from start: String, to end: String) -> Substring? {
        guard let open = text.range(of: start), let close = text.range(of: end, range: open.upperBound..<text.endIndex) else {
            return nil
        }
        return text[open.lowerBound..<close.upperBound]
    }

    /// The lines of `source` that are code, not comments.
    private static func codeLines(_ source: String) -> [String] {
        source.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
    }

    /// What is wrong with the confirmation's wiring in `source` (ProfileSelectionView.swift), one line each; empty when it is right.
    ///
    /// 1. The identifier `deletionWarning` appears in exactly six places, each a whole line or an exact form:
    ///    - the declaration, with no initial value;
    ///    - two assignments, `deletionWarning = nil` and `deletionWarning = warning`;
    ///    - `if let deletionWarning {`, immediately followed by `Text(deletionWarning.message())`;
    ///    - inside that `if`, the spoken label.
    ///    So the line is never drawn without a warning, and nothing but the loader's answer sets one.
    /// 2. The line sits inside the existing confirmation, between the Danger Zone label and the reason field.
    /// 3. Opening the confirmation clears the line, then hands the loader the model's answer (only when the profile being deleted is the
    ///    active one) and the client `performAccountDeletion` uses; the loader's answer is the only thing assigned. Never StoreKit or
    ///    RevenueCat.
    /// 4. It never gates or delays the delete: the delete button's condition is unchanged and the delete never reads it.
    static func wiringFindings(in source: String) -> [String] {
        var findings: [String] = []
        let code = codeLines(source)
        let identifier = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9_.$])deletionWarning(?![A-Za-z0-9_])"#)

        // 1. Every use of the identifier, as a trimmed line.
        var uses: [String] = []
        for line in code {
            let range = NSRange(line.startIndex..., in: line)
            let count = identifier?.numberOfMatches(in: line, range: range) ?? 0
            for _ in 0..<count { uses.append(line.trimmingCharacters(in: .whitespaces)) }
        }
        let expectedUses = [
            "@State private var deletionWarning: AccountDeletionWarning?",
            "if let deletionWarning {",
            "Text(deletionWarning.message())",
            ".accessibilityLabel(String(localized: deletionWarning.message()))",
            "deletionWarning = nil",
            "deletionWarning = warning",
        ]
        if uses != expectedUses {
            findings.append("`deletionWarning` is used outside its six expected lines: \(uses)")
        }
        if source.range(of: #"if let deletionWarning \{\s*\n\s*Text\(deletionWarning\.message\(\)\)"#, options: .regularExpression) == nil {
            findings.append("the line is not drawn right inside `if let deletionWarning {`")
        }

        // 2. Inside the confirmation.
        if let confirmation = slice(source, from: "Label(\"Danger Zone\"", to: "TextField(\"Why are you leaving?") {
            for anchor in ["if let deletionWarning {", "Text(deletionWarning.message())",
                           ".accessibilityLabel(String(localized: deletionWarning.message()))"] where !confirmation.contains(anchor) {
                findings.append("the confirmation does not hold `\(anchor)`")
            }
        } else {
            findings.append("the confirmation's anchors (Danger Zone label, reason field) are gone")
        }

        // 3. The ask.
        if let ask = slice(source, from: ".task(id: showDeleteAccount) {", to: "deletionWarning = warning") {
            for anchor in ["deletionWarning = nil", "guard showDeleteAccount, isProProfile else { return }",
                           "await UltraOfferModel.loadAccountDeletionWarning(",
                           "remembered: isActive ? ultraOffer?.activeAccountOffer : nil",
                           "api: SyncClientFactory.accountClient(wired: podcastManager.currentSyncClient, profile: profile)",
                           ") { warning in"] where !ask.contains(anchor) {
                findings.append("opening the confirmation does not `\(anchor)`")
            }
            for banned in ["StoreKit", "Purchases", "Transaction", "subscriptionManager", "rcHas", "entitlement"] where ask.contains(banned) {
                findings.append("the warning reads `\(banned)`: only the server's answer may decide it")
            }
        } else {
            findings.append("opening the confirmation does not ask for the warning (`.task(id: showDeleteAccount)`)")
        }

        // 4. The delete.
        let gate = ".disabled(deleteConfirmation != Self.deleteConfirmationWord || isDeletingAccount)"
        if source.components(separatedBy: gate).count != 2 {
            findings.append("the delete button's condition changed: the warning must never gate the delete")
        }
        if let delete = slice(source, from: "private func performAccountDeletion() async {", to: "/// GDPR:") {
            if delete.contains("deletionWarning") || delete.contains("DeletionWarning") {
                findings.append("the delete reads the warning: it must never wait on it")
            }
        } else {
            findings.append("`performAccountDeletion` is gone")
        }
        return findings
    }

    func test_theConfirmation_isWired() throws {
        XCTAssertEqual(Self.wiringFindings(in: try Self.source("YourPods/YourPods/Views/ProfileSelectionView.swift")), [])
    }

    /// The scan catches each way of breaking the wiring, so a passing scan of the real file means something.
    func test_theWiringScan_catchesPlantedBreaks() throws {
        let real = try Self.source("YourPods/YourPods/Views/ProfileSelectionView.swift")
        let plants: [(name: String, from: String, to: String)] = [
            ("the line removed", "Text(deletionWarning.message())", "EmptyView()"),
            ("the spoken label removed", ".accessibilityLabel(String(localized: deletionWarning.message()))", ""),
            ("the `if let` removed: the line drawn unconditionally", "if let deletionWarning {", "if true {"),
            ("the line drawn with a fallback", "Text(deletionWarning.message())", "Text((deletionWarning ?? .pro).message())"),
            ("a guessed warning", "deletionWarning = warning", "deletionWarning = warning ?? .pro"),
            ("an extra assignment elsewhere", "private func deleteProfile() async {",
             "private func deleteProfile() async {\n        deletionWarning = .ultra"),
            ("an initial value", "@State private var deletionWarning: AccountDeletionWarning?",
             "@State private var deletionWarning: AccountDeletionWarning? = .pro"),
            ("the line not cleared on open", "            deletionWarning = nil\n", ""),
            ("the ask removed", ".task(id: showDeleteAccount) {", ".onAppear {"),
            ("a guess from RevenueCat", "remembered: isActive ? ultraOffer?.activeAccountOffer : nil",
             "remembered: subscriptionManager.rcHasUltraEntitlement ? nil : nil"),
            ("the model's answer for any profile", "remembered: isActive ? ultraOffer?.activeAccountOffer : nil",
             "remembered: ultraOffer?.activeAccountOffer"),
            ("another client", "api: SyncClientFactory.accountClient(wired: podcastManager.currentSyncClient, profile: profile)",
             "api: nil"),
            ("the delete gated on it", ".disabled(deleteConfirmation != Self.deleteConfirmationWord || isDeletingAccount)",
             ".disabled(deleteConfirmation != Self.deleteConfirmationWord || isDeletingAccount || deletionWarning == nil)"),
            ("the delete waits on it", "private func performAccountDeletion() async {",
             "private func performAccountDeletion() async {\n        _ = deletionWarning"),
        ]
        for plant in plants {
            XCTAssertTrue(real.contains(plant.from), "\(plant.name): the real source has no `\(plant.from)` to break")
            let broken = real.replacingOccurrences(of: plant.from, with: plant.to)
            XCTAssertFalse(Self.wiringFindings(in: broken).isEmpty, "the scan misses: \(plant.name)")
        }
        XCTAssertFalse(Self.wiringFindings(in: "").isEmpty, "an empty file is not wired")
    }

}
