import XCTest
@testable import YourPods

/// The data-transparency screen discloses what Ultra sends, in the same change as the privacy manifest. A structural scan: the view's source and the app catalog.
///
/// The rows go through `String(localized:)` because `dataRow(icon:label:detail:)` takes a `String` and draws it verbatim,
/// so a bare literal would ship in English in every language. Every detail ends with "Ultra accounts only." so that none of it
/// reads as Sync-tier collection.
///
/// Who sees them changed with the in-app purchase: a buyer must be able to read what
/// Ultra sends BEFORE buying, so the rows are drawn for every active YourPods account, with or without Ultra, and never for Vault
/// or gPodder. They used to be drawn only while Ultra was on. The ratings row is drawn only for an account with Ultra on while the
/// session says ratings are open: the server sends `ultraRatingsOpen: true` to every account once its switch is on.
///
/// The Ultra-only mode adds a third kind of listener: a Vault, Nextcloud or gPodder
/// listener whose saved, inactive YourPods account serves Ultra alone. Its Ultra rows draw too; the one row that is false in the mode
/// (clips in Up Next syncing, which the mode never does) is hidden; and the mode has its own section, drawn with `dataRow`, directly
/// above "With a YourPods Sync Account". Its keys (`privacy.ultraOnly.*`, read through `UltraChoiceCopy`) are not detail rows of Ultra's
/// block, so they are kept out of `keys` and `detailKeys` below: they do not end "Ultra accounts only.".
final class DataTransparencyUltraRowsTests: XCTestCase {

    private static let labelKeys = ["privacy.ultra.audio.label", "ultra.privacy.used.label", "ultra.privacy.files.label", "ultra.privacy.finished.label",
                                      "ultra.privacy.upNext.label", "ultra.privacy.share.label",
                                      "ultra.privacy.followed.label", "ultra.privacy.ratings.label"]
    private static let detailKeys = ["privacy.ultra.audio.detail", "ultra.privacy.used.detail", "ultra.privacy.files.detail", "ultra.privacy.finished.detail",
                                       "ultra.privacy.upNext.detail", "ultra.privacy.share.detail",
                                       "ultra.privacy.followed.detail", "ultra.privacy.ratings.detail"]
    private static var keys: [String] { labelKeys + detailKeys }

    private func repoFile(_ path: String) throws -> Data {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        return try Data(contentsOf: url.appendingPathComponent(path))
    }

    private func repoText(_ path: String) throws -> String {
        try XCTUnwrap(String(data: try repoFile(path), encoding: .utf8))
    }

    private func viewSource() throws -> String {
        try XCTUnwrap(String(data: try repoFile("YourPods/YourPods/Views/DataTransparencyView.swift"), encoding: .utf8))
    }

    /// The character range of the block a gate's opening line starts, from its `{` to the matching `}`, in the masked source (the same
    /// offsets as the source's: masking blanks characters and moves none).
    private static func block(of gate: String, in source: String) throws -> ClosedRange<Int> {
        let code = SourceScanning.masked(source)
        let found = SourceScanning.indices(of: gate, in: code)
        guard found.count == 1, let at = found.first else {
            XCTFail("expected one `\(gate)`, found \(found.count)")
            throw CocoaError(.fileReadCorruptFile)
        }
        let open = at + gate.count - 1
        let close = try XCTUnwrap(SourceScanning.matching(code, open: open), "\(gate): no closing brace")
        return open...close
    }

    /// How many `{` are open at `index` of the masked source.
    private static func braceDepth(at index: Int, in code: [Character]) -> Int {
        code[..<index].reduce(0) { $0 + ($1 == "{" ? 1 : $1 == "}" ? -1 : 0) }
    }

