import XCTest
@testable import YourPods

/// The Settings row that opens the Ultra offer sheet: when it shows, that it outlives its own sheet, its own
/// dismissal key, its words in six languages, and the wiring around it (Settings builds it beside the Pro row, both sheets that can hold
/// it carry the offer model, the app asks the model when it comes to the foreground, and the simulator seam exists in DEBUG builds only).
final class UltraOfferRowTests: XCTestCase {

    private static let rowPath = "YourPods/YourPods/Views/Components/UltraOfferRow.swift"
    private static let exampleNotePath = "YourPods/YourPods/Views/GetStarted/GetStartedExampleNote.swift"
    private static let settingsPath = "YourPods/YourPods/Views/SettingsView.swift"
    private static let contentViewPath = "YourPods/YourPods/Views/ContentView.swift"
    private static let appPath = "YourPods/YourPods/YourPodsApp.swift"
    private static let seamPath = "YourPods/YourPods/Views/Ultra/UltraOfferPreview.swift"

    private static let someURL = URL(string: "https://account.yourpods.app/#ultra")
    private static let plan = UltraOfferState.plan(place: .appStore, date: .renews(Date(timeIntervalSince1970: 1_800_000_000)),
                                                   manage: .appleSheet)

    // MARK: - When the row shows

    /// The row shows for the offer and the web-billed Pro line unless "Don't show again" was chosen, and always while a purchase is being
    /// confirmed, so the sheet it hosts is never torn down mid-purchase. Never for a plan (Settings' Ultra section shows it) or for nothing.
    /// The account has Pro here, the one case where the offer (`.buy`) shows; `test_ultraRow_offersBuy_onlyToAnAccountWithPro` covers the rest.
    func test_showsRow_table() {
        let rows: [(name: String, state: UltraOfferState, dismissed: Bool, shows: Bool)] = [
            ("buy", .buy, false, true),
            ("buy, dismissed", .buy, true, false),
            ("web-billed Pro, link", .webBilledPro(link: Self.someURL), false, true),
            ("web-billed Pro, link, dismissed", .webBilledPro(link: Self.someURL), true, false),
            ("web-billed Pro, no link", .webBilledPro(link: nil), false, true),
            ("web-billed Pro, no link, dismissed", .webBilledPro(link: nil), true, false),
            ("confirming", .confirming(waitingForApproval: false), false, true),
            ("confirming, dismissed", .confirming(waitingForApproval: false), true, true),
            ("waiting for approval", .confirming(waitingForApproval: true), false, true),
            ("waiting for approval, dismissed", .confirming(waitingForApproval: true), true, true),
            ("plan", Self.plan, false, false),
            ("plan, dismissed", Self.plan, true, false),
            ("nothing", .nothing, false, false),
            ("nothing, dismissed", .nothing, true, false),
        ]
        for row in rows {
            XCTAssertEqual(UltraOfferRowPolicy.showsRow(state: row.state, dismissed: row.dismissed, accountHasPro: true), row.shows, row.name)
        }
    }

    /// Once its sheet is up the row stays in the hierarchy until the sheet is dismissed, whatever the state becomes: a confirmed purchase
    /// turns the state into a plan, and "Don't show again" sets the dismissal, both while the sheet is still on screen, and removing the
    /// row would tear down the sheet it hosts (the hazard `ProNudgeRow.showsRow` documents). The account has Pro here.
    func test_keepsRow_whileItsSheetIsUp_table() {
        let rows: [(name: String, state: UltraOfferState, dismissed: Bool, sheet: Bool, kept: Bool)] = [
            ("buy, no sheet", .buy, false, false, true),
            ("buy, dismissed, no sheet", .buy, true, false, false),
            ("buy, dismissed while the sheet is up", .buy, true, true, true),
            ("web-billed Pro, dismissed while the sheet is up", .webBilledPro(link: nil), true, true, true),
            ("confirming, no sheet", .confirming(waitingForApproval: false), true, false, true),
            ("a purchase confirmed while the sheet is up: a plan", Self.plan, false, true, true),
            ("a plan, no sheet", Self.plan, false, false, false),
            ("the offer gone while the sheet is up", .nothing, false, true, true),
            ("nothing, no sheet", .nothing, false, false, false),
            ("nothing, dismissed, no sheet", .nothing, true, false, false),
        ]
        for row in rows {
            XCTAssertEqual(UltraOfferRowPolicy.keepsRow(state: row.state, dismissed: row.dismissed, accountHasPro: true,
                                                        sheetPresented: row.sheet),
                           row.kept, row.name)
        }
    }

