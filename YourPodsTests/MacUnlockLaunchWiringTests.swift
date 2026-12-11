import XCTest
@testable import YourPods

/// App/scene construction cannot be driven inside a hosted unit test. Guard the actual composition boundary.
final class MacUnlockLaunchWiringTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func test_appOwnsOneIdlePurchaseServiceGateAndPresenter_andGuardsBeforeCallbackAndStart() throws {
        let app = try source("YourPods/YourPods/YourPodsApp.swift")
        XCTAssertEqual(app.components(separatedBy: "MacUnlockPurchaseService(store:").count - 1, 1)
        XCTAssertEqual(app.components(separatedBy: "MacFeatureGate(provider:").count - 1, 1)
        XCTAssertEqual(app.components(separatedBy: "MacUnlockPresenter()").count - 1, 1)
        let hostGuard = app.range(of: "if !isMacUnlockTestHost {")?.lowerBound
        let callback = app.range(of: "subscriptions.onCurrentCustomerSnapshot =")?.lowerBound
        XCTAssertNotNil(hostGuard); XCTAssertNotNil(callback)
        if let hostGuard, let callback { XCTAssertLessThan(hostGuard, callback) }
        XCTAssertNotNil(app.range(of: #"if !isMacUnlockTestHost \{\s*await macUnlockPurchases\.startIfPurchased\(\)"#, options: .regularExpression))
        XCTAssertTrue(app.contains("entitlementStore.startTransactionListener()"), "universal Sync startup remains independent")
        XCTAssertTrue(app.contains("entitlementStore.runLaunchChecks()"))
        XCTAssertFalse(app.contains("macUnlockPurchases.restoreMacUnlock()"), "launch never restores or prompts")
        XCTAssertFalse(app.contains("macUnlockPurchases.macUnlockOffer()"), "free launch never fetches an offering")
    }

    /// The Mac Unlock refresh can wait on RevenueCat's identity transition, a fresh AppTransaction and a
    /// customer-info fetch, each to its own network timeout. The launch Pro session check
    /// (`POST /auth/session`: the Pro verdict, the account tier, the un-pause of a paused YourPods account) and
    /// the RevenueCat `identify` it ends with are independent of Mac, so the Mac refresh starts after them.
    func test_macUnlockRefresh_startsAfterTheLaunchProSessionCheck() throws {
        let app = try source("YourPods/YourPods/YourPodsApp.swift")
        let launchTask = try XCTUnwrap(app.components(separatedBy: "guard LaunchOnce.startup.claim() else {").last,
                                       "positive control: the once-per-process launch task exists")
        let proCheck = try XCTUnwrap(launchTask.range(of: "await refreshProEntitlementOnLaunch()")?.lowerBound)
        let macRefresh = try XCTUnwrap(launchTask.range(of: "await macUnlockPurchases.startIfPurchased()")?.lowerBound)
        XCTAssertLessThan(proCheck, macRefresh, "the Mac Unlock refresh must not run before the launch Pro session check")
    }

    func test_nativeReleaseMacServiceSettlesThroughFreshAppCheckAtActualEntryPoints() throws {
        let service = try source("YourPods/YourPods/Services/Entitlements/MacUnlockPurchaseService.swift")
        // The explicit entry points settle every time; the launch refresh only while a sandbox purchase is held (2026-12-08), so a
        // listener who bought for real adds no Apple call at launch.
        for (name, call) in [("macUnlockOffer", "await store.settleBuildChannelIfNeeded()"),
                             ("buyMacUnlock", "await store.settleBuildChannelIfNeeded()"),
                             ("restoreMacUnlock", "await store.settleBuildChannelIfNeeded()"),
                             ("startIfPurchased", "await store.settleBuildChannelIfNeeded(onlyForSandboxPurchases: true)")] {
            let body = try XCTUnwrap(service.components(separatedBy: "func \(name)()").last?.components(separatedBy: "\n    func ").first)
            XCTAssertTrue(body.contains(call), name)
        }
        let store = try source("YourPods/YourPods/Services/Entitlements/EntitlementStore.swift")
        for signature in ["func settleBuildChannelIfNeeded(onlyForSandboxPurchases: Bool = false) async {",
                          "func settleAppStoreEnvironmentIfNeeded() async {"] {
            let body = try XCTUnwrap(store.components(separatedBy: signature).dropFirst().first?.components(separatedBy: "\n    }").first,
                                     signature)
            XCTAssertFalse(body.contains("paidAppVerified"), signature)
            XCTAssertFalse(body.contains("restore()"), signature)
        }
        let settle = try XCTUnwrap(store.components(separatedBy: "func settleBuildChannelIfNeeded(onlyForSandboxPurchases: Bool = false) async {")
            .dropFirst().first?.components(separatedBy: "\n    }").first)
        XCTAssertTrue(settle.contains("await appStore.checkAppPurchase()"), "an unknown channel asks Apple fresh")
        let environment = try XCTUnwrap(store.components(separatedBy: "func settleAppStoreEnvironmentIfNeeded() async {")
            .dropFirst().first?.components(separatedBy: "\n    }").first)
        XCTAssertTrue(environment.contains("await appStore.checkAppPurchase()"), "an App Store build asks Apple fresh")
        XCTAssertFalse(environment.contains("apply("), "it keeps the environment only, never a pre-free purchase")
    }

    func test_eachExistingMacScene_injectsTheGatePresenter_andExplicitPurchaseProvider() throws {
        let app = try source("YourPods/YourPods/YourPodsApp.swift")
        let contexts = ["mainWindow", "settingsWindow", "transcriptSearchWindow", "liveCaptionsWindow"]
        for injection in [".environment(macFeatureGate)", ".environment(macUnlockPresenter)"] {
            XCTAssertEqual(app.components(separatedBy: injection).count - 1, contexts.count, injection)
        }
        for context in contexts {
            XCTAssertTrue(app.contains(".macUnlockSheet(context: .\(context), presenter: macUnlockPresenter, purchases: macUnlockPurchases, entitlements: entitlementStore)"))
        }
        let presenter = try source("YourPods/YourPods/Services/Entitlements/MacUnlockPresenter.swift")
        XCTAssertTrue(presenter.contains("transcriptSearchWindow")); XCTAssertTrue(presenter.contains("liveCaptionsWindow"))
        XCTAssertFalse(app.contains("WindowGroup(\"Transcript"), "future utility scenes are not empty implementations")
        XCTAssertTrue(app.contains(#".handlesExternalEvents(matching: ["*"])"#))
        let commands = try source("YourPods/YourPods/Mac/MacCommands.swift")
        XCTAssertTrue(commands.contains("CommandGroup(replacing: .newItem) { }"))
    }

    /// entitlements-1: the transcript sheet hosts its own unlock sheet, so the Mac scenes that carry the main window's environment
    /// (the main window, and Settings, which must inject exactly what it does) only seed the host (presenter, purchase provider, store)
    /// for it. The sheet context belongs to the transcript sheet alone: no scene attaches it at its root, where a request would queue
    /// behind the transcript sheet.
    func test_transcriptSheetHost_isSeededForTheMainEnvironmentScenesOnly_andTheSheetContextIsNeverAttachedAtARoot() throws {
        let app = try source("YourPods/YourPods/YourPodsApp.swift")
        let seed = ".environment(\\.macUnlockSheetHost, MacUnlockSheetHost(presenter: macUnlockPresenter, purchases: macUnlockPurchases, entitlements: entitlementStore))"
        XCTAssertEqual(app.components(separatedBy: seed).count - 1, 2, "the main window and the Settings scene, not the utility windows")
        let seedAt = try XCTUnwrap(app.range(of: seed)?.lowerBound)
        let mainSheet = try XCTUnwrap(app.range(of: ".macUnlockSheet(context: .mainWindow")?.lowerBound)
        let macOnly = try XCTUnwrap(app.range(of: ".environment(\\.transcriptTools, macTranscriptTools)")?.lowerBound)
        XCTAssertLessThan(macOnly, seedAt, "inside the Mac-only block that carries the transcript tools")
        XCTAssertLessThan(seedAt, mainSheet)
        XCTAssertFalse(app.contains("context: .transcriptSheet"), "only the transcript sheet attaches its own context")
        let sheet = try source("YourPods/YourPods/Views/Components/TranscriptListSheet.swift")
        XCTAssertEqual(sheet.components(separatedBy: ".macUnlockSheet(context: .transcriptSheet").count - 1, 1)
    }

    /// Mac Extras and the Sync Unlock are separate purchases, so the Mac Extras sheet says whether sync is already on
    /// and offers the Sync Unlock only when it is not. Sync access is the store's status (a grandfathered buyer, Pro or
    /// an account has sync without owning the Sync Unlock product), passed in explicitly: a Mac sheet inherits no environment.
    func test_macExtrasSheet_showsSyncStatusFromTheEntitlementStoreAndOffersTheSyncUnlock() throws {
        let sheet = try source("YourPods/YourPods/Views/MacUnlock/MacUnlockSheet.swift")
        XCTAssertFalse(sheet.contains("@Environment(EntitlementStore.self)"))
        XCTAssertTrue(sheet.contains("SyncAccessStatusRow.title(for: entitlements.status"))
        XCTAssertTrue(sheet.contains("entitlements.status == .locked"))
        XCTAssertTrue(sheet.contains(".syncUnlockSheet(isPresented:"))
        XCTAssertFalse(sheet.contains("syncUnlockProductID"), "never read ownership of the Sync Unlock product")
        XCTAssertTrue(sheet.contains("purchases: any MacUnlockPurchaseProviding, entitlements: EntitlementStore"),
                      "every presentation passes the store; the app's four call sites are pinned above")
    }

    func test_sharedSheet_isExplicitGenericAccessible_andSettingsRemainAnExplicitEntry() throws {
        let sheet = try source("YourPods/YourPods/Views/MacUnlock/MacUnlockSheet.swift")
        XCTAssertFalse(sheet.contains("@Environment(EntitlementStore.self)"))
        XCTAssertFalse(sheet.contains("@Environment(SubscriptionManager.self)"))
        XCTAssertFalse(sheet.contains("import RevenueCat"))
        XCTAssertTrue(sheet.contains("offer.displayPrice"))
        XCTAssertNil(sheet.range(of: #"\d+\.\d\d"#, options: .regularExpression), "no hard-coded price"); XCTAssertFalse(sheet.contains("localizedDescription"))
        XCTAssertTrue(sheet.contains(".accessibilityHint(")); XCTAssertTrue(sheet.contains("AccessibilityNotification.Announcement("))
        XCTAssertTrue(sheet.contains("guard !finished"), "unlock callback must run exactly once")
        let settings = try source("YourPods/YourPods/Mac/MacSettingsWindow.swift")
        XCTAssertTrue(settings.contains("requestMacUnlock(from: .settingsWindow)"))
        XCTAssertFalse(settings.contains(".disabled(macFeatureGate.isMacUnlocked)"), "capability override cannot hide purchase/restore")
    }

    func test_privacyDisclosesReceiptWideAnonymousValidation_andManifestMatches() throws {
        let privacy = try source("YourPods/YourPods/Views/DataTransparencyView.swift")
        XCTAssertFalse(privacy.contains("YourPods collects no data when used without a YourPods Sync account."))
        XCTAssertTrue(privacy.contains("anonymous purchase identity")); XCTAssertTrue(privacy.contains("other YourPods purchases"))
        let manifest = try source("YourPods/PrivacyInfo.xcprivacy")
        XCTAssertTrue(manifest.contains("NSPrivacyCollectedDataTypePurchaseHistory"))
        XCTAssertTrue(manifest.contains("NSPrivacyCollectedDataTypeUserID"))
        let data = try PropertyListSerialization.propertyList(from: Data(manifest.utf8), format: nil) as? [String: Any]
        let rows = try XCTUnwrap(data?["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        for type in ["NSPrivacyCollectedDataTypePurchaseHistory", "NSPrivacyCollectedDataTypeUserID"] {
            let row = rows.first { $0["NSPrivacyCollectedDataType"] as? String == type }
            XCTAssertEqual(row?["NSPrivacyCollectedDataTypeLinked"] as? Bool, true)
            XCTAssertEqual(row?["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
            let purposes = row?["NSPrivacyCollectedDataTypePurposes"] as? [String] ?? []
            XCTAssertTrue(purposes.contains("NSPrivacyCollectedDataTypePurposeAppFunctionality"))
            XCTAssertTrue(purposes.contains("NSPrivacyCollectedDataTypePurposeAnalytics"))
        }
        XCTAssertEqual(data?["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual(data?["NSPrivacyTrackingDomains"] as? [String], [])
    }

    // MARK: - Required-reason APIs

    /// Apple's required-reason APIs: a binary that calls one without declaring its category and a reason for how this
    /// app uses it is flagged at upload (ITMS-91053). The sources are scanned for the call sites, so the next one
    /// added fails here instead of at App Store Connect. One manifest covers the iOS and the Mac app (project.yml).
    private func assertManifestDeclares(_ category: String, reason: String, forSourcesCalling calls: [String],
                                        file: StaticString = #filePath, line: UInt = #line) throws {
        let manifest = try PropertyListSerialization.propertyList(
            from: Data(try source("YourPods/PrivacyInfo.xcprivacy").utf8), format: nil) as? [String: Any]
        let declared = (manifest?["NSPrivacyAccessedAPITypes"] as? [[String: Any]]) ?? []
        let reasons = declared.first { $0["NSPrivacyAccessedAPIType"] as? String == category }?["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? []
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sources = try XCTUnwrap(FileManager.default.enumerator(at: root.appendingPathComponent("YourPods/YourPods"),
                                                                    includingPropertiesForKeys: nil))
        var users: [String] = []
        var scanned = 0
        for case let file as URL in sources where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            scanned += 1
            if calls.contains(where: { text.contains($0) }) { users.append(file.lastPathComponent) }
        }
        XCTAssertGreaterThan(scanned, 100, "the scan found the app's sources", file: file, line: line)
        XCTAssertFalse(users.isEmpty, "\(category): positive control, the scan found a use of \(calls)", file: file, line: line)
        XCTAssertTrue(reasons.contains(reason),
                      "\(category) is used by \(users.prefix(3)) and needs reason \(reason) in PrivacyInfo.xcprivacy",
                      file: file, line: line)
    }

    /// Elapsed time between two events inside the app (the drag-and-drop record's expiry): 35F9.1.
    func test_privacyManifest_declaresSystemBootTime_andUserDefaults() throws {
        try assertManifestDeclares("NSPrivacyAccessedAPICategorySystemBootTime", reason: "35F9.1",
                                   forSourcesCalling: ["systemUptime", "mach_absolute_time"])
        try assertManifestDeclares("NSPrivacyAccessedAPICategoryUserDefaults", reason: "CA92.1",
                                   forSourcesCalling: ["UserDefaults"])
    }

    /// Timestamps and sizes of files inside the app container and the app group (downloads, caches, the store): C617.1.
    func test_privacyManifest_declaresFileTimestamp() throws {
        try assertManifestDeclares("NSPrivacyAccessedAPICategoryFileTimestamp", reason: "C617.1",
                                   forSourcesCalling: [".modificationDate", ".creationDate", "contentModificationDateKey",
                                                       "creationDateKey", "NSFileModificationDate", "NSFileCreationDate",
                                                       "fileModificationDate", "fileCreationDate"])
    }

    func test_standaloneOfferNamesTheApprovedPaidCapabilitiesInEveryLanguage() throws {
        let sheet = try source("YourPods/YourPods/Views/MacUnlock/MacUnlockSheet.swift")
        XCTAssertTrue(sheet.contains("String(localized: \"macUnlock.capabilities\""), "standalone sheet must present its paid capabilities")
        let catalog = try LocalizationCatalogFixture.load("YourPods/YourPods/Localizable.xcstrings")
        let strings = LocalizationCatalogFixture.strings(in: catalog)
        let entry = try XCTUnwrap(strings["macUnlock.capabilities"] as? [String: Any])
        let localizations = try XCTUnwrap(entry["localizations"] as? [String: [String: Any]])
        // Mac Extras is the menu bar player and the transcript tools. Generating a transcript is
        // free, so the offer must not list it.
        let concepts: [String: (includes: [String], excludes: String)] = [
            "en": (["menu bar player", "Transcript Search", "transcript export", "Live Captions"], "generation"),
            "de": (["Menüleisten", "Transkriptsuche", "Transkriptexport", "Live-Untertitel"], "Transkripterstellung"),
            "es": (["barra de menús", "búsqueda de transcripciones", "exportación de transcripciones", "subtítulos en directo"], "generación"),
            "fr": (["barre de menus", "recherche dans les transcriptions", "exportation des transcriptions", "sous-titres en direct"], "génération"),
            "it": (["barra dei menu", "ricerca nelle trascrizioni", "esportazione delle trascrizioni", "sottotitoli in tempo reale"], "generazione"),
            "nl": (["menubalkspeler", "zoeken in transcripten", "transcripten exporteren", "liveondertiteling"], "generatie")
        ]
        for (language, terms) in concepts {
            let unit = try XCTUnwrap(localizations[language]?["stringUnit"] as? [String: String])
            XCTAssertEqual(unit["state"], "translated")
            let value = unit["value"] ?? ""
            for term in terms.includes { XCTAssertTrue(value.contains(term), "\(language): missing \(term)") }
            XCTAssertFalse(value.contains(terms.excludes), "\(language): generation is free and is not part of Mac Extras")
        }
    }

    func test_newPurchaseStrings_areTranslatedIntoEveryShippingLanguage() throws {
        let sheet = try source("YourPods/YourPods/Views/MacUnlock/MacUnlockSheet.swift")
        let settings = try source("YourPods/YourPods/Mac/MacSettingsWindow.swift")
        let privacy = try source("YourPods/YourPods/Views/DataTransparencyView.swift")
        let combined = sheet + settings + privacy
        let pattern = #"String\(localized: "(macUnlock\.[^"]+|privacy\.purchases[^"]*|privacy\.local[^"]*)""#
        let regex = try NSRegularExpression(pattern: pattern)
        let keys = Set(regex.matches(in: combined, range: NSRange(combined.startIndex..., in: combined)).compactMap {
            Range($0.range(at: 1), in: combined).map { String(combined[$0]) }
        })
        XCTAssertGreaterThan(keys.count, 12, "the shared UI and purchase privacy disclosure must supply real localized text")
        let catalog = try source("YourPods/YourPods/Localizable.xcstrings")
        let json = try JSONSerialization.jsonObject(with: Data(catalog.utf8)) as? [String: Any]
        let strings = try XCTUnwrap(json?["strings"] as? [String: [String: Any]])
        for key in keys {
            let entry = strings[key]
            XCTAssertNotNil(entry, key)
            let localizations = entry?["localizations"] as? [String: [String: Any]] ?? [:]
            for language in ["en", "de", "es", "fr", "it", "nl"] {
                let unit = localizations[language]?["stringUnit"] as? [String: String]
                XCTAssertEqual(unit?["state"], "translated", "\(key)/\(language)")
                XCTAssertFalse((unit?["value"] ?? "").isEmpty, "\(key)/\(language)")
            }
        }
    }
}