    private func catalogStrings() throws -> [String: Any] {
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: try repoFile("YourPods/YourPods/Localizable.xcstrings")) as? [String: Any])
        return try XCTUnwrap(catalog["strings"] as? [String: Any])
    }

    private func value(_ key: String, _ language: String, in strings: [String: Any]) -> String? {
        let entry = strings[key] as? [String: Any]
        let localizations = entry?["localizations"] as? [String: Any]
        let unit = (localizations?[language] as? [String: Any])?["stringUnit"] as? [String: Any]
        return unit?["value"] as? String
    }

    func test_theView_usesEveryKey_asStringLocalized() throws {
        let source = try viewSource()
        for key in Self.keys {
            XCTAssertTrue(source.contains("String(localized: \"\(key)\""), "\(key) must be read with String(localized:)")
        }
    }

    /// The gate: the active profile is a YourPods account, read as the offer reads it. `EntitlementStore.activeAccount`
    /// is the predicate behind the offer model's `activeAccountID` (the offer also needs a signed-in uid, so it can draw nothing where these
    /// rows draw). The view reads the store optionally (a missing one draws no rows). `UltraDisclosure` decides; the body asks it once.
    private static let gate = "if ultra.rows {"
    private static let ratingsGate = "if ultra.ratings {"
    private static let upNextGate = "if ultra.upNextRow {"
    private static let modeGate = "if ultra.modeRows {"
    private static let lookupGate = "if ultra.lookupOnOpenRows {"
    private static let decision = "letultra=Self.ultraDisclosure(hasYourPodsAccount:entitlements?.activeAccount()!=nil,ultraOnly:entitlements?.ultraOnlyAccount()!=nil,ultraOn:ultraStore?.isEnabled==true,ratingsOpen:ultraStore?.ratingsOpenAdvisory==true)"

    /// What the screen draws of Ultra, for every account: the rows for any active YourPods account, Ultra or not; the
    /// ratings row only with Ultra on AND ratings open, because the session's ratings switch reaches every account once it is on. With
    /// the Ultra-only mode, the rows draw for the mode's account too, its Up Next row never does (clips never leave the
    /// device there), and its own section draws only there. The mode and an active YourPods account never hold together (the resolver
    /// answers the mode only for a saved, inactive profile), so no row sets both.
    /// `lookupOnOpenRows`: the used row and the follows row describe reads made on opening a podcast or an episode,
    /// which Ultra-only mode no longer makes (our server learns of a podcast only when the listener uses Ultra on it), so they are hidden
    /// there and the mode's own section says what is sent. An active YourPods account sees exactly what it saw.
    func test_ultraDisclosure_table() {
        typealias Draws = DataTransparencyView.UltraDisclosure
        let rows: [(name: String, account: Bool, ultraOnly: Bool, ultra: Bool, ratings: Bool, draws: Draws)] = [
            ("a YourPods account with Ultra, ratings open", true, false, true, true,
             Draws(rows: true, ratings: true, upNextRow: true, modeRows: false, lookupOnOpenRows: true)),
            ("a YourPods account with Ultra, ratings closed", true, false, true, false,
             Draws(rows: true, ratings: false, upNextRow: true, modeRows: false, lookupOnOpenRows: true)),
            ("a YourPods account without Ultra, ratings open", true, false, false, true,
             Draws(rows: true, ratings: false, upNextRow: true, modeRows: false, lookupOnOpenRows: true)),
            ("a YourPods account without Ultra, ratings closed", true, false, false, false,
             Draws(rows: true, ratings: false, upNextRow: true, modeRows: false, lookupOnOpenRows: true)),
            ("an Ultra-only account, Ultra on, ratings open", false, true, true, true,
             Draws(rows: true, ratings: true, upNextRow: false, modeRows: true, lookupOnOpenRows: false)),
            ("an Ultra-only account, Ultra off, ratings closed", false, true, false, false,
             Draws(rows: true, ratings: false, upNextRow: false, modeRows: true, lookupOnOpenRows: false)),
            ("an Ultra-only account, Ultra on, ratings closed", false, true, true, false,
             Draws(rows: true, ratings: false, upNextRow: false, modeRows: true, lookupOnOpenRows: false)),
            ("an Ultra-only account, Ultra off, ratings open: the ratings row needs Ultra on", false, true, false, true,
             Draws(rows: true, ratings: false, upNextRow: false, modeRows: true, lookupOnOpenRows: false)),
            ("no YourPods account (Vault, gPodder), ratings open", false, false, true, true,
             Draws(rows: false, ratings: false, upNextRow: false, modeRows: false, lookupOnOpenRows: false)),
            ("no YourPods account, Ultra flag left on, ratings closed", false, false, true, false,
             Draws(rows: false, ratings: false, upNextRow: false, modeRows: false, lookupOnOpenRows: false)),
            ("no YourPods account, Ultra off, ratings open", false, false, false, true,
             Draws(rows: false, ratings: false, upNextRow: false, modeRows: false, lookupOnOpenRows: false)),
            ("no YourPods account, nothing on", false, false, false, false,
             Draws(rows: false, ratings: false, upNextRow: false, modeRows: false, lookupOnOpenRows: false)),
        ]
        for row in rows {
            XCTAssertEqual(DataTransparencyView.ultraDisclosure(hasYourPodsAccount: row.account, ultraOnly: row.ultraOnly,
                                                                ultraOn: row.ultra, ratingsOpen: row.ratings),
                           row.draws, row.name)
        }
    }

    func test_theRows_areDrawnForAnActiveYourPodsAccount_withOrWithoutUltra() throws {
        let source = try viewSource()
        XCTAssertTrue(source.contains("@Environment(EntitlementStore.self) private var entitlements: EntitlementStore?"),
                      "the view reads the account through an optional: a missing store draws no Ultra row, and never traps a Mac sheet")
        let code = String(SourceScanning.masked(source))
        let compact = code.filter { !$0.isWhitespace }
        XCTAssertEqual(compact.components(separatedBy: Self.decision).count - 1, 1, "the body asks the rule once, with the account, the mode, the flag and the switch")
        XCTAssertEqual(code.components(separatedBy: Self.gate).count - 1, 1, "one gate for the rows")
        XCTAssertEqual(code.components(separatedBy: Self.ratingsGate).count - 1, 1, "one gate for the ratings row")
        XCTAssertEqual(code.components(separatedBy: Self.upNextGate).count - 1, 1, "one gate for the Up Next row")
        XCTAssertEqual(code.components(separatedBy: Self.modeGate).count - 1, 1, "one gate for the Ultra-only mode's section")
        XCTAssertEqual(code.components(separatedBy: "isEnabled").count - 1, 1, "the Ultra flag is read once, as the ratings row's input; the rows never wait for it")
        XCTAssertEqual(code.components(separatedBy: "ratingsOpenAdvisory").count - 1, 1, "the ratings switch is read once, into the rule")
        let gate = try XCTUnwrap(source.range(of: Self.gate), "the Ultra rows need the account's gate")
        for key in Self.keys {
            let use = try XCTUnwrap(source.range(of: "\"\(key)\""), "\(key) is not used")
            XCTAssertLessThan(gate.lowerBound, use.lowerBound, "\(key) must sit behind the gate")
        }
    }

    /// The predicate answers nil, so no row draws, for Vault (a local profile) and for every gPodder profile: one rule,
    /// `EntitlementStore.yourPodsAccount(active:)`, answers for a YourPods profile on a server only; the app wires `activeAccount` to it.
    /// The offer's live dependencies ask `ultraAccounts.account` instead: the active YourPods profile, which is the same
    /// answer, or in Ultra-only mode the saved one the mode names, and nothing for a Vault or gPodder profile without the mode (run end
    /// to end, Vault and gPodder rows included, by `UltraOfferWiringTests`).
    func test_theGatesPredicate_isTheOffersAndExcludesVaultAndGPodder() throws {
        let app = String(SourceScanning.masked(try repoText("YourPods/YourPods/YourPodsApp.swift"))).filter { !$0.isWhitespace }
        let store = String(SourceScanning.masked(try repoText("YourPods/YourPods/Services/Entitlements/EntitlementStore.swift")))
            .filter { !$0.isWhitespace }
        let rule = "staticfuncyourPodsAccount(active:ServerProfile?)->String?{guardletactive,active.profileType==.yourpodsPro,!active.isLocalelse{returnnil}returnactive.username}"
        XCTAssertEqual(store.components(separatedBy: rule).count - 1, 1, "the predicate: a YourPods profile on a server, else nil")
        let wiring = "entitlements.activeAccount={[settings]inEntitlementStore.yourPodsAccount(active:settings.activeProfile)}"
        XCTAssertEqual(app.components(separatedBy: wiring).count - 1, 1, "the gate's closure is the rule")
        XCTAssertEqual(app.components(separatedBy: "activeAccountID:{guardultraAccounts.account!=nil,!ultraAccounts.needsSignInelse{returnnil}returncurrentFirebaseUID()}")
            .count - 1, 1, "the offer model asks the Ultra account: the active YourPods profile, or the Ultra-only one; and it has no "
                + "account while the Ultra-only account needs to sign in again")
        XCTAssertFalse(app.contains("EntitlementStore.yourPodsAccount(active:settings?.activeProfile)"),
                       "the offer no longer reads the active profile's account itself")
    }

    /// Every route to the screen that opens its own sheet carries the store the gate reads: a Mac sheet is a window that inherits nothing,
    /// and without it the rows would silently vanish there. Settings' profile sheet already carries it; these two are the others.
    func test_theSheetsThatLeadToTheScreen_carryTheAccount() throws {
        let rows: [(path: String, sheet: String)] = [
            ("YourPods/YourPods/Views/MacUnlock/MacUnlockSheet.swift", "content.sheet(isPresented:presenter.binding(for:context)){"),
            ("YourPods/YourPods/Views/SyncSetup/YourPodsAccountForm.swift", ".sheet(isPresented:$showDataTransparency){"),
            ("YourPods/YourPods/Views/SettingsView.swift", ".sheet(isPresented:$showProfileSelection){"),
        ]
        for row in rows {
            let code = String(SourceScanning.masked(try repoText(row.path))).filter { !$0.isWhitespace }
            let open = try XCTUnwrap(code.range(of: row.sheet), "\(row.path): the sheet")
            let chars = Array(code)
            let start = code.distance(from: code.startIndex, to: open.upperBound) - 1
            let close = try XCTUnwrap(SourceScanning.matching(chars, open: start), "\(row.path): the sheet's closing brace")
            XCTAssertTrue(String(chars[start..<close]).contains(".environment(entitlements)"), "\(row.path): the sheet carries the account")
        }
    }

    /// The gate reads two things of the listener's accounts: the active YourPods profile's account (`activeAccount`, the offer's predicate)
    /// and the Ultra-only mode's account (`ultraOnlyAccount`, which the resolver answers only for a saved, inactive YourPods profile). Each
    /// once, into the one call to `ultraDisclosure`, and through the optional store, so a sheet that does not carry it draws nothing.
    func test_theGatesPredicate_readsTheActiveAccountAndTheUltraOnlyAccount() throws {
        let code = String(SourceScanning.masked(try viewSource())).filter { !$0.isWhitespace }
        XCTAssertEqual(code.components(separatedBy: "hasYourPodsAccount:entitlements?.activeAccount()!=nil,ultraOnly:entitlements?.ultraOnlyAccount()!=nil,")
            .count - 1, 1, "the body passes the two reads, in this order, into the rule")
        XCTAssertEqual(code.components(separatedBy: "activeAccount()").count - 1, 1, "the active account is read once")
        XCTAssertEqual(code.components(separatedBy: "ultraOnlyAccount()").count - 1, 1, "the Ultra-only account is read once")
        XCTAssertEqual(code.components(separatedBy: "entitlements?.").count - 1, 2, "both reads go through the optional store, and nothing else does")
    }

    /// The mode's section: "YourPods for Ultra only", with what is sent and what is not, each a `dataRow` whose words are
    /// `UltraChoiceCopy`'s. It sits inside `if ultra.modeRows`, between the Third-Party section and "With a YourPods Sync Account", so the
    /// Sync section's own opening follows the gate's closing brace and nothing else: a section drawn *inside* the Sync section, or one
    /// further up, would not satisfy it. (The design's third row, that removing Ultra history removes the link, is later work: the purge
    /// does not exist yet, and the screen does not describe a control that is not there.)
    func test_theModesSection_sitsAboveTheSyncAccountSection_insideItsGate() throws {
        let source = try viewSource()
        let code = SourceScanning.masked(source)
        let offset = { (needle: String) throws -> Int in
            source.distance(from: source.startIndex, to: try XCTUnwrap(source.range(of: needle), "\(needle) is missing").lowerBound)
        }
        let mode = try Self.block(of: Self.modeGate, in: source)
        let thirdParty = try offset("Text(\"Third-Party Sync Services\")")
        let syncOpening = try offset("Label(\"Minimal data for sync\"")
        XCTAssertLessThan(thirdParty, mode.lowerBound, "the mode's section comes after the Third-Party section")
        XCTAssertLessThan(mode.upperBound, syncOpening, "the mode's section ends before the Sync section opens")
        // Directly above: only the Sync section's own opening (`Section {`, its VStack, its first label) follows the gate's closing brace.
        let after = String(code[(mode.upperBound + 1)...]).filter { !$0.isWhitespace }
        XCTAssertTrue(after.hasPrefix("Section{VStack(alignment:.leading,spacing:12){Label("), "the Sync section follows the gate directly")

        let inside = String(code[mode]).filter { !$0.isWhitespace }
        XCTAssertEqual(inside.components(separatedBy: "dataRow(").count - 1, 2, "two rows: what is sent, what is not")
        let ordered = ["UltraChoiceCopy.privacySentLabel", "UltraChoiceCopy.privacySentDetail",
                       "UltraChoiceCopy.privacyNotSentLabel", "UltraChoiceCopy.privacyNotSentDetail", "UltraChoiceCopy.privacyHeader"]
        let whole = String(code).filter { !$0.isWhitespace }
        var cursor = inside.startIndex
        for member in ordered {
            XCTAssertEqual(whole.components(separatedBy: member).count - 1, 1, "\(member) is used once")
            let found = try XCTUnwrap(inside.range(of: member, range: cursor..<inside.endIndex), "\(member) is missing from the gate, or out of order")
            cursor = found.upperBound
        }
        // `dataRow` takes a `String` and draws it verbatim: the rows' words go through `String(localized:)`; the header is a `Text`.
        for member in ordered.dropLast() {
            XCTAssertTrue(inside.contains("String(localized:\(member))"), "\(member) reaches `dataRow` as a localized String")
        }
        XCTAssertTrue(inside.contains("header:{Text(UltraChoiceCopy.privacyHeader)}"), "the header is the section's header")
    }

    /// Purchases: a purchase made in the app is handled by Apple, which holds the billing details. Every listener sees the
    /// sentence, so it sits in no `if`: it opens the purchases section, and its brace depth is that of the unconditional sections' own
    /// first lines (the import section's, and the purchase section's second text).
    func test_theAppleBillingSentence_opensThePurchasesSection_forEveryListener() throws {
        let source = try viewSource()
        let code = SourceScanning.masked(source)
        let offset = { (needle: String) throws -> Int in
            source.distance(from: source.startIndex, to: try XCTUnwrap(source.range(of: needle), "\(needle) is missing").lowerBound)
        }
        let apple = try offset("Text(UltraChoiceCopy.privacyPurchasesApple)")
        let identity = try offset("Text(String(localized: \"privacy.purchases.identity\"")
        let section = try XCTUnwrap(SourceScanning.indices(of: "Section {", in: code).last { $0 < identity }, "the purchases section")
        let head = String(code[(section + "Section {".count)..<identity]).filter { !$0.isWhitespace }
        XCTAssertEqual(head, "Text(UltraChoiceCopy.privacyPurchasesApple)", "the Apple sentence is the first Text of the purchases section, with nothing before the identity text")
        XCTAssertEqual(SourceScanning.indices(of: "UltraChoiceCopy.privacyPurchasesApple", in: code).count, 1, "drawn once")
        let importText = try offset("Text(String(localized: \"privacy.import.apple\"")
        XCTAssertEqual(Self.braceDepth(at: apple, in: code), Self.braceDepth(at: importText, in: code),
                       "the sentence sits as deep as an unconditional section's first line: in no `if`")
        XCTAssertEqual(Self.braceDepth(at: apple, in: code), Self.braceDepth(at: identity, in: code), "as deep as the section's own texts")
    }

    func test_everyKey_hasAllFiveTranslations() throws {
        let strings = try catalogStrings()
        for key in Self.keys {
            XCTAssertNotNil(strings[key], "\(key) is not in the app catalog")
            XCTAssertFalse(value(key, "en", in: strings)?.isEmpty ?? true, "\(key): no English")
            for language in ["de", "es", "fr", "it", "nl"] {
                let translated = value(key, language, in: strings)
                XCTAssertFalse(translated?.isEmpty ?? true, "\(key): no \(language) translation")
                XCTAssertNotEqual(translated, value(key, "en", in: strings), "\(key): \(language) is the English text")
            }
        }
    }

    /// The Up Next row (clips in Up Next syncing) is false for an Ultra-only account, whose clip rows never leave the device, so it has its
    /// own gate, nested in the rows' gate: the finished row before it and the share row after it stay behind the rows' gate alone.
    func test_theClipRows_followTheFinishedRow_insideTheGate_withTheirIcons() throws {
        let source = try viewSource()
        let gate = try XCTUnwrap(source.range(of: Self.gate))
        let finished = try XCTUnwrap(source.range(of: "\"ultra.privacy.finished.detail\""))
        let upNext = try XCTUnwrap(source.range(of: "\"ultra.privacy.upNext.label\""), "the Up Next row is missing")
        let upNextDetail = try XCTUnwrap(source.range(of: "\"ultra.privacy.upNext.detail\""))
        let share = try XCTUnwrap(source.range(of: "\"ultra.privacy.share.label\""), "the share row is missing")
        XCTAssertLessThan(gate.lowerBound, finished.lowerBound)
        XCTAssertLessThan(finished.lowerBound, upNext.lowerBound)
        XCTAssertLessThan(upNext.lowerBound, share.lowerBound)
        XCTAssertTrue(source.contains("icon: \"text.badge.plus\""), "the Up Next row's icon")
        XCTAssertTrue(source.contains("icon: \"square.and.arrow.up\""), "the share row's icon")

        // The Up Next row alone sits behind `ultra.upNextRow`, which sits inside the rows' gate.
        let code = SourceScanning.masked(source)
        let rows = try Self.block(of: Self.gate, in: source)
        let upNextBlock = try Self.block(of: Self.upNextGate, in: source)
        XCTAssertTrue(rows.contains(upNextBlock.lowerBound) && rows.contains(upNextBlock.upperBound), "the Up Next gate is nested in the rows' gate")
        let offset = { (range: Range<String.Index>) in source.distance(from: source.startIndex, to: range.lowerBound) }
        XCTAssertLessThan(offset(finished), upNextBlock.lowerBound, "the finished row stays outside the Up Next gate")
        XCTAssertTrue(upNextBlock.contains(offset(upNext)) && upNextBlock.contains(offset(upNextDetail)), "the Up Next row is behind its gate")
        XCTAssertGreaterThan(offset(share), upNextBlock.upperBound, "the share row stays outside the Up Next gate")
        let inside = String(code[upNextBlock]).filter { !$0.isWhitespace }
        XCTAssertEqual(inside.components(separatedBy: "dataRow(").count - 1, 1, "the Up Next gate holds exactly the Up Next row")
    }

    /// The used row and the follows row each sit behind their own `ultra.lookupOnOpenRows` gate, nested in the rows' gate,
    /// each gate holding exactly its one row; the rows around them stay behind the rows' gate alone.
    func test_theUsedRowAndTheFollowsRow_eachSitBehindTheLookupGate_insideTheRowsGate() throws {
        let source = try viewSource()
        let code = SourceScanning.masked(source)
        let rows = try Self.block(of: Self.gate, in: source)
        let found = SourceScanning.indices(of: Self.lookupGate, in: code)
        XCTAssertEqual(found.count, 2, "two lookup gates, one per row")
        let offset = { (key: String) throws -> Int in
            let range = try XCTUnwrap(source.range(of: "\"\(key)\""), key)
            return source.distance(from: source.startIndex, to: range.lowerBound)
        }
        var held: [String] = []
        for at in found {
            let open = at + Self.lookupGate.count - 1
            let close = try XCTUnwrap(SourceScanning.matching(code, open: open))
            XCTAssertTrue(rows.contains(open) && rows.contains(close), "a lookup gate is nested in the rows' gate")
            let inside = String(code[open...close]).filter { !$0.isWhitespace }
            XCTAssertEqual(inside.components(separatedBy: "dataRow(").count - 1, 1, "each lookup gate holds exactly one row")
            for key in ["ultra.privacy.used.label", "ultra.privacy.followed.label", "ultra.privacy.files.label", "ultra.privacy.share.label"]
            where (open...close).contains(try offset(key)) { held.append(key) }
        }
        XCTAssertEqual(held.sorted(), ["ultra.privacy.followed.label", "ultra.privacy.used.label"], "the two rows, and only they, are gated")
    }

    /// The follows row: turning automatic processing on or off for a podcast sends its feed address, so the screen says so,
    /// after the share row and inside the same gate.
    func test_theFollowsRow_followsTheShareRow_insideTheGate_withItsIcon() throws {
        let source = try viewSource()
        let gate = try XCTUnwrap(source.range(of: Self.gate))
        let share = try XCTUnwrap(source.range(of: "\"ultra.privacy.share.detail\""))
        let followed = try XCTUnwrap(source.range(of: "\"ultra.privacy.followed.label\""), "the follows row is missing")
        let detail = try XCTUnwrap(source.range(of: "\"ultra.privacy.followed.detail\""))
        XCTAssertLessThan(gate.lowerBound, share.lowerBound)
        XCTAssertLessThan(share.lowerBound, followed.lowerBound)
        XCTAssertLessThan(followed.lowerBound, detail.lowerBound)
        let icon = try XCTUnwrap(source.range(of: "icon: \"arrow.clockwise.circle\""), "the follows row's icon")
        XCTAssertLessThan(share.lowerBound, icon.lowerBound)
        XCTAssertLessThan(icon.lowerBound, followed.lowerBound, "the icon belongs to the follows row, which opens with it")
    }

    /// The ratings row: a thumbs up or down on a section, and its reason when one is written,
    /// go to the server with the episode they are about; reasons are kept 12 months. Last in the gate's block, after the
    /// follows row. Drawn only while Ultra is on and the session says ratings are open.
    func test_theRatingsRow_followsTheFollowsRow_endsTheBlock_andSaysHowLongReasonsAreKept() throws {
        let source = try viewSource()
        let followed = try XCTUnwrap(source.range(of: "\"ultra.privacy.followed.detail\""))
        let ratings = try XCTUnwrap(source.range(of: "\"ultra.privacy.ratings.label\""), "the ratings row is missing")
        let detail = try XCTUnwrap(source.range(of: "\"ultra.privacy.ratings.detail\""))
        let icon = try XCTUnwrap(source.range(of: "icon: \"hand.thumbsup\""), "the ratings row's icon")
        let open = try XCTUnwrap(source.range(of: Self.ratingsGate),
                                 "the ratings row needs its own gate: Ultra on and the session's switch")
        XCTAssertLessThan(followed.lowerBound, icon.lowerBound)
        XCTAssertLessThan(followed.lowerBound, open.lowerBound)
        XCTAssertLessThan(open.lowerBound, icon.lowerBound)
        XCTAssertLessThan(icon.lowerBound, ratings.lowerBound, "the icon belongs to the ratings row, which opens with it")
        XCTAssertLessThan(ratings.lowerBound, detail.lowerBound)
        // The row is the last in the gate's block: nothing but the closing braces of its own gate and the Ultra gate follows before the
        // combine modifier.
        let tail = source[detail.upperBound...].prefix(1500).filter { !$0.isWhitespace }
        XCTAssertTrue(tail.contains("}}}.accessibilityElement(children:.combine)"), "the ratings row ends the Ultra block, inside both gates")

        let strings = try catalogStrings()
        let english = try XCTUnwrap(value("ultra.privacy.ratings.detail", "en", in: strings))
        XCTAssertTrue(english.contains("12 months"), "the row says how long a reason is kept")
        XCTAssertTrue(english.contains("reason"), "the row names the written reason, not only the thumbs")
        for language in ["de", "es", "fr", "it", "nl"] {
            XCTAssertTrue(value("ultra.privacy.ratings.detail", language, in: strings)?.contains("12") == true,
                          "ultra.privacy.ratings.detail (\(language)) must say how long a reason is kept")
        }
    }

    /// The files row (ultra sources): Ultra's transcript and chapter files come from `cdn.yourpods.app`, so the screen names
    /// them, right after the row that says what is sent to Ultra's routes and before the done marks. The icon is the row's own.
    func test_theFilesRow_followsTheUsedRow_insideTheGate_withItsIcon() throws {
        let source = try viewSource()
        let gate = try XCTUnwrap(source.range(of: Self.gate))
        let used = try XCTUnwrap(source.range(of: "\"ultra.privacy.used.detail\""))
        let files = try XCTUnwrap(source.range(of: "\"ultra.privacy.files.label\""), "the files row is missing")
        let finished = try XCTUnwrap(source.range(of: "\"ultra.privacy.finished.label\""))
        XCTAssertLessThan(gate.lowerBound, used.lowerBound)
        XCTAssertLessThan(used.lowerBound, files.lowerBound)
        XCTAssertLessThan(files.lowerBound, finished.lowerBound)
        XCTAssertTrue(source.contains("icon: \"arrow.down.doc\""), "the files row's icon")
    }

    /// The words of the two rows this task owns, pinned. Ultra is contacted when an episode LOADS in the player (a play, a resume, the
    /// cold-launch seed of the restored item, the chapters coordinator's re-check) as well as when the listener opens a transcript or the
    /// chapters, so the used row says "Playing or resuming an episode, or opening its transcript, also checks that episode with Ultra",
    /// and the files row says the files come down "when an episode loads in the player or you open its transcript or chapters". The files
    /// row names its host, which no language translates.
    func test_theUsedRowAndTheFilesRow_sayWhatTheyDisclose_inEveryLanguage() throws {
        let strings = try catalogStrings()
        XCTAssertEqual(value("ultra.privacy.used.detail", "en", in: strings),
                       "The podcast's feed address and the episode's identifier, when you open an episode of a podcast in your library with Ultra on, when you unlock an episode, and when you ask Ultra to try again. Playing or resuming an episode, or opening its transcript, also checks that episode with Ultra. Ultra accounts only.")
        XCTAssertEqual(value("ultra.privacy.files.label", "en", in: strings), "Ultra transcripts and chapters")
        XCTAssertEqual(value("ultra.privacy.files.detail", "en", in: strings),
                       "Ultra's transcript and chapter files are downloaded from cdn.yourpods.app when an episode loads in the player or you open its transcript or chapters. Nothing that identifies you is sent. Ultra accounts only.")

        let playOrTranscript = [
            "de": "Auch wenn du eine Folge abspielst oder fortsetzt oder ihr Transkript öffnest, wird diese Folge mit Ultra geprüft.",
            "es": "Al reproducir o reanudar un episodio, o al abrir su transcripción, ese episodio también se comprueba con Ultra.",
            "fr": "Lorsque vous lancez ou reprenez la lecture d'un épisode, ou ouvrez sa transcription, cet épisode est aussi vérifié auprès d'Ultra.",
            "it": "Anche quando riproduci o riprendi un episodio, o apri la sua trascrizione, quell'episodio viene verificato con Ultra.",
            "nl": "Ook wanneer je een aflevering afspeelt of hervat, of het transcript ervan opent, wordt die aflevering met Ultra gecontroleerd.",
        ]
        let filesDetail = [
            "de": "Die Transkript- und Kapiteldateien von Ultra werden von cdn.yourpods.app heruntergeladen, wenn eine Folge im Player geladen wird oder du ihr Transkript oder ihre Kapitel öffnest. Dabei wird nichts gesendet, was dich identifiziert. Nur für Ultra-Accounts.",
            "es": "Los archivos de transcripción y de capítulos de Ultra se descargan de cdn.yourpods.app cuando un episodio se carga en el reproductor o abres su transcripción o sus capítulos. No se envía nada que te identifique. Solo para cuentas de Ultra.",
            "fr": "Les fichiers de transcription et de chapitres d'Ultra sont téléchargés depuis cdn.yourpods.app lorsqu'un épisode est chargé dans le lecteur ou que vous ouvrez sa transcription ou ses chapitres. Rien qui permette de vous identifier n'est envoyé. Réservé aux comptes Ultra.",
            "it": "I file di trascrizione e di capitoli di Ultra vengono scaricati da cdn.yourpods.app quando un episodio viene caricato nel player o apri la sua trascrizione o i suoi capitoli. Non viene inviato nulla che ti identifichi. Solo per gli account Ultra.",
            "nl": "De transcript- en hoofdstukbestanden van Ultra worden van cdn.yourpods.app gedownload wanneer een aflevering in de speler wordt geladen of je het transcript of de hoofdstukken ervan opent. Er wordt niets verstuurd dat je identificeert. Alleen voor Ultra-accounts.",
        ]
        for (language, sentence) in playOrTranscript {
            XCTAssertTrue(value("ultra.privacy.used.detail", language, in: strings)?.contains(sentence) == true,
                          "ultra.privacy.used.detail (\(language)) carries the play-or-resume-or-transcript sentence")
        }
        for (language, text) in filesDetail {
            XCTAssertEqual(value("ultra.privacy.files.detail", language, in: strings), text, "ultra.privacy.files.detail (\(language))")
            XCTAssertTrue(text.contains("cdn.yourpods.app"), "the pinned text names its host as written (\(language))")
        }
    }

    /// The audio row: when Ultra is used on an episode the server fetches that
    /// episode's public audio and processes it. It opens the block, before the row that says what is sent, with its own icon.
    func test_theAudioRow_opensTheBlock_withItsIcon() throws {
        let source = try viewSource()
        let gate = try XCTUnwrap(source.range(of: Self.gate))
        let icon = try XCTUnwrap(source.range(of: "icon: \"waveform\""), "the audio row's icon")
        let label = try XCTUnwrap(source.range(of: "\"privacy.ultra.audio.label\""), "the audio row is missing")
        let detail = try XCTUnwrap(source.range(of: "\"privacy.ultra.audio.detail\""))
        let used = try XCTUnwrap(source.range(of: "\"ultra.privacy.used.label\""))
        XCTAssertLessThan(gate.lowerBound, icon.lowerBound)
        XCTAssertLessThan(icon.lowerBound, label.lowerBound, "the icon belongs to the audio row, which opens with it")
        XCTAssertLessThan(label.lowerBound, detail.lowerBound)
        XCTAssertLessThan(detail.lowerBound, used.lowerBound, "the audio row comes first")
    }

    /// The audio row's words: the brief's English, and in each language the app's own words for summary, chapters and transcript.
    func test_audioRow_inSixLanguages() throws {
        let strings = try catalogStrings()
        XCTAssertEqual(value("privacy.ultra.audio.label", "en", in: strings), "Episode audio and Ultra")
        XCTAssertEqual(value("privacy.ultra.audio.detail", "en", in: strings),
                       "When Ultra works on an episode, our server downloads that episode's public audio from the podcast's host and processes it to make the summary, chapters and transcript. Ultra refuses feeds that look private or paid, such as a feed whose address carries a login or a subscriber key. Ultra accounts only.")
        for language in ["de", "es", "fr", "it", "nl"] {
            let detail = try XCTUnwrap(value("privacy.ultra.audio.detail", language, in: strings), "no \(language)").lowercased()
            for key in ["ultra.results.summary", "ultra.results.chapters", "export.row.transcript"] {
                let word = try XCTUnwrap(value(key, language, in: strings)).lowercased()
                XCTAssertTrue(detail.contains(word), "privacy.ultra.audio.detail (\(language)) uses the app's word \(word)")
            }
            XCTAssertFalse(value("privacy.ultra.audio.label", language, in: strings)?.isEmpty ?? true, "label: no \(language)")
        }
    }

    func test_everyDetail_endsWithUltraAccountsOnly_inEnglish() throws {
        let strings = try catalogStrings()
        for key in Self.detailKeys {
            let english = try XCTUnwrap(value(key, "en", in: strings), "\(key): no English")
            XCTAssertTrue(english.hasSuffix("Ultra accounts only."), "\(key) must end with \"Ultra accounts only.\": \(english)")
        }
    }

    func test_everyDetail_endsWithTheClosingSentence_inEveryLanguage() throws {
        let strings = try catalogStrings()
        let closing = ["de": "Nur für Ultra-Accounts.", "es": "Solo para cuentas de Ultra.", "fr": "Réservé aux comptes Ultra.",
                       "it": "Solo per gli account Ultra.", "nl": "Alleen voor Ultra-accounts."]
        for key in Self.detailKeys {
            for (language, sentence) in closing {
                XCTAssertTrue(value(key, language, in: strings)?.hasSuffix(sentence) == true, "\(key) (\(language)) keeps its closing sentence")
            }
        }
    }
}