    /// The offer (`.buy`) is for an account that already has Pro, because Apple's Ultra purchase upgrades a Pro subscription:
    /// a listener without Pro is led to the plan screen instead. The web-billed Pro line and a purchase being
    /// confirmed do not depend on the account, and a dismissal still hides the offer.
    func test_ultraRow_offersBuy_onlyToAnAccountWithPro() {
        let rows: [(name: String, state: UltraOfferState, dismissed: Bool, accountHasPro: Bool, shows: Bool)] = [
            ("buy, account has Pro", .buy, false, true, true),
            ("buy, no Pro", .buy, false, false, false),
            ("buy, account has Pro, dismissed", .buy, true, true, false),
            ("buy, no Pro, dismissed", .buy, true, false, false),
            ("web-billed Pro, no Pro", .webBilledPro(link: Self.someURL), false, false, true),
            ("web-billed Pro, has Pro", .webBilledPro(link: Self.someURL), false, true, true),
            ("web-billed Pro, no Pro, dismissed", .webBilledPro(link: nil), true, false, false),
            ("confirming, no Pro", .confirming(waitingForApproval: false), false, false, true),
            ("confirming, has Pro", .confirming(waitingForApproval: false), false, true, true),
            ("waiting for approval, no Pro, dismissed", .confirming(waitingForApproval: true), true, false, true),
            ("plan, no Pro", Self.plan, false, false, false),
            ("plan, has Pro", Self.plan, false, true, false),
            ("nothing, no Pro", .nothing, false, false, false),
            ("nothing, has Pro", .nothing, false, true, false),
        ]
        for row in rows {
            XCTAssertEqual(UltraOfferRowPolicy.showsRow(state: row.state, dismissed: row.dismissed, accountHasPro: row.accountHasPro),
                           row.shows, row.name)
        }

        // The sheet still keeps the row alive when the offer no longer shows, as in the table above.
        XCTAssertFalse(UltraOfferRowPolicy.keepsRow(state: .buy, dismissed: false, accountHasPro: false, sheetPresented: false),
                       "buy, no Pro, no sheet")
        XCTAssertTrue(UltraOfferRowPolicy.keepsRow(state: .buy, dismissed: false, accountHasPro: false, sheetPresented: true),
                      "buy, no Pro, while its sheet is up")
    }

    // MARK: - The dismissal

    func test_ultraOfferDismissed_defaultsToFalse_andPersists() throws {
        let suite = "UltraOfferRowTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        XCTAssertFalse(settings.ultraOfferDismissed, "a fresh install shows the row")
        settings.ultraOfferDismissed = true
        XCTAssertTrue(SettingsManager(defaults: defaults).ultraOfferDismissed, "the choice survives a relaunch")
        XCTAssertFalse(settings.proNudgeDismissed, "hiding the Ultra row does not hide the Pro row")
    }

    /// The row has its own dismissal: it never reads or writes the Pro row's key, it asks the one visibility rule with its own
    /// key, and "Don't show again" sets that key and closes the sheet.
    func test_dismissal_doesNotUseProNudgeKey() throws {
        let row = try compact(Self.rowPath)
        XCTAssertFalse(row.contains("proNudgeDismissed"), "the Ultra row has its own dismissal")
        XCTAssertTrue(row.contains("UltraOfferRowPolicy.keepsRow(state:"), "the row asks the one rule")
        XCTAssertTrue(row.contains("dismissed:settings.ultraOfferDismissed"), "with its own key")
        XCTAssertTrue(row.contains("UltraOfferSheet(onDoNotShowAgain:{settings.ultraOfferDismissed=trueshowSheet=false})"),
                      "Don't show again sets the key and closes the sheet")
    }

