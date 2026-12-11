import XCTest
@testable import YourPods

/// The Ultra-only account's `/auth/session` answer describes that account, never the active sync profile.
/// `applyServerSession` keeps setting `isPro`, the Ultra advisory and the ratings flag and keeps firing the advisory and
/// tier hooks for it, but does not fire `onServerVerdict`, whose receiver (`PlayerManager.recordQueueEntitlement`) forgets the
/// queue's Pro period and claims the single tier-memory slot. With the mode absent every session is applied exactly as before.
@MainActor
final class UltraOnlySessionIsolationTests: XCTestCase {

    private static let ultraAccount = "listener@example.com"
    /// The queue's bookkeeping lives in the standard domain (`PlayerManager` writes it there), so it is cleared around every test.
    private static let standardKeys = [
        "proQueueSyncCompleted", "savedQueue", "savedCurrentItem", "savedCurrentPosition",
        "proQueueVersion", "hasCompletedInitialQueuePull", "proQueueReadGated", "proQueueServerVerdict",
        "proSettingsReadGated", SettingsManager.proTierAccountKey,
        PlayerManager.proQueueSyncServerGuidsKey, PlayerManager.proQueueStateAccountKey,
    ]

    private var suiteName: String?

    override func setUp() async throws {
        try await super.setUp()
        Self.standardKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    override func tearDown() async throws {
        if let suiteName { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        Self.standardKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        try await super.tearDown()
    }

    /// A `/auth/session` answer, decoded from JSON as the client decodes it.
    private func session(email: String, isPro: Bool, ultra: Bool, tier: String) throws -> ProSessionResponse {
        let json = #"{"user": {"id": "u1", "email": "\#(email)", "firebaseUid": "uid-a"}, "accountTier": "\#(tier)", "isPro": \#(isPro), "ultra": \#(ultra)}"#
        return try JSONDecoder().decode(ProSessionResponse.self, from: Data(json.utf8))
    }

    private static func isTheUltraOnlyAccount(_ email: String?) -> Bool {
        EntitlementStore.isSameAccount(email, as: Self.ultraAccount)
    }

    // MARK: - applyServerSession

    func test_applyServerSession_forTheUltraOnlyAccount_firesNoServerVerdict() throws {
        let subscriptions = SubscriptionManager()
        var verdicts: [String?] = [], advisories: [String?] = [], tiers: [String?] = []
        subscriptions.onServerVerdict = { _, account in verdicts.append(account) }
        subscriptions.onUltraAdvisoryChanged = { _, account in advisories.append(account) }
        subscriptions.onAccountTier = { _, _, account in tiers.append(account) }
        subscriptions.isUltraOnlyAccount = { Self.isTheUltraOnlyAccount($0) }

        subscriptions.applyServerSession(try session(email: "Listener@Example.com", isPro: true, ultra: true, tier: "pro"))

        XCTAssertEqual(verdicts, [], "the Ultra-only account's verdict must not reach the active profile's tier memory")
        XCTAssertEqual(advisories, ["Listener@Example.com"], "the Ultra advisory is about the account: it still fires")
        XCTAssertEqual(tiers, ["Listener@Example.com"], "the account tier is that account's lock memory: it still fires")
        XCTAssertTrue(subscriptions.isPro, "about the account: paywalls must not offer Pro")
        XCTAssertTrue(subscriptions.ultraAdvisory)

        subscriptions.applyServerSession(try session(email: "other@example.com", isPro: false, ultra: false, tier: "sync"))

        XCTAssertEqual(verdicts, ["other@example.com"], "any other account: as today")
        XCTAssertEqual(advisories, ["Listener@Example.com", "other@example.com"])
        XCTAssertEqual(tiers, ["Listener@Example.com", "other@example.com"])
        XCTAssertFalse(subscriptions.isPro)
    }

    func test_applyServerSession_accountOnly_firesNoServerVerdict_whateverTheMode() throws {
        let subscriptions = SubscriptionManager()   // `isUltraOnlyAccount` left at its default: no mode
        var verdicts: [String?] = [], advisories: [String?] = [], tiers: [String?] = []
        subscriptions.onServerVerdict = { _, account in verdicts.append(account) }
        subscriptions.onUltraAdvisoryChanged = { _, account in advisories.append(account) }
        subscriptions.onAccountTier = { _, _, account in tiers.append(account) }

        subscriptions.applyServerSession(try session(email: Self.ultraAccount, isPro: true, ultra: true, tier: "pro"),
                                         accountOnly: true)

        XCTAssertEqual(verdicts, [], "an account-only apply (the account sign-in, before the mode is set) must not record a verdict")
        XCTAssertEqual(advisories, [Self.ultraAccount])
        XCTAssertEqual(tiers, [Self.ultraAccount])
        XCTAssertTrue(subscriptions.isPro)
        XCTAssertTrue(subscriptions.ultraAdvisory)
    }

    /// A pin: with the mode absent the session is applied exactly as before this task, all three hooks in today's order.
    func test_applyServerSession_modeAbsent_firesAllThree_inTodaysOrder() throws {
        let subscriptions = SubscriptionManager()
        var order: [String] = []
        subscriptions.onServerVerdict = { isPro, account in
            XCTAssertTrue(isPro)
            XCTAssertEqual(account, Self.ultraAccount)
            order.append("verdict")
        }
        subscriptions.onUltraAdvisoryChanged = { _, _ in order.append("advisory") }
        subscriptions.onAccountTier = { _, _, _ in order.append("tier") }

        subscriptions.applyServerSession(try session(email: Self.ultraAccount, isPro: true, ultra: true, tier: "pro"))

        XCTAssertEqual(order, ["verdict", "advisory", "tier"])
    }

    // MARK: - The session isolation, end to end over the real sinks

    /// A gPodder profile is active, the tier memory and the queue period hold values, and an Ultra-only session answer (Pro, then
    /// lapsed) changes none of them.
    func test_anUltraOnlyVerdict_changesNothingAboutTheActiveProfilesQueuePeriodOrTierMemory() throws {
        let name = "UltraOnlySessionIsolationTests.\(UUID().uuidString)"
        suiteName = name
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let gPodder = ServerProfile(id: "gpodder", name: "Nextcloud", baseUrl: "https://cloud.example.com",
                                    username: "user", profileType: .gpodder)
        let yourPods = ServerProfile(id: "yourpods", name: "YourPods", baseUrl: "https://api.yourpods.app",
                                     username: Self.ultraAccount, profileType: .yourpodsPro)
        defaults.set(try JSONEncoder().encode([gPodder, yourPods]), forKey: "serverProfiles")
        defaults.set(gPodder.id, forKey: "activeProfileId")
        // The gPodder login's tier memory, and a Pro queue period this device remembers.
        defaults.set("user", forKey: SettingsManager.proTierAccountKey)
        defaults.set(true, forKey: SettingsManager.proServerVerdictKey)
        UserDefaults.standard.set(true, forKey: "proQueueSyncCompleted")

        let settings = SettingsManager(defaults: defaults)
        let player = PlayerManager(audioManager: AudioManager())
        player.settingsManager = settings
        let subscriptions = SubscriptionManager()
        // Wired as `YourPodsApp.init` wires it.
        subscriptions.onServerVerdict = { [weak player] isPro, account in
            player?.recordQueueEntitlement(isPro: isPro, account: account)
        }
        subscriptions.isUltraOnlyAccount = { Self.isTheUltraOnlyAccount($0) }
        XCTAssertEqual(settings.activeTierAccount, "user", "precondition: the gPodder profile is active")

        subscriptions.applyServerSession(try session(email: "Listener@Example.com", isPro: true, ultra: true, tier: "pro"))
        subscriptions.applyServerSession(try session(email: "Listener@Example.com", isPro: false, ultra: false, tier: "sync"))

        XCTAssertEqual(defaults.string(forKey: SettingsManager.proTierAccountKey), "user",
                       "the tier memory still belongs to the gPodder login")
        XCTAssertEqual(defaults.object(forKey: SettingsManager.proServerVerdictKey) as? Bool, true,
                       "the gPodder login's verdict is untouched")
        XCTAssertTrue(UserDefaults.standard.bool(forKey: "proQueueSyncCompleted"), "the queue's Pro period is not forgotten")
        XCTAssertEqual(settings.proServerVerdict, true)
        XCTAssertFalse(settings.proSyncWritesBlocked)
        withExtendedLifetime(player) {}
    }
}
