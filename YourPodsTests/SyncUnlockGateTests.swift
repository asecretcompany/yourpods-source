import XCTest
@testable import YourPods

@MainActor
final class SyncUnlockGateTests: XCTestCase {

    private func store(unlocked: Bool) throws -> (EntitlementStore, String) {
        let suite = "test.gate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .appStore)
        if unlocked { store.record(.syncUnlock()) }
        return (store, suite)
    }

    func test_needsUnlock_table() throws {
        let vault = ServerProfile(name: "Vault Mode")
        let nc = ServerProfile(name: "NC", baseUrl: "https://nc.example.com", username: "u", deviceId: "d", profileType: .gpodder)
        let gnet = ServerProfile(name: "g", baseUrl: "https://gpodder.net", username: "u", deviceId: "d", profileType: .gpodderNet)
        let pro = ServerProfile(name: "me", baseUrl: "https://sync.yourpods.app", username: "me@example.com",
                                deviceId: "yourpodssync", profileType: .yourpodsPro, proProfileName: "yourpodssync")
        let cases: [(profile: ServerProfile, unlocked: Bool, needs: Bool)] = [
            (vault, false, false), (nc, false, true), (gnet, false, true), (pro, false, false),
            (nc, true, false), (gnet, true, false),
        ]
        for c in cases {
            let (s, suite) = try store(unlocked: c.unlocked)
            defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            XCTAssertEqual(SyncUnlockGate.needsUnlock(for: c.profile, entitlements: s), c.needs,
                           "\(c.profile.profileType) unlocked=\(c.unlocked) local=\(c.profile.isLocal)")
        }
    }

    // MARK: - The profile that takes over when the active one is deleted

    /// A locked device never activates a profile that needs the unlock, and never keeps an id that names
    /// the deleted profile. EDGE: every remaining profile locked, and no profiles at all.
    func test_nextActiveProfile_table() throws {
        let vault = ServerProfile(name: "Vault Mode")
        let nc = ServerProfile(name: "NC", baseUrl: "https://nc.example.com", username: "u", deviceId: "d", profileType: .gpodder)
        let gnet = ServerProfile(name: "g", baseUrl: "https://gpodder.net", username: "u", deviceId: "d", profileType: .gpodderNet)
        let pro = ServerProfile(name: "me", baseUrl: "https://sync.yourpods.app", username: "me@example.com",
                                deviceId: "yourpodssync", profileType: .yourpodsPro, proProfileName: "yourpodssync")
        let cases: [(remaining: [ServerProfile], unlocked: Bool, expected: ServerProfile?, label: String)] = [
            ([nc, vault], false, vault, "locked: skips the locked gPodder profile for Vault"),
            ([nc, gnet], false, nil, "EDGE: locked, every remaining profile needs the unlock"),
            ([pro, nc], false, pro, "locked: a YourPods profile is decided by the server, so it qualifies"),
            ([nc], true, nc, "unlocked: the gPodder profile qualifies"),
            ([], false, nil, "EDGE: no profiles left"),
        ]
        for c in cases {
            let (s, suite) = try store(unlocked: c.unlocked)
            defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
            XCTAssertEqual(SyncUnlockGate.nextActiveProfile(from: c.remaining, entitlements: s)?.id, c.expected?.id, c.label)
        }
    }

    /// In an App Store build Buy appears only after a verified "not a buyer"; a failed check
    /// shows Try Again and Restore.
    func test_phaseAfterCheck_table() {
        let cases: [(outcome: PurchaseCheckOutcome, channel: BuildChannel, price: String?, expected: SyncUnlockSheet.Phase)] = [
            (.unknown, .appStore, "$0.50", .checkFailed),
            (.notABuyer, .appStore, "$0.50", .offer),
            (.notABuyer, .appStore, nil, .unavailable),
            (.notApplicable, .testFlight, "$0.50", .offer),
            (.preFreeBuyer, .appStore, "$0.50", .unlocked),
        ]
        for c in cases {
            XCTAssertEqual(SyncUnlockSheet.phase(after: c.outcome, channel: c.channel, price: c.price), c.expected,
                           "\(c.outcome) \(c.channel) \(String(describing: c.price))")
        }
    }

    // MARK: - The Buy rule at the edges

    /// EDGE: an unverified App Store check never reaches Buy, in any channel and with any price (the
    /// global constraint "a failed check never shows Buy in an App Store build").
    func test_phaseAfterCheck_EDGE_aFailedCheckNeverOffersBuy() {
        for channel in BuildChannel.allCases {
            for price in [nil, "$0.50"] as [String?] {
                XCTAssertEqual(SyncUnlockSheet.phase(after: .unknown, channel: channel, price: price), .checkFailed,
                               "\(channel) price=\(String(describing: price))")
            }
        }
    }

    // MARK: - VoiceOver and restore