    /// The key is local: it is set in Settings' store and read by the row, and nothing that syncs settings names it. The plan row
    /// (`ProNudgeRow`) names it too: it shows until both offers are hidden, and its "Don't show this again" hides both (Choose Pro or
    /// Ultra). The Get started card reads it and never writes it: its "Ultra can be added … in Settings" line must
    /// not point at an offer the listener hid; the pure rule it hands the value to,
    /// `GetStartedIsolationNote.showsUltraLater`, names it as a parameter and reads nothing itself. The example note on the
    /// showcase episode's page offers the same Ultra sheet as the Settings row, so it reads the key to decide its button and
    /// sets it only from that sheet's own "Don't show again" (`UltraOfferSheet(onDoNotShowAgain:)`), exactly as the row does.
    func test_theDismissal_isLocal_namedOnlyByTheSettingsStoreAndTheRows() throws {
        let sources = try SourceScanning.swiftSources(under: ["YourPods/YourPods", "YourPodsWatch", "YourPodsWidgets"])
        let naming = sources.filter { String(SourceScanning.masked($0.text)).contains("ultraOfferDismissed") }.map(\.path).sorted()
        let card = "YourPods/YourPods/Views/Home/GetStartedCard.swift"
        let note = Self.exampleNotePath
        XCTAssertEqual(naming, ["YourPods/YourPods/State/SettingsManager.swift", "YourPods/YourPods/Views/Components/ProNudgeRow.swift",
                                Self.rowPath, card, note, "YourPods/YourPods/Models/GetStarted/GetStartedIsolationNote.swift"].sorted())
        let cardCode = try XCTUnwrap(sources.first { $0.path == card }).text
        XCTAssertFalse(String(SourceScanning.masked(cardCode)).filter { !$0.isWhitespace }.contains("ultraOfferDismissed="),
                       "the Get started card only reads the dismissal")
        // The example note writes it in one place only: the offer sheet's own "Don't show again" closure.
        let noteCode = String(SourceScanning.masked(try XCTUnwrap(sources.first { $0.path == note }).text)).filter { !$0.isWhitespace }
        XCTAssertEqual(noteCode.components(separatedBy: "ultraOfferDismissed=").count - 1, 1, "the note writes the dismissal in one place")
        XCTAssertTrue(noteCode.contains("UltraOfferSheet(onDoNotShowAgain:{settings.ultraOfferDismissed=trueshowSheet=false})"),
                      "and that place is the offer sheet's Don't show again")
    }

    // MARK: - The words

    private func catalogStrings() throws -> [String: Any] {
        let url = SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/Localizable.xcstrings")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        return try XCTUnwrap((object as? [String: Any])?["strings"] as? [String: Any])
    }

    private func value(_ key: String, _ locale: String, in strings: [String: Any]) -> (value: String?, state: String?) {
        let entry = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?[locale] as? [String: Any]
        let unit = entry?["stringUnit"] as? [String: Any]
        return (unit?["value"] as? String, unit?["state"] as? String)
    }

    /// The row's title and line, in English as the brief gives them and in the five translations; the title is the product's name, written
    /// as the app writes it in every language.
    func test_rowStrings_inSixLanguages() throws {
        XCTAssertEqual(UltraOfferCopy.rowTitle.key, "ultra.offer.row.title")
        XCTAssertEqual(UltraOfferCopy.rowSubtitle.key, "ultra.offer.row.subtitle")
        let strings = try catalogStrings()
        XCTAssertEqual(value("ultra.offer.row.title", "en", in: strings).value, "YourPods Ultra")
        XCTAssertEqual(value("ultra.offer.row.subtitle", "en", in: strings).value, "Summaries, chapters and key moments for your episodes")
        for locale in ["de", "es", "fr", "it", "nl"] {
            XCTAssertEqual(value("ultra.offer.row.title", locale, in: strings).value, value("ultra.name", locale, in: strings).value, locale)
            let subtitle = value("ultra.offer.row.subtitle", locale, in: strings)
            XCTAssertFalse(subtitle.value?.isEmpty ?? true, "subtitle: no \(locale)")
            XCTAssertNotEqual(subtitle.value, "Summaries, chapters and key moments for your episodes", "subtitle: \(locale) is the English")
            for key in ["ultra.offer.row.title", "ultra.offer.row.subtitle"] {
                XCTAssertEqual(value(key, locale, in: strings).state, "translated", "\(key) (\(locale))")
            }
        }
    }

    // MARK: - Source

    private func source(_ path: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
    }

    /// The code of `path` with comments and strings blanked and every space removed.
    private func compact(_ path: String) throws -> String {
        String(SourceScanning.masked(try source(path))).filter { !$0.isWhitespace }
    }

    /// The code between the braces of the first `needle` in `text` (`needle` ends with the opening brace), or nil.
    private static func braced(_ needle: String, in text: String, from start: String.Index? = nil) -> (range: Range<Int>, inside: String)? {
        guard let found = text.range(of: needle, range: (start ?? text.startIndex)..<text.endIndex) else { return nil }
        let chars = Array(text)
        let open = text.distance(from: text.startIndex, to: found.upperBound) - 1
        guard let close = SourceScanning.matching(chars, open: open) else { return nil }
        return (open..<close, String(chars[(open + 1)..<close]))
    }

