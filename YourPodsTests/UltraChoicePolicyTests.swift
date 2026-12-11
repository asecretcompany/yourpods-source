import XCTest
@testable import YourPods

/// What the Ultra choice offers, what Settings shows, and when keeping a sync needs the Sync Unlock warning. Each test
/// is one table of rows as data, so a failure names its row, and each table asserts its row count so it cannot silently shrink.
@MainActor
final class UltraChoicePolicyTests: XCTestCase {

    // MARK: - Fixtures (as in UltraAccountResolverTests)

    private static let username = "Listener@Example.com"
    private static let email = "listener@example.com"
    private static let yourPods = ServerProfile(name: "YourPods", baseUrl: "https://sync.yourpods.app", username: username,
                                                profileType: .yourpodsPro)
    private static let gPodder = ServerProfile(name: "Nextcloud", baseUrl: "https://cloud.example.com", username: "user",
                                               profileType: .gpodder)
    private static let gpodderNet = ServerProfile(name: "gpodder.net", baseUrl: "https://gpodder.net", username: "user",
                                                  profileType: .gpodderNet)
    private static let vault = ServerProfile(name: "On this device")
    /// A gPodder profile on our own server's `/api/2`: the excluded combination.
    private static let ownServerGPodder = ServerProfile(name: "Own server", baseUrl: "https://SYNC.yourpods.app/api/2",
                                                        username: "user", profileType: .gpodder)
    /// A YourPods profile with a blank username: no account (the resolver and the gate read it as none).
    private static let blankYourPods = ServerProfile(name: "Blank", baseUrl: "https://sync.yourpods.app", username: "  \n",
                                                     profileType: .yourpodsPro)
    /// A second saved YourPods account.
    private static let otherYourPods = ServerProfile(name: "YourPods 2", baseUrl: "https://sync.yourpods.app",
                                                     username: "second@example.com", profileType: .yourpodsPro)
    /// A gPodder server stored without a scheme, in mixed case.
    private static let schemelessGPodder = ServerProfile(name: "Home", baseUrl: "Cloud.Example.com/nextcloud", username: "user",
                                                         profileType: .gpodder)
    /// A gPodder profile whose stored address parses to no host: the profile's name stands in.
    private static let hostlessGPodder = ServerProfile(name: "My server", baseUrl: "", username: "user", profileType: .gpodder)

    private static let ultraOnly = UltraAccount(profileID: yourPods.id, email: email, binding: .ultraOnly)

    /// Every `SyncAccessStatus` case. `ordinal` switches exhaustively, so a new case breaks the build until it is listed here.
    private static let allStatuses: [SyncAccessStatus] = [.includedWithPurchase, .unlocked, .includedWithPro, .includedWithAccount,
                                                          .locked]
    private static func ordinal(_ status: SyncAccessStatus) -> Int {
        switch status {
        case .includedWithPurchase: 0
        case .unlocked: 1
        case .includedWithPro: 2
        case .includedWithAccount: 3
        case .locked: 4
        }
    }

    private static func expected(_ currentSync: UltraChoiceOffer.CurrentSync, _ move: UltraChoiceOffer.Move, keepAllowed: Bool,
                                 needsUnlock: Bool, switchBack: Bool, preselected: UltraChoice,
                                 dismissalKeeps: Bool) -> UltraChoiceOffer {
        UltraChoiceOffer(email: email, currentSync: currentSync, move: move, keepAllowed: keepAllowed,
                         keepNeedsSyncUnlock: needsUnlock, moveIsSwitchBack: switchBack, preselected: preselected,
                         dismissalKeeps: dismissalKeeps)
    }

    private static func input(_ active: ServerProfile?, _ saved: ServerProfile?, _ status: SyncAccessStatus,
                              inSetupFlow: Bool, savedIsUltraOnly: Bool = false) -> UltraChoicePolicy.Input {
        UltraChoicePolicy.Input(active: active, email: email, savedProfile: saved, savedProfileIsUltraOnly: savedIsUltraOnly,
                                statusAssumingUltraOnly: status, inSetupFlow: inSetupFlow)
    }

