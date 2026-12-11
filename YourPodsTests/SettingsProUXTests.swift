import XCTest
@testable import YourPods

/// Verifies the Settings Account section header adapts to the active profile
/// type and Pro status, and that the Pro nudge is hidden for Pro users.
///
/// Table-driven: each case defines (profileType, isPro) → expected (title, icon).
final class SettingsProUXTests: XCTestCase {

    // MARK: - Account Header

    /// Table-driven: (profileType, isLocal, isPro) → expected header title and SF Symbol.
    func test_accountSectionHeader_matchesProfileType() {
        // `title` is a LocalizedStringResource; compare its `.key` (the English
        // source string, which is also the catalog key) rather than the resolved
        // value, so the assertion is locale- and bundle-independent.
        let cases: [(profile: ProfileType?, isLocal: Bool, isPro: Bool, titleKey: String, icon: String)] = [
            // Pro user with a yourpodsPro profile
            (.yourpodsPro, false, true,  "YourPods Pro",       "star.circle.fill"),
            // Free user with a yourpodsPro profile
            (.yourpodsPro, false, false, "YourPods Free Sync", "arrow.triangle.2.circlepath.circle"),
            // gPodder user
            (.gpodder,     false, false, "gPodder Sync",       "server.rack"),
            // gpodder.net user
            (.gpodderNet,  false, false, "gPodder Sync",       "server.rack"),
            // No active profile
            (nil,          false, false, "Account",            "person.circle"),
            // A Vault profile has no baseUrl, and `ServerProfile` defaults its type to `.gpodder`: the type lies, so
            // `isLocal` decides (otherwise "gPodder Sync" shows over a Vault library).
            (.gpodder,     true,  false, "Vault Mode",         "lock.shield"),
            // EDGE: a Pro entitlement does not turn a Vault profile into a YourPods one.
            (.yourpodsPro, true,  true,  "Vault Mode",         "lock.shield"),
        ]

        for (i, c) in cases.enumerated() {
            let result = SettingsAccountHeader.resolve(profileType: c.profile, isLocal: c.isLocal, isPro: c.isPro, isUltra: false)
            XCTAssertEqual(result.title.key, c.titleKey,
                           "Case \(i): expected title '\(c.titleKey)' for profileType=\(String(describing: c.profile)), isLocal=\(c.isLocal), isPro=\(c.isPro)")
            XCTAssertEqual(result.icon, c.icon,
                           "Case \(i): expected icon '\(c.icon)' for profileType=\(String(describing: c.profile)), isLocal=\(c.isLocal), isPro=\(c.isPro)")
        }
    }

    /// The ULTRA badge: beside "YourPods Pro" only, for a Pro account on a real sync profile that has Ultra.
    /// Ultra without Pro reads "YourPods Free Sync" and no badge; a Vault or gPodder profile never has one, whatever the flag.
    func test_accountHeader_ultraBadge_table() {
        let cases: [(profile: ProfileType?, isLocal: Bool, isPro: Bool, isUltra: Bool, titleKey: String, badge: Bool)] = [
            (.yourpodsPro, false, true,  true,  "YourPods Pro",       true),
            (.yourpodsPro, false, true,  false, "YourPods Pro",       false),
            (.yourpodsPro, false, false, true,  "YourPods Free Sync", false),
            (.yourpodsPro, false, false, false, "YourPods Free Sync", false),
            (.gpodder,     false, true,  true,  "gPodder Sync",       false),
            (.gpodderNet,  false, true,  true,  "gPodder Sync",       false),
            (nil,          false, true,  true,  "Account",            false),
            // EDGE: a local (Vault) profile decides before the type, so Pro and Ultra cannot give it a badge.
            (.yourpodsPro, true,  true,  true,  "Vault Mode",         false),
            (.gpodder,     true,  true,  true,  "Vault Mode",         false),
        ]
        for (i, c) in cases.enumerated() {
            let result = SettingsAccountHeader.resolve(profileType: c.profile, isLocal: c.isLocal, isPro: c.isPro, isUltra: c.isUltra)
            XCTAssertEqual(result.title.key, c.titleKey, "Case \(i): title")
            XCTAssertEqual(result.showsUltraBadge, c.badge,
                           "Case \(i): profile=\(String(describing: c.profile)) isLocal=\(c.isLocal) isPro=\(c.isPro) isUltra=\(c.isUltra)")
        }
    }

    // MARK: - Pro Upgrade Row Visibility (free users, until dismissed)

    /// The dismiss choice must survive relaunch (backed by UserDefaults). Who sees the row is `PlanRowPolicy`, table-tested in
    /// `PlanChoicePolicyTests`.
    func test_proNudgeDismissed_persistsAcrossInstances() {
        let suiteName = "test.proNudge.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsManager(defaults: defaults)
        XCTAssertFalse(settings.proNudgeDismissed, "must default to not-dismissed (row visible)")

        settings.proNudgeDismissed = true
        XCTAssertTrue(SettingsManager(defaults: defaults).proNudgeDismissed,
                      "dismiss flag must persist to a fresh SettingsManager over the same defaults")
    }