    /// Settings shows the row directly beside the Pro row, each once (a free account can see both).
    func test_settings_buildsTheRowBesideTheProRow() throws {
        let settings = try compact(Self.settingsPath)
        XCTAssertEqual(settings.components(separatedBy: "UltraOfferRow()").count - 1, 1)
        XCTAssertEqual(settings.components(separatedBy: "ProNudgeRow()").count - 1, 1)
        XCTAssertTrue(settings.contains("ProNudgeRow()UltraOfferRow()"), "the Ultra row sits directly after the Pro row")
    }

    /// Where `compacted` (Settings) loads the offer from inside the Ultra flag's braces, one sentence each. An account without Ultra needs
    /// the offer, so the one `settingsAppeared()` task sits outside every `if ultraStore?.isEnabled == true { … }`.
    private static func taskViolations(in compacted: String) -> [String] {
        let task = ".task{awaitultraOfferModel?.settingsAppeared()}"
        guard let taskRange = compacted.range(of: task) else { return ["the settingsAppeared() task is missing"] }
        guard compacted.components(separatedBy: task).count - 1 == 1 else { return ["the settingsAppeared() task is not there once"] }
        let at = compacted.distance(from: compacted.startIndex, to: taskRange.lowerBound)
        var out: [String] = []
        var from = compacted.startIndex
        var gates = 0
        while let gate = braced("ifultraStore?.isEnabled==true{", in: compacted, from: from) {
            gates += 1
            if gate.range.contains(at) { out.append("the settingsAppeared() task sits inside the Ultra flag's braces") }
            from = compacted.index(compacted.startIndex, offsetBy: gate.range.lowerBound + 1)
        }
        if gates == 0 { out.append("no Ultra flag gate found: the scan checks nothing") }
        return out
    }

    func test_settingsAppeared_taskSitsOutsideTheUltraFlag() throws {
        XCTAssertEqual(Self.taskViolations(in: try compact(Self.settingsPath)), [])
        let good = """
        Form {
            if pane.shows(.ultra) {
                if ultraStore?.isEnabled == true {
                    UltraAllowanceSettingsSection()
                }
            }
        }
        .task { await ultraOfferModel?.settingsAppeared() }
        """
        let planted = """
        Form {
            if pane.shows(.ultra) {
                if ultraStore?.isEnabled == true {
                    UltraAllowanceSettingsSection()
                        .task { await ultraOfferModel?.settingsAppeared() }
                }
            }
        }
        """
        func squeeze(_ text: String) -> String { String(SourceScanning.masked(text)).filter { !$0.isWhitespace } }
        XCTAssertEqual(Self.taskViolations(in: squeeze(good)), [], "the control: the task outside the flag is clean")
        XCTAssertEqual(Self.taskViolations(in: squeeze(planted)), ["the settingsAppeared() task sits inside the Ultra flag's braces"],
                       "PLANTED: the task inside the flag")
    }

    /// A macOS sheet inherits no environment, and the model is read optionally everywhere, so no sweep sees a missing one: the row's sheet
    /// and ContentView's hidden-destination sheet (which can hold Settings, and so the row) each hand the model on.
    func test_theRowSheet_andTheHiddenSettingsSheet_handTheModelOn() throws {
        let row = try compact(Self.rowPath)
        XCTAssertTrue(row.contains("@Environment(UltraOfferModel.self)privatevarultraOfferModel:UltraOfferModel?"), "an optional read")
        let rowSheet = try XCTUnwrap(Self.braced(".sheet(isPresented:$showSheet){", in: row), "the row presents its sheet")
        XCTAssertTrue(rowSheet.inside.contains("UltraOfferSheet("))
        XCTAssertTrue(rowSheet.inside.contains(".environment(ultraOfferModel)"), "the row's sheet hands the model on")

        let content = try compact(Self.contentViewPath)
        XCTAssertTrue(content.contains("@Environment(UltraOfferModel.self)privatevarultraOfferModel:UltraOfferModel?"), "an optional read")
        let hidden = try XCTUnwrap(Self.braced(".sheet(item:$nav.modalDestination){", in: content), "the hidden-destination sheet")
        XCTAssertTrue(hidden.inside.contains(".environment(ultraOfferModel)"), "the hidden-destination sheet hands the model on")
    }

