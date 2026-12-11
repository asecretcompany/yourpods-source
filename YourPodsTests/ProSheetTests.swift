import XCTest
@testable import YourPods

/// The one Pro sheet and its Settings row.
@MainActor
final class ProSheetTests: XCTestCase {
    private func source(_ relativePath: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/\(relativePath)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func english(_ resource: LocalizedStringResource) -> String {
        var resource = resource
        resource.locale = Locale(identifier: "en")
        return String(localized: resource)
    }

    private func profile(_ type: ProfileType, local: Bool = false) -> ServerProfile {
        ServerProfile(name: "p", baseUrl: local ? nil : "https://example.test", username: local ? nil : "a@example.test",
                      profileType: type)
    }

    // MARK: - The sheet

    func test_theSheet_hasNoComparisonTable_noFreeTier_andNoP3NearAds() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        for gone in ["featureComparison", "Continue with Free", "Your free account is ready", "paywall.tier.free",
                     "Built indie. Funded by listeners.", "Restore Purchase\""] {
            XCTAssertFalse(sheet.contains(gone), "ProPaywallView still has \(gone)")
        }
        XCTAssertFalse(sheet.contains("P3"), "P3 is a privacy tool and is never named near ads")
        XCTAssertTrue(sheet.contains("SettingsAccountHeader.canHideProNudge("), "the hide rule is read live")
        XCTAssertTrue(sheet.contains("ForEach(SyncChoiceCopy.proFeatures)"), "the rows come from the shared copy")
        // With no YourPods account the sheet contacts Apple only. It never configures RevenueCat itself.
        XCTAssertFalse(sheet.contains(".identify("), "RevenueCat starts only at a YourPods sign-in")
        XCTAssertFalse(sheet.contains("fetchOfferings("), "RevenueCat starts only at a YourPods sign-in")
        XCTAssertTrue(sheet.contains("entitlements.proCardOffer()"), "the no-account price comes from StoreKit")
    }