    /// Each announced phase says its own message (the keys the sheet's `Text`s use), so VoiceOver and the screen agree.
    func test_announcement_table() {
        let cases: [(phase: SyncUnlockSheet.Phase, message: String?)] = [
            (.checking, nil), (.offer, nil), (.working, nil),
            (.checkFailed, "We couldn't check your App Store purchase. Try again, or restore your purchases."),
            (.waitingForApproval, "Waiting for approval. Sync unlocks as soon as the purchase is approved."),
            (.unavailable, "The Sync Unlock isn't available right now. Try again later."),
            (.failed, "The purchase didn't go through."),
            (.unlocked, "Sync unlocked"),
        ]
        for c in cases {
            XCTAssertEqual(SyncUnlockSheet.announcement(for: c.phase),
                           c.message.map { String(localized: String.LocalizationValue($0)) }, "\(c.phase)")
        }
    }

    /// A restore that found nothing speaks ONE message: the phase's own message (if it has one), then the note.
    /// Two announcements in a row would let the second cut the first off.
    func test_restoreAnnouncement_table() {
        let note = String(localized: SyncUnlockCopy.nothingToRestore)
        let cases: [(phase: SyncUnlockSheet.Phase, expected: String)] = [
            (.offer, note),                                                                 // no message of its own: the note alone
            (.unavailable, "\(SyncUnlockSheet.announcement(for: .unavailable) ?? "<missing>") \(note)"),
        ]
        for c in cases {
            XCTAssertEqual(SyncUnlockSheet.restoreAnnouncement(phase: c.phase), c.expected, "\(c.phase)")
        }
        XCTAssertNotNil(SyncUnlockSheet.announcement(for: .unavailable), "positive control: .unavailable has a message of its own")
    }

    /// The success message must survive the sheet's own dismissal, which is a screen change.
    func test_successAnnouncement_isHighPriority() {
        let message = SyncUnlockSheet.highPriorityAnnouncement("Sync unlocked")
        XCTAssertEqual(String(message.characters), "Sync unlocked")
        XCTAssertEqual(message.accessibilitySpeechAnnouncementPriority, .high)
    }

    /// Every success path ends in `finish()`, so it is where "Sync unlocked" is spoken (once, at high priority, before
    /// the dismissal). The phase observer skips `.unlocked` (the pre-free-buyer path reaches both) and stays silent
    /// while a restore's single combined message is the one being spoken.
    func test_theSheet_announcesSuccessInFinish_andTheObserverDoesNotRepeatIt() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/SyncUnlock/SyncUnlockSheet.swift")
        let source = try String(contentsOf: url, encoding: .utf8)

        let finishStart = try XCTUnwrap(source.range(of: "private func finish() {"), "positive control: finish() exists")
        let finishTail = source[finishStart.upperBound...]
        let finishBody = String(finishTail[..<(try XCTUnwrap(finishTail.range(of: "\n    }\n")).lowerBound)])
        let posts = try XCTUnwrap(finishBody.range(of: "highPriorityAnnouncement("), "finish() speaks the success message")
        let dismisses = try XCTUnwrap(finishBody.range(of: "dismiss()"))
        XCTAssertLessThan(posts.lowerBound, dismisses.lowerBound, "spoken before the dismissal's screen change")
        XCTAssertTrue(finishBody.contains("announcement(for: .unlocked)"), "the message is the table's .unlocked row")

        let observerStart = try XCTUnwrap(source.range(of: ".onChange(of: phase) { _, newPhase in"))
        let observerTail = source[observerStart.upperBound...]
        let observer = String(observerTail[..<(try XCTUnwrap(observerTail.range(of: "\n        }\n")).lowerBound)])
        XCTAssertTrue(observer.contains("newPhase != .unlocked"), "finish() already spoke it")
        XCTAssertTrue(observer.contains("!restoreFoundNothing"), "restore() speaks one combined message")

