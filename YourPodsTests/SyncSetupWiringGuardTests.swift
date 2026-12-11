import XCTest

/// One sync-setup flow everywhere: onboarding, Add Account and Connect to Sync present
/// `SyncSetupView`, and no screen signs in, sends a proof or saves a sync profile by itself any more.
final class SyncSetupWiringGuardTests: XCTestCase {
    private func source(_ relativePath: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/\(relativePath)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The text from the first line containing `marker`, `lineCount` lines long.
    private func window(after marker: String, in source: String, lineCount: Int) throws -> String {
        let lines = source.components(separatedBy: "\n")
        let index = try XCTUnwrap(lines.firstIndex { $0.contains(marker) }, "\(marker) not found")
        return lines[index..<min(index + lineCount, lines.count)].joined(separator: "\n")
    }

    /// The text from the first `marker` to the next `func ` (or the end): one function's body, not the rest of the file.
    private func functionBody(startingAt marker: String, in source: String) throws -> String {
        let start = try XCTUnwrap(source.range(of: marker), "\(marker) not found")
        let rest = source[start.upperBound...]
        let end = rest.range(of: "func ")?.lowerBound ?? rest.endIndex
        return String(rest[..<end])
    }

    /// How deeply `statement` is nested in the `{ finish in` closure that follows `marker`: 1 is a statement of the
    /// closure itself, 2 would be inside a branch of it (an `if finish == .connected { … }`).
    private func nesting(of statement: String, inClosureAfter marker: String, in source: String) throws -> Int {
        let start = try XCTUnwrap(source.range(of: marker), "\(marker) not found")
        let closure = try XCTUnwrap(["{ finish in", "{ _ in"].compactMap {
            source.range(of: $0, range: start.upperBound..<source.endIndex)
        }.min { $0.lowerBound < $1.lowerBound }, "no finish callback after \(marker)")
        let statementRange = try XCTUnwrap(source.range(of: statement, range: closure.upperBound..<source.endIndex),
                                           "\(statement) not found in the closure after \(marker)")
        let before = source[closure.lowerBound..<statementRange.lowerBound]
        return before.filter { $0 == "{" }.count - before.filter { $0 == "}" }.count
    }

    func test_everyEntryPresentsTheOneFlow() throws {
        let cases: [(file: String, entry: String)] = [
            ("Views/OnboardingView.swift", "SyncSetupView(entry: .onboarding,"),
            ("Views/ProfileSelectionView.swift", "SyncSetupView(entry: .addAccount("),
            ("Views/VaultToSyncSection.swift", "SyncSetupView(entry: .connectVault("),
        ]
        for c in cases {
            XCTAssertTrue(try source(c.file).contains(c.entry), "\(c.file) must present \(c.entry)")
        }
    }

    func test_noScreen_signsIn_sendsAProof_orSavesASyncProfileItself() throws {
        for file in ["Views/OnboardingView.swift", "Views/ProfileSelectionView.swift", "Views/VaultToSyncSection.swift",
                     "Views/Components/ProNudgeRow.swift", "Views/Ultra/UltraChoiceScreen.swift", "Views/Ultra/UltraModeSheet.swift"] {
            let text = try source(file)
            for forbidden in ["sendProofIfNeeded(", "createUser(", ".signIn(email:", "promoteVaultTo",
                              "struct AddProfileSheet", "struct AddProProfileSheet", "Your account is free"] {
                XCTAssertFalse(text.contains(forbidden), "\(file) still contains \(forbidden)")
            }
        }
    }

    /// The Learn More link to yourpods.app/account-types goes until the web page matches the new screen.
    func test_onboarding_hasNoLearnMoreLink_andRunsTheAppStoreCheckOnWelcome() throws {
        let text = try source("Views/OnboardingView.swift")
        XCTAssertFalse(text.contains("AppURLs.accountTypes"))
        XCTAssertFalse(text.contains("Learn More"), "the link and its label go until the web page matches")
        let task = try window(after: ".task {", in: text, lineCount: 6)
        XCTAssertTrue(task.contains("await entitlements.checkAppStorePurchaseInStoreBuild()"),
                      "the App Store check runs when the screen appears, not on some later tap")
    }

    // MARK: - Presenters

    /// A Mac sheet inherits no environment, and `SyncSetupView` reads these six. Onboarding embeds the flow in the
    /// cover `ContentView` presents, which injects all six (`MacSheetEnvironmentSweepTests` follows that one).
    func test_everySheetThatPresentsTheFlow_injectsAllSixManagers() throws {
        let sixManagers = [".environment(settings)", ".environment(podcastManager)", ".environment(playerManager)",
                           ".environment(downloadManager)", ".environment(subscriptionManager)", ".environment(entitlements)"]
        for (file, marker) in [("Views/ProfileSelectionView.swift", "SyncSetupView(entry: .addAccount("),
                               ("Views/VaultToSyncSection.swift", "SyncSetupView(entry: .connectVault("),
                               ("Views/Components/ProNudgeRow.swift", "SyncSetupView(entry: accountEntry")] {
            let block = try window(after: marker, in: try source(file), lineCount: 20)
            for injection in sixManagers {
                XCTAssertTrue(block.contains(injection), "\(file) must inject \(injection) into the sheet")
            }
        }
    }

    /// A swipe-dismiss with nothing held ends the flow with no `onFinish`, so the sheets' own state is what notices it:
    /// the profile list reloads however a sheet closes, and a failed upload after a conversion never
    /// shows the profile as Vault.
    func test_theSheets_reloadTheProfilesWhenTheyCloseHoweverTheyClose() throws {
        let list = try source("Views/ProfileSelectionView.swift")
        XCTAssertTrue(list.contains(".sheet(isPresented: $showAddAccount, onDismiss: { runProfileAction { try await loadProfiles() } })"), "Add Account")
        XCTAssertTrue(list.contains(".onChange(of: showConnectToSync)"), "Connect to Sync reloads when its sheet closes")
        XCTAssertTrue(list.contains("if !isShowing { runProfileAction { try await loadProfiles() } }"), "…on every close, not only on .connected")
        XCTAssertTrue(list.contains("VaultToSyncSection(profile: vault, hasYourPodsProfile: hasProProfile, isPresented: $showConnectToSync)"))
        let section = try source("Views/VaultToSyncSection.swift")
        XCTAssertTrue(section.contains(".sheet(isPresented: $isPresented)"))
    }

    func test_vaultPresentersUseAwaitedRetryableCompletion_beforeDismissOrAdvance() throws {
        let view = try source("Views/SyncSetup/SyncSetupView.swift")
        let completeStart = try XCTUnwrap(view.range(of: "func complete(_ finish:"))
        let reportStart = try XCTUnwrap(view.range(of: "private func report(", range: completeStart.upperBound..<view.endIndex))
        let complete = String(view[completeStart.lowerBound..<reportStart.lowerBound])
        let create = complete.range(of: "try await onCreateVault?()")
        let acknowledge = complete.range(of: "try await onFinish(finish)")
        XCTAssertNotNil(create)
        XCTAssertNotNil(acknowledge)
        if let create, let acknowledge { XCTAssertLessThan(create.lowerBound, acknowledge.lowerBound) }
        XCTAssertTrue(view.contains("reportFinish(using: complete)"), "actual view delivery owns error/retry state")
        for file in ["Views/ProfileSelectionView.swift", "Views/OnboardingView.swift"] {
            let presenter = try source(file)
            XCTAssertTrue(presenter.contains("onCreateVault:"), "\(file) must wire its real fallible Vault creation")
        }
        let onboarding = try source("Views/OnboardingView.swift")
        XCTAssertFalse(onboarding.contains("finish in Task { await finishSetup(finish) }"),
                       "onboarding cannot detach the completion or swallow its failure")
    }

    /// Every ending closes the sheet: the close is a statement of the `onFinish` closure itself, after any branch on
    /// the ending. Inside `if finish == .connected { … }` a Not Now would leave the sheet open on a finished flow.
    func test_everyFinish_closesTheSheet_notOnlyTheOnesThatReportSomething() throws {
        XCTAssertEqual(try nesting(of: "isPresented = false", inClosureAfter: "SyncSetupView(entry: .connectVault(",
                                   in: try source("Views/VaultToSyncSection.swift")), 1,
                       "Connect to Sync: `isPresented = false` must not sit inside a branch of the finish closure")
        XCTAssertEqual(try nesting(of: "showAddAccount = false", inClosureAfter: "SyncSetupView(entry: .addAccount(",
                                   in: try source("Views/ProfileSelectionView.swift")), 1,
                       "Add Account: `showAddAccount = false` must not sit inside a branch of the finish closure")
        XCTAssertEqual(try nesting(of: "showAccountSetup = false", inClosureAfter: "SyncSetupView(entry: accountEntry",
                                   in: try source("Views/Components/ProNudgeRow.swift")), 1,
                       "Pro row: `showAccountSetup = false` must not sit inside a branch of the finish closure")
        // `.ultraOnly` (Keep, or leaving the Ultra choice): the three sheets above close on it like any ending, and onboarding,
        // which never reaches the choice, leaves the flow as on a cancel rather than going on into the app.
        let onboarding = try functionBody(startingAt: "private func finishSetup(", in: try source("Views/OnboardingView.swift"))
        let ending = try window(after: "case .cancelled, .ultraOnly:", in: onboarding, lineCount: 3)
        XCTAssertTrue(ending.contains("showSetup = false") && ending.contains("return"), "onboarding closes the flow on .ultraOnly")
    }

    // MARK: - The Ultra choice

    /// The flow is given the coordinator, so the choice can be offered; without it the connector keeps today's flow exactly.
    func test_theFlow_isGivenTheUltraCoordinator() throws {
        let view = try source("Views/SyncSetup/SyncSetupView.swift")
        let make = try functionBody(startingAt: "private func makeFlowIfNeeded()", in: view)
        XCTAssertTrue(make.contains("ultraMode: playerManager.ultraMode"), "SyncSetupView must pass the coordinator to the connector")
    }

    /// The choice and the after-move notice draw on every platform (no `#if os(` in the step switch), and act through the flow:
    /// Continue with the option drawn as selected, the warning's unlock through the flow's continuation, the notice's Done.
    func test_theUltraSteps_drawOnEveryPlatform_andActThroughTheFlow() throws {
        let view = try source("Views/SyncSetup/SyncSetupView.swift")
        let content = try window(after: "@ViewBuilder private var content", in: view, lineCount: 12)
        XCTAssertFalse(content.contains("#if os("), "the steps are drawn on every platform")
        XCTAssertTrue(content.contains("case .ultraChoice(let offer): SyncSetupUltraChoiceStep(flow: flow, offer: offer)"))
        XCTAssertTrue(content.contains("case .movedNotice(let host): UltraMovedNotice(host: host, onDone: { flow.movedNoticeClosed() })"))
        let step = String(view[try XCTUnwrap(view.range(of: "struct SyncSetupUltraChoiceStep")).upperBound...])
        for needle in ["UltraChoiceScreen(offer: offer", "isWorking: flow.isWorking", "errorMessage: flow.errorMessage",
                       "flow.chooseUltra(drawn.selection)", "onUnlockSync: { flow.unlockSyncFromTheChoice() }",
                       // A changed pick clears the line about the other option.
                       "set: { selection = $0; flow.ultraPickChanged() }"] {
            XCTAssertTrue(step.contains(needle), "the choice step must contain \(needle)")
        }
    }

    /// Not Now is drawn only where the flow offers it, in both layouts; with no Not Now the sheet cannot be swiped away either
    /// (the after-move notice holds no account, so the held-account rule alone would let it go with no ending).
    func test_notNow_isDrawnOnlyWhereTheFlowOffersIt_andThenTheSheetHolds() throws {
        let view = try source("Views/SyncSetup/SyncSetupView.swift")
        let screens = String(view[try XCTUnwrap(view.range(of: "struct SyncSetupScreens")).upperBound...])
        let body = try window(after: "var body: some View {", in: screens, lineCount: 24)
        XCTAssertEqual(body.components(separatedBy: "if flow.offersNotNow").count - 1, 2, "the Mac bar and the iOS toolbar")
        XCTAssertEqual(body.components(separatedBy: "notNowButton").count - 1, 2, "drawn once per layout, each under the check")
        let modifier = try window(after: ".interactiveDismissDisabled(entry", in: view, lineCount: 1)
        XCTAssertTrue(modifier.contains("!flow.offersNotNow"), "no Not Now, no swipe")
    }

    /// A connection that makes another profile active (Keep It Separate) must not remove the section, and the sheet
    /// hosted on it, before the flow has finished.
    func test_theConnectSection_staysWhileItsSheetIsOpen() throws {
        let list = try source("Views/ProfileSelectionView.swift")
        XCTAssertTrue(list.contains("return showConnectToSync ? profiles.first { $0.isLocal } : nil"))
        XCTAssertTrue(list.contains("if let vault = vaultProfileForConnect {"))
    }

    /// `isPro` flips mid-flow (a Pro purchase sets `rcIsPro`, signing in to a Pro account sets `serverIsPro`), and a row
    /// that hides itself on `isPro` takes the sheet it hosts with it, and with it the purchase window, the held first
    /// sync and the error line. The row's own visibility holds while any of its sheets is open or about to open.
    func test_theProRow_staysWhileOneOfItsSheetsIsOpen() throws {
        let row = try source("Views/Components/ProNudgeRow.swift")
        let condition = try window(after: "private var showsRow: Bool {", in: row, lineCount: 5)
        for needed in ["PlanRowPolicy.showsRow(", "|| showPaywall", "|| openAccountAfterPaywall",
                       "|| showAccountSetup"] {
            XCTAssertTrue(condition.contains(needed), "the row's visibility must include \(needed)")
        }
        XCTAssertTrue(row.contains("if showsRow {"), "the body is gated on showsRow, not on isPro")
        XCTAssertFalse(row.contains("if !subscriptionManager.isPro"), "a bare isPro gate removes the row mid-flow")
    }

    // MARK: - Activation order

    /// Save the profile, set `activeProfileId`, `switchActiveProfile(to:)`, THEN `setSyncClient`.
    func test_onboarding_createsTheVaultProfile_inTheActivationOrder() throws {
        let function = try functionBody(startingAt: "func createVaultProfile()",
                                        in: try source("Views/OnboardingView.swift"))
        var cursor = function.startIndex
        for step in ["forKey: \"serverProfiles\"", "settingsManager.activeProfileId = profile.id",
                     "podcastManager.switchActiveProfile(to: profile.id)", "podcastManager.setSyncClient(nil"] {
            let found = try XCTUnwrap(function.range(of: step, range: cursor..<function.endIndex),
                                      "\(step) is missing, or comes before an earlier step")
            cursor = found.upperBound
        }
    }

    // MARK: - VoiceOver

    /// Both the error line and the card's "needs the Sync Unlock or Pro" note appear away from the button just pressed, so
    /// VoiceOver is told when each appears (the sentence is read from the same resource the note shows).
    func test_theErrorLineAndTheCardNotice_areAnnouncedWhenTheyAppear() throws {
        let line = try window(after: "struct SyncSetupErrorLine", in: try source("Views/SyncSetup/SyncSetupView.swift"), lineCount: 18)
        XCTAssertTrue(line.contains(".onAppear { AccessibilityNotification.Announcement(message).post() }"))
        let notice = try window(after: "if notice == .needsUnlockOrPro", in: try source("Views/SyncSetup/YourPodsCardScreen.swift"),
                                lineCount: 14)
        XCTAssertTrue(notice.contains(".onAppear {"), "the note is announced when it appears")
        XCTAssertTrue(notice.contains("AccessibilityNotification.Announcement(String(localized: SyncChoiceCopy.yourPodsNeedsUnlockOrPro)).post()"),
                      "the same sentence the note shows")
    }

    // MARK: - Ultra on the card, and sign-in from the plan's account step

    /// The Ultra tier and its StoreKit-before-sign-in price load are shared by native iOS and macOS. Eligibility and app-only APIs remain
    /// gated: `ultraPrice` rejects `BuildChannel.unknown`, while the native card still compiles the shared tier and loads its price.
    func test_theUltraTier_isShared_buysThroughTheFlow_andAnnouncesItsNotice() throws {
        let card = try source("Views/SyncSetup/YourPodsCardScreen.swift")
        let body = try window(after: "                proTier", in: card, lineCount: 4)
        XCTAssertTrue(body.contains("ultraTier"), "the shared card draws the Ultra tier")
        XCTAssertFalse(body.contains("#if os(iOS)"), "the shared tier is not hidden from macOS at the call site")
        let load = try window(after: "ultraCardPrice = await entitlements.ultraCardPrice()", in: card, lineCount: 1)
        let loadScope = try window(after: "proOffer = await entitlements.proCardOffer()", in: card, lineCount: 4)
        XCTAssertTrue(loadScope.contains(load), "the shared card loads Ultra's native price")

        let tier = try window(after: "@ViewBuilder private var ultraTier", in: card, lineCount: 32)
        for needle in ["Self.ultraPrice(channel: entitlements.channel", "subscriptionManager.ultraDisplayPrice",
                       "flow.startUltra()", "flow.ultraNotice", "PlanChoiceCopy.notice(notice)", ".onAppear {",
                       "AccessibilityNotification.Announcement(String(localized: PlanChoiceCopy.notice(notice))).post()",
                       ".disabled(flow.isWorking)", ".accessibilityLabel(UltraOfferCopy.buyAccessibilityLabel(price: price))",
                       // The priced spoken label does not contain the visible "Get Ultra", so Voice Control needs it as an input label.
                       ".accessibilityInputLabels([Text(PlanChoiceCopy.getUltra)])",
                       "if Self.showsGetUltra(under: flow.ultraNotice) {",
                       "UltraLearnMoreLink()"] {
            XCTAssertTrue(tier.contains(needle), "the Ultra tier must contain \(needle)")
        }
        XCTAssertFalse(tier.contains("} else {"), "the notice no longer replaces Get Ultra by itself: showsGetUltra decides")
    }

    /// App Store guideline 5.1.2(i): every card where Ultra is bought says, above its buy button, that Ultra is
    /// an AI feature and that buying and using it sends the chosen episodes to AI on YourPods' servers. One string, six languages.
    func test_everyUltraPurchaseCard_showsTheAIDisclosure_aboveItsBuyButton() throws {
        let cards: [(path: String, buy: String)] = [
            ("Views/SyncSetup/YourPodsCardScreen.swift", "flow.startUltra()"),
            ("Views/Ultra/UltraPlanCard.swift", "\n            action\n"),
            ("Views/Ultra/UltraOfferSection.swift", "onBuy()"),
        ]
        for card in cards {
            let text = try source(card.path)
            let disclosure = try XCTUnwrap(text.range(of: "UltraAIDisclosure()"), "\(card.path) shows the AI disclosure")
            let buy = try XCTUnwrap(text.range(of: card.buy), "\(card.path): the buy button moved; update this test")
            XCTAssertLessThan(disclosure.lowerBound, buy.lowerBound, "\(card.path): the disclosure comes before the buy button")
        }
        let view = try source("Views/Ultra/UltraLearnMoreLink.swift")
        XCTAssertTrue(view.contains("Text(PlanChoiceCopy.aiDisclosure)"), "the disclosure is plain text, read by VoiceOver in order")

        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(source("Localizable.xcstrings").utf8))
                                    as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        let entry = try XCTUnwrap(strings["plans.ultra.aiDisclosure"] as? [String: Any], "the disclosure is in the catalog")
        let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any])
        for language in ["en", "de", "es", "fr", "it", "nl"] {
            let unit = ((localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
            XCTAssertFalse((unit ?? "").isEmpty, "\(language) has the disclosure")
            XCTAssertTrue((unit ?? "").contains("YourPods"), "\(language) names YourPods' servers")
        }
    }

    /// The yearly plan: while the flow holds a plan choice, the card asks "Choose your plan" in a dialog with its
    /// title shown, one button per plan, yearly first, each named by the plan picker's own row label ("Yearly, $X.XX per year,
    /// Save N%"). A pick buys that plan through the flow; Cancel, or dismissing the dialog, clears the question and buys nothing. The
    /// Ultra tier itself is unchanged (monthly price and label).
    func test_theCard_asksForTheUltraPlan_inADialog_andAPickBuysThroughTheFlow() throws {
        let card = try source("Views/SyncSetup/YourPodsCardScreen.swift").filter { !$0.isWhitespace }
        for needle in [".confirmationDialog(Text(UltraOfferCopy.planChoose),isPresented:ultraPlanChoiceIsPresented,titleVisibility:.visible,presenting:flow.ultraPlanChoice){choicein",
                       "ForEach(UltraPlanPicker.order,id:\\.self){planin",
                       "Button(UltraPlanPicker.rowLabel(for:plan,monthlyPrice:choice.monthlyPrice,yearly:choice.yearly)){Task{awaitflow.buyUltra(plan:plan)}}",
                       "Button(\"Cancel\",role:.cancel){flow.cancelUltraPlanChoice()}",
                       "Binding(get:{flow.ultraPlanChoice!=nil},set:{presentedinif!presented{flow.cancelUltraPlanChoice()}})"] {
            XCTAssertTrue(card.contains(needle), "the card must contain \(needle)")
        }
        XCTAssertEqual(card.components(separatedBy: ".confirmationDialog(").count - 1, 1, "one plan question")
    }

    func test_thePlanChooser_isRenderedThroughOneSharedPath_andHandoffsBothPlans() throws {
        let paywall = try source("Views/ProPaywallView.swift")
        XCTAssertTrue(paywall.contains("ScrollView {\n            plans\n        }"),
                      "both targets render the shared plan chooser")
        XCTAssertFalse(paywall.contains("#if os(iOS)"), "the Ultra card and its actions must compile on Mac too")
        let plans = try window(after: "private var plans: some View", in: paywall, lineCount: 12)
        XCTAssertTrue(plans.contains("proCard") && plans.contains("ultraCard"), "the chooser displays both plan cards")
        XCTAssertTrue(plans.contains("secondaryActions"), "the chooser keeps the shared restore and Sync Unlock actions")

        let row = try source("Views/Components/ProNudgeRow.swift")
        XCTAssertFalse(row.contains("#if os(iOS)"), "the plan row and selected-plan handoff are shared")
        XCTAssertTrue(row.contains(".account(pendingPlan == .ultra ? .createForUltra : .createForPro)"))
        XCTAssertTrue(row.contains(".environment(ultraOfferModel)"), "the Mac chooser needs its model injected into the sheet")
        let dismissal = try window(after: "onDoNotAskAgain:", in: row, lineCount: 14)
        XCTAssertTrue(dismissal.contains("settings.proNudgeDismissed = true"), "the shared dismissal sets the Pro flag")
        XCTAssertTrue(dismissal.contains("settings.ultraOfferDismissed = true"), "the shared dismissal sets the Ultra flag")
        XCTAssertFalse(dismissal.contains("#if os(iOS)"), "both dismissal flags are shared across native platforms")
    }

    /// Pro's button on the card is off while the held account's Ultra purchase waits for approval, as well as while a call runs. The
    /// rule is `proButtonDisabled(isWorking:ultraNotice:)`, tested in `YourPodsCardPricingTests`; this pins that Pro's button uses it.
    func test_theProButton_waitsWhileAnUltraPurchaseWaitsForApproval() throws {
        let card = try source("Views/SyncSetup/YourPodsCardScreen.swift")
        let button = try window(after: "Button { Task { await flow.startPro() } }", in: card, lineCount: 5)
        XCTAssertTrue(button.contains(".disabled(Self.proButtonDisabled(isWorking: flow.isWorking, ultraNotice: flow.ultraNotice))"),
                      "Pro's button must wait for an Ultra purchase that waits for approval")
    }

    /// Choosing Pro or Ultra before there is an account opens the account form with the plan remembered; the form says which plan
    /// starts next and offers sign-in, which keeps that plan (`SyncSetupFlow.signIn()`), in both layouts.
    func test_theAccountForm_namesThePlanNext_andOffersSignIn_inBothLayouts() throws {
        let form = try source("Views/SyncSetup/YourPodsAccountForm.swift")
        for needle in ["case .createForPro: SyncSetupCopy.proNext", "case .createForUltra: SyncSetupCopy.ultraNext"] {
            XCTAssertTrue(form.contains(needle), "the form must contain \(needle)")
        }
        let button = try window(after: "private var signInInstead", in: form, lineCount: 4)
        XCTAssertTrue(button.contains("flow.signIn()") && button.contains("SyncChoiceCopy.yourPodsSignIn")
                      && button.contains(".disabled(flow.isWorking)"))
        XCTAssertEqual(form.components(separatedBy: "signInInstead").count - 1, 3, "defined once, drawn once per layout")
        XCTAssertEqual(form.components(separatedBy: "if chosePlan {").count - 1, 2, "both layouts, only for a chosen plan")
    }

    // MARK: - The confirmation after Connect to Sync

    /// The sheet reports where the library went with the connection, and Manage Profiles confirms by it.
    func test_connectToSync_confirmsByWhereTheLibraryWent() throws {
        let section = try source("Views/VaultToSyncSection.swift")
        let entry = try XCTUnwrap(section.range(of: "SyncSetupView(entry: .connectVault("))
        XCTAssertTrue(String(section[entry.lowerBound...].prefix(900)).contains("SyncSetupCopy.connected(placement: placement)"),
                      "the confirmation is chosen by the placement")
        XCTAssertFalse(section.contains("SyncSetupCopy.connected)"), "never the merged confirmation unconditionally")
        let view = try source("Views/SyncSetup/SyncSetupView.swift")
        let complete = try functionBody(startingAt: "func complete(", in: view)
        XCTAssertTrue(complete.contains("onConnected?(flow?.placement ?? .merge)"), "reported with the confirmed connection, once")
        let delivered = try XCTUnwrap(complete.range(of: "try await onFinish(finish)"))
        let connected = try XCTUnwrap(complete.range(of: "onConnected?"))
        XCTAssertLessThan(delivered.lowerBound, connected.lowerBound, "no connected confirmation before successful delivery")
        let copy = try source("Views/SyncSetup/SyncSetupCopy.swift")
        XCTAssertTrue(copy.contains("Connected. Your Vault library stays in Vault Mode."))
    }

    // MARK: - One YourPods account per device

    /// Connect to Sync carries "a YourPods profile is saved" into the flow, as Add Account does, so the choice screen's
    /// YourPods row is the disabled "Already added" one.
    func test_everyPresenterOfConnectVault_passesWhetherAYourPodsProfileIsSaved() throws {
        let cases: [(file: String, lines: Int)] = [("Views/VaultToSyncSection.swift", 2), ("Views/Components/ProNudgeRow.swift", 1)]
        for c in cases {
            let entry = try window(after: ".connectVault(", in: try source(c.file), lineCount: c.lines)
            XCTAssertTrue(entry.contains("hasYourPodsProfile:"), "\(c.file) must pass hasYourPodsProfile to .connectVault")
        }
    }

    // MARK: - Resuming sync

    /// A paused YourPods account that resumes inside its Pro purchase window waits for the session to say pro. The decision
    /// is `ProConfirmation.syncWhenServerConfirmsPro`; this pins that the app's handler reaches it, and that every sync still
    /// goes through `refreshAndSync` with the listener's conflict strategy.
    func test_theResumeHandler_syncsThroughTheConfirmationHelper_andRefreshAndSync() throws {
        let handler = try window(after: "entitlements.onSyncAccessChanged = ", in: try source("YourPodsApp.swift"),
                                 lineCount: 45)
        for needle in ["isFinishingProPurchase(account:", "ProConfirmation.syncWhenServerConfirmsPro(",
                       "currentSyncClient as? YourPodsProClient", "refreshAndSync(", "strategy: settings.syncConflictStrategy"] {
            XCTAssertTrue(handler.contains(needle), "the resume handler must contain \(needle)")
        }
    }

    // MARK: - Dismissal and layout

    /// On the Mac the onboarding cover is a sheet whose own `.interactiveDismissDisabled()` an inner `false` overrides,
    /// and Esc would close onboarding with no ending. The onboarding flow is never dismissed from outside.
    func test_theOnboardingFlow_isNeverInteractivelyDismissed() throws {
        let view = try source("Views/SyncSetup/SyncSetupView.swift")
        let modifier = try window(after: ".interactiveDismissDisabled(", in: view, lineCount: 3)
        XCTAssertTrue(modifier.contains("entry == .onboarding"), "onboarding is always held; the others hold for an account or a call")
    }

    /// At accessibility sizes a row of icon, text and chevron leaves the text a sliver (words broke mid-word at AX5), so
    /// the choice button and the tier card stack their parts, and the icons scale with the text.
    func test_theChoiceButtonAndTheTierCard_changeLayoutAtAccessibilitySizes() throws {
        let choice = try source("Views/SyncSetup/SyncChoiceScreen.swift")
        let button = String(choice[try XCTUnwrap(choice.range(of: "struct SyncChoiceButton")).upperBound...])
        XCTAssertTrue(button.contains("dynamicTypeSize.isAccessibilitySize"), "SyncChoiceButton must branch on accessibility sizes")
        XCTAssertTrue(button.contains("@ScaledMetric(relativeTo: .title2)"), "the icon width scales with its text")
        XCTAssertFalse(button.contains(".frame(width: 32)"), "a literal icon width overflows into the title at AX5")

        let card = try source("Views/SyncSetup/YourPodsCardScreen.swift")
        let tier = String(card[try XCTUnwrap(card.range(of: "struct TierCard")).upperBound...])
        XCTAssertTrue(tier.contains("dynamicTypeSize.isAccessibilitySize"), "TierCard must branch on accessibility sizes")
        XCTAssertTrue(card.contains("@ScaledMetric(relativeTo: .subheadline)"), "the feature icons share one scaled width")
    }
}