    /// The app asks the model when it comes to the foreground, from the one scene-phase handler, in its `.active` branch (while
    /// confirming, a return to the foreground re-posts `/auth/session` once).
    func test_theApp_asksTheModelWhenItBecomesActive() throws {
        let app = try compact(Self.appPath)
        XCTAssertEqual(app.components(separatedBy: ".onChange(of:scenePhase").count - 1, 1, "one scene-phase handler")
        XCTAssertEqual(app.components(separatedBy: "ultraOfferModel.appBecameActive()").count - 1, 1, "asked once")
        let handler = try XCTUnwrap(app.range(of: ".onChange(of:scenePhase"))
        let active = try XCTUnwrap(Self.braced("ifnewPhase==.active{", in: app, from: handler.upperBound), "the .active branch")
        XCTAssertTrue(active.inside.contains("Task{awaitultraOfferModel.appBecameActive()}"), "inside the .active branch")
    }

    // MARK: - The call sites of the two rules

    /// Where `compacted` (the row) asks the keep-alive rule with anything but its own sheet flag: a literal there tears the sheet down
    /// mid-purchase.
    private static func keepAliveViolations(in compacted: String) -> [String] {
        let call = "UltraOfferRowPolicy.keepsRow(state:ultraOfferModel.state,dismissed:settings.ultraOfferDismissed,accountHasPro:subscriptionManager?.isPro??false,sheetPresented:showSheet)"
        var out: [String] = []
        let calls = compacted.components(separatedBy: "UltraOfferRowPolicy.keepsRow(").count - 1
        if calls != 1 { out.append("the row asks keepsRow \(calls) times, not once") }
        if !compacted.contains(call) { out.append("the row does not pass its own sheet flag, sheetPresented: showSheet, into keepsRow") }
        if compacted.contains("UltraOfferRowPolicy.showsRow(") { out.append("the row asks showsRow directly, which drops the sheet") }
        return out
    }

    /// The row reads the account's Pro state from an optional `SubscriptionManager`: a macOS sheet inherits no environment, so a required
    /// read would trap there, and a missing manager means no Pro, hence no Buy.
    func test_theRow_readsTheSubscriptionManagerOptionally() throws {
        let row = try compact(Self.rowPath)
        XCTAssertTrue(row.contains("@Environment(SubscriptionManager.self)privatevarsubscriptionManager:SubscriptionManager?"), "an optional read")
        XCTAssertTrue(row.contains("accountHasPro:subscriptionManager?.isPro??false"), "no manager means no Pro")
    }

    func test_theRow_passesItsSheetIntoTheKeepAliveRule() throws {
        let real = try source(Self.rowPath)
        func violations(_ text: String) -> [String] { Self.keepAliveViolations(in: String(SourceScanning.masked(text)).filter { !$0.isWhitespace }) }
        XCTAssertEqual(violations(real), [])
        let rows: [(name: String, from: String, to: String, mentions: String)] = [
            ("PLANTED: a literal instead of the sheet flag", "sheetPresented: showSheet", "sheetPresented: false", "does not pass its own sheet flag"),
            // The real call spans two lines, so the plant swaps the rule's name and leaves the arguments alone.
            ("PLANTED: the rule without the sheet", "UltraOfferRowPolicy.keepsRow(state: ultraOfferModel.state",
             "UltraOfferRowPolicy.showsRow(state: ultraOfferModel.state", "asks showsRow directly"),
        ]
        for row in rows {
            XCTAssertEqual(real.components(separatedBy: row.from).count - 1, 1, "\(row.name): the anchor is in the real file once")
            XCTAssertTrue(violations(real.replacingOccurrences(of: row.from, with: row.to)).contains { $0.contains(row.mentions) }, row.name)
        }
    }

    /// Where `compacted` (the offer section) offers "Don't show again" without the rule's verdict: the button sits inside the rule's
    /// `!= .hidden` branch and takes `.disabled` from the same verdict, which the body asks once with the state and both in-flight flags.
    private static func doNotShowAgainViolations(in compacted: String) -> [String] {
        var out: [String] = []
        let ask = "letdoNotShowAgain=Self.doNotShowAgain(for:state,isBuying:isBuying,isRestoring:isRestoring)"
        if compacted.components(separatedBy: ask).count - 1 != 1 { out.append("the body does not ask the rule once with the state and both flags") }
        guard let branch = braced("ifdoNotShowAgain!=.hidden{", in: compacted) else { return out + ["the button is not behind the rule's hidden check"] }
        if !branch.inside.contains("Button(action:onDoNotShowAgain){Text(UltraOfferCopy.doNotShowAgain)") {
            out.append("the button is not inside the rule's branch")
        }
        if !branch.inside.contains(".disabled(doNotShowAgain==.disabled)") { out.append("the button does not take .disabled from the rule") }
        if compacted.components(separatedBy: "UltraOfferCopy.doNotShowAgain").count - 1 != 1 { out.append("the button is built more than once") }
        return out
    }