        let restoreStart = try XCTUnwrap(source.range(of: "private func restore() async {"))
        let restoreTail = source[restoreStart.upperBound...]
        let restore = String(restoreTail[..<(try XCTUnwrap(restoreTail.range(of: "\n    }\n")).lowerBound)])
        XCTAssertTrue(restore.contains("Self.restoreAnnouncement(phase: phase)"), "restore() speaks the combined message")
        XCTAssertFalse(restore.contains("String(localized: SyncUnlockCopy.nothingToRestore)"),
                       "restore() no longer speaks the note on its own")
    }

    func test_restoreFoundNothing_table() {
        let cases: [(outcome: PurchaseCheckOutcome, unlocked: Bool, nothing: Bool)] = [
            (.notABuyer, false, true),
            (.notApplicable, false, true),
            (.unknown, false, false),        // EDGE: a failed check is not "nothing found"; the sheet says it failed
            (.preFreeBuyer, false, false),
            (.notABuyer, true, false),       // the restore unlocked it
        ]
        for c in cases {
            XCTAssertEqual(SyncUnlockSheet.restoreFoundNothing(outcome: c.outcome, unlocked: c.unlocked), c.nothing,
                           "\(c.outcome) unlocked=\(c.unlocked)")
        }
    }

    /// The sheet runs the App Store check through the store's channel wrapper, as the onboarding screens do, so
    /// TestFlight and Xcode builds never ask Apple. A direct call would put a second copy of the
    /// channel switch in the sheet.
    func test_theSheet_runsTheAppStoreCheckThroughTheChannelWrapper() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/SyncUnlock/SyncUnlockSheet.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        func count(_ needle: String) -> Int { source.components(separatedBy: needle).count - 1 }

        XCTAssertEqual(count("checkAppStorePurchaseInStoreBuild()"), 1, "the sheet asks through the wrapper, once")
        XCTAssertEqual(count("checkAppStorePurchase()"), 0, "the sheet never calls the unwrapped check")
        XCTAssertEqual(count("entitlements.channel {"), 0, "the sheet no longer switches on the channel itself")
    }

    /// The pure tables above are only worth something if the body uses them: the announcement is posted on a phase
    /// change, both spinners carry words, `.unavailable` offers Restore Purchases and the restore note is shown.
    func test_theSheetBody_wiresTheAnnouncement_theSpinnerLabels_andTheRestoreNote() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/SyncUnlock/SyncUnlockSheet.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        func count(_ needle: String) -> Int { source.components(separatedBy: needle).count - 1 }

        XCTAssertEqual(count(".onChange(of: phase)"), 1, "a phase change is announced")
        XCTAssertEqual(count("Self.announcement(for: newPhase)"), 1, "the announcement comes from the pure table")
        XCTAssertEqual(count("ProgressView()"), 0, "a bare spinner says nothing to VoiceOver")
        XCTAssertEqual(count("ProgressView { Text(SyncUnlockCopy.working) }"), 1)
        XCTAssertEqual(count("ProgressView(\"Sync unlocked\")"), 1)
        XCTAssertEqual(count("Text(SyncUnlockCopy.nothingToRestore)"), 1, "the note under the buttons")
        XCTAssertEqual(count("String(localized: SyncUnlockCopy.nothingToRestore)"), 1, "spoken only through restoreAnnouncement")

        let unavailable = try XCTUnwrap(source.range(of: "case .unavailable:\n            Text("), "positive control: the actions case")
        let tail = source[unavailable.lowerBound...]
        let caseBody = try XCTUnwrap(tail.range(of: "case .failed:")).lowerBound
        XCTAssertTrue(tail[..<caseBody].contains("restoreButton"),
                      "someone who bought it on another device can restore from the unavailable state")
    }

    /// Every way the active profile can be removed (the swipe delete and Edit Profile's Delete Profile, Delete My
    /// Account and the Change Password completion) picks its successor through `SyncUnlockGate.nextActiveProfile` and
    /// wires it through `activateProfile` (or runs as Vault), in ONE helper. Re-pointing `activeProfileId` at
    /// `profiles.first` without wiring it left the removed profile's client syncing a Vault library (views-other-5).
    func test_everyProfileRemovalPath_repairsTheActiveProfileThroughOneHelper() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views/ProfileSelectionView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        func count(_ needle: String) -> Int { source.components(separatedBy: needle).count - 1 }

        XCTAssertEqual(count("if let first = profiles.first {"), 0,
                       "a removal path re-points the active profile at the first profile without activating it")
        XCTAssertEqual(count("private func removeProfiles("), 1, "positive control: the shared retirement/publication helper exists")
        XCTAssertEqual(count("SyncUnlockGate.nextActiveProfile("), 1, "one place chooses the successor")
        XCTAssertEqual(count("try await removeProfiles("), 3,
                       "the swipe delete, its confirmation for the Ultra-only profile and Edit Profile's callback all await it")
        XCTAssertEqual(count("try await onRemove(profile.id,"), 3,
                       "Delete Profile, Delete My Account and Change Password await the shared removal")
    }

    // MARK: - The sheet's copy

    /// The sheet says where sync goes (YourPods on other devices, a gPodder or Nextcloud server, the
    /// web player with Pro) and that it is one purchase for good. The web player is Pro, so
    /// the sentence names Pro beside it rather than letting the unlock sound like it grants the web.
    func test_sheetBody_namesWhereSyncGoes_andPutsTheWebPlayerUnderPro() throws {
        var resource = SyncUnlockCopy.body
        resource.locale = Locale(identifier: "en")
        let body = String(localized: resource)
        for needle in ["subscriptions and listen positions", "YourPods on your other devices", "Nextcloud", "gPodder",
                       "web player if you have YourPods Pro", "One-time purchase", "for life"] {
            XCTAssertTrue(body.contains(needle), "the sheet says \(needle.debugDescription): \(body)")
        }
        XCTAssertFalse(body.contains("One payment, no subscription"), "the old body is gone")

        let url = LocalizationCatalogFixture.repositoryRoot.appendingPathComponent("YourPods/YourPods/Localizable.xcstrings")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try XCTUnwrap(json["strings"] as? [String: Any])
        let entry = try XCTUnwrap(strings[resource.key] as? [String: Any], "\(resource.key) is in the catalog")
        let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any])
        for language in ["en", "de", "es", "fr", "it", "nl"] {
            XCTAssertNotNil(localizations[language], "\(resource.key) has \(language)")
        }
    }
}