    // MARK: - Hiding the Pro row

    func test_proRow_canBeHidden_onlyOnceSyncIsUnlocked_orWithPro() {
        let cases: [(isPro: Bool, unlocked: Bool, canHide: Bool)] = [
            (false, false, false),   // sync locked: the row cannot be hidden
            (false, true, true),
            (true, false, true),
            (true, true, true),
        ]
        for c in cases {
            XCTAssertEqual(SettingsAccountHeader.canHideProNudge(isPro: c.isPro, syncUnlocked: c.unlocked), c.canHide,
                           "isPro=\(c.isPro) unlocked=\(c.unlocked)")
        }
    }

    /// Who SEES the row is unchanged by the unlock, existing users included; only hiding it depends on the unlock.
    /// The plan row (Choose Pro or Ultra) asks `PlanRowPolicy`, which `PlanChoicePolicyTests` pins: a
    /// recorded Pro dismissal still hides it on the Mac, and on iOS it shows once more until Ultra is hidden too, because
    /// Ultra is new to that listener. This pins that the row asks that rule (the gate moved from Settings into the row, so
    /// the row can stay while one of its own sheets is open) instead of growing a rule of its own, that "Don't show this
    /// again" records both dismissals on iOS, and that the row refuses nobody on account of the unlock.
    func test_theProRow_isGatedOnThePlanRowPolicy_insideTheRow() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Views")
        let settings = try String(contentsOf: root.appendingPathComponent("SettingsView.swift"), encoding: .utf8)
        XCTAssertTrue(settings.contains("ProNudgeRow()"), "Settings still shows the row")
        XCTAssertFalse(settings.contains("PlanRowPolicy.showsRow("),
                       "a Settings-level gate removes the row, and the sheet it hosts, the moment isPro flips mid-flow")
        let row = try String(contentsOf: root.appendingPathComponent("Components/ProNudgeRow.swift"), encoding: .utf8)
        XCTAssertTrue(row.contains("PlanRowPolicy.showsRow(isPro: subscriptionManager.isPro"),
                      "the row asks the one visibility rule about plans")
        XCTAssertTrue(row.contains("proDismissed: settings.proNudgeDismissed"), "…about a recorded Pro dismissal")
        XCTAssertTrue(row.contains("ultraDismissed: settings.ultraOfferDismissed"), "…and about a recorded Ultra dismissal")
        XCTAssertTrue(row.contains("settings.ultraOfferDismissed = true"), "\"Don't show this again\" hides both offers on iOS")
        XCTAssertFalse(row.contains("syncUnlocked"), "the row's visibility ignores the unlock; only hiding it depends on it")
    }

    // MARK: - Force Push / Force Pull

    /// A Vault library has no server to push to or pull from. With no active profile the app runs
    /// as Vault too. `ServerProfile` defaults its type to `.gpodder`, so the Vault row says `.gpodder` and `isLocal` decides.
    func test_showsForceSync_onlyForAProfileWithAServer() {
        let cases: [(name: String, profile: ServerProfile?, shown: Bool)] = [
            ("no active profile: runs as Vault", nil, false),
            ("Vault", ServerProfile(name: "Vault Mode"), false),
            ("gPodder", ServerProfile(name: "g", baseUrl: "https://g.example", username: "u"), true),
            ("gpodder.net", ServerProfile(name: "n", baseUrl: "https://gpodder.net", username: "u", profileType: .gpodderNet), true),
            ("YourPods", ServerProfile(name: "y", baseUrl: "https://api.example", username: "a@b.c", profileType: .yourpodsPro), true),
        ]
        for c in cases {
            XCTAssertEqual(SettingsAccountHeader.showsForceSync(activeProfile: c.profile), c.shown, c.name)
        }
    }

    /// The rule above is only worth anything if Settings asks it before drawing either button.
    func test_settings_gatesForcePushAndPull_onShowsForceSync() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let settings = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/SettingsView.swift"),
                                  encoding: .utf8)
        let gate = try XCTUnwrap(settings.range(of: "if SettingsAccountHeader.showsForceSync(activeProfile: settings.activeProfile) {"),
                                 "Settings gates the buttons on the rule")
        let push = try XCTUnwrap(settings.range(of: "Label(\"Force Push to Server\""))
        let pull = try XCTUnwrap(settings.range(of: "Label(\"Force Pull from Server\""))
        XCTAssertLessThan(gate.lowerBound, push.lowerBound, "Force Push sits inside the gate")
        let between = settings[gate.upperBound..<pull.lowerBound]
        XCTAssertFalse(between.contains("NavigationLink"), "Force Pull sits inside the same gate, ahead of the links that follow")
    }
}