    func test_doNotShowAgain_takesDisabledFromTheRule() throws {
        let path = "YourPods/YourPods/Views/Ultra/UltraOfferSection.swift"
        let real = try source(path)
        func violations(_ text: String) -> [String] { Self.doNotShowAgainViolations(in: String(SourceScanning.masked(text)).filter { !$0.isWhitespace }) }
        XCTAssertEqual(violations(real), [])
        let rows: [(name: String, from: String, to: String, mentions: String)] = [
            ("PLANTED: the modifier dropped", ".disabled(doNotShowAgain == .disabled)", "", "does not take .disabled from the rule"),
            ("PLANTED: disabled by one flag only", ".disabled(doNotShowAgain == .disabled)", ".disabled(isBuying)", "does not take .disabled from the rule"),
            ("PLANTED: the rule asked without the restore flag", "isRestoring: isRestoring)\n        VStack", "isRestoring: false)\n        VStack",
             "does not ask the rule once"),
        ]
        for row in rows {
            XCTAssertEqual(real.components(separatedBy: row.from).count - 1, 1, "\(row.name): the anchor is in the real file once")
            XCTAssertTrue(violations(real.replacingOccurrences(of: row.from, with: row.to)).contains { $0.contains(row.mentions) }, row.name)
        }
    }

    // MARK: - Where the row and the sheet are built

    /// The shipped Swift trees (those `UltraGuardTests` scans).
    private static let appRoots = ["YourPods/YourPods", "YourPodsWidgets", "YourPodsWatch", "YourPodsComplication"]