    // MARK: - offer

    func test_offer_table() {
        typealias Row = (name: String, active: ServerProfile?, saved: ServerProfile?, status: SyncAccessStatus, inSetupFlow: Bool,
                         expected: UltraChoiceOffer?)
        let cloud = UltraChoiceOffer.CurrentSync.server(host: "cloud.example.com")
        var rows: [Row] = [
            ("gPodder, nothing saved, unlocked, in the flow: keep, dismissal keeps", Self.gPodder, nil, .unlocked, true,
             Self.expected(cloud, .migrate, keepAllowed: true, needsUnlock: false, switchBack: false, preselected: .keep,
                           dismissalKeeps: true)),
            ("gPodder, nothing saved, locked, in the flow: the warning, dismissal never keeps", Self.gPodder, nil, .locked, true,
             Self.expected(cloud, .migrate, keepAllowed: true, needsUnlock: true, switchBack: false, preselected: .keep,
                           dismissalKeeps: false)),
            ("gPodder, YourPods saved, locked, outside the flow: the warning, switch back", Self.gPodder, Self.yourPods, .locked, false,
             Self.expected(cloud, .migrate, keepAllowed: true, needsUnlock: true, switchBack: true, preselected: .keep,
                           dismissalKeeps: false)),
            ("gPodder, YourPods saved, included with purchase, outside the flow: no warning, dismissal changes nothing",
             Self.gPodder, Self.yourPods, .includedWithPurchase, false,
             Self.expected(cloud, .migrate, keepAllowed: true, needsUnlock: false, switchBack: true, preselected: .keep,
                           dismissalKeeps: false)),
            ("gpodder.net, nothing saved, unlocked, in the flow", Self.gpodderNet, nil, .unlocked, true,
             Self.expected(.server(host: "gpodder.net"), .migrate, keepAllowed: true, needsUnlock: false, switchBack: false,
                           preselected: .keep, dismissalKeeps: true)),
            ("Vault, nothing saved, locked, in the flow: promote, never a warning, move preselected", Self.vault, nil, .locked, true,
             Self.expected(.vault, .promoteVault(profileID: Self.vault.id), keepAllowed: true, needsUnlock: false,
                           switchBack: false, preselected: .move, dismissalKeeps: true)),
            ("Vault, YourPods saved, locked, outside the flow: migrate, switch back", Self.vault, Self.yourPods, .locked, false,
             Self.expected(.vault, .migrate, keepAllowed: true, needsUnlock: false, switchBack: true, preselected: .move,
                           dismissalKeeps: false)),
            ("gPodder on our own server, nothing saved, unlocked, in the flow: only move", Self.ownServerGPodder, nil, .unlocked,
             true,
             Self.expected(.server(host: "sync.yourpods.app"), .migrate, keepAllowed: false, needsUnlock: false, switchBack: false,
                           preselected: .move, dismissalKeeps: false)),
            // Host parsing, as the resolver reads a stored address.
            ("gPodder stored without a scheme, mixed case: the lowercased host", Self.schemelessGPodder, nil, .unlocked, true,
             Self.expected(cloud, .migrate, keepAllowed: true, needsUnlock: false, switchBack: false, preselected: .keep,
                           dismissalKeeps: true)),
            ("gPodder with no parsable host: the profile's name", Self.hostlessGPodder, nil, .unlocked, true,
             Self.expected(.server(host: "My server"), .migrate, keepAllowed: true, needsUnlock: false, switchBack: false,
                           preselected: .keep, dismissalKeeps: true)),
            // The screen is only for a Nextcloud, gPodder, gpodder.net or Vault
            // listener. Any YourPods profile on a server ends the resolver's resolution, blank username or not, so it gets no offer.
            ("an active YourPods profile with a blank username: no offer", Self.blankYourPods, nil, .locked, true, nil),
        ]
        // "(yourPods, yourPods, any, any) → nil" and "(nil, nil, any, true) → nil", expanded over every status.
        for status in Self.allStatuses {
            for inSetupFlow in [true, false] {
                rows.append(("a live YourPods profile is active (\(status), inSetupFlow \(inSetupFlow)): no offer", Self.yourPods,
                             Self.yourPods, status, inSetupFlow, nil))
            }
            rows.append(("no active profile, onboarding (\(status)): no offer", nil, nil, status, true, nil))
        }

        XCTAssertEqual(rows.count, 26, "the offer table must not shrink")
        for row in rows {
            let offer = UltraChoicePolicy.offer(Self.input(row.active, row.saved, row.status, inSetupFlow: row.inSetupFlow))
            XCTAssertEqual(offer, row.expected, row.name)
        }
    }

