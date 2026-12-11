import XCTest
@testable import YourPods

/// What the listener is told while YourPods serves Ultra only: the note on the Ultra page,
/// the line under a podcast's automatic switch, the Settings section of the account, and the sign-in-again form. Everything here draws
/// only while the mode is in effect. The views are held by the source rules below; their decisions are pure functions tested as tables.
@MainActor
final class UltraOnlyListenerTextTests: XCTestCase {

    // MARK: - Source

    private func source(_ relativePath: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/\(relativePath)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The source with whole-line and trailing comments gone.
    private func code(_ source: String) -> String {
        source.components(separatedBy: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//") else { return nil }
            return line.range(of: " // ").map { String(line[..<$0.lowerBound]) } ?? line
        }.joined(separator: "\n")
    }

    /// The text from `marker` to the first line after it that has the marker's indentation and starts with `}`.
    private func block(after marker: String, in text: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: marker), "\(marker) is in the source")
        let lines = text[start.lowerBound...].components(separatedBy: "\n")
        let first = try XCTUnwrap(text[..<start.lowerBound].components(separatedBy: "\n").last)
        let indent = first.prefix { $0 == " " }.count
        var taken: [String] = []
        for (index, line) in lines.enumerated() {
            taken.append(line)
            if index > 0, line.prefix(while: { $0 == " " }).count == indent, line.trimmingCharacters(in: .whitespaces).hasPrefix("}") {
                break
            }
        }
        return taken.joined(separator: "\n")
    }

    // MARK: - The four texts

    func test_theModesText_isDrawnOnlyForAnUltraOnlyAccount() throws {
        let page = code(try source("Views/Ultra/UltraPageView.swift"))
        let gate = try XCTUnwrap(page.range(of: "if store.servesUltraOnly"), "the page's note is gated on the store serving Ultra only")
        let note = try XCTUnwrap(page.range(of: "UltraChoiceCopy.note(for:"), "the page draws the note for the current sync")
        XCTAssertLessThan(gate.lowerBound, note.lowerBound)
        let gated = try block(after: "if store.servesUltraOnly", in: page)
        XCTAssertTrue(gated.contains("UltraChoiceCopy.note(for:"), "the note sits inside the gate:\n\(gated)")
        XCTAssertTrue(gated.contains("UltraOnlyNote("), "with its Learn more:\n\(gated)")
        XCTAssertTrue(gated.contains("UltraOnlyExplanationSheet("), "Learn more opens the explanation:\n\(gated)")
        // The note is the page's first section, above the title.
        let title = try XCTUnwrap(page.range(of: "titleRow\n"))
        XCTAssertLessThan(gate.lowerBound, title.lowerBound, "the note comes first")

        let follow = code(try source("Views/Ultra/UltraFollowControl.swift"))
        let followGate = try XCTUnwrap(follow.range(of: "store.servesUltraOnly"), "the follow line is gated on the same reading")
        let followNote = try XCTUnwrap(follow.range(of: "UltraChoiceCopy.followNote"))
        XCTAssertLessThan(followGate.lowerBound, followNote.lowerBound)
        XCTAssertTrue(follow.contains(".accessibilityHint(String(localized: UltraChoiceCopy.followNote))"),
                      "the line joins the switch's hint, so VoiceOver hears it with the switch")

        let settings = code(try source("Views/SettingsView.swift"))
        XCTAssertEqual(settings.components(separatedBy: "UltraAccountSettingsSection()").count - 1, 1, "the section is drawn once")
        let offer = try XCTUnwrap(settings.range(of: "UltraOfferRow()"))
        let section = try XCTUnwrap(settings.range(of: "UltraAccountSettingsSection()"))
        XCTAssertLessThan(offer.lowerBound, section.lowerBound, "after the Ultra offer row")
        let between = String(settings[offer.upperBound..<section.lowerBound])
        XCTAssertFalse(between.contains("Section"), "directly after it:\n\(between)")
    }

    /// Settings changes the mode only through the two sheets, each with its own confirmation, so the mode is never set
    /// silently. The section presents them; it calls nothing that sets the mode.
    func test_theSettingsSection_offersUltraOnly_throughTheSheets_never_directly() throws {
        let section = code(try source("Views/Ultra/UltraAccountSettingsSection.swift"))
        for forbidden in [".keep(", ".useForUltraOnly(", "setUltraOnly(", ".moveLibrary("] {
            XCTAssertFalse(section.contains(forbidden), "UltraAccountSettingsSection.swift calls \(forbidden)")
        }
        // The state that offers the mode is drawn now, by the policy, and its row opens one of the two sheets.
        XCTAssertTrue(section.contains("case .offered(let yourPodsIsActive)"), "the section draws the offered state")
        XCTAssertTrue(section.contains("Text(UltraChoiceCopy.useForUltraOnly)"), "its row")
        XCTAssertTrue(section.contains("Text(UltraChoiceCopy.useForUltraOnlyFooter)"), "its footer")
        let open = try block(after: "private func openUseForUltraOnly(", in: section)
        XCTAssertTrue(open.contains(".useForUltraOnly"), "YourPods active: the confirmation sheet:\n\(open)")
        XCTAssertTrue(open.contains(".choice(profileID:"), "YourPods saved, inactive: the choice:\n\(open)")
        XCTAssertTrue(open.contains("choiceProfileID"), "the choice is opened for the coordinator's profile, only where it offers one:\n\(open)")
        XCTAssertTrue(section.contains("UltraModeSheet(profileID: profileID) {"), "the choice opens with the offer's own preselection")
        XCTAssertTrue(section.contains("UltraUseForUltraOnlySheet {"), "the confirmation sheet")

        // Production sets the mode in three files only, and only the confirmation sheet's model asks for Ultra only beside a new sync.
        var setters: [String] = []
        var useForUltraOnly: [String] = []
        for file in try SourceScanning.swiftSources(under: ["YourPods/YourPods", "YourPodsWidgets", "YourPodsWatch",
                                                            "YourPodsComplication", "YourPodsMenuBarKit"]) {
            let masked = String(SourceScanning.masked(file.text))
            let name = (file.path as NSString).lastPathComponent
            if masked.contains("setUltraOnly(") { setters.append(name) }
            if masked.contains(".useForUltraOnly(syncWith:") { useForUltraOnly.append(name) }
        }
        XCTAssertEqual(setters, ["UltraAccountResolver.swift", "UltraModeCoordinator.swift", "UltraOnlyModeDebugHook.swift"])
        XCTAssertEqual(useForUltraOnly, ["UltraModeSheet.swift"])
    }

    // MARK: - The confirmation sheet ("Use YourPods for Ultra only?")

    func test_theBackSheet_showsTheWarning_onlyForAServerWhoseSyncWouldBeLocked() {
        let server = UltraBackTarget(target: .profile(id: "g"), name: "Nextcloud", kind: .server(host: "cloud.example.com"),
                                     needsSyncUnlock: true)
        let gpodderNet = UltraBackTarget(target: .profile(id: "n"), name: "gpodder.net", kind: .server(host: "gpodder.net"),
                                                    needsSyncUnlock: true)
        let savedVault = UltraBackTarget(target: .profile(id: "v"), name: "Vault Mode", kind: .thisDevice, needsSyncUnlock: false)
        let newVault = UltraBackTarget(target: .newVault, name: nil, kind: .thisDevice, needsSyncUnlock: false)
        let rows: [(name: String, target: UltraBackTarget, status: SyncAccessStatus, warns: Bool)] = [
            ("a server, locked", server, .locked, true),
            ("a server, unlocked by the purchase", server, .unlocked, false),
            ("a server, included with the paid app", server, .includedWithPurchase, false),
            ("gpodder.net, locked", gpodderNet, .locked, true),
            ("this device (saved Vault), locked: Vault needs no Sync Unlock", savedVault, .locked, false),
            ("this device (new Vault), locked", newVault, .locked, false),
        ]
        for row in rows {
            XCTAssertEqual(UltraUseForUltraOnlyPolicy.showsWarning(row.target, status: row.status), row.warns, row.name)
        }
    }

    /// The confirmation acknowledges Sync Unlock exactly when the warning was on the screen it confirmed on. Here the warning was not
    /// drawn (Sync Unlock is bought), and the purchase is revoked while the switch waits: the acknowledgement it sent must be false,
    /// so the coordinator refuses inside the switch and nothing changes. An acknowledgement sent as true would lock the listener's
    /// sync without the warning ever being shown.
    func test_theBackSheet_acknowledgesSyncUnlock_onlyWhenItsWarningWasShown() async throws {
        let rig = try CoordinatorRig(test: self, active: .yourPods, saved: [.yourPods, .gPodder])
        rig.wireYourPodsClient()
        rig.accountVerdictUnlocked()
        rig.purchaseSyncUnlock()
        rig.ultraAdvisory = (true, CoordinatorRig.email)
        let model = UltraUseForUltraOnlyModel(coordinator: rig.coordinator, entitlements: rig.entitlements, savedProfiles: { rig.saved })
        let drawn = try XCTUnwrap(model.selected)
        XCTAssertEqual(drawn.target, .profile(id: rig.gPodder.id))
        XCTAssertFalse(model.showsWarning, "precondition: the purchase unlocks the gPodder sync, so no warning is drawn")
        let entitlements = rig.entitlements
        rig.manager.discoveryCoordinator.publicationRequested = { _ in entitlements.record(.syncUnlock(revoked: true)) }
        defer { rig.manager.discoveryCoordinator.publicationRequested = nil }

        await model.confirm(drawn: drawn, drawnWarning: false)

        XCTAssertNil(rig.settings.ultraOnlyProfileID, "the warning was never shown: the mode is not set")
        XCTAssertEqual(rig.settings.activeProfileId, rig.yourPods.id, "and nothing switched")
        XCTAssertNil(model.errorMessage, "not an error: the warning is drawn now")
        XCTAssertFalse(model.isFinished, "the sheet stays")
        XCTAssertTrue(model.showsWarning, "the screen now shows the warning, from the revoked status")
    }

    /// The picked target is gone (its profile was removed elsewhere): the screen draws the first target, and a tap on the old one does
    /// nothing.
    func test_theBackSheet_whenThePickedTargetDisappears_drawsTheFirst_andAnOldTapDoesNothing() async throws {
        let rig = try CoordinatorRig(test: self, active: .yourPods, saved: [.yourPods, .gPodder, .vault])
        rig.wireYourPodsClient()
        rig.purchaseSyncUnlock()
        rig.ultraAdvisory = (true, CoordinatorRig.email)
        var saved = [rig.yourPods, rig.gPodder, rig.vault]
        let model = UltraUseForUltraOnlyModel(coordinator: rig.coordinator, entitlements: rig.entitlements, savedProfiles: { saved })
        model.select(rig.vault.id)
        let picked = try XCTUnwrap(model.selected)
        XCTAssertEqual(picked.target, .profile(id: rig.vault.id), "precondition: the Vault profile is picked")

        saved = [rig.yourPods, rig.gPodder]

        XCTAssertEqual(model.selected?.target, .profile(id: rig.gPodder.id), "the pick is gone: the first target is drawn")
        await model.confirm(drawn: picked, drawnWarning: false)
        XCTAssertNil(rig.settings.ultraOnlyProfileID, "the old tap did nothing")
        XCTAssertEqual(rig.settings.activeProfileId, rig.yourPods.id)
        XCTAssertFalse(model.isFinished)
    }

    func test_theBackSheet_listsOnlyTheTargetsTheCoordinatorAccepts_andOneThisDevice() throws {
        let rig = try CoordinatorRig(test: self, active: .yourPods)
        let rows: [(name: String, saved: [CoordinatorRig.Role], expected: [UltraModeCoordinator.SyncTarget])] = [
            ("a gPodder profile, no Vault: the server, then this device as a new Vault", [.yourPods, .gPodder],
             [.profile(id: rig.gPodder.id), .newVault]),
            ("a saved Vault is listed, and no second one is made", [.yourPods, .gPodder, .vault],
             [.profile(id: rig.gPodder.id), .profile(id: rig.vault.id)]),
            ("a gPodder profile on our own server is excluded (the coordinator refuses it)", [.yourPods, .ownServerGPodder],
             [.newVault]),
            ("a YourPods profile on a server is never a target, blank username or not", [.yourPods, .blankYourPods, .gPodder],
             [.profile(id: rig.gPodder.id), .newVault]),
        ]
        for row in rows {
            let targets = UltraUseForUltraOnlyPolicy.targets(saved: row.saved.map(rig.profile), ultra: rig.yourPods)
            XCTAssertEqual(targets.map(\.target), row.expected, row.name)
        }
        let targets = UltraUseForUltraOnlyPolicy.targets(saved: [rig.yourPods, rig.gPodder, rig.vault], ultra: rig.yourPods)
        XCTAssertEqual(targets.first?.kind, .server(host: CoordinatorWireProtocol.ownHost), "a server is named by its host")
        XCTAssertEqual(targets.first?.name, rig.gPodder.name, "and its name")
        XCTAssertEqual(targets.first?.needsSyncUnlock, true, "a gPodder profile needs Sync Unlock beside an Ultra-only account")
        XCTAssertEqual(targets.last?.kind, .thisDevice)
        XCTAssertEqual(targets.last?.needsSyncUnlock, false, "Vault needs none")
    }

    func test_theBackSheet_aFailure_isShownByItsCase() {
        typealias Failure = UltraModeCoordinator.Failure
        let failed = String(localized: UltraChoiceCopy.moveFailed)
        let rows: [(failure: Failure, expected: String?)] = [
            (.busy, nil),
            (.notNeeded, nil),
            // The warning is drawn now (the status it reads is observed), so the screen says it; no error line beside it.
            (.needsSyncUnlockAcknowledged, nil),
            (.stopped, failed),
            (.profileNotFound, failed),
            (.refused(.activeSyncIsOnTheSameServer), failed),
            (.syncLocked, failed),
            (.signInAgain, String(localized: UltraChoiceCopy.signInAgain)),
            (.wrongPassword, String(localized: UltraChoiceCopy.wrongPassword)),
        ]
        for row in rows {
            XCTAssertEqual(UltraUseForUltraOnlyModel.screenLine(for: row.failure), row.expected, "\(row.failure)")
        }
    }

    func test_theBackSheet_confirmsWhatWasDrawn_withTheAcknowledgementItShowed() async throws {
        // YourPods active, a gPodder profile saved, no Sync Unlock: beside an Ultra-only account its sync would be locked.
        let rig = try CoordinatorRig(test: self, active: .yourPods, saved: [.yourPods, .gPodder])
        rig.wireYourPodsClient()
        rig.ultraAdvisory = (true, CoordinatorRig.email)
        let model = UltraUseForUltraOnlyModel(coordinator: rig.coordinator, entitlements: rig.entitlements, savedProfiles: { rig.saved })
        let drawn = try XCTUnwrap(model.selected)
        XCTAssertEqual(drawn.target, .profile(id: rig.gPodder.id), "the first target is picked")
        XCTAssertTrue(model.showsWarning, "precondition: the warning is on screen")

        // A tap on a screen that no longer matches does nothing.
        await model.confirm(drawn: drawn, drawnWarning: false)
        XCTAssertNil(rig.settings.ultraOnlyProfileID, "stale: nothing was done")
        XCTAssertEqual(rig.settings.activeProfileId, rig.yourPods.id)
        XCTAssertFalse(model.isFinished)

        await model.confirm(drawn: drawn, drawnWarning: true)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.isFinished)
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id, "the gPodder profile syncs")
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id, "and YourPods is used for Ultra only")
    }

    func test_theBackSheet_keepsItsVoiceOverPromises() throws {
        let sheet = code(try source("Views/Ultra/UltraModeSheet.swift"))
        let view = try block(after: "struct UltraUseForUltraOnlySheet", in: sheet)
        XCTAssertTrue(view.contains("Text(UltraChoiceCopy.backTitle)"), view)
        XCTAssertTrue(view.contains("} label: {\n                    Text(UltraChoiceCopy.backSyncWith)"), "the picker is labelled Sync with:\n\(view)")
        XCTAssertTrue(view.contains(".accessibilityHint(String(localized: UltraChoiceCopy.backBody(host: host)))"),
                      "the confirm button's hint is the whole body:\n\(view)")
        XCTAssertTrue(view.contains("AccessibilityNotification.Announcement("), "the warning is announced when it appears:\n\(view)")
        XCTAssertTrue(view.contains("Text(UltraChoiceCopy.backConfirm)"), view)
        XCTAssertTrue(view.contains("Text(UltraChoiceCopy.unlockSync)"), view)
        XCTAssertTrue(view.contains("SyncSetupErrorLine("), "a failure is announced by the shared line:\n\(view)")
        XCTAssertTrue(view.contains(".syncUnlockSheet(isPresented:"), view)
        XCTAssertTrue(view.contains(".interactiveDismissDisabled("), view)
    }

    // MARK: - The plan screen

    func test_thePlanRow_offersTheChoice_onlyToASavedInactiveAccountWithTheModeAbsent() throws {
        let row = code(try source("Views/Components/ProNudgeRow.swift"))
        let read = try XCTUnwrap(row.range(of: "let choiceProfileID = playerManager.ultraMode?.choiceProfileID"),
                                 "the row reads the coordinator's answer (the rule without the Ultra requirement)")
        let gate = try XCTUnwrap(row.range(of: "if showsRow {"))
        XCTAssertLessThan(read.lowerBound, gate.lowerBound, "in body, so the sheet is refreshed by it")
        XCTAssertTrue(row.contains("offersChoice: choiceProfileID != nil"), "the plan screen offers the choice from it")
        XCTAssertFalse(row.contains("settingsState"), "not from the Settings state, which requires Ultra")
        XCTAssertTrue(row.contains("onSignInAgain: openSignInAfterPlanScreen"), "the card's sign-in opens the existing form")
        // One sheet at a time: the plan screen closes, then its onDismiss opens what was asked for.
        XCTAssertTrue(row.contains(".sheet(isPresented: $showPaywall, onDismiss: openAfterPlanScreen)"))
        let after = try block(after: "private func openAfterPlanScreen()", in: row)
        XCTAssertTrue(after.contains("modeSheet = .choice(profileID:"), after)
        XCTAssertTrue(after.contains("modeSheet = .signIn("), after)
        XCTAssertTrue(after.contains("openAccountIfAsked()"), after)
        XCTAssertTrue(row.contains(".sheet(item: $modeSheet, onDismiss: afterModeSheet)"))
        XCTAssertTrue(row.contains("UltraModeSheet(profileID: profileID) { modeSheet = nil }"))
        XCTAssertTrue(row.contains("UltraSignInAgainSheet(model: model) { modeSheet = nil }"))
        // After a choice made from here, the plan screen comes back.
        let back = try block(after: "private func afterModeSheet()", in: row)
        XCTAssertTrue(back.contains("Self.reopensPlanScreen("), back)
        XCTAssertTrue(back.contains("showPaywall = true"), back)
        // The row stays while any of these is open or about to open.
        let showsRow = try block(after: "private var showsRow: Bool {", in: row)
        for flag in ["choiceAfterPaywall != nil", "signInAfterPaywall", "modeSheet != nil", "choiceOpenFor != nil"] {
            XCTAssertTrue(showsRow.contains(flag), "showsRow holds for \(flag):\n\(showsRow)")
        }
    }

    func test_servesUltraOnly_isTheInverseOfRecordsTierVerdict() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "UltraOnlyListenerTextTests.\(UUID().uuidString)"))
        let settings = SettingsManager(defaults: defaults)
        func store(_ recordsTierVerdict: (() -> Bool)?) -> UltraStore {
            let scheduler = UltraRefreshScheduler(sleep: { _ in throw CancellationError() })
            if let recordsTierVerdict {
                return UltraStore(api: { nil }, library: { [] }, isConnected: { true }, settingsManager: settings,
                                  subscriptionManager: SubscriptionManager(), scheduler: scheduler, defaults: defaults,
                                  recordsTierVerdict: recordsTierVerdict)
            }
            return UltraStore(api: { nil }, library: { [] }, isConnected: { true }, settingsManager: settings,
                              subscriptionManager: SubscriptionManager(), scheduler: scheduler, defaults: defaults)
        }
        XCTAssertTrue(store({ false }).servesUltraOnly, "an account whose tier is not recorded is the Ultra-only account")
        XCTAssertFalse(store({ true }).servesUltraOnly)
        XCTAssertFalse(store(nil).servesUltraOnly, "the default is today's behaviour")
    }

    func test_theSignInForm_callsTheCoordinator_andNothingElse() throws {
        let sheet = try source("Views/Ultra/UltraModeSheet.swift")
        XCTAssertEqual(sheet.components(separatedBy: ".signInAgain(password:").count - 1, 1, "one call, in the form's model")
        for forbidden in ["auth", "Auth", "Firebase", "createUser(", ".signIn(email:"] {
            XCTAssertFalse(sheet.contains(forbidden), "UltraModeSheet.swift names \(forbidden)")
        }
        XCTAssertTrue(sheet.contains("struct UltraSignInAgainForm"), "the form lives beside the sheet")
        let form = try block(after: "struct UltraSignInAgainForm", in: sheet)
        XCTAssertTrue(form.contains("SecureField(\"Password\""), "a secure field named Password:\n\(form)")
        XCTAssertTrue(form.contains("Text(\"Sign In\")"), "and Sign In:\n\(form)")
        XCTAssertTrue(form.contains("SyncSetupErrorLine("), "the failure goes through the shared line, which announces it:\n\(form)")
        XCTAssertTrue(form.contains("Text(UltraChoiceCopy.signInAgainTitle)"), form)
        XCTAssertTrue(form.contains(".accessibilityAddTraits(.isHeader)"), "the title is a header:\n\(form)")
        XCTAssertFalse(code(sheet).contains("localizedDescription)"), "a failure is never shown by its description")
    }

    // MARK: - The note

    func test_theNote_namesTheListenersServer_orThisDevice() {
        let rows: [(sync: UltraChoiceOffer.CurrentSync, device: SyncChoiceDevice, expected: String)] = [
            (.server(host: "cloud.example.com"), .iPhone, "Ultra only: your library stays with cloud.example.com."),
            (.server(host: "cloud.example.com"), .mac, "Ultra only: your library stays with cloud.example.com."),
            (.vault, .iPhone, "Ultra only: your library stays on this iPhone."),
            (.vault, .iPad, "Ultra only: your library stays on this iPad."),
            (.vault, .mac, "Ultra only: your library stays on this Mac."),
        ]
        for row in rows {
            XCTAssertEqual(String(localized: UltraChoiceCopy.note(for: row.sync, device: row.device)), row.expected, "\(row)")
        }
    }

    func test_theNoteAndLearnMore_areTwoElements_andLearnMoreNamesWhatItOpens() throws {
        let section = code(try source("Views/Ultra/UltraAccountSettingsSection.swift"))
        let note = try block(after: "struct UltraOnlyNote", in: section)
        XCTAssertTrue(note.contains("Text(UltraChoiceCopy.noteLearnMore)"), note)
        XCTAssertTrue(note.contains(".accessibilityLabel(String(localized: UltraChoiceCopy.noteLearnMoreAccessibility))"), note)
        XCTAssertFalse(note.contains(".accessibilityElement(children: .combine)"), "the note and the button stay two elements:\n\(note)")
    }

    // MARK: - The Settings section

    func test_theSection_drawsWhatIsLive_elseWhatItDrewWhileASheetIsUp_elseNothing() {
        typealias Values = UltraAccountSectionValues
        let server = UltraChoiceOffer.CurrentSync.server(host: "cloud.example.com")
        let live = Values(email: "a@example.com", kind: .ultraOnly(needsSignIn: false, currentSync: server))
        let signedOut = Values(email: "a@example.com", kind: .ultraOnly(needsSignIn: true, currentSync: server))
        let offeredInactive = Values(email: "a@example.com", kind: .offered(yourPodsIsActive: false))
        let offeredActive = Values(email: "a@example.com", kind: .offered(yourPodsIsActive: true))
        let rows: [(name: String, live: UltraAccountSettingsState?, last: Values?, sheet: Bool, expected: Values?)] = [
            ("no coordinator", nil, nil, false, nil),
            ("hidden", .hidden, nil, false, nil),
            ("the state that offers the mode, YourPods inactive", .canUseForUltraOnly(email: "a@example.com", yourPodsIsActive: false),
             nil, false, offeredInactive),
            ("the state that offers the mode, YourPods active", .canUseForUltraOnly(email: "a@example.com", yourPodsIsActive: true),
             nil, false, offeredActive),
            ("the mode, signed in", .ultraOnly(email: "a@example.com", needsSignIn: false, currentSync: server), nil, false, live),
            ("the mode, signed out", .ultraOnly(email: "a@example.com", needsSignIn: true, currentSync: server), nil, false, signedOut),
            ("live wins over what was drawn, in the same shape", .ultraOnly(email: "a@example.com", needsSignIn: false, currentSync: server),
             signedOut, true, live),
            ("a move cleared the mode under its own sheet: the section stays", .hidden, live, true, live),
            ("a move cleared the mode and offers it back: the section keeps its shape", .canUseForUltraOnly(email: "a@example.com", yourPodsIsActive: true),
             live, true, live),
            ("a keep set the mode under the choice: the section keeps its shape", .ultraOnly(email: "a@example.com", needsSignIn: false, currentSync: server),
             offeredInactive, true, offeredInactive),
            ("a move made YourPods active under the choice: still the offered shape, live", .canUseForUltraOnly(email: "a@example.com", yourPodsIsActive: true),
             offeredInactive, true, offeredActive),
            ("the confirmation set the mode under itself: the section keeps its shape", .ultraOnly(email: "a@example.com", needsSignIn: false, currentSync: server),
             offeredActive, true, offeredActive),
            ("the sheet is gone: the new shape", .ultraOnly(email: "a@example.com", needsSignIn: false, currentSync: server),
             offeredActive, false, live),
            ("the sheet is gone: nothing", .hidden, live, false, nil),
            ("a sheet with nothing drawn before: nothing", .hidden, nil, true, nil),
        ]
        for row in rows {
            XCTAssertEqual(UltraAccountSectionPolicy.values(live: row.live, lastDrawn: row.last, sheetPresented: row.sheet), row.expected,
                           row.name)
        }
    }

    /// With no active profile the policy still offers a saved, inactive account (`canUseForUltraOnly(yourPodsIsActive: false)`), but the
    /// coordinator has no choice to open for it: the section draws nothing for it rather than a row whose tap does nothing.
    func test_theSection_drawsNoOfferedRow_whenNoChoiceCanBeOpened() throws {
        let inactive = UltraAccountSettingsState.canUseForUltraOnly(email: "a@example.com", yourPodsIsActive: false)
        let active = UltraAccountSettingsState.canUseForUltraOnly(email: "a@example.com", yourPodsIsActive: true)
        let mode = UltraAccountSettingsState.ultraOnly(email: "a@example.com", needsSignIn: false, currentSync: .vault)
        let rows: [(name: String, state: UltraAccountSettingsState?, choice: String?, expected: UltraAccountSettingsState?)] = [
            ("inactive, a choice to open", inactive, "y", inactive),
            ("inactive, no choice to open (no active profile)", inactive, nil, .hidden),
            ("YourPods active needs no choice", active, nil, active),
            ("the mode in effect", mode, nil, mode),
            ("hidden", .hidden, nil, .hidden),
            ("no coordinator", nil, nil, nil),
        ]
        for row in rows {
            XCTAssertEqual(UltraAccountSectionPolicy.drawable(row.state, choiceProfileID: row.choice), row.expected, row.name)
        }
        let section = code(try source("Views/Ultra/UltraAccountSettingsSection.swift"))
        XCTAssertTrue(section.contains("UltraAccountSectionPolicy.drawable(coordinator?.settingsState, choiceProfileID: coordinator?.choiceProfileID)"),
                      "the section draws from that rule")
    }

    func test_theSection_drawsItsRows_andHangsEverySheetOnTheAccountRow() throws {
        let section = code(try source("Views/Ultra/UltraAccountSettingsSection.swift"))
        XCTAssertTrue(section.contains("UltraAccountSectionPolicy.values("), "the section draws by the keep-alive rule")
        XCTAssertTrue(section.contains("coordinator?.settingsState"), "from the coordinator's state")
        // The account row: email and status, one element.
        let account = try block(after: "private func accountRow(", in: section)
        XCTAssertTrue(account.contains("Text(UltraChoiceCopy.status)"), account)
        XCTAssertTrue(account.contains(".accessibilityElement(children: .combine)"), account)
        XCTAssertTrue(account.contains(".sheet(item:"), "every sheet hangs on the always-drawn row:\n\(account)")
        XCTAssertEqual(section.components(separatedBy: ".sheet(").count - 1, 1, "and nowhere else")
        // Every presentation remembers what was drawn first, so the section never depends on an `onChange` having fired.
        XCTAssertFalse(section.contains("sheet = ."), "sheets are presented through present(_:drawn:) only")
        let present = try block(after: "private func present(", in: section)
        XCTAssertTrue(present.contains("lastDrawn = values"), present)
        // The sign-in row only while a sign-in is needed.
        let signIn = try block(after: "if needsSignIn", in: section)
        XCTAssertTrue(signIn.contains("Text(UltraChoiceCopy.signInAgain)"), signIn)
        // Move opens the choice with Move picked; a Mac sheet inherits nothing, so the two managers it reads are handed to it.
        XCTAssertTrue(section.contains("Text(UltraChoiceCopy.accountMove)"))
        XCTAssertTrue(section.contains("UltraModeSheet(profileID:"))
        XCTAssertTrue(section.contains("initialSelection: .move"))
        XCTAssertTrue(section.contains(".environment(playerManager)"))
        XCTAssertTrue(section.contains(".environment(entitlements)"))
        XCTAssertTrue(section.contains("settings.ultraOnlyProfileID"), "the mode's profile is the sheet's")
        // The header and the footer.
        XCTAssertTrue(section.contains("Text(UltraChoiceCopy.accountHeader)"))
        XCTAssertTrue(section.contains("UltraChoiceCopy.note(for:"))
        XCTAssertTrue(section.contains("UltraSignInAgainForm("))
        XCTAssertFalse(section.contains("#if os(iOS)"), "the file compiles into the Mac app")
    }

    // MARK: - The sign-in form's model

    func test_aSignInFailure_isShownByItsCase_neverByItsDescription() {
        typealias Failure = UltraModeCoordinator.Failure
        let rows: [(failure: Failure, expected: UltraSignInAgainModel.Outcome)] = [
            (.wrongPassword, .wrongPassword),
            // Already signed in as the account (another screen did it): the form's job is done.
            (.notNeeded, .signedIn),
            // Not the listener's error, or not the password's: nothing is said, and the form stays.
            (.busy, .nothing),
            (.stopped, .nothing),
            (.signInAgain, .nothing),
            (.profileNotFound, .nothing),
            (.syncLocked, .nothing),
            (.needsSyncUnlockAcknowledged, .nothing),
            (.refused(.activeSyncIsOnTheSameServer), .nothing),
            (.upload(.uploadFailed("x")), .nothing),
        ]
        for row in rows {
            XCTAssertEqual(UltraSignInAgainModel.outcome(for: row.failure), row.expected, "\(row.failure)")
        }
    }

    func test_theForm_withTheWrongPassword_saysSo_andStays() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        rig.signedIn = nil
        var signedIn = 0
        let model = UltraSignInAgainModel(coordinator: rig.coordinator, onSignedIn: { signedIn += 1 })
        XCTAssertEqual(model.email?.lowercased(), CoordinatorRig.email, "the form names the account it signs in")
        model.password = "wrong"

        await model.submit()

        XCTAssertEqual(model.errorMessage, String(localized: UltraChoiceCopy.wrongPassword))
        XCTAssertEqual(signedIn, 0)
        XCTAssertFalse(model.isWorking)
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id, "the mode is untouched")
    }

    func test_theForm_withTheRightPassword_signsIn_andHandsBack() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        rig.signedIn = nil
        rig.auth.onSignedIn = { [unowned rig] email in rig.signedIn = email }
        var signedIn = 0
        let model = UltraSignInAgainModel(coordinator: rig.coordinator, onSignedIn: { signedIn += 1 })
        model.password = "wrong"
        await model.submit()
        XCTAssertNotNil(model.errorMessage, "precondition: a first try failed")
        model.password = "right-password"

        await model.submit()

        XCTAssertEqual(rig.auth.signInCalls, [CoordinatorRig.email, CoordinatorRig.email])
        XCTAssertEqual(signedIn, 1, "the host is told once")
        XCTAssertNil(model.errorMessage, "the new try cleared the line")
        XCTAssertEqual(model.password, "", "the password is not kept")
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id, "nothing else changed")
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id)
    }

    func test_theForm_withNoPassword_sendsNothing() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        rig.signedIn = nil
        let model = UltraSignInAgainModel(coordinator: rig.coordinator, onSignedIn: {})

        await model.submit()

        XCTAssertEqual(rig.auth.signInCalls, [])
        XCTAssertNil(model.errorMessage)
    }
}
