import XCTest
@testable import YourPods

/// The device-local keys behind the What's New card and News from YourPods: their defaults,
/// that they persist, and that none of them leaks into the synced settings payload.
final class WhatsNewSettingsTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "WhatsNewSettingsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func manager() -> SettingsManager { SettingsManager(defaults: defaults) }

    // MARK: - News from YourPods

    func test_newsFromYourPodsOptIn_defaultsOff_andPersists() {
        XCTAssertFalse(manager().newsFromYourPodsOptIn, "a listener without an account is asked; nothing is fetched until they say yes")
        manager().newsFromYourPodsOptIn = true
        XCTAssertTrue(manager().newsFromYourPodsOptIn)
        manager().newsFromYourPodsOptIn = false
        XCTAssertFalse(manager().newsFromYourPodsOptIn)
    }

    // MARK: - What's New

    func test_showWhatsNewOnHome_defaultsOn_andPersists() {
        XCTAssertTrue(manager().showWhatsNewOnHome)
        manager().showWhatsNewOnHome = false
        XCTAssertFalse(manager().showWhatsNewOnHome)
        manager().showWhatsNewOnHome = true
        XCTAssertTrue(manager().showWhatsNewOnHome)
    }

    func test_whatsNewLastSeenVersion_isNilUntilSet_andClears() {
        XCTAssertNil(manager().whatsNewLastSeenVersion)
        manager().whatsNewLastSeenVersion = "26.11.0"
        XCTAssertEqual(manager().whatsNewLastSeenVersion, "26.11.0")
        manager().whatsNewLastSeenVersion = nil
        XCTAssertNil(manager().whatsNewLastSeenVersion)
        XCTAssertNil(defaults.object(forKey: "whatsNewLastSeenVersion"), "nil removes the key")
    }

    func test_newsDismissedIDs_isEmptyUntilSet_andPersists() {
        XCTAssertEqual(manager().newsDismissedIDs, [])
        manager().newsDismissedIDs = ["2026-12-05-sync-maintenance", "2026-12-01-other"]
        XCTAssertEqual(manager().newsDismissedIDs, ["2026-12-05-sync-maintenance", "2026-12-01-other"])
        manager().newsDismissedIDs = []
        XCTAssertEqual(manager().newsDismissedIDs, [])
    }

    // MARK: - Onboarding marks the installed version

    func test_completingOnboarding_marksThisVersion_onAFreshInstall() {
        let settings = SettingsManager(defaults: defaults, marketingVersion: "26.11.0")
        settings.hasCompletedOnboarding = true
        XCTAssertEqual(settings.whatsNewLastSeenVersion, "26.11.0")
        XCTAssertFalse(WhatsNewVisibility.showsHighlights(currentVersion: "26.11.0", lastSeenVersion: settings.whatsNewLastSeenVersion,
                                                          showOnHome: settings.showWhatsNewOnHome,
                                                          hasCompletedOnboarding: settings.hasCompletedOnboarding),
                       "a fresh install does not see the version it installed")
    }

    func test_completingOnboarding_leavesAnExistingMarkerAlone() {
        let settings = SettingsManager(defaults: defaults, marketingVersion: "26.11.0")
        settings.whatsNewLastSeenVersion = "26.10.0"
        settings.hasCompletedOnboarding = true
        XCTAssertEqual(settings.whatsNewLastSeenVersion, "26.10.0")
    }

    /// An updater already onboarded must still see the card in the first build that has the marker: writing `true` again (the
    /// profile sheet's Done during onboarding can run after the cover's own write) never stamps the version.
    func test_rewritingOnboardingComplete_doesNotMarkThisVersion() {
        defaults.set(true, forKey: "hasCompletedOnboarding")
        let settings = SettingsManager(defaults: defaults, marketingVersion: "26.11.0")
        settings.hasCompletedOnboarding = true
        XCTAssertNil(settings.whatsNewLastSeenVersion)
        XCTAssertTrue(WhatsNewVisibility.showsHighlights(currentVersion: "26.11.0", lastSeenVersion: settings.whatsNewLastSeenVersion,
                                                         showOnHome: settings.showWhatsNewOnHome,
                                                         hasCompletedOnboarding: settings.hasCompletedOnboarding))
    }

    /// A bundle with no marketing version reads as "", which `WhatsNewVisibility.compare` cannot parse: completing onboarding then
    /// stamps nothing rather than a marker no later build can compare with.
    func test_completingOnboarding_withAnUnreadableMarketingVersion_stampsNothing() {
        for version in ["", "garbage"] {
            defaults.removePersistentDomain(forName: suiteName)
            let settings = SettingsManager(defaults: defaults, marketingVersion: version)
            settings.hasCompletedOnboarding = true
            XCTAssertNil(settings.whatsNewLastSeenVersion, "marketing version \"\(version)\"")
            XCTAssertTrue(settings.hasCompletedOnboarding)
        }
    }

    func test_completingOnboarding_replacesAnUnreadableMarker() {
        let settings = SettingsManager(defaults: defaults, marketingVersion: "26.11.0")
        settings.whatsNewLastSeenVersion = "garbage"
        settings.hasCompletedOnboarding = true
        XCTAssertEqual(settings.whatsNewLastSeenVersion, "26.11.0")
    }

    func test_onboardingSetFalse_doesNotMarkThisVersion() {
        let settings = SettingsManager(defaults: defaults, marketingVersion: "26.11.0")
        settings.hasCompletedOnboarding = false
        XCTAssertNil(settings.whatsNewLastSeenVersion)
    }

    func test_theAppsMarketingVersion_isTheBundles() {
        let bundle = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        XCTAssertNotNil(bundle)
        XCTAssertEqual(SettingsManager.bundleMarketingVersion, bundle)
    }

    // MARK: - Device-local

    /// None of the four keys syncs: each is written with a non-default value, seen in the defaults, and absent from the payload,
    /// which is also unchanged (a key sent under another wire name would show up there).
    func test_whatsNewAndNewsKeys_areDeviceLocal() {
        let keys = ["whatsNewLastSeenVersion", "showWhatsNewOnHome", "newsFromYourPodsOptIn", "newsDismissedIDs"]
        let settings = manager()
        let before = settings.asProfilePayload()
        settings.whatsNewLastSeenVersion = "26.11.0"
        settings.showWhatsNewOnHome = false
        settings.newsFromYourPodsOptIn = true
        settings.newsDismissedIDs = ["2026-12-05-sync-maintenance"]
        for key in keys {
            XCTAssertNotNil(defaults.object(forKey: key), "\(key) should have been written, or this test proves nothing")
        }
        let payload = settings.asProfilePayload()
        for key in keys {
            XCTAssertNil(payload[key], "\(key) must not sync")
        }
        XCTAssertEqual(payload, before, "the synced payload must not change")
    }
}