    /// "Switch back to YourPods sync" only for a saved YourPods profile the Ultra-only mode is not in effect for: a
    /// listener who chose Keep never synced with YourPods, so with the mode in effect for the saved profile "Move" reads "Move my
    /// library to YourPods". With the mode absent a saved, inactive profile still reads "Switch back", in and out of the setup flow.
    func test_offer_moveIsASwitchBack_onlyWhenTheSavedProfileIsNotKeptForUltraOnly() {
        let rows: [(name: String, active: ServerProfile, saved: ServerProfile?, ultraOnly: Bool, switchBack: Bool)] = [
            ("gPodder, nothing saved", Self.gPodder, nil, false, false),
            ("gPodder, YourPods saved, the mode absent: switch back", Self.gPodder, Self.yourPods, false, true),
            ("gPodder, YourPods saved and kept for Ultra only: a move, not a switch back", Self.gPodder, Self.yourPods, true, false),
            ("gpodder.net, YourPods kept for Ultra only", Self.gpodderNet, Self.yourPods, true, false),
            ("Vault, YourPods saved, the mode absent: switch back", Self.vault, Self.yourPods, false, true),
            ("Vault, YourPods kept for Ultra only", Self.vault, Self.yourPods, true, false),
        ]
        var checked = 0
        for row in rows {
            for status in Self.allStatuses {
                for inSetupFlow in [true, false] {
                    let name = "\(row.name) (\(status), inSetupFlow \(inSetupFlow))"
                    let offer = UltraChoicePolicy.offer(Self.input(row.active, row.saved, status, inSetupFlow: inSetupFlow,
                                                                   savedIsUltraOnly: row.ultraOnly))
                    XCTAssertEqual(offer?.moveIsSwitchBack, row.switchBack, name)
                    checked += 1
                }
            }
        }
        XCTAssertEqual(checked, 6 * 5 * 2, "the table must not shrink")
    }