    /// The trial shows only through `SyncChoiceCopy`, which reads a trial whose
    /// length could not be written out as no trial; the App Store check goes through the store-build helper.
    func test_theSheet_showsTheTrialOnlyThroughTheSharedCopy_andChecksTheStoreOnlyInAStoreBuild() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        XCTAssertTrue(sheet.contains("SyncChoiceCopy.proTierPrice(price: price, trial: trial)"))
        XCTAssertTrue(sheet.contains("SyncChoiceCopy.proButton(price: price, trial: trial)"))
        XCTAssertFalse(sheet.contains("trial != nil"), "an empty trial length must read as no trial")
        XCTAssertFalse(sheet.contains(".trial != nil"))
        XCTAssertTrue(sheet.contains("entitlements.checkAppStorePurchaseInStoreBuild()"))
        XCTAssertFalse(sheet.contains("checkAppStorePurchase()"), "TestFlight and Xcode builds never ask Apple")
    }

    /// A purchase from the sheet records the unlocked account and opens the purchase window, as the setup flow does.
    func test_aPurchaseFromTheSheet_recordsItForTheActiveAccount() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        let purchase = try XCTUnwrap(sheet.range(of: "try await subscriptionManager.purchasePro()"))
        let record = try XCTUnwrap(sheet.range(of: "entitlements.recordPurchasedPro(account:"))
        XCTAssertLessThan(purchase.lowerBound, record.lowerBound, "recorded after the purchase, not before")
    }

    /// The purchase is recorded under the Ultra-only account when the mode is in effect, else under the active profile's login, as
    /// before: with a gPodder profile syncing, the active login is not the account a purchase was made for. The closure is
    /// the Ultra-only account's email (`EntitlementStore.ultraOnlyAccount`), nil when the mode is absent.
    func test_aPurchaseFromTheSheet_recordsUnderTheUltraOnlyAccount_elseTheActiveProfilesLogin() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        let body = try window(after: "private func subscribe()", in: sheet, lineCount: 30)
        let code = String(SourceScanning.masked(body)).filter { !$0.isWhitespace }
        let rule = "ifletaccount=entitlements.ultraOnlyAccount()??settings.activeProfile?.username{entitlements.recordPurchasedPro(account:account)}"
        XCTAssertEqual(code.components(separatedBy: rule).count - 1, 1, "subscribe() records under the Ultra-only account, else the active login")
        XCTAssertFalse(code.contains("ifletaccount=settings.activeProfile?.username"), "never the active login alone")
    }

    /// The sheet's Subscribe in a TestFlight build shows for an account the
    /// server allows (`appStoreSandboxProOk`). With no account, Subscribe opens the account step, which asks the server before buying.
    func test_showsSubscribe_table() {
        let rows: [(name: String, sold: Bool, hasAccount: Bool, allowed: Bool?, shows: Bool)] = [
            ("a build that sells Pro", true, true, nil, true),
            ("TestFlight, no account yet", false, false, nil, true),
            ("TestFlight, no answer yet: the tap asks", false, true, nil, true),
            ("TestFlight, not allowed", false, true, false, false),
            ("TestFlight, allowed", false, true, true, true),
        ]
        for row in rows {
            XCTAssertEqual(ProPaywallView.showsSubscribe(proPurchaseAvailable: row.sold, hasAccount: row.hasAccount,
                                                         sandboxProOk: row.allowed), row.shows, row.name)
        }
    }

    func test_theProCard_asksShowsSubscribe_withTheActiveAccountsAnswer() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        XCTAssertTrue(sheet.contains("ultraOfferModel?.activeAccountOffer?.appStoreSandboxProOk"), "the active account's answer")
        XCTAssertFalse(sheet.contains("if entitlements.proPurchaseAvailable {"), "not the channel alone")
        let subscribe = try window(after: "private func subscribe()", in: sheet, lineCount: 25)
        XCTAssertTrue(subscribe.contains("freshSandboxProAnswer()"), "a sandbox build asks the server again at the tap")
    }

    func test_justWantSync_namesThePrice_whenThereIsOne() {
        XCTAssertEqual(ProSheetCopy.justWantSync(price: "$0.50").key, "proSheet.justWantSync.price")
        XCTAssertTrue(english(ProSheetCopy.justWantSync(price: "$0.50")).contains("$0.50"))
        XCTAssertEqual(ProSheetCopy.justWantSync(price: nil).key, "proSheet.justWantSync")
    }

    func test_theNote_saysAdsInEpisodesStay() {
        let note = english(ProSheetCopy.adsNote).lowercased()
        XCTAssertTrue(note.contains("does not remove"), note)
        XCTAssertFalse(note.contains("block"), note)
    }

    func test_currentProductID_isTheOfferingsFirstPackage() async {
        let rc = RevenueCatSessionFake(identity: "$RCAnonymousID:fixture", productID: "pro_yearly")
        let manager = SubscriptionManager(configureClient: { _ in rc }, currentFirebaseUID: { "uid-1" })
        XCTAssertNil(manager.currentProductID, "no offering before a sign-in")
        manager.identify(firebaseUID: "uid-1", earlyAdopterPricingEligible: false)
        await manager.waitForPendingIdentityTransitionForTesting()
        XCTAssertEqual(manager.currentProductID, "pro_yearly")
    }

    /// Above the button: nothing with an account; "needs an account" with none; and when a YourPods profile is saved but
    /// not active (the Add Account flow has no way to add a second), the way to the one that exists.
    func test_accountLine_followsTheAccountState() {
        let cases: [(active: Bool, saved: Bool, key: String?)] = [
            (true, false, nil),
            (true, true, nil),                              // EDGE: an active account needs no line, whatever else is saved
            (false, false, "proSheet.needsAccount"),
            (false, true, "proSheet.switchAccount"),
        ]
        for c in cases {
            XCTAssertEqual(ProSheetCopy.accountLine(hasActiveAccount: c.active, hasSavedAccount: c.saved, ultraOnly: false)?.key, c.key,
                           "active=\(c.active) saved=\(c.saved)")
        }
    }

    /// In the Ultra-only mode the saved YourPods profile is inactive by design, and Manage Profiles would start the move: the Pro card
    /// says why Pro waits and where the move is (Settings) instead. Everyone else keeps today's three answers.
    func test_accountLine_inUltraOnlyMode_pointsToTheMove_notToManageProfiles() {
        XCTAssertEqual(ProSheetCopy.accountLine(hasActiveAccount: false, hasSavedAccount: true, ultraOnly: true)?.key, "ultraPlan.proNeedsLibrary")
        XCTAssertEqual(ProSheetCopy.accountLine(hasActiveAccount: false, hasSavedAccount: true, ultraOnly: false)?.key, "proSheet.switchAccount")
        // EDGE: the mode wins over the saved flag (the Settings presenter and the onboarding presenter pass different ones)
        XCTAssertEqual(ProSheetCopy.accountLine(hasActiveAccount: false, hasSavedAccount: false, ultraOnly: true)?.key, "ultraPlan.proNeedsLibrary")
        // EDGE: an active account needs no line, whatever the mode says
        XCTAssertNil(ProSheetCopy.accountLine(hasActiveAccount: true, hasSavedAccount: true, ultraOnly: true))
        XCTAssertFalse(english(UltraChoiceCopy.proNeedsLibrary).contains("Manage Profiles"), "the mode's line never sends the listener there")
    }

    func test_theSwitchNote_isOneSentence_andNeverSaysTapOrClick() {
        let note = english(ProSheetCopy.switchAccount)
        XCTAssertTrue(note.contains("Manage Profiles"), note)
        for word in ["tap", "click"] {
            XCTAssertFalse(note.lowercased().contains(word), "Mac-visible text: \(note)")
        }
    }

    /// "Just want sync?" buys the Sync Unlock from inside the Pro sheet. Like every other unlock presenter, the sheet must then
    /// send the proof, so a paused YourPods account unlocks on our server too (a Vault listener has nothing to send: the call
    /// returns nil and logs).
    func test_theSheet_sendsTheProof_whenItsUnlockSheetReportsUnlocked() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        let unlock = try XCTUnwrap(sheet.range(of: ".syncUnlockSheet("), ".syncUnlockSheet( not found")
        XCTAssertTrue(String(sheet[unlock.lowerBound...].prefix(300)).contains("entitlements.sendProofForLockedActiveAccount()"),
                      "the sheet's onUnlocked must send the proof")
    }

    /// The shared screen passes the actual build channel to the card, preserves the selected plan, and explains how to
    /// restore both subscriptions after sign-in.
    func test_thePlanScreen_feedsTheUltraCardPolicy_andHandsEachPlanToTheAccountStep() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        XCTAssertTrue(sheet.contains("UltraPlanCardPolicy.content(channel: entitlements.channel,"),
                      "no Ultra card on BuildChannel.unknown")
        XCTAssertTrue(sheet.contains("onNeedsAccount(.pro)"), "Pro's button remembers Pro")
        XCTAssertTrue(sheet.contains("onNeedsAccount(.ultra)"), "Get Ultra remembers Ultra")
        XCTAssertTrue(sheet.contains("await ultraOfferModel.buy()"), "an account buys through the one offer model")
        XCTAssertTrue(sheet.contains(".onChange(of: ultraOfferModel?.state)"), "the sheet closes once Ultra is on")
        XCTAssertTrue(sheet.contains("restoreNote = PlanChoiceCopy.restoreBySigningIn"))
        XCTAssertTrue(sheet.contains("message: ultraOfferModel?.message"),
                      "the Ultra card shows what the account's last purchase came to, as the Ultra offer sheet does")
    }

    /// What the plan screen does when the account's Ultra offer changes. The server's confirmation of a purchase
    /// usually turns confirming into nothing first (the session says Ultra before the plan's reload lands), so the screen asks the Ultra
    /// offer sheet's own rule (`UltraOfferSheet.announcesUltraIsOn`): it says "YourPods Ultra is on." and closes, instead of showing "not
    /// yet" after a paid purchase. A plan closes it. A plain nothing is a valid "not yet" card and keeps it open, and so does an
    /// account switch out of confirming, which makes the same change with Ultra off.
    func test_thePlanScreen_announcesAndCloses_whenTheServerConfirmsUltra_butNeverOnAPlainNothing() throws {
        let plan = UltraOfferState.plan(place: .appStore, date: .renews(Date(timeIntervalSince1970: 0)), manage: .appleSheet)
        let cases: [(name: String, old: UltraOfferState?, new: UltraOfferState?, ultraIsOn: Bool, change: ProPaywallView.UltraChange)] = [
            ("confirming → nothing, Ultra on: the confirmation", .confirming(waitingForApproval: false), .nothing, true, .announceAndClose),
            ("confirming → plan, Ultra on: the confirmation", .confirming(waitingForApproval: false), plan, true, .announceAndClose),
            ("EDGE: confirming → nothing, Ultra off (an account switch)", .confirming(waitingForApproval: false), .nothing, false, .stay),
            ("nothing → plan: a plan closes the screen", .nothing, plan, true, .close),
            ("buy → plan, Ultra off in the session: still a plan", .buy, plan, false, .close),
            ("buy → nothing: a valid not-yet card", .buy, .nothing, false, .stay),
            ("EDGE: buy → nothing, Ultra on: not a confirmation from here", .buy, .nothing, true, .stay),
            ("buy → confirming: the wait starts", .buy, .confirming(waitingForApproval: false), false, .stay),
            ("Ask to Buy → still waiting", .confirming(waitingForApproval: true), .confirming(waitingForApproval: true), true, .stay),
        ]
        for c in cases {
            XCTAssertEqual(ProPaywallView.ultraChange(from: c.old, to: c.new, ultraIsOn: c.ultraIsOn), c.change, c.name)
        }
        let sheet = try source("Views/ProPaywallView.swift")
        XCTAssertTrue(sheet.contains("Self.ultraChange(from: old, to: new, ultraIsOn: ultraOfferModel?.ultraIsOn ?? false)"),
                      "the screen asks the rule with the old and the new state")
        XCTAssertTrue(sheet.contains("AccessibilityNotification.Announcement(UltraOfferSheet.confirmedAnnouncement()).post()"),
                      "it says what the Ultra offer sheet says")
    }

    /// Pro's button waits while an Ultra purchase is in flight and while one is being confirmed or waits for Ask to Buy (review fix
    /// round 1): `isBuying` clears as soon as StoreKit returns, and a listener who has just paid for Ultra must not start a Pro purchase
    /// in the same subscription group ("a second purchase for an account that already has the plan").
    func test_prosButton_waits_whileAnUltraPurchaseIsInFlightOrBeingConfirmed() throws {
        let cases: [(name: String, isBuying: Bool, content: UltraPlanCardContent, pending: Bool)] = [
            ("buying", true, .getUltra(needsAccount: false), true),
            ("being confirmed", false, .confirming(waitingForApproval: false), true),
            ("Ask to Buy", false, .confirming(waitingForApproval: true), true),
            ("the offer, idle", false, .getUltra(needsAccount: false), false),
            ("no account", false, .getUltra(needsAccount: true), false),
            ("not yet", false, .unavailable(.notYet), false),
            ("loading", false, .loading, false),
            ("no card", false, .hidden, false),
            ("switch account", false, .switchAccount, false),
        ]
        for c in cases {
            XCTAssertEqual(ProPaywallView.isUltraPurchasePending(isBuying: c.isBuying, content: c.content), c.pending, c.name)
        }
        let sheet = try source("Views/ProPaywallView.swift")
        let button = try window(after: "private var subscribeButton: some View {", in: sheet, lineCount: 20)
        XCTAssertTrue(button.contains("|| ultraPurchasePending"), "Pro's button asks the rule")
        XCTAssertTrue(sheet.contains("Self.isUltraPurchasePending(isBuying: ultraOfferModel?.isBuying ?? false, content: ultraContent)"),
                      "from the same content the Ultra card draws")
    }

    /// The Pro card is headed "YourPods Pro", as the Ultra card beside it is headed "YourPods Ultra" (the sketch and the
    /// VoiceOver headings). It reuses the existing "YourPods Pro" entry, translated in all five languages, and never the YourPods card's
    /// short tier name "Pro".
    func test_theProCard_isHeadedYourPodsPro_fromTheExistingEntry() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        XCTAssertTrue(sheet.contains("TierCard(name: ProSheetCopy.proCardName,"), "the Pro card is named by the shared member")
        XCTAssertFalse(sheet.contains("TierCard(name: SyncChoiceCopy.proTierName"), "not the YourPods card's short tier name")
        XCTAssertEqual(ProSheetCopy.proCardName.key, "YourPods Pro")
        XCTAssertEqual(english(ProSheetCopy.proCardName), "YourPods Pro")

        let catalog = try LocalizationCatalogFixture.load("YourPods/YourPods/Localizable.xcstrings")
        let entry = try XCTUnwrap(LocalizationCatalogFixture.strings(in: catalog)["YourPods Pro"] as? [String: Any],
                                  "the existing entry is gone")
        let localizations = entry["localizations"] as? [String: Any] ?? [:]
        for language in ["de", "es", "fr", "it", "nl"] {
            let unit = (localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any]
            XCTAssertEqual(unit?["state"] as? String, "translated", language)
            XCTAssertEqual(unit?["value"] as? String, "YourPods Pro", "\(language): a product name, never translated")
        }
    }

    // MARK: - The row

    func test_theRow_dropsTheGPodderLine_andOffersTheAccountPath() throws {
        let row = try source("Views/Components/ProNudgeRow.swift")
        XCTAssertFalse(row.contains("Use gPodder or Nextcloud?"), "that path fails today")
        XCTAssertTrue(row.contains("onNeedsAccount:"))
        XCTAssertTrue(row.contains("SyncSetupView(entry:"))
        XCTAssertTrue(row.contains(".environment(entitlements)"), "a Mac sheet inherits no environment")
    }

    /// With a YourPods profile already saved, the choice screen's YourPods row is disabled, so the flow
    /// must not open there. The row opens the account step only when none is saved, and opens it with the plan the
    /// listener chose on the plan screen, so neither plan is asked for twice. The plan is read in
    /// `body`, before the row's gate, and the sheet gets the value: a state read only inside a sheet's closure does not
    /// refresh the sheet, which would open for the plan from before the tap.
    func test_theRow_neverOpensTheChoiceScreen_andPassesTheSavedStateToTheSheet() throws {
        let row = try source("Views/Components/ProNudgeRow.swift")
        XCTAssertFalse(row.contains(".choose"), "a dead end when a YourPods profile is saved")
        let step = try XCTUnwrap(row.range(of: "let accountStep = SyncSetupStep.account(pendingPlan == .ultra ? .createForUltra : .createForPro)"),
                                 "the account step is computed from the chosen plan")
        let body = try XCTUnwrap(row.range(of: "var body: some View {"))
        let gate = try XCTUnwrap(row.range(of: "if showsRow {"))
        XCTAssertLessThan(body.lowerBound, step.lowerBound, "read in body…")
        XCTAssertLessThan(step.lowerBound, gate.lowerBound, "…before the row's gate, so body depends on the plan")
        XCTAssertTrue(row.contains("SyncSetupView(entry: accountEntry, startAt: accountStep)"), "the sheet gets the value")
        XCTAssertEqual(row.components(separatedBy: "pendingPlan ==").count - 1, 2,
                       "the plan is read in body and in the log only, never again inside a sheet's closure")
        XCTAssertFalse(row.contains("let accountStep = SyncSetupStep.yourPods(nil)"),
                       "both platforms open account setup with the selected plan")
        XCTAssertTrue(row.contains("yourPodsAccountSaved:"))
        XCTAssertTrue(row.contains("hasYourPodsProfile ? nil"), "no account step when one is saved but not active")
    }

    /// The choice opened from the plan screen brings the plan screen back only when a choice was made, so the card
    /// now sells Ultra to that account. A dismissed choice changes nothing and presents nothing. The choice was offered only with the
    /// mode absent and the profile inactive, so either now being true means Keep or a completed Move.
    func test_reopensPlanScreen_onlyAfterKeepOrACompletedMove() {
        let rows: [(name: String, active: String?, mode: String?, expected: Bool)] = [
            ("dismissed: nothing changed", "gpodder", nil, false),
            ("kept: the mode names the profile", "gpodder", "yourpods", true),
            ("moved: the profile is the sync", "yourpods", nil, true),
            ("dismissed, with no active profile", nil, nil, false),
            ("the mode names another profile", "gpodder", "other", false),
        ]
        for row in rows {
            XCTAssertEqual(ProNudgeRow.reopensPlanScreen(afterChoiceFor: "yourpods", activeProfileID: row.active, modeProfileID: row.mode),
                           row.expected, row.name)
        }
    }

    func test_accountEntry_isConnectVaultForAVaultLibrary_andAddAccountOtherwise() {
        let vault = profile(.gpodder, local: true)
        let gpodder = profile(.gpodder)
        XCTAssertEqual(ProNudgeRow.accountEntry(active: vault, podcastCount: 7),
                       .connectVault(profileID: vault.id, podcastCount: 7))
        XCTAssertEqual(ProNudgeRow.accountEntry(active: gpodder, podcastCount: 7),
                       .addAccount(offersLocal: false, hasYourPodsProfile: false))
        XCTAssertEqual(ProNudgeRow.accountEntry(active: nil, podcastCount: 0),
                       .addAccount(offersLocal: false, hasYourPodsProfile: false), "EDGE: no active profile")
    }

    func test_hasSavedYourPodsProfile_countsASavedAccount_notAVaultOrAGPodderProfile() {
        let cases: [(profiles: [ServerProfile], saved: Bool)] = [
            ([], false),
            ([profile(.gpodder, local: true), profile(.gpodder), profile(.gpodderNet)], false),
            ([profile(.gpodder, local: true), profile(.yourpodsPro)], true),
            ([profile(.yourpodsPro, local: true)], false),   // EDGE: a YourPods type with no server is not an account
        ]
        for (i, c) in cases.enumerated() {
            XCTAssertEqual(ProNudgeRow.hasSavedYourPodsProfile(in: c.profiles), c.saved, "case \(i)")
        }
    }

    // MARK: - Accessibility sizes and the account step

    /// The text from the first line containing `marker`, `lineCount` lines long.
    private func window(after marker: String, in source: String, lineCount: Int) throws -> String {
        let lines = source.components(separatedBy: "\n")
        let index = try XCTUnwrap(lines.firstIndex { $0.contains(marker) }, "\(marker) not found")
        return lines[index..<min(index + lineCount, lines.count)].joined(separator: "\n")
    }

    /// At AX5 the `.title3` icon outgrew a literal 28-point column and overlapped the titles. One scaled width
    /// serves every row, so the icons grow with the text and the titles still start at the same edge.
    func test_theFeatureIcons_shareOneScaledWidth() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        XCTAssertTrue(sheet.contains("@ScaledMetric(relativeTo: .title3) private var featureIconWidth"))
        XCTAssertTrue(sheet.contains(".frame(width: featureIconWidth)"))
        XCTAssertFalse(sheet.contains(".frame(width: 28)"), "a literal width overflows into the title at AX5")
    }

    /// At AX5 the row's text column was about 196 points and words broke mid-word: the icon sits above the
    /// text instead of beside it, as in `SyncChoiceButton`.
    func test_theRow_stacksItsParts_atAccessibilitySizes() throws {
        let row = try source("Views/Components/ProNudgeRow.swift")
        XCTAssertTrue(row.contains("dynamicTypeSize.isAccessibilitySize"))
        XCTAssertTrue(row.contains("AnyLayout(VStackLayout("))
        XCTAssertTrue(row.contains("AnyLayout(HStackLayout("))
    }

    /// While the button waits for an account step that does not exist (a YourPods profile is saved but not active) it is
    /// dimmed, and a rotor user hears only "dimmed" unless the button says why.
    func test_subscribeHint_isTheSwitchNote_onlyWhileTheButtonWaitsForTheSavedAccount() {
        let cases: [(active: Bool, saved: Bool, ultraOnly: Bool, hint: String)] = [
            (true, false, false, ""),
            (true, true, false, ""),
            (false, false, false, ""),   // the button is enabled and opens the account step: nothing to explain
            (false, true, false, String(localized: ProSheetCopy.switchAccount)),
            // The Ultra-only mode: the button waits for the move, and the hint says so instead of pointing at Manage Profiles.
            (false, true, true, String(localized: UltraChoiceCopy.proNeedsLibrary)),
            (false, false, true, String(localized: UltraChoiceCopy.proNeedsLibrary)),   // EDGE: the mode wins over the saved flag
            (true, true, true, ""),                                                      // EDGE: an active account never waits
        ]
        for c in cases {
            XCTAssertEqual(ProSheetCopy.subscribeHint(hasActiveAccount: c.active, hasSavedAccount: c.saved, ultraOnly: c.ultraOnly), c.hint,
                           "active=\(c.active) saved=\(c.saved) ultraOnly=\(c.ultraOnly)")
        }
        XCTAssertFalse(String(localized: ProSheetCopy.switchAccount).isEmpty)
    }

    func test_theSubscribeButton_waitsWithoutAnAccountStep_andCarriesTheHint() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        XCTAssertTrue(sheet.contains("(!hasYourPodsAccount && onNeedsAccount == nil)"),
                      "no account and nowhere to send the listener: the button waits")
        XCTAssertTrue(sheet.contains(".accessibilityHint(ProSheetCopy.subscribeHint("))
    }

    /// `subscribe()` says it handed over only when it had an account step to hand over to.
    func test_subscribe_logsTheHandOverOnlyWhenThereIsAnAccountStep() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        let body = try window(after: "private func subscribe()", in: sheet, lineCount: 14)
        XCTAssertTrue(body.contains("if let onNeedsAccount {"), body)
        let handover = try XCTUnwrap(body.range(of: "handing over to the account step"))
        let guardLine = try XCTUnwrap(body.range(of: "if let onNeedsAccount {"))
        XCTAssertLessThan(guardLine.lowerBound, handover.lowerBound, "the hand-over log sits inside the `if let`")
    }

    /// The trial lookup is a `.task(id:)`: a result that arrives after the task was cancelled (the product changed, or
    /// the sheet went) must not overwrite a newer one.
    func test_theTrialLookup_dropsAResultThatArrivesAfterCancellation() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        let body = try window(after: "private func loadAccountTrial()", in: sheet, lineCount: 14)
        let awaited = try XCTUnwrap(body.range(of: "await entitlements.proTrial("))
        let cancelled = try XCTUnwrap(body.range(of: "guard !Task.isCancelled"))
        let assigned = try XCTUnwrap(body.range(of: "accountTrial = trial"))
        XCTAssertLessThan(awaited.lowerBound, cancelled.lowerBound)
        XCTAssertLessThan(cancelled.lowerBound, assigned.lowerBound)
    }

    // MARK: - The plan screen for an Ultra-only account

    /// The plan screen reads the Ultra-only mode from the entitlement store, the same answer the Ultra offer model's account rule
    /// reaches through the resolver. `hasUltraAccount` is "an active YourPods account, or the mode".
    func test_ultraOnlyMode_isReadFromTheEntitlementStore_andHasUltraAccountIncludesIt() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        let mode = try window(after: "private var ultraOnly: Bool", in: sheet, lineCount: 2)
        XCTAssertTrue(mode.contains("entitlements.ultraOnlyAccount() != nil"), mode)
        let has = try window(after: "private var hasUltraAccount: Bool", in: sheet, lineCount: 2)
        XCTAssertTrue(has.contains("hasYourPodsAccount || ultraOnly"), has)
    }

    /// Get Ultra for the Ultra-only account reaches the offer model's purchase: its guard reads `hasUltraAccount`, not the active
    /// profile (which in the mode is a gPodder or Vault profile). The offer model buys for the resolver's account.
    func test_getUltra_inUltraOnlyMode_buysThroughTheOfferModel() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        let body = try window(after: "private func getUltra()", in: sheet, lineCount: 16)
        XCTAssertTrue(body.contains("guard hasUltraAccount else {"), "the guard reads hasUltraAccount:\n\(body)")
        XCTAssertFalse(body.contains("guard hasYourPodsAccount"), "no guard on the active profile alone:\n\(body)")
        XCTAssertTrue(body.contains("await ultraOfferModel.buy()"), body)
        let guardAt = try XCTUnwrap(body.range(of: "guard hasUltraAccount else {"))
        let buyAt = try XCTUnwrap(body.range(of: "await ultraOfferModel.buy()"))
        XCTAssertLessThan(guardAt.lowerBound, buyAt.lowerBound)
    }

    /// The offer loads for the Ultra-only account too: with the old guard the mode's card sat on "loading" for good.
    func test_loadUltraOffer_guardsOnHasUltraAccount() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        let body = try window(after: "private func loadUltraOffer()", in: sheet, lineCount: 8)
        XCTAssertTrue(body.contains("guard hasUltraAccount else {"), "the guard reads hasUltraAccount:\n\(body)")
        XCTAssertFalse(body.contains("guard hasYourPodsAccount"), body)
    }

    /// The shared Pro card uses Ultra-only wording for both its account message and its VoiceOver hint.
    func test_everyAccountLineAndSubscribeHint_passesTheUltraOnlyMode() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        for name in ["ProSheetCopy.accountLine(", "ProSheetCopy.subscribeHint("] {
            let pattern = try NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: name) + "[^)]*\\)")
            let calls = pattern.matches(in: sheet, range: NSRange(sheet.startIndex..., in: sheet))
                .compactMap { Range($0.range, in: sheet).map { String(sheet[$0]) } }
            XCTAssertFalse(calls.isEmpty, "\(name) calls not found")
            for call in calls {
                XCTAssertTrue(call.contains("ultraOnly: ultraOnly"), "a call that does not pass the mode: \(call)")
            }
        }
    }

    /// The paywall's two new inputs come after the existing ones and default off, so the two presenters (Settings' plan row and the
    /// onboarding Pro offer) build it unchanged. Both reach the policy and the card.
    func test_theNewInputs_defaultOff_andReachThePolicyAndTheCard() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        let yourPodsSaved = try XCTUnwrap(sheet.range(of: "var yourPodsAccountSaved = false"))
        let closure = try XCTUnwrap(sheet.range(of: "var onChooseHowToUse: (() -> Void)? = nil"))
        let offers = try XCTUnwrap(sheet.range(of: "var offersChoice = false"))
        XCTAssertLessThan(yourPodsSaved.lowerBound, closure.lowerBound)
        XCTAssertLessThan(closure.lowerBound, offers.lowerBound)
        XCTAssertTrue(sheet.contains("offersChoice: offersChoice,"), "the policy is told")
        XCTAssertTrue(sheet.contains("onChooseHowToUse: onChooseHowToUse"), "the card is given the closure")
    }

    /// `.chooseHowToUse` draws the line and a button, and the button only when the paywall was given something for it to do: a button that
    /// does nothing is worse than none. The line and the button are the catalog's, spoken as the card's other buttons are.
    func test_chooseHowToUse_drawsItsButtonOnlyWithAnAction() throws {
        let card = try source("Views/Ultra/UltraPlanCard.swift")
        let branch = try window(after: "case .chooseHowToUse:", in: card, lineCount: 4)
        XCTAssertTrue(branch.contains("chooseHowToUseView"), branch)
        let view = try window(after: "private var chooseHowToUseView", in: card, lineCount: 20)
        XCTAssertTrue(view.contains("line(UltraChoiceCopy.setUpLine)"), view)
        XCTAssertTrue(view.contains("if let onChooseHowToUse {"), "the button needs an action:\n\(view)")
        XCTAssertTrue(view.contains("Text(UltraChoiceCopy.setUp)"), view)
        XCTAssertTrue(view.contains(".accessibilityLabel(String(localized: UltraChoiceCopy.setUp))"),
                      "the button is named for VoiceOver, as the card's other button is:\n\(view)")
    }

    // MARK: - The plan screen for a signed-out Ultra-only account, and its Restore

    /// The card is told whether the Ultra-only account needs a sign-in, through the entitlement store's seam, which the app wires to
    /// the resolver beside `ultraOnlyAccount`. A presenter may hand over what "Sign in again" does; none does yet, so it defaults off.
    func test_thePlanScreen_tellsTheCardTheUltraOnlyAccountNeedsASignIn() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        let policy = try window(after: "UltraPlanCardPolicy.content(channel:", in: sheet, lineCount: 5)
        XCTAssertTrue(policy.contains("needsSignIn: entitlements.ultraOnlyNeedsSignIn()"), policy)
        let offers = try XCTUnwrap(sheet.range(of: "var offersChoice = false"))
        let closure = try XCTUnwrap(sheet.range(of: "var onSignInAgain: (() -> Void)? = nil"))
        XCTAssertLessThan(offers.lowerBound, closure.lowerBound, "the new input comes after the existing ones")
        XCTAssertTrue(sheet.contains("onSignInAgain: onSignInAgain"), "the card is given the closure")

        let store = try source("Services/Entitlements/EntitlementStore.swift")
        XCTAssertTrue(store.contains("@ObservationIgnored var ultraOnlyNeedsSignIn: @MainActor () -> Bool = { false }"),
                      "the seam defaults to today's behaviour")
        let app = try source("YourPodsApp.swift")
        let account = try XCTUnwrap(app.range(of: "entitlements.ultraOnlyAccount = { ultraAccounts.ultraOnlyAccount?.email }"))
        let signIn = try XCTUnwrap(app.range(of: "entitlements.ultraOnlyNeedsSignIn = { ultraAccounts.needsSignIn }"))
        XCTAssertLessThan(account.lowerBound, signIn.lowerBound, "wired beside the account seam")
    }

    /// `.signInAgain` draws the line, and a button only when the paywall was given something for it to do; never a purchase button.
    func test_signInAgain_drawsTheLine_andItsButtonOnlyWithAnAction() throws {
        let card = try source("Views/Ultra/UltraPlanCard.swift")
        let branch = try window(after: "case .signInAgain:", in: card, lineCount: 2)
        XCTAssertTrue(branch.contains("signInAgainView"), branch)
        let view = try window(after: "private var signInAgainView", in: card, lineCount: 16)
        XCTAssertTrue(view.contains("if let onSignInAgain {"), "the button needs an action:\n\(view)")
        XCTAssertTrue(view.contains("Text(UltraChoiceCopy.signInAgain)"), view)
        XCTAssertTrue(view.contains(".accessibilityLabel(String(localized: UltraChoiceCopy.signInAgain))"), view)
        XCTAssertTrue(view.contains("line(UltraChoiceCopy.signInAgain)"), "without an action, the line alone:\n\(view)")
        XCTAssertFalse(view.contains("getUltraButton"), "no purchase button:\n\(view)")
        XCTAssertTrue(card.contains("var onSignInAgain: (() -> Void)?"))
    }

    /// Who restores what. The Ultra-only account restores Ultra through the one offer model and the Sync Unlock from the App Store;
    /// RevenueCat's Pro restore follows the active profile (a gPodder or Vault one in the mode) and is never asked. An unknown build channel cannot offer Ultra,
    /// so the mode keeps the no-account path until the channel is known.
    func test_restore_routesTheUltraOnlyAccount_toItsOfferModel() {
        let rows: [(name: String, hasAccount: Bool, ultraOnly: Bool, offersUltra: Bool, expected: ProPaywallView.RestoreRoute)] = [
            ("an active YourPods account, iOS", true, false, true, .account),
            ("an active YourPods account, unknown channel", true, false, false, .account),
            ("no account, iOS", false, false, true, .noAccount),
            ("no account, unknown channel", false, false, false, .noAccount),
            ("the Ultra-only mode, iOS", false, true, true, .ultraOnlyAccount),
            ("the Ultra-only mode, unknown channel", false, true, false, .noAccount),
            ("EDGE: an active account and the mode (the resolver never makes both)", true, true, true, .account),
        ]
        for row in rows {
            XCTAssertEqual(ProPaywallView.restoreRoute(hasYourPodsAccount: row.hasAccount, ultraOnly: row.ultraOnly,
                                                       offersUltra: row.offersUltra), row.expected, row.name)
        }
    }

    func test_restore_inTheMode_neverAsksProsRestore_andLeavesNoSignInNote() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        let body = try window(after: "private func restore()", in: sheet, lineCount: 40)
        XCTAssertTrue(body.contains("switch Self.restoreRoute(hasYourPodsAccount: hasYourPodsAccount, ultraOnly: ultraOnly,"), body)
        let start = try XCTUnwrap(body.range(of: "case .ultraOnlyAccount:"))
        let rest = body[start.upperBound...]
        let mode = String(rest[..<(rest.range(of: "case .")?.lowerBound ?? rest.endIndex)])
        XCTAssertTrue(mode.contains("await ultraOfferModel?.restore()"), mode)
        XCTAssertTrue(mode.contains("_ = await entitlements.restorePurchases()"), mode)
        XCTAssertFalse(mode.contains("subscriptionManager.restorePurchases"), "Pro's restore follows the active profile:\n\(mode)")
        XCTAssertFalse(mode.contains("restoreNote ="), "a subscription is not restored by signing in here:\n\(mode)")
    }

    /// Pro waits for an active YourPods account; the Ultra-only account never buys Pro from here.
    func test_subscribe_guardsOnTheActiveYourPodsAccount() throws {
        let sheet = try source("Views/ProPaywallView.swift")
        let body = try window(after: "private func subscribe()", in: sheet, lineCount: 2)
        XCTAssertTrue(body.contains("guard hasYourPodsAccount else {"), body)
    }
}
