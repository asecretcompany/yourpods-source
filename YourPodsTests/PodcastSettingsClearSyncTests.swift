import XCTest
import SwiftData
@testable import YourPods

// MARK: - Per-Podcast Setting Clears

/// Turning a per-podcast setting back to Default has to reach the server.
///
/// `toServerPayload()` is built from `if let`, so a cleared setting is simply an
/// absent key — and the server's per-podcast merge is additive (`payload ||
/// EXCLUDED.payload`), where an absent key means "leave it alone". Absence is
/// therefore indistinguishable from silence: the old value survived on the
/// server and came back on the next pull. Every picker with a Default row is
/// affected, and so is Reset to Defaults, which additionally dropped the podcast
/// from the batch altogether once nothing was overridden.
///
/// A clear has to be said out loud, and on this endpoint an explicit `null`
/// deletes the key. Saying it requires knowing what this device last had the
/// server accept — hence the confirmed-push record these tests drive.
@MainActor
final class PodcastSettingsClearSyncTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private let profileName = "testpro"

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "proPodcastSettingsBase_\(profileName)")
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        manager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "proPodcastSettingsBase_\(profileName)")
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - One key at a time

    func test_clearingOneSetting_sendsAnExplicitNullForIt() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.privacyMode = true
        podcast.effectiveSettings.skipIntroSeconds = 30

        let firstPush = manager.collectDirtyPodcastSettings(profileName: profileName)
        XCTAssertEqual(firstPush.count, 1, "Precondition: the overrides go out once")
        manager.commitPodcastSettingsPush(firstPush, profileName: profileName)

        podcast.effectiveSettings.privacyMode = nil

        let payload = payloadForOnlyPodcast(
            in: manager.collectDirtyPodcastSettings(profileName: profileName))
        XCTAssertEqual(payload?["privacyMode"], .null,
                       "A setting turned back to Default must be sent as an explicit null. Omitting it "
                       + "leaves the old value on the server, and the next pull puts it back.")
        XCTAssertNil(payload?["skipIntroSec"],
                     "an override the user kept is unchanged since the last confirmed push, so it is not re-sent "
                     + "(sparse push): a re-send overwrites whatever the web wrote to it since")
    }

    func test_resettingEverySetting_stillSendsThePodcast() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.privacyMode = true
        podcast.effectiveSettings.skipIntroSeconds = 30

        manager.commitPodcastSettingsPush(
            manager.collectDirtyPodcastSettings(profileName: profileName), profileName: profileName)

        podcast.effectiveSettings = PodcastSettings()   // Reset to Defaults

        let payload = payloadForOnlyPodcast(
            in: manager.collectDirtyPodcastSettings(profileName: profileName))
        XCTAssertNotNil(payload,
                        "Reset to Defaults dropped the podcast from the batch entirely — nothing was sent, "
                        + "so the server kept every override the user had just cleared.")
        XCTAssertEqual(payload?["privacyMode"], .null)
        XCTAssertEqual(payload?["skipIntroSec"], .null)
    }

    // MARK: - Nothing invented

    func test_aPodcastThisDeviceNeverPushed_announcesNoClears() {
        _ = makeSubscribedPodcast()   // no overrides, never pushed

        XCTAssertTrue(manager.collectDirtyPodcastSettings(profileName: profileName).isEmpty,
                      "A podcast with nothing to say must stay out of the batch — a fresh install must "
                      + "never announce clears it did not make")
    }

    func test_aValueClearedBeforeItWasEverConfirmed_sendsNoNull() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.privacyMode = true
        // Collected but never committed: the push failed, or never happened.
        _ = manager.collectDirtyPodcastSettings(profileName: profileName)

        podcast.effectiveSettings.privacyMode = nil

        XCTAssertTrue(manager.collectDirtyPodcastSettings(profileName: profileName).isEmpty,
                      "The server was never told about this value, so there is nothing to clear")
    }

    // MARK: - Confirmation

    func test_theClearIsRepeatedUntilTheServerConfirmsIt() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.privacyMode = true
        manager.commitPodcastSettingsPush(
            manager.collectDirtyPodcastSettings(profileName: profileName), profileName: profileName)

        podcast.effectiveSettings.privacyMode = nil

        let attempt = manager.collectDirtyPodcastSettings(profileName: profileName)
        XCTAssertEqual(payloadForOnlyPodcast(in: attempt)?["privacyMode"], .null,
                       "Precondition: the clear is queued")

        // The PATCH failed — nothing committed.
        XCTAssertEqual(
            payloadForOnlyPodcast(in: manager.collectDirtyPodcastSettings(profileName: profileName))?["privacyMode"],
            .null,
            "An unconfirmed clear must be retried. A base advanced before the 2xx makes a lost push "
            + "read clean forever.")

        manager.commitPodcastSettingsPush(attempt, profileName: profileName)

        XCTAssertTrue(manager.collectDirtyPodcastSettings(profileName: profileName).isEmpty,
                      "Once the server has deleted the key there is nothing left to say about it")
    }

    /// Commit records what was *sent*, not what is current — otherwise a clear
    /// made while the request was in flight is lost: the base would never learn
    /// the key existed, so the null is never sent.
    func test_commitRecordsTheCapturedPayload_notTheStateAtCommitTime() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.privacyMode = true

        let inFlight = manager.collectDirtyPodcastSettings(profileName: profileName)
        podcast.effectiveSettings.privacyMode = nil       // cleared mid-request
        manager.commitPodcastSettingsPush(inFlight, profileName: profileName)

        XCTAssertEqual(
            payloadForOnlyPodcast(in: manager.collectDirtyPodcastSettings(profileName: profileName))?["privacyMode"],
            .null,
            "The server accepted privacyMode, so the clear that landed mid-flight still has to go out")
    }

    // MARK: - Isolation

    func test_clearingOnOnePodcast_leavesTheOtherAlone() {
        let cleared = makeSubscribedPodcast(url: "https://example.com/a")
        let kept = makeSubscribedPodcast(url: "https://example.com/b")
        cleared.effectiveSettings.privacyMode = true
        kept.effectiveSettings.privacyMode = true

        manager.commitPodcastSettingsPush(
            manager.collectDirtyPodcastSettings(profileName: profileName), profileName: profileName)

        cleared.effectiveSettings.privacyMode = nil

        let batch = manager.collectDirtyPodcastSettings(profileName: profileName)
        XCTAssertEqual(batch.first(where: { $0.podcastUrl == cleared.url })?.payload["privacyMode"], .null)
        XCTAssertNil(batch.first(where: { $0.podcastUrl == kept.url }),
                     "the other podcast's value must be untouched: it is unchanged, so it says nothing")
    }

    func test_theRecordIsPerProfile() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.privacyMode = true
        manager.commitPodcastSettingsPush(
            manager.collectDirtyPodcastSettings(profileName: profileName), profileName: profileName)
        podcast.effectiveSettings.privacyMode = nil

        defer { UserDefaults.standard.removeObject(forKey: "proPodcastSettingsBase_otherpro") }
        XCTAssertTrue(manager.collectDirtyPodcastSettings(profileName: "otherpro").isEmpty,
                      "A different profile is a different server document — this device has never "
                      + "pushed anything there, so it has no clears to announce")
    }

    // MARK: - Keys this build does not model

    /// Reset to Defaults must not delete a key this build cannot show the user.
    ///
    /// A per-podcast override written by another platform arrives as an
    /// unrecognised key and is carried in `serverExtras` for round-tripping.
    /// Resetting wipes the local copy of it along with everything else — but the
    /// settings sheet never displayed it, so the user did not ask for it to go.
    /// Clearing is limited to the keys this build actually models; the unknown
    /// one comes back into `serverExtras` on the next pull and life goes on.
    func test_aResetDoesNotClearAKeyThisBuildDoesNotModel() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.skipIntroSeconds = 30
        podcast.effectiveSettings.serverExtras["futureThing"] = .string("web-only")

        let firstPush = manager.collectDirtyPodcastSettings(profileName: profileName)
        XCTAssertNil(payloadForOnlyPodcast(in: firstPush)?["futureThing"],
                     "Precondition: a key this build only carries is not echoed back out either (sparse push)")
        manager.commitPodcastSettingsPush(firstPush, profileName: profileName)

        podcast.effectiveSettings = PodcastSettings()   // Reset to Defaults

        let payload = payloadForOnlyPodcast(
            in: manager.collectDirtyPodcastSettings(profileName: profileName))
        XCTAssertEqual(payload?["skipIntroSec"], .null,
                       "the setting the user could see is cleared")
        XCTAssertNil(payload?["futureThing"],
                     "but a key this build only carries must not be deleted from the server by a "
                     + "reset performed in a sheet that never showed it")
    }

    // MARK: - Unsubscribe

    /// Unsubscribing and resubscribing must not look like a clear.
    ///
    /// The podcast comes back with no local overrides while the record still
    /// lists what was pushed last time — and the push runs *before* the pull, so
    /// without forgetting the record first, this device would delete the
    /// server's settings for that podcast before it ever saw them.
    func test_resubscribing_doesNotAnnounceAClearTheUserNeverMade() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.privacyMode = true
        manager.commitPodcastSettingsPush(
            manager.collectDirtyPodcastSettings(profileName: profileName), profileName: profileName)

        // Unsubscribe, with another podcast left behind so the list is not empty.
        makeSubscribedPodcast(url: "https://example.com/other")
        manager.subscriptions.removeAll { $0.url == podcast.url }
        _ = manager.collectDirtyPodcastSettings(profileName: profileName)

        // Resubscribe: a new row, no overrides.
        let resubscribed = makeSubscribedPodcast()

        let batch = manager.collectDirtyPodcastSettings(profileName: profileName)
        XCTAssertNil(batch.first(where: { $0.podcastUrl == resubscribed.url }),
                     "A resubscribed podcast must say nothing about settings it never set — sending "
                     + "nulls here deletes the overrides the server is holding for it")
    }

    /// …but a subscription list that has not loaded yet must not be read as
    /// "unsubscribed from everything". Wrongly forgetting costs an unannounced
    /// clear; wrongly remembering costs the user data on the server.
    func test_anEmptySubscriptionList_doesNotForgetTheRecord() {
        let podcast = makeSubscribedPodcast()
        podcast.effectiveSettings.privacyMode = true
        manager.commitPodcastSettingsPush(
            manager.collectDirtyPodcastSettings(profileName: profileName), profileName: profileName)

        let saved = manager.subscriptions
        manager.subscriptions = []
        XCTAssertTrue(manager.collectDirtyPodcastSettings(profileName: profileName).isEmpty,
                      "Precondition: nothing to push while the list is empty")
        manager.subscriptions = saved

        podcast.effectiveSettings.privacyMode = nil

        XCTAssertEqual(
            payloadForOnlyPodcast(in: manager.collectDirtyPodcastSettings(profileName: profileName))?["privacyMode"],
            .null,
            "The record must survive a momentarily empty subscription list, or the clear the user "
            + "makes next is silently dropped")
    }

    // MARK: - Helpers

    private func payloadForOnlyPodcast(
        in batch: [(podcastUrl: String, payload: [String: AnyCodableValue])]
    ) -> [String: AnyCodableValue]? {
        batch.first?.payload
    }

    @discardableResult
    private func makeSubscribedPodcast(url: String = "https://example.com/feed") -> Podcast {
        let podcast = Podcast(url: url, title: "Test Pod")
        context.insert(podcast)
        manager.subscriptions.append(podcast)
        return podcast
    }
}