    /// Ultra-only mode is never set without the Sync Unlock warning on screen: over every fixture, saved or not, every
    /// status and both places, dismissal keeps only when keeping is allowed, needs no warning, and happens inside the flow; and
    /// Vault never needs the warning.
    func test_offer_dismissalNeverKeeps_whenTheWarningApplies_andVaultNeverNeedsIt() {
        XCTAssertEqual(Set(Self.allStatuses.map(Self.ordinal)), Set(0..<5), "every SyncAccessStatus case is listed")
        let actives: [ServerProfile?] = [Self.yourPods, Self.gPodder, Self.gpodderNet, Self.vault, Self.ownServerGPodder,
                                         Self.blankYourPods, nil]
        var combinations = 0
        var offers = 0
        for active in actives {
            for saved in [nil, Self.yourPods] {
                for status in Self.allStatuses {
                    for inSetupFlow in [true, false] {
                        combinations += 1
                        let name = "active \(active?.name ?? "nil"), saved \(saved?.name ?? "nil"), \(status), inSetupFlow \(inSetupFlow)"
                        guard let offer = UltraChoicePolicy.offer(Self.input(active, saved, status, inSetupFlow: inSetupFlow)) else {
                            continue
                        }
                        offers += 1
                        if offer.dismissalKeeps {
                            XCTAssertTrue(offer.keepAllowed && !offer.keepNeedsSyncUnlock && inSetupFlow,
                                          "dismissal keeps only when keep is allowed, needs no warning, in the flow: \(name)")
                        }
                        if active?.isLocal == true {
                            XCTAssertFalse(offer.keepNeedsSyncUnlock, "Vault never needs Sync Unlock: \(name)")
                        }
                        XCTAssertNotEqual(active?.id, Self.blankYourPods.id, "a YourPods profile on a server is never offered: \(name)")
                        let isVault = active?.isLocal == true
                        XCTAssertEqual(offer.preselected == .move, isVault || !offer.keepAllowed,
                                       "move is preselected exactly for Vault or when keep is not allowed: \(name)")
                        let isGPodderServer = active.map { !$0.isLocal && ($0.profileType == .gpodder || $0.profileType == .gpodderNet) }
                            ?? false
                        XCTAssertEqual(offer.keepNeedsSyncUnlock, isGPodderServer && status == .locked,
                                       "the warning applies exactly to a locked gPodder or gpodder.net server: \(name)")
                    }
                }
            }
        }
        XCTAssertEqual(combinations, 7 * 2 * 5 * 2)
        XCTAssertEqual(offers, 4 * 2 * 5 * 2, "every fixture but the YourPods profiles and no profile is offered")
    }

    /// The other direction: a gPodder or gpodder.net listener whose sync would be locked always sees the warning, and dismissal
    /// never keeps for them, saved or not, in or out of the flow.
    func test_offer_gPodderLocked_alwaysNeedsTheWarning_andDismissalNeverKeeps() {
        var checked = 0
        for active in [Self.gPodder, Self.gpodderNet, Self.ownServerGPodder, Self.schemelessGPodder, Self.hostlessGPodder] {
            for saved in [nil, Self.yourPods] {
                for inSetupFlow in [true, false] {
                    let name = "active \(active.name), saved \(saved?.name ?? "nil"), inSetupFlow \(inSetupFlow)"
                    let offer = UltraChoicePolicy.offer(Self.input(active, saved, .locked, inSetupFlow: inSetupFlow))
                    XCTAssertEqual(offer?.keepNeedsSyncUnlock, true, "the warning applies: \(name)")
                    XCTAssertEqual(offer?.dismissalKeeps, false, "dismissal never keeps: \(name)")
                    checked += 1
                }
            }
        }
        XCTAssertEqual(checked, 5 * 2 * 2)
    }

    // MARK: - settingsState