    /// Where `files` build the row or the sheet anywhere but their allowed places, one sentence each: the row only in Settings; the sheet
    /// only in the row and in the example note on a showcase episode's page (which offers the same
    /// sheet to a Pro account without Ultra), and, inside `#if DEBUG`, in the simulator seam and the sheet's own previews. Comments and
    /// strings are not builds.
    private static func buildViolations(in files: [(path: String, text: String)]) -> [String] {
        var rowBuilders: [String] = []
        var sheetBuilders: [String] = []
        var debugSheetBuilders: [String] = []
        for file in files where file.text.contains("UltraOfferRow(") || file.text.contains("UltraOfferSheet(") {
            for row in conditions(in: file.text) {
                if row.line.range(of: #"\bUltraOfferRow\s*\("#, options: .regularExpression) != nil { rowBuilders.append(file.path) }
                if row.line.range(of: #"\bUltraOfferSheet\s*\("#, options: .regularExpression) != nil {
                    if row.enclosing.contains("DEBUG") { debugSheetBuilders.append(file.path) } else { sheetBuilders.append(file.path) }
                }
            }
        }
        var out: [String] = []
        if rowBuilders != [settingsPath] { out.append("UltraOfferRow is built in \(rowBuilders), not only once in Settings") }
        if sheetBuilders.sorted() != [rowPath, exampleNotePath].sorted() {
            out.append("UltraOfferSheet is built in \(sheetBuilders) outside DEBUG, not only once in the row and once in the example note")
        }
        let debugAllowed: Set = [seamPath, "YourPods/YourPods/Views/Ultra/UltraOfferSheet.swift"]
        let strays = Set(debugSheetBuilders).subtracting(debugAllowed)
        if !strays.isEmpty { out.append("UltraOfferSheet is built in DEBUG code outside the seam and its previews: \(strays.sorted())") }
        return out
    }

    func test_theRowAndTheSheet_areBuiltOnlyWhereTheyBelong() throws {
        let files = try SourceScanning.swiftSources(under: Self.appRoots)
        XCTAssertGreaterThan(files.count, 100, "the scan found suspiciously few files")
        XCTAssertEqual(Self.buildViolations(in: files), [])
        let elsewhere = "YourPods/YourPods/Views/Home/SomeHomeSection.swift"
        let rows: [(name: String, extra: String, mentions: String)] = [
            ("PLANTED: the row built on Home", "struct S: View { var body: some View { UltraOfferRow() } }", "UltraOfferRow is built in"),
            ("PLANTED: the sheet presented from Home",
             "struct S: View { @State var s = false\n var body: some View { Text(\"x\").sheet(isPresented: $s) { UltraOfferSheet(onDoNotShowAgain: {}) } } }",
             "UltraOfferSheet is built in"),
            ("PLANTED: a DEBUG preview of the sheet elsewhere", "#if DEBUG\n#Preview { UltraOfferSheet(onDoNotShowAgain: {}) }\n#endif",
             "in DEBUG code outside the seam"),
            ("PLANTED: a comment and a string are not builds", "// UltraOfferRow()\nlet s = \"UltraOfferSheet(\"", ""),
        ]
        for row in rows {
            let found = Self.buildViolations(in: files + [(elsewhere, row.extra)])
            if row.mentions.isEmpty {
                XCTAssertEqual(found, [], row.name)
            } else {
                XCTAssertTrue(found.contains { $0.contains(row.mentions) }, "\(row.name): \(found)")
            }
        }
    }

    // MARK: - The simulator seam

    /// The conditional-compilation conditions around each code line of `source` (comments and strings blanked).
    private static func conditions(in source: String) -> [(line: String, enclosing: [String])] {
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

    /// The lines of `source` that are code (not blank, not a directive, not an import) outside `#if DEBUG`; with `naming`, only the lines
    /// that name it.
    private static func linesOutsideDebug(_ source: String, naming: String? = nil) -> [String] {
        conditions(in: source).filter { row in
            !row.line.isEmpty && !row.line.hasPrefix("#") && !row.line.hasPrefix("import ")
                && (naming.map { row.line.contains($0) } ?? true)
                && !row.enclosing.contains("DEBUG")
        }.map(\.line)
    }

    /// `-ultraOfferPreview` builds the model from canned values; it exists in DEBUG builds only: every code line of the seam's file, and
    /// every line of the app that names it, is inside `#if DEBUG`.
    func test_theSimulatorSeam_existsInDebugBuildsOnly() throws {
        let seam = try source(Self.seamPath)
        XCTAssertTrue(seam.contains("-ultraOfferPreview"), "the seam reads its launch argument")
        XCTAssertEqual(Self.linesOutsideDebug(seam), [], "the seam's code is all inside #if DEBUG")
        let app = try source(Self.appPath)
        XCTAssertGreaterThanOrEqual(app.components(separatedBy: "UltraOfferPreview").count - 1, 1, "the app uses the seam")
        XCTAssertEqual(Self.linesOutsideDebug(app, naming: "UltraOfferPreview"), [], "the app names the seam only inside #if DEBUG")

        let planted = """
        import SwiftUI
        #if DEBUG
        enum UltraOfferPreview { static let argument = "-ultraOfferPreview" }
        #endif
        extension UltraOfferPreview { static let leaked = true }
        """
        XCTAssertEqual(Self.linesOutsideDebug(planted), ["extension UltraOfferPreview { static let leaked = true }"],
                       "PLANTED: a line after #endif is outside DEBUG")
        XCTAssertEqual(Self.linesOutsideDebug(planted.replacingOccurrences(of: "#if DEBUG", with: "#if os(iOS)"), naming: "UltraOfferPreview").count,
                       2, "PLANTED: another condition is not DEBUG")
    }

    /// The seam's states parse from the launch argument, and an unknown or missing one is no seam at all.
    func test_theSimulatorSeam_readsItsArguments() {
        XCTAssertEqual(UltraOfferPreview.scenario(in: ["app", "-ultraOfferPreview", "confirming"]), .confirming)
        XCTAssertEqual(UltraOfferPreview.scenario(in: ["app", "-ultraOfferPreview", "webBilledOther", "-ultraOfferPreviewOpensSheet"]),
                       .webBilledOther)
        XCTAssertNil(UltraOfferPreview.scenario(in: ["app", "-ultraOfferPreview", "bogus"]))
        XCTAssertNil(UltraOfferPreview.scenario(in: ["app", "-ultraOfferPreview"]))
        XCTAssertNil(UltraOfferPreview.scenario(in: ["app"]))
        XCTAssertTrue(UltraOfferPreview.opensSheet(in: ["app", "-ultraOfferPreview", "buy", "-ultraOfferPreviewOpensSheet"]))
        XCTAssertFalse(UltraOfferPreview.opensSheet(in: ["app", "-ultraOfferPreview", "buy"]))
        XCTAssertEqual(Set(UltraOfferPreview.Scenario.allCases.map(\.rawValue)),
                       ["buy", "buyNoPrice", "confirming", "waitingForApproval", "webBilledUS", "webBilledOther", "planAppStore", "planWeb",
                        "paidAwaitingServer", "confirmingOverdue", "confirmingOverdueSandbox", "buyYearly"])
        XCTAssertTrue(UltraOfferPreview.scrollsToBottom(in: ["app", "-ultraOfferPreview", "buy", "-ultraOfferPreviewScrollToBottom"]))
        XCTAssertFalse(UltraOfferPreview.scrollsToBottom(in: ["app", "-ultraOfferPreview", "buy", "-ultraOfferPreviewOpensSheet"]))
    }

    /// Each state of the seam reaches the policy state it is named for, through the real model: the canned dependencies stand in for the
    /// account, the server's answer, StoreKit's price and the purchase.
    @MainActor
    func test_theSimulatorSeam_reachesEachNamedState_throughTheRealModel() async throws {
        let renews = UltraOfferPreview.renewalDate
        let webManage = try XCTUnwrap(UltraOfferPreview.webManageURL)
        let rows: [(scenario: UltraOfferPreview.Scenario, state: UltraOfferState)] = [
            (.buy, .buy),
            (.buyNoPrice, .nothing),
            (.confirming, .confirming(waitingForApproval: false)),
            (.waitingForApproval, .confirming(waitingForApproval: true)),
            (.webBilledUS, .webBilledPro(link: UltraOfferPolicy.ultraAccountURL)),
            (.webBilledOther, .webBilledPro(link: nil)),
            (.planAppStore, .plan(place: .appStore, date: .renews(renews), manage: .appleSheet)),
            (.planWeb, .plan(place: .web, date: .ends(renews), manage: .link(webManage))),
            // RevenueCat says Ultra, the session does not: no purchase in memory, as after a relaunch inside the webhook window.
            (.paidAwaitingServer, .confirming(waitingForApproval: false)),
            (.confirmingOverdue, .confirming(waitingForApproval: false)),
            (.confirmingOverdueSandbox, .confirming(waitingForApproval: false)),
            (.buyYearly, .buy),
        ]
        for row in rows {
            let model = UltraOfferModel(dependencies: UltraOfferPreview.dependencies(for: row.scenario, isMac: false))
            await UltraOfferPreview.drive(model, for: row.scenario)
            XCTAssertEqual(model.state, row.state, row.scenario.rawValue)
            // Only `buyYearly` offers the yearly plan: every other state draws what it drew before the yearly plan.
            XCTAssertEqual(model.offersYearly, row.scenario == .buyYearly, "\(row.scenario.rawValue): yearly offered")
        }
        XCTAssertEqual(Set(rows.map(\.scenario)), Set(UltraOfferPreview.Scenario.allCases), "every state of the seam has a row")
    }

    /// `buyYearly`: Buy with the yearly plan offered at the sample prices below ($1.00 a month, $8.50 a year,
    /// "Save 29%"), yearly selected, so Subscribe buys yearly.
    @MainActor
    func test_theSimulatorSeam_offersTheYearlyPlan() async {
        let model = UltraOfferModel(dependencies: UltraOfferPreview.dependencies(for: .buyYearly, isMac: false))
        await UltraOfferPreview.drive(model, for: .buyYearly)
        XCTAssertEqual(model.displayPrice, "$1.00")
        XCTAssertEqual(model.yearlyPrice, UltraYearlyPrice(display: "$8.50", savingPercent: 29))
        XCTAssertEqual(model.planToBuy, .yearly)
        XCTAssertFalse(model.ultraIsOn, "the seam never turns Ultra on")
    }

    /// The two overdue states of the seam: "being confirmed" has run out on an App Store build, and on a test build, which adds the line
    /// about test purchases. Each has a canned session that answers "not Ultra", so the seam's one check makes it overdue.
    /// `paidAwaitingServer` has no session to ask, so it shows the ordinary "being confirmed" a relaunch shows before the server has
    /// answered; nor are the confirming states that come from a purchase made in the seam overdue. None of them is ever Ultra.
    @MainActor
    func test_theSimulatorSeam_showsTheOverdueStates() async {
        let rows: [(scenario: UltraOfferPreview.Scenario, overdue: Bool, sandbox: Bool)] = [
            (.confirmingOverdue, true, false),
            (.confirmingOverdueSandbox, true, true),
            (.paidAwaitingServer, false, true),
            (.confirming, false, true),
            (.waitingForApproval, false, true),
        ]
        for row in rows {
            let model = UltraOfferModel(dependencies: UltraOfferPreview.dependencies(for: row.scenario, isMac: false))
            await UltraOfferPreview.drive(model, for: row.scenario)
            XCTAssertEqual(model.confirmingIsOverdue, row.overdue, "\(row.scenario.rawValue): overdue")
            XCTAssertEqual(model.isSandboxBuild, row.sandbox, "\(row.scenario.rawValue): a test build")
            XCTAssertFalse(model.ultraIsOn, "\(row.scenario.rawValue): the seam never turns Ultra on")
        }
    }
}