    func test_settingsState_table() {
        typealias Row = (name: String, ultraOnly: UltraAccount?, needsSignIn: Bool, hasUltra: Bool, active: ServerProfile?,
                         saved: [ServerProfile], expected: UltraAccountSettingsState)
        let cloud = UltraChoiceOffer.CurrentSync.server(host: "cloud.example.com")
        let rows: [Row] = [
            ("the mode in effect beside gPodder", Self.ultraOnly, false, true, Self.gPodder, [Self.gPodder, Self.yourPods],
             .ultraOnly(email: Self.email, needsSignIn: false, currentSync: cloud)),
            ("the mode in effect beside Vault, signed out, without Ultra: still shown so the listener can leave",
             Self.ultraOnly, true, false, Self.vault, [Self.vault, Self.yourPods],
             .ultraOnly(email: Self.email, needsSignIn: true, currentSync: .vault)),
            ("the mode in effect beside gPodder, without Ultra: still shown", Self.ultraOnly, false, false, Self.gPodder,
             [Self.gPodder, Self.yourPods], .ultraOnly(email: Self.email, needsSignIn: false, currentSync: cloud)),
            ("the mode in effect with no active profile: read as Vault", Self.ultraOnly, false, true, nil, [Self.yourPods],
             .ultraOnly(email: Self.email, needsSignIn: false, currentSync: .vault)),
            ("one saved YourPods profile, active, with Ultra", nil, false, true, Self.yourPods, [Self.yourPods],
             .canUseForUltraOnly(email: Self.email, yourPodsIsActive: true)),
            ("one saved YourPods profile, inactive beside gPodder, with Ultra", nil, false, true, Self.gPodder,
             [Self.gPodder, Self.yourPods], .canUseForUltraOnly(email: Self.email, yourPodsIsActive: false)),
            ("one saved YourPods profile, inactive beside Vault, with Ultra", nil, false, true, Self.vault,
             [Self.vault, Self.yourPods], .canUseForUltraOnly(email: Self.email, yourPodsIsActive: false)),
            ("a blank-username YourPods profile is not live, so one live profile remains", nil, false, true, Self.gPodder,
             [Self.gPodder, Self.yourPods, Self.blankYourPods], .canUseForUltraOnly(email: Self.email, yourPodsIsActive: false)),
            ("a blank-username YourPods profile is active beside one saved live profile: hidden", nil, false, true,
             Self.blankYourPods, [Self.blankYourPods, Self.yourPods], .hidden),
            ("one saved YourPods profile, inactive and excluded (gPodder on our own server)", nil, false, true,
             Self.ownServerGPodder, [Self.ownServerGPodder, Self.yourPods], .hidden),
            ("no saved YourPods profile", nil, false, true, Self.gPodder, [Self.gPodder], .hidden),
            ("two saved YourPods profiles", nil, false, true, Self.gPodder, [Self.gPodder, Self.yourPods, Self.otherYourPods],
             .hidden),
            ("one saved YourPods profile, active, without Ultra", nil, false, false, Self.yourPods, [Self.yourPods], .hidden),
            ("one saved YourPods profile, inactive and not excluded, without Ultra", nil, false, false, Self.gPodder,
             [Self.gPodder, Self.yourPods], .hidden),
        ]

        XCTAssertEqual(rows.count, 14, "the settings table must not shrink")
        for row in rows {
            let state = UltraChoicePolicy.settingsState(ultraOnly: row.ultraOnly, needsSignIn: row.needsSignIn,
                                                        hasUltra: row.hasUltra, active: row.active, saved: row.saved)
            XCTAssertEqual(state, row.expected, row.name)
        }
    }

    // MARK: - activation and stored-mode clearing

    func test_activation_andStoredModeClearing_tables() {
        let activations: [(name: String, profile: ServerProfile, ultraOnly: UltraAccount?, expected: UltraChoicePolicy.Activation)] = [
            ("activating the Ultra-only profile confirms the move", Self.yourPods, Self.ultraOnly, .confirmMove),
            ("the mode absent: as today", Self.yourPods, nil, .asToday),
            ("another profile while the mode is in effect: as today", Self.otherYourPods, Self.ultraOnly, .asToday),
        ]
        XCTAssertEqual(activations.count, 3)
        for row in activations {
            XCTAssertEqual(UltraChoicePolicy.activation(of: row.profile, ultraOnly: row.ultraOnly), row.expected, row.name)
        }

        let clears: [(name: String, active: String?, stored: String?, expected: Bool)] = [
            ("the active profile is the stored mode's: clear", "A", "A", true),
            ("another profile is active: keep", "A", "B", false),
            ("no stored mode: nothing to clear", "A", nil, false),
            ("no active profile: keep", nil, "A", false),
            ("neither: nothing to clear", nil, nil, false),
        ]
        XCTAssertEqual(clears.count, 5)
        for row in clears {
            XCTAssertEqual(UltraChoicePolicy.shouldClearStoredMode(activeProfileID: row.active, storedModeProfileID: row.stored),
                           row.expected, row.name)
        }
    }
}
