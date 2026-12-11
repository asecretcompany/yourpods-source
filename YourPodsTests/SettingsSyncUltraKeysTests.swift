import XCTest
@testable import YourPods

/// The synced YourPods Ultra settings keys: the three source and unlock keys, `ultraTranscriptSource`
/// and `ultraChaptersSource` (strings, "ultra" | "publisher", default "ultra") and `ultraInstantUnlock`
/// (Bool, default false), and the three Topics keys, `ultraTopicJumpNote` and `ultraTopicJumpSound`
/// (Bools, default true) and `ultraTopicNext` ("part" | "item", default "part"), and the seventh, `ultraGauge` (Bool, default
/// false: the allowance ring). They ride
/// `GET`/`PATCH /settings/profile` like every other global key and resolve through `resolveSettingKey`
/// with no special path.
///
/// An unpicked key is no local opinion (agreed with the server; this covers the source keys, the unlock switch, the three
/// Topics keys and the gauge key):
/// `asProfilePayload()` omits each of the seven while the device
/// has stored nothing for it, so no branch of `applyFromProfile` can push it, and a remote value of the key's own type is adopted.
/// An absent key already means the default on the server and the web.
///
/// Three facts these tests hold in place:
/// - An unknown string is stored raw, read as the default by every reader, and re-emitted unchanged:
///   a later build may add a third value, and this build must not rewrite it. A value of another type
///   un-picks the key (it reads the default, as the web reads it) and is never written back either.
/// - `effectiveBase` gains a String arm beside the Bool one: a String key with no base entry that
///   still equals its factory default is untouched, so an upgrading device adopts the server and
///   pushes nothing until the user changes it. The rule is generic (every String key in the payload).
/// - A server `null` for a string key reads as unset and is never pushed back (see the scenario at
///   the end: no cycle pushes it). A null also un-picks a picked Bool key:
///   the stored value is removed, so the key reads its default and leaves the payload, as for the string keys.
///
/// How a resolver reads a stored word is `UltraSourceResolverTests`'; here the keys only store, adopt and re-emit it, and one
/// characterization row (`mine`, which the transcript and chapters pickers now write) pins both halves together.
final class SettingsSyncUltraKeysTests: XCTestCase {

    /// Every String key. An unset one emits nothing at all.
    private static let stringKeys = ["ultraTranscriptSource", "ultraChaptersSource", "ultraTopicNext"]
    private static let sourceKeys = ["ultraTranscriptSource", "ultraChaptersSource"]
    private static let strategies: [SyncStrategy] = [.ask, .serverWins, .deviceWins]
    private static let boolKeys = ["ultraInstantUnlock", "ultraTopicJumpNote", "ultraTopicJumpSound", "ultraGauge", "ultraSponsorsCollapsed"]
    private static let ultraKeys = ["ultraTranscriptSource", "ultraChaptersSource", "ultraInstantUnlock"]
    private static let topicKeys = ["ultraTopicJumpNote", "ultraTopicJumpSound", "ultraTopicNext"]
    private static let everyKey = ultraKeys + topicKeys

    // MARK: - Storage

    func test_automaticSleepSettingsAdoptOnlyChosenValuesAndNormalizeWireIntegers() {
        let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
        let chosen: [String: AnyCodableValue] = [
            "sleepTimerAutoEnabled": .bool(true),
            "sleepTimerAutoStartMinute": .double(1380),
            "sleepTimerAutoEndMinute": .int(360),
            "sleepTimerAutoMinutes": .int(55),
            "sleepTimerAutoMode": .string("endOfEpisode"),
        ]
        let keys = Set(chosen.keys)
        XCTAssertFalse(settings.sleepTimerAutoEnabled)
        XCTAssertEqual(settings.sleepTimerAutoStartMinute, 1320)
        XCTAssertEqual(settings.sleepTimerAutoEndMinute, 420)
        XCTAssertEqual(settings.sleepTimerAutoMinutes, 30)
        XCTAssertEqual(settings.sleepTimerAutoMode, .minutes)
        XCTAssertTrue(settings.asProfilePayload().keys.allSatisfy { !keys.contains($0) })
        XCTAssertTrue(Self.reconcile(settings, chosen, "Sleep").keys.allSatisfy { !keys.contains($0) })
        var expected = chosen
        expected["sleepTimerAutoStartMinute"] = .int(1380)
        XCTAssertEqual(settings.asProfilePayload().filter { keys.contains($0.key) }, expected)

        var invalid = chosen
        invalid["sleepTimerAutoEnabled"] = .int(1)
        invalid["sleepTimerAutoStartMinute"] = .double(90.5)
        invalid["sleepTimerAutoEndMinute"] = .int(1440)
        invalid["sleepTimerAutoMinutes"] = .int(0)
        invalid["sleepTimerAutoMode"] = .null
        XCTAssertTrue(Self.reconcile(settings, invalid, "Sleep").keys.allSatisfy { !keys.contains($0) })
        XCTAssertTrue(settings.asProfilePayload().keys.allSatisfy { !keys.contains($0) })

        let futureMode: [String: AnyCodableValue] = ["sleepTimerAutoMode": .string("endOfChapter")]
        XCTAssertTrue(Self.reconcile(settings, futureMode, "Sleep").keys.allSatisfy { !keys.contains($0) })
        XCTAssertEqual(settings.sleepTimerAutoMode, .minutes)
        XCTAssertEqual(settings.asProfilePayload()["sleepTimerAutoMode"], futureMode["sleepTimerAutoMode"])

        XCTAssertTrue(Self.reconcile(settings, [:], "Sleep").keys.allSatisfy { !keys.contains($0) })
        XCTAssertNil(settings.asProfilePayload()["sleepTimerAutoMode"])
    }

    // MARK: - The merge base belongs to one account

    private static let sleepChoice: [String: AnyCodableValue] = [
        "sleepTimerAutoEnabled": .bool(true),
        "sleepTimerAutoStartMinute": .int(1380),
        "sleepTimerAutoEndMinute": .int(360),
        "sleepTimerAutoMinutes": .int(55),
        "sleepTimerAutoMode": .string("endOfEpisode"),
    ]

    /// Makes `account` the active YourPods profile's account, on the profile name every account on a device shares by default.
    private static func signIn(_ defaults: UserDefaults, account: String) throws {
        let profile = ServerProfile(id: "pro-profile", name: "YourPods", baseUrl: "https://api.yourpods.app", username: account,
                                    profileType: .yourpodsPro, proProfileName: "yourpodssync")
        defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        defaults.set("pro-profile", forKey: "activeProfileId")
    }

    /// Account A synced this device's automatic sleep settings; account B, signed in to the same profile name, has none on its
    /// server. B's first reconcile is a first reconcile: the device keeps its sleep settings instead of reading A's base as "B
    /// removed them" and resetting them to the defaults. They are carried from account A, so (as agreed with the server team)
    /// they are not pushed into B, and a later read in which B still lacks them is not "B removed them" either.
    func test_aSecondAccountOnTheSameProfileName_neverMergesAgainstTheFirstAccountsBase() throws {
        let defaults = Self.isolatedDefaults()
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        try Self.signIn(defaults, account: "a@example.com")
        _ = Self.reconcile(settings, Self.sleepChoice, "yourpodssync")
        XCTAssertTrue(settings.sleepTimerAutoEnabled, "precondition: account A's sleep settings applied here")

        try Self.signIn(defaults, account: "b@example.com")
        let push = Self.reconcile(settings, ["playbackSpeed": .double(1.0)], "yourpodssync")

        XCTAssertTrue(settings.sleepTimerAutoEnabled, "the device's sleep settings survive")
        XCTAssertEqual(settings.sleepTimerAutoStartMinute, 1380)
        XCTAssertEqual(settings.sleepTimerAutoEndMinute, 360)
        XCTAssertEqual(settings.sleepTimerAutoMinutes, 55)
        XCTAssertEqual(settings.sleepTimerAutoMode, .endOfEpisode)
        XCTAssertEqual(push.filter { Self.sleepChoice.keys.contains($0.key) }, [:],
                       "and are not pushed into account B's profile: they are carried from account A")

        XCTAssertEqual(Self.reconcile(settings, ["playbackSpeed": .double(1.0)], "yourpodssync"), [:],
                       "a later read that still lacks them pushes nothing")
        XCTAssertTrue(settings.sleepTimerAutoEnabled, "and keeps them: B never had them, so it did not remove them")
        XCTAssertEqual(settings.sleepTimerAutoStartMinute, 1380)
        XCTAssertEqual(settings.sleepTimerAutoEndMinute, 360)
        XCTAssertEqual(settings.sleepTimerAutoMinutes, 55)
        XCTAssertEqual(settings.sleepTimerAutoMode, .endOfEpisode)
    }

    /// A base written before the base had an owner belongs to the account that syncs next: no reset, no re-push of everything.
    func test_aBaseFromBeforeTheUpdate_staysWithTheAccountThatSyncsNext() throws {
        let defaults = Self.isolatedDefaults()
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        _ = Self.reconcile(settings, Self.sleepChoice, "yourpodssync")   // no account active: the base has no owner
        settings.sleepTimerAutoMinutes = 90                               // a change made here since

        try Self.signIn(defaults, account: "a@example.com")
        let push = Self.reconcile(settings, Self.sleepChoice, "yourpodssync")

        XCTAssertEqual(push, ["sleepTimerAutoMinutes": .int(90)], "a steady-state merge: only the change made here goes out")
        XCTAssertEqual(settings.sleepTimerAutoMinutes, 90)
    }

    /// Right after a switch to account B, B's settings read fails (not a 402) while a PATCH would work. With
    /// no server view, the device's customizations are mostly account A's: nothing is pushed into B, the base is not seeded and
    /// B's first reconcile stays owed, through as many failed reads as it takes. The next read that lands is a fresh adopt, which
    /// seeds nothing carried from account A.
    func test_aFailedReadRightAfterAnAccountSwitch_pushesNothing_andTheFirstReconcileStaysOwed() throws {
        let defaults = Self.isolatedDefaults()
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        try Self.signIn(defaults, account: "a@example.com")
        _ = Self.reconcile(settings, Self.sleepChoice, "yourpodssync")
        XCTAssertTrue(settings.proFirstSyncCompleted(profileName: "yourpodssync"), "precondition: account A reconciled")

        try Self.signIn(defaults, account: "b@example.com")
        for attempt in 1...2 {
            XCTAssertEqual(settings.applyFromProfile(nil, profileName: "yourpodssync"), [:],
                           "attempt \(attempt): no server view right after the switch, so nothing is pushed into account B")
            XCTAssertFalse(settings.proFirstSyncCompleted(profileName: "yourpodssync"),
                           "attempt \(attempt): account B's first reconcile is still owed")
            XCTAssertNil(defaults.data(forKey: "proSettingsBase_yourpodssync"), "attempt \(attempt): and no base is seeded")
        }

        let push = Self.reconcile(settings, ["playbackSpeed": .double(1.0)], "yourpodssync")
        XCTAssertEqual(push.filter { Self.sleepChoice.keys.contains($0.key) }, [:],
                       "the read that lands is a fresh adopt: the keys account B lacks are carried from A, not seeded")
        XCTAssertTrue(settings.sleepTimerAutoEnabled, "and kept here")
        XCTAssertTrue(settings.proFirstSyncCompleted(profileName: "yourpodssync"))
    }

    /// A 402 is not a pull. Right after a switch, account B's 402'd read (B is
    /// Sync tier) neither seeds the base nor marks the first reconcile, through as many gated reads as it takes, so the read
    /// that lands once B is Pro is still B's first: B's value wins for a key both hold, even under `deviceWins`. (The orchestrator
    /// withholds every PATCH while gated either way; what a free account sends does not change.) Before this, the 402 seeded
    /// the base from the device and the strategy settled the key on B's first Pro read.
    func test_aGatedReadRightAfterAnAccountSwitch_seedsNothing_andTheFirstSuccessfulReadIsTheFirstReconcile() throws {
        let defaults = Self.isolatedDefaults()
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        settings.syncConflictStrategy = .deviceWins
        settings.playbackSpeed = 1.7
        try Self.signIn(defaults, account: "a@example.com")
        _ = Self.reconcile(settings, Self.sleepChoice, "yourpodssync")

        try Self.signIn(defaults, account: "b@example.com")
        settings.proSettingsReadGated = true
        for attempt in 1...2 {
            XCTAssertEqual(settings.applyFromProfile(nil, profileName: "yourpodssync"), [:], "attempt \(attempt): nothing to push")
            XCTAssertFalse(settings.proFirstSyncCompleted(profileName: "yourpodssync"),
                           "attempt \(attempt): a 402 is not account B's first read, which stays owed")
            XCTAssertNil(defaults.data(forKey: "proSettingsBase_yourpodssync"), "attempt \(attempt): and no base is seeded")
        }

        settings.recordProVerdict(isPro: true)
        let push = Self.reconcile(settings, ["playbackSpeed": .double(1.25), "syncConflictStrategy": .string("serverWins")],
                                  "yourpodssync")
        XCTAssertEqual(settings.playbackSpeed, 1.25, accuracy: 0.001, "account B's first successful read: B's value wins")
        XCTAssertNil(push["playbackSpeed"], "and the device's value is not pushed over it")
        XCTAssertNil(push["syncConflictStrategy"])
        XCTAssertTrue(settings.proFirstSyncCompleted(profileName: "yourpodssync"))
    }

    /// A→B→A: each switch is a first reconcile for the account switched to, so A's server values are adopted again and the
    /// device's sleep settings are never reset. Signing out and back in to the same account keeps the base (a steady-state merge).
    func test_switchingBackToTheFirstAccount_isAFirstReconcile_andSigningBackInKeepsTheBase() throws {
        let defaults = Self.isolatedDefaults()
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        try Self.signIn(defaults, account: "a@example.com")
        _ = Self.reconcile(settings, Self.sleepChoice, "yourpodssync")
        try Self.signIn(defaults, account: "b@example.com")
        _ = Self.reconcile(settings, [:], "yourpodssync")

        try Self.signIn(defaults, account: "a@example.com")
        var accountA = Self.sleepChoice
        accountA["sleepTimerAutoMinutes"] = .int(70)   // changed on the web while B was signed in here
        _ = Self.reconcile(settings, accountA, "yourpodssync")
        XCTAssertEqual(settings.sleepTimerAutoMinutes, 70, "account A's value is adopted")
        XCTAssertTrue(settings.sleepTimerAutoEnabled)

        defaults.removeObject(forKey: "serverProfiles")   // signed out
        settings.sleepTimerAutoMinutes = 80
        try Self.signIn(defaults, account: "a@example.com")
        XCTAssertEqual(Self.reconcile(settings, accountA, "yourpodssync"), ["sleepTimerAutoMinutes": .int(80)],
                       "back in to the same account: a steady-state merge, only the change made here goes out")
    }

    func test_onAFreshInstall_theKeysReadAsUnset_andInstantUnlockIsOff() {
        let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
        XCTAssertNil(settings.ultraTranscriptSourceRaw)
        XCTAssertNil(settings.ultraChaptersSourceRaw)
        XCTAssertFalse(settings.ultraInstantUnlock)
    }

    func test_onAFreshInstall_theGaugeIsOff_unpicked_andAbsentFromThePayload() {
        let defaults = Self.isolatedDefaults()
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        XCTAssertFalse(settings.ultraGauge, "default false")
        XCTAssertNil(defaults.object(forKey: "ultraGauge"))
        XCTAssertNil(settings.asProfilePayload()["ultraGauge"], "left out of a push until the listener touches the switch")
    }

    /// The Ultra sponsors block's collapsed state (agreed with the server team): wire
    /// `ultraSponsorsCollapsed`, a plain Bool, default false (expanded). Unpicked it is omitted, so a device that never touched the
    /// toggle never pushes `false` over another device's choice; any write, `false` included, is a pick.
    func test_ultraSponsorsCollapsed_freshInstall_isUnsetAndExpanded() {
        let defaults = Self.isolatedDefaults()
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "ultraSponsorsCollapsed"), "nothing stored: nobody picked it")
        XCTAssertFalse(settings.ultraSponsorsCollapsed, "default false: the block is expanded")
        XCTAssertNil(settings.asProfilePayload()["ultraSponsorsCollapsed"], "left out of a push until the listener touches the toggle")

        settings.ultraSponsorsCollapsed = true
        XCTAssertEqual(settings.asProfilePayload()["ultraSponsorsCollapsed"], .bool(true), "collapsing is a pick, and goes out")

        settings.ultraSponsorsCollapsed = false
        XCTAssertEqual(settings.asProfilePayload()["ultraSponsorsCollapsed"], .bool(false), "expanding again is a pick too")
    }

    /// An absent key reads as the default. The two toggles default to ON, so a fresh install
    /// (no stored key) must read `true`, not the `false` a bare `defaults.bool(forKey:)` would give.
    func test_onAFreshInstall_theTopicKeysReadAsTheirDefaults() {
        let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
        XCTAssertTrue(settings.ultraTopicJumpNote)
        XCTAssertTrue(settings.ultraTopicJumpSound)
        XCTAssertNil(settings.ultraTopicNextRaw)
        XCTAssertFalse(settings.ultraTopicNextLeavesTopic, "unset means the next part, not the next Up Next item")
    }

    func test_theKeys_persistAcrossInstances_andNilRemovesTheStoredKey() {
        let defaults = Self.isolatedDefaults()
        let writer = SettingsManager.withTestAccounts(defaults: defaults)
        writer.ultraTranscriptSourceRaw = "publisher"
        writer.ultraChaptersSourceRaw = "someFutureValue"
        writer.ultraInstantUnlock = true

        let reader = SettingsManager.withTestAccounts(defaults: defaults)
        XCTAssertEqual(reader.ultraTranscriptSourceRaw, "publisher")
        XCTAssertEqual(reader.ultraChaptersSourceRaw, "someFutureValue", "an unknown value is kept exactly as received")
        XCTAssertTrue(reader.ultraInstantUnlock)
        XCTAssertEqual(defaults.string(forKey: "ultraTranscriptSource"), "publisher", "the defaults key is the wire key")

        writer.ultraTranscriptSourceRaw = nil
        XCTAssertNil(defaults.object(forKey: "ultraTranscriptSource"), "nil must remove the stored key, not store an empty string")
        XCTAssertNil(SettingsManager.withTestAccounts(defaults: defaults).ultraTranscriptSourceRaw)
    }

    func test_theTopicKeys_persistAcrossInstances_underTheirWireKeys_andNilRemovesTheStoredKey() {
        let defaults = Self.isolatedDefaults()
        let writer = SettingsManager.withTestAccounts(defaults: defaults)
        writer.ultraTopicJumpNote = false
        writer.ultraTopicJumpSound = false
        writer.ultraTopicNextRaw = "item"

        let reader = SettingsManager.withTestAccounts(defaults: defaults)
        XCTAssertFalse(reader.ultraTopicJumpNote, "an explicit off must not read back as the default")
        XCTAssertFalse(reader.ultraTopicJumpSound)
        XCTAssertEqual(reader.ultraTopicNextRaw, "item")
        XCTAssertTrue(reader.ultraTopicNextLeavesTopic)
        XCTAssertEqual(defaults.object(forKey: "ultraTopicJumpNote") as? Bool, false, "the defaults key is the wire key")
        XCTAssertEqual(defaults.object(forKey: "ultraTopicJumpSound") as? Bool, false)
        XCTAssertEqual(defaults.string(forKey: "ultraTopicNext"), "item")

        writer.ultraTopicJumpNote = true
        XCTAssertTrue(SettingsManager.withTestAccounts(defaults: defaults).ultraTopicJumpNote, "turning it back on persists too")

        writer.ultraTopicNextRaw = nil
        XCTAssertNil(defaults.object(forKey: "ultraTopicNext"), "nil must remove the stored key, not store an empty string")
        XCTAssertFalse(SettingsManager.withTestAccounts(defaults: defaults).ultraTopicNextLeavesTopic)
    }

    /// Next leaves the topic only for the word "item". Any other word (a later build's, a typo, another
    /// case) and unset mean "part".
    func test_ultraTopicNextLeavesTopic_isTrueOnlyForTheWordItem() {
        let rows: [(raw: String?, leaves: Bool)] = [
            (nil, false), ("part", false), ("item", true),
            ("zigzag", false), ("", false), ("Item", false), ("items", false),
        ]
        for row in rows {
            let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
            settings.ultraTopicNextRaw = row.raw
            XCTAssertEqual(settings.ultraTopicNextLeavesTopic, row.leaves, "ultraTopicNext = \(String(describing: row.raw))")
        }
    }

    // MARK: - Payload

    /// An unpicked source key is left out: a device that never chose has no opinion to send, and sending its emitted `"ultra"`
    /// overwrote a `publisher` the listener set on web (the server's global PATCH is a per-key overwrite). A picked or received word goes
    /// out as itself. The two sources and the four unlock and Topics keys (`test_unpickedKeys_areAbsentFromTheProfilePayload`) are the only
    /// conditional keys: every other key is present on a fresh manager, so the three-way merge (which iterates `local.keys`) visits it.
    func test_asProfilePayload_omitsAnUnpickedSource_carriesAPickedOneAsItsWord_andNoOtherKeyIsConditional() {
        let unpicked = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults()).asProfilePayload()
        for key in Self.sourceKeys { XCTAssertNil(unpicked[key], "\(key): nobody picked it, so there is nothing to send") }
        XCTAssertFalse(unpicked.values.contains(.null), "an unpicked key is absent, never a null")

        for key in Self.sourceKeys {
            for word in ["ultra", "publisher", "mine", "someFutureValue"] {
                let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
                Self.setRaw(settings, key, word)
                let payload = settings.asProfilePayload()
                XCTAssertEqual(payload[key], .string(word), "\(key) = \(word): a pick goes out as its word, \"ultra\" included")
                XCTAssertEqual(Set(payload.keys), Set(unpicked.keys).union([key]), "\(key): picking it adds that key and no other")
            }
        }
    }

    func test_asProfilePayload_reEmitsAChosenOrUnknownValueUnchanged() {
        let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
        settings.ultraTranscriptSourceRaw = "someFutureValue"
        settings.ultraChaptersSourceRaw = "publisher"
        settings.ultraInstantUnlock = true
        let payload = settings.asProfilePayload()
        XCTAssertEqual(payload["ultraTranscriptSource"], .string("someFutureValue"), "never coerced to a known value")
        XCTAssertEqual(payload["ultraChaptersSource"], .string("publisher"))
        XCTAssertEqual(payload["ultraInstantUnlock"], .bool(true))
    }

    func test_asProfilePayload_reEmitsAChosenOrUnknownTopicValueUnchanged() {
        for word in ["item", "part", "zigzag"] {
            let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
            settings.ultraTopicJumpNote = false
            settings.ultraTopicJumpSound = false
            settings.ultraTopicNextRaw = word
            let payload = settings.asProfilePayload()
            XCTAssertEqual(payload["ultraTopicNext"], .string(word), "\"\(word)\" is never coerced to a known word")
            XCTAssertEqual(payload["ultraTopicJumpNote"], .bool(false))
            XCTAssertEqual(payload["ultraTopicJumpSound"], .bool(false))
        }
    }

    /// `factoryDefaultProfilePayload` is derived from a fresh `SettingsManager`, so the defaults
    /// enter it with no further change, and `customizedProfileKeys(in:)` pushes none of them until the
    /// user changes one. (This is the no-server-view path: free tier or offline.) The two topic toggles
    /// default to ON, so "at its default" means `true` there.
    func test_aFreshDeviceWithNoServerView_pushesNoUltraKeyAtItsDefault_andPushesAChangedOne() {
        let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
        let profile = "fresh_\(UUID().uuidString)"

        let first = settings.applyFromProfileConfirmingPush(nil, profileName: profile)
        for key in Self.everyKey { XCTAssertNil(first[key], "\(key) is at its default and nobody chose it") }

        settings.ultraTranscriptSourceRaw = "publisher"
        settings.ultraInstantUnlock = true
        settings.ultraTopicJumpSound = false
        settings.ultraTopicNextRaw = "item"
        let second = settings.applyFromProfileConfirmingPush(nil, profileName: profile)
        XCTAssertEqual(second["ultraTranscriptSource"], .string("publisher"), "a changed key goes out")
        XCTAssertEqual(second["ultraInstantUnlock"], .bool(true), "a changed key goes out")
        XCTAssertEqual(second["ultraTopicJumpSound"], .bool(false), "a toggle turned off goes out")
        XCTAssertEqual(second["ultraTopicNext"], .string("item"), "a changed key goes out")
        XCTAssertNil(second["ultraChaptersSource"], "an unchanged key beside them stays out")
        XCTAssertNil(second["ultraTopicJumpNote"], "an unchanged key beside them stays out")
    }

    // MARK: - Applying server values

    /// A fresh device adopts the server wholesale, which runs `applyServerValues` on exactly the
    /// payload given. Any string is stored raw (the readers fall back to the default for a word they do not know); a JSON null or a
    /// value of another type reads as unset, as the web reads it (the key's default), so the previous pick is dropped, not kept.
    func test_applyServerValues_adoptsAnyString_readsNullOrAnyOtherTypeAsUnset() {
        let rows: [(sent: AnyCodableValue, raw: String?, emitted: String?)] = [   // emitted nil = unset: nothing is emitted
            (.string("publisher"), "publisher", "publisher"),
            (.string("ultra"), "ultra", "ultra"),
            (.string("both"), "both", "both"),                                // web's own example of an unknown value
            (.string("someFutureValue"), "someFutureValue", "someFutureValue"),
            (.string("item"), "item", "item"),
            (.string("zigzag"), "zigzag", "zigzag"),                          // an unknown word is stored, never rewritten
            (.null, nil, nil),                                                // a global null is stored and read back
            (.bool(true), nil, nil),                                          // wrong type: unset, like a null
            (.int(3), nil, nil),
        ]
        for key in Self.stringKeys {
            for row in rows {
                let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
                Self.setRaw(settings, key, "local-before")
                let push = Self.reconcile(settings, [key: row.sent], "adopt_\(UUID().uuidString)")
                XCTAssertEqual(Self.raw(settings, key), row.raw, "\(key) <- \(row.sent)")
                XCTAssertEqual(settings.asProfilePayload()[key], row.emitted.map { .string($0) },
                               "\(key) <- \(row.sent): what the next push would re-emit (nothing, for an unset key)")
                XCTAssertNil(push[key], "\(key) <- \(row.sent): a key the server already holds is not pushed back")
            }
        }
    }

    /// Characterization (passes against the code as it stands, so it is not a failing-first test): `mine` is a word like any other. A
    /// server value is stored and re-emitted unchanged, never pushed back, and the resolver reads it as a value for the transcript
    /// only. The pickers write it (iOS is a writer of these keys), so what a picker writes must survive a round trip.
    func test_mine_isStoredAndReEmittedUnchanged_andTheResolverReadsItForTheTranscriptOnly() {
        for key in ["ultraTranscriptSource", "ultraChaptersSource"] {
            let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
            let push = Self.reconcile(settings, [key: .string("mine")], "mine_\(UUID().uuidString)")
            XCTAssertEqual(Self.raw(settings, key), "mine", "\(key): stored as received")
            XCTAssertEqual(settings.asProfilePayload()[key], .string("mine"), "\(key): re-emitted unchanged")
            XCTAssertNil(push[key], "\(key): a key the server already holds is not pushed back")
        }
        XCTAssertEqual(UltraSourceResolver.value("mine", kind: .transcript), .mine)
        XCTAssertNil(UltraSourceResolver.value("mine", kind: .chapters), "a device makes no chapters: a chapters `mine` is a value the key does not know")
    }

    /// A Bool key adopts a Bool; any other type reads as the key's default (the web reads `=== true` for the unlock switch and
    /// `!== false` for the two topic toggles, so a string "false" reads ON), and the previous pick is dropped, not kept. A wrong type
    /// is not an edit, so the key leaves the payload. A null does the same (`test_aServerNull_unpicksAPickedKey_...`).
    func test_theBoolKeys_adoptABool_andOtherTypesReadAsTheDefault() {
        let rows: [(sent: AnyCodableValue, start: Bool, adopted: Bool?)] = [   // adopted nil = read as the key's default
            (.bool(true), false, true),
            (.bool(false), true, false),
            (.string("true"), false, nil),
            (.int(1), false, nil),
            (.string("false"), true, nil),
            (.int(0), true, nil),
            (.string("yes"), true, nil),
            (.string("yes"), false, nil),
            (.int(1), true, nil),
            (.int(0), false, nil),
        ]
        let defaultOn: Set<String> = ["ultraTopicJumpNote", "ultraTopicJumpSound"]
        for key in Self.boolKeys {
            for row in rows {
                let defaults = Self.isolatedDefaults()
                let settings = SettingsManager.withTestAccounts(defaults: defaults)
                Self.setBool(settings, key, row.start)
                _ = Self.reconcile(settings, [key: row.sent], "bool_\(UUID().uuidString)")
                let expected = row.adopted ?? defaultOn.contains(key)
                XCTAssertEqual(Self.bool(settings, key), expected, "\(key) <- \(row.sent) (started \(row.start))")
                if row.adopted == nil {
                    XCTAssertNil(defaults.object(forKey: key), "\(key) <- \(row.sent): un-picked, the stored value is removed")
                    XCTAssertNil(settings.asProfilePayload()[key], "\(key) <- \(row.sent): and the key leaves the payload")
                } else {
                    XCTAssertEqual(settings.asProfilePayload()[key], .bool(expected))
                }
            }
        }
    }

    /// Steady state: web changes keys this device never touched. They are adopted and not echoed back.
    func test_aWebChange_toAnUntouchedKey_isAdopted_andNotEchoedBack() {
        let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
        let profile = "steady_\(UUID().uuidString)"
        var server = settings.asProfilePayload()
        _ = Self.reconcile(settings, server, profile)                         // seeds the base with every default

        server["ultraChaptersSource"] = .string("publisher")
        server["ultraInstantUnlock"] = .bool(true)
        server["ultraTopicJumpNote"] = .bool(false)
        server["ultraTopicJumpSound"] = .bool(false)
        server["ultraTopicNext"] = .string("item")
        let push = Self.reconcile(settings, server, profile)

        XCTAssertEqual(settings.ultraChaptersSourceRaw, "publisher", "web's change to an untouched key is adopted")
        XCTAssertTrue(settings.ultraInstantUnlock)
        XCTAssertFalse(settings.ultraTopicJumpNote)
        XCTAssertFalse(settings.ultraTopicJumpSound)
        XCTAssertTrue(settings.ultraTopicNextLeavesTopic)
        for key in Self.everyKey { XCTAssertNil(push[key], "\(key): an adopted key is not echoed back") }
    }

    /// "Respect `syncConflictStrategy` in all code paths": a key both sides changed since the base, to
    /// different values, is resolved by the strategy, with no Ultra-specific path.
    func test_aGenuineConflict_followsTheConflictStrategy_likeEveryOtherKey() {
        let strategies: [(strategy: SyncStrategy, winnerIsDevice: Bool)] = [(.ask, false), (.serverWins, false), (.deviceWins, true)]
        // (key, this device's choice, the other side's choice: a value this build does not know)
        let keys: [(key: String, device: String, other: String)] = [
            ("ultraTranscriptSource", "publisher", "both"),
            ("ultraTopicNext", "item", "zigzag"),
        ]
        for (key, device, other) in keys {
            for row in strategies {
                let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
                settings.syncConflictStrategy = row.strategy
                let profile = "conflict_\(UUID().uuidString)"
                var server = settings.asProfilePayload()
                _ = Self.reconcile(settings, server, profile)                 // first sync: the base is every default

                Self.setRaw(settings, key, device)                            // this device changes it ...
                server[key] = .string(other)                                  // ... and so does the other side, to a value this build does not know
                let push = Self.reconcile(settings, server, profile)

                let expectedPush: AnyCodableValue? = row.winnerIsDevice ? .string(device) : nil
                XCTAssertEqual(Self.raw(settings, key), row.winnerIsDevice ? device : other, "\(key) [\(row.strategy)]")
                XCTAssertEqual(push[key], expectedPush, "\(key) [\(row.strategy)]")
            }
        }
    }

    // MARK: - The String rule in effectiveBase (an upgrading device)

    /// Scenario: device B already holds a base recorded on 26.10.0, so it has no entry for the three
    /// keys, and web has chosen "publisher" for transcripts. Before the String rule B read its untouched
    /// "ultra" as a local edit: it pushed "ultra" for the two keys the server never held, and under
    /// Keep This Device's it won the conflict and overwrote web's "publisher". With the rule B adopts
    /// the server and says nothing, under every strategy. Deliberate changes still go out afterwards.
    func test_Scenario_upgrade_adoptsTheWebsChoice_andPushesNoneOfTheThreeKeys() throws {
        for strategy in [SyncStrategy.ask, .serverWins, .deviceWins] {
            let device = try Self.upgradedDevice(strategy: strategy, without: Self.ultraKeys)
            var server = device.server
            server["ultraTranscriptSource"] = .string("publisher")           // web's choice; the other two keys are absent

            let push = Self.reconcile(device.settings, server, device.profile)

            XCTAssertEqual(device.settings.ultraTranscriptSourceRaw, "publisher", "[\(strategy)] B must adopt web's choice")
            XCTAssertNil(device.settings.ultraChaptersSourceRaw, "[\(strategy)]")
            for key in Self.ultraKeys {
                XCTAssertNil(push[key], "[\(strategy)] \(key) was pushed: an untouched default went out over web's choice or to a server that had none")
            }

            device.settings.ultraChaptersSourceRaw = "publisher"
            device.settings.ultraInstantUnlock = true
            let second = Self.reconcile(device.settings, server, device.profile)
            XCTAssertEqual(second["ultraChaptersSource"], .string("publisher"), "[\(strategy)] a deliberate change still goes out")
            XCTAssertEqual(second["ultraInstantUnlock"], .bool(true), "[\(strategy)] a deliberate change still goes out")
        }
    }

    /// Scenario: the same upgrade for the topic keys, whose two toggles default to ON. A device
    /// with no base entry for them, none of the three picked, meets web's `false` for the jump sound:
    /// it adopts it and pushes nothing, under every strategy. (The keys are absent from the payload while unpicked, so
    /// `effectiveBase`'s factory-default arms no longer see them, and the adoption comes from the pre-pass.) Deliberate changes still go
    /// out afterwards.
    func test_Scenario_upgrade_aWebFalseForTheJumpSound_isAdopted_andNothingIsPushed() throws {
        for strategy in [SyncStrategy.ask, .serverWins, .deviceWins] {
            let device = try Self.upgradedDevice(strategy: strategy, without: Self.topicKeys)
            var server = device.server
            server["ultraTopicJumpSound"] = .bool(false)                     // web's choice; the other two keys are absent

            let push = Self.reconcile(device.settings, server, device.profile)

            XCTAssertFalse(device.settings.ultraTopicJumpSound, "[\(strategy)] B must adopt web's choice")
            XCTAssertTrue(device.settings.ultraTopicJumpNote, "[\(strategy)] the key the server never held stays at its default")
            XCTAssertNil(device.settings.ultraTopicNextRaw, "[\(strategy)]")
            for key in Self.topicKeys {
                XCTAssertNil(push[key], "[\(strategy)] \(key) was pushed: an untouched default went out over web's choice or to a server that had none")
            }

            device.settings.ultraTopicJumpNote = false
            device.settings.ultraTopicNextRaw = "item"
            let second = Self.reconcile(device.settings, server, device.profile)
            XCTAssertEqual(second["ultraTopicJumpNote"], .bool(false), "[\(strategy)] a deliberate change still goes out")
            XCTAssertEqual(second["ultraTopicNext"], .string("item"), "[\(strategy)] a deliberate change still goes out")
            XCTAssertNil(second["ultraTopicJumpSound"], "[\(strategy)] the adopted key is still not echoed back")
        }
    }

    /// A choice made before the first sync after upgrading is still a choice: only a key sitting AT its
    /// factory default reads as untouched. Beside it, an untouched key is not pushed. For the topic
    /// toggles the choice is `false` (the default is `true`); for the next-word it is "item".
    func test_upgrade_aDeliberateChoiceBeforeTheFirstSync_isStillPushed() throws {
        let device = try Self.upgradedDevice(strategy: .deviceWins, without: Self.everyKey)
        device.settings.ultraTranscriptSourceRaw = "publisher"
        device.settings.ultraInstantUnlock = true
        device.settings.ultraTopicJumpNote = false
        device.settings.ultraTopicNextRaw = "item"

        let push = Self.reconcile(device.settings, device.server, device.profile)  // the server row holds none of the keys

        XCTAssertEqual(push["ultraTranscriptSource"], .string("publisher"))
        XCTAssertEqual(push["ultraInstantUnlock"], .bool(true))
        XCTAssertEqual(push["ultraTopicJumpNote"], .bool(false))
        XCTAssertEqual(push["ultraTopicNext"], .string("item"))
        XCTAssertNil(push["ultraChaptersSource"], "the untouched key beside them is not pushed")
        XCTAssertNil(push["ultraTopicJumpSound"], "the untouched key beside them is not pushed")
    }

    /// Generalised, not special-cased: every String key in the payload with a registered factory default
    /// follows the rule, exactly as the Bool keys do (`VoiceBoostNormalizeSettingsTests`). This changes
    /// behaviour for six keys that exist today, so it is pinned here on four of them.
    func test_upgrade_everyStringKeyAtItsDefault_withNoBaseEntry_adoptsRatherThanPushes() throws {
        let rows: [(key: String, serverValue: String)] = [
            ("glassAppearance", "classic"),       // default "regular"
            ("startPage", "library"),             // default "home"
            ("recentArtworkSize", "small"),       // default "default"
            ("queueRemoval", "remove"),           // default "ask"
        ]
        for row in rows {
            let device = try Self.upgradedDevice(strategy: .deviceWins, without: [row.key])
            var server = device.server
            server[row.key] = .string(row.serverValue)

            let push = Self.reconcile(device.settings, server, device.profile)

            XCTAssertNil(push[row.key], "\(row.key): an untouched default was pushed over another device's choice")
            XCTAssertEqual(device.settings.asProfilePayload()[row.key], .string(row.serverValue),
                           "\(row.key): the server's value was not adopted")
        }
    }

    // MARK: - An unpicked source is no local opinion

    private static func editBase(_ defaults: UserDefaults, profile: String,
                                 _ edit: (inout [String: AnyCodableValue]) -> Void) throws {
        let baseKey = "proSettingsBase_\(profile)"
        var base = try JSONDecoder().decode([String: AnyCodableValue].self,
                                            from: try XCTUnwrap(defaults.data(forKey: baseKey)))
        edit(&base)
        defaults.set(try JSONEncoder().encode(base), forKey: baseKey)
    }

    /// Scenario (a): the legacy-migration branch (no base, first sync already completed) pushes every key that differs from the
    /// server. A device that never picked used to send its emitted `"ultra"` over a `publisher` set on web. It now sends neither source
    /// key, adopts web's word, and stays converged on the cycles after.
    func test_Scenario_aNeverPickedDevice_inTheMigrationBranch_adoptsWebsChoice_andPushesNeitherSourceKey() {
        for strategy in Self.strategies {
            for key in Self.sourceKeys {
                let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
                settings.syncConflictStrategy = strategy
                let profile = "migration_\(UUID().uuidString)"
                settings.markProFirstSyncCompleted(profileName: profile)   // no base, but this profile already synced under the old model
                XCTAssertNil(Self.raw(settings, key), "precondition: nobody picked \(key)")
                var server = settings.asProfilePayload()
                server[key] = .string("publisher")

                for cycle in 1...3 {
                    let push = Self.reconcile(settings, server, profile)
                    let label = "[\(strategy)] \(key) cycle \(cycle)"
                    XCTAssertEqual(Self.raw(settings, key), "publisher", "\(label): web's choice is adopted")
                    for sourceKey in Self.sourceKeys { XCTAssertNil(push[sourceKey], "\(label): \(sourceKey) was pushed") }
                    XCTAssertFalse(push.values.contains(.null), "\(label): a null went out")
                }
            }
        }
    }

    /// Scenario (b): steady state. An older build wrote its emitted `"ultra"` into the base; this device has since had no pick (its
    /// raw is nil, so the key is absent), and web chooses `publisher`. Absence is not a change under any strategy (`.deviceWins` read
    /// it as a local change and kept nothing): web's word is adopted and nothing is pushed.
    func test_Scenario_aNeverPickedDevice_whoseBaseHoldsAnOlderBuildsUltra_adoptsWebsChoice_underEveryStrategy() throws {
        for strategy in Self.strategies {
            for key in Self.sourceKeys {
                let defaults = Self.isolatedDefaults()
                let settings = SettingsManager.withTestAccounts(defaults: defaults)
                settings.syncConflictStrategy = strategy
                let profile = "olderBase_\(UUID().uuidString)"
                let before = settings.asProfilePayload()
                _ = Self.reconcile(settings, before, profile)                       // first sync: a base exists
                try Self.editBase(defaults, profile: profile) { $0[key] = .string("ultra") }   // what the older build left in it
                var server = before
                server[key] = .string("publisher")

                for cycle in 1...3 {
                    let push = Self.reconcile(settings, server, profile)
                    let label = "[\(strategy)] \(key) cycle \(cycle)"
                    XCTAssertEqual(Self.raw(settings, key), "publisher", "\(label): web's choice is adopted")
                    for sourceKey in Self.sourceKeys { XCTAssertNil(push[sourceKey], "\(label): \(sourceKey) was pushed") }
                    XCTAssertFalse(push.values.contains(.null), "\(label): a null went out")
                }
            }
        }
    }

    /// Scenario (c): a pick is an opinion and goes out as its word, in the steady state and in the migration branch, whichever word the
    /// server holds (a pick of "ultra" over web's "publisher" included: returning to the default is a choice).
    func test_aPickedSource_goesOutAsItsWord_whateverTheServerHolds() {
        let rows: [(shape: String, held: String, pick: String)] = [
            ("steady", "ultra", "publisher"), ("steady", "publisher", "ultra"), ("steady", "ultra", "mine"),
            ("migration", "ultra", "publisher"), ("migration", "publisher", "ultra"),
        ]
        for row in rows {
            for key in Self.sourceKeys {
                let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
                settings.syncConflictStrategy = .deviceWins
                let profile = "picked_\(UUID().uuidString)"
                var server = settings.asProfilePayload()
                server[key] = .string(row.held)
                if row.shape == "steady" {
                    _ = Self.reconcile(settings, server, profile)               // first sync adopts the server's word; the base holds it
                    XCTAssertEqual(Self.raw(settings, key), row.held, "precondition: \(row.shape) \(key)")
                } else {
                    settings.markProFirstSyncCompleted(profileName: profile)
                }
                Self.setRaw(settings, key, row.pick)

                let push = Self.reconcile(settings, server, profile)

                XCTAssertEqual(push[key], .string(row.pick), "\(row.shape) \(key): \(row.held) -> \(row.pick) goes out as its word")
                for other in Self.sourceKeys where other != key { XCTAssertNil(push[other], "\(row.shape) \(key): the other source key stays out") }
                XCTAssertFalse(push.values.contains(.null))
            }
        }
    }

    /// The other branches that build a push: a fresh device meeting a server row that lacks the keys, and one with no server view at
    /// all. Neither may seed or send an unpicked source key (the fresh-adopt branch used to seed `"ultra"` to a server without it).
    func test_noBranchSeedsOrSendsAnUnpickedSource_whenTheServerRowLacksTheKeys_orThereIsNoServerView() {
        for shape in ["fresh adopt, server row lacks the keys", "no server view", "migration, server row lacks the keys"] {
            let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
            let profile = "lacks_\(UUID().uuidString)"
            var server = settings.asProfilePayload()
            for key in Self.sourceKeys { server.removeValue(forKey: key) }
            if shape.hasPrefix("migration") { settings.markProFirstSyncCompleted(profileName: profile) }

            let push = shape == "no server view"
                ? settings.applyFromProfileConfirmingPush(nil, profileName: profile)
                : Self.reconcile(settings, server, profile)

            for key in Self.sourceKeys {
                XCTAssertNil(push[key], "\(shape): \(key) was sent")
                XCTAssertNil(Self.raw(settings, key), "\(shape): \(key) was written locally")
            }
            XCTAssertFalse(push.values.contains(.null), "\(shape): a null went out")
        }
    }

    // MARK: - Unpicked unlock and Topics keys stay off the wire

    /// The four keys that join the two sources in being omitted until picked, each with the default a write of it stores and a
    /// server value that differs from it. The server's global PATCH is a per-key overwrite and the web never sends an unedited key
    /// (`withDefaults` puts each default in both its applied state and its base), so a default sent by a device that never chose
    /// would replace another client's pick.
    private static let unpickedRows: [(key: String, defaultValue: AnyCodableValue, remote: AnyCodableValue)] = [
        ("ultraTopicNext", .string("part"), .string("item")),
        ("ultraInstantUnlock", .bool(false), .bool(true)),
        ("ultraTopicJumpNote", .bool(true), .bool(false)),
        ("ultraTopicJumpSound", .bool(true), .bool(false)),
        ("ultraGauge", .bool(false), .bool(true)),
        ("ultraSponsorsCollapsed", .bool(false), .bool(true)),
    ]

    func test_unpickedKeys_areAbsentFromTheProfilePayload() {
        let unpicked = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults()).asProfilePayload()
        for row in Self.unpickedRows { XCTAssertNil(unpicked[row.key], "\(row.key): nobody picked it, so there is nothing to send") }
        XCTAssertFalse(unpicked.values.contains(.null), "an unpicked key is absent, never a null")

        for row in Self.unpickedRows {
            let defaults = Self.isolatedDefaults()
            let settings = SettingsManager.withTestAccounts(defaults: defaults)
            XCTAssertNil(defaults.object(forKey: row.key), "precondition: \(row.key) is unpicked")
            XCTAssertEqual(Self.read(settings, row.key), row.defaultValue, "\(row.key): the getter still reads its default")

            Self.write(settings, row.key, row.defaultValue)

            let payload = settings.asProfilePayload()
            XCTAssertEqual(payload[row.key], row.defaultValue, "\(row.key): writing the default is a pick, and a pick goes out as itself")
            XCTAssertEqual(Set(payload.keys), Set(unpicked.keys).union([row.key]), "\(row.key): picking it adds that key and no other")
        }
    }

    /// The legacy-migration branch (no base, first sync already completed) pushes every key that differs from the server. A device
    /// that never picked used to send its emitted defaults over whatever another client had chosen. It now sends none of the four,
    /// adopts the server's value of each, and stays converged on the cycles after, under every strategy.
    func test_migrationBranch_aNeverPickedDevice_adoptsTheServersValue_andPushesNone() {
        for strategy in Self.strategies {
            let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
            settings.syncConflictStrategy = strategy
            let profile = "migration1b_\(UUID().uuidString)"
            settings.markProFirstSyncCompleted(profileName: profile)   // no base, but this profile already synced under the old model
            var server = settings.asProfilePayload()
            for row in Self.unpickedRows { server[row.key] = row.remote }

            for cycle in 1...3 {
                let push = Self.reconcile(settings, server, profile)
                for row in Self.unpickedRows {
                    let label = "[\(strategy)] \(row.key) cycle \(cycle)"
                    XCTAssertNil(push[row.key], "\(label): was pushed")
                    XCTAssertEqual(Self.read(settings, row.key), row.remote, "\(label): the server's value is adopted")
                    XCTAssertEqual(settings.asProfilePayload()[row.key], row.remote, "\(label): and a received value is carried like a pick")
                }
                XCTAssertFalse(push.values.contains(.null), "[\(strategy)] cycle \(cycle): a null went out")
            }
        }
    }

    /// Steady state (the analogue of scenario (b), above). An older build wrote its emitted default into the base; this device has
    /// since had no pick (the key is absent from its payload), and another client chooses a different value. Absence is not a change
    /// under any strategy: the server's value is adopted and nothing is pushed.
    func test_steadyState_baseHoldsTheDefault_localUnpicked_adoptsRemote_noPush() throws {
        for strategy in Self.strategies {
            for row in Self.unpickedRows {
                let defaults = Self.isolatedDefaults()
                let settings = SettingsManager.withTestAccounts(defaults: defaults)
                settings.syncConflictStrategy = strategy
                let profile = "steady1b_\(UUID().uuidString)"
                let before = settings.asProfilePayload()
                _ = Self.reconcile(settings, before, profile)                       // first sync: a base exists
                try Self.editBase(defaults, profile: profile) { $0[row.key] = row.defaultValue }   // what the older build left in it
                var server = before
                server[row.key] = row.remote

                for cycle in 1...3 {
                    let push = Self.reconcile(settings, server, profile)
                    let label = "[\(strategy)] \(row.key) cycle \(cycle)"
                    XCTAssertEqual(Self.read(settings, row.key), row.remote, "\(label): the server's value is adopted")
                    XCTAssertNil(push[row.key], "\(label): was pushed")
                    XCTAssertFalse(push.values.contains(.null), "\(label): a null went out")
                }
            }
        }
    }

    /// A choice is a choice, even of the default: it is stored, so it goes out. In the migration branch (every local key that differs
    /// from the server is pushed) a pick of the default wins over a different server value, because last write wins.
    func test_aPickedDefault_isPushedOverADifferentRemote() {
        for row in Self.unpickedRows {
            let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
            let profile = "pickedDefault_\(UUID().uuidString)"
            settings.markProFirstSyncCompleted(profileName: profile)
            Self.write(settings, row.key, row.defaultValue)                         // the listener chose the default
            var server = settings.asProfilePayload()
            server[row.key] = row.remote

            let push = Self.reconcile(settings, server, profile)

            XCTAssertEqual(push[row.key], row.defaultValue, "\(row.key): a picked default goes out over a different server value")
            XCTAssertEqual(Self.read(settings, row.key), row.defaultValue, "\(row.key): and the server's value is not adopted over it")
            for other in Self.unpickedRows where other.key != row.key {
                XCTAssertNil(push[other.key], "\(row.key): the unpicked \(other.key) beside it stays out")
            }
        }
    }

    /// The pre-pass adopts only a value of the key's own type: a string for `ultraTopicNext`, a Bool for the other three. Any other
    /// type, and a null, leave the key unpicked and absent, in every branch that builds a push or adopts a server row.
    func test_wrongTypedOrNullRemote_leavesTheKeyUnpicked() {
        let rows: [(key: String, remote: AnyCodableValue)] = [
            ("ultraInstantUnlock", .string("true")), ("ultraInstantUnlock", .int(1)), ("ultraInstantUnlock", .null),
            ("ultraTopicJumpNote", .string("yes")), ("ultraTopicJumpNote", .double(0)), ("ultraTopicJumpNote", .null),
            ("ultraTopicJumpSound", .int(0)), ("ultraTopicJumpSound", .array([.bool(false)])), ("ultraTopicJumpSound", .null),
            ("ultraTopicNext", .bool(true)), ("ultraTopicNext", .int(7)), ("ultraTopicNext", .object([:])), ("ultraTopicNext", .null),
            ("ultraGauge", .string("true")), ("ultraGauge", .int(1)), ("ultraGauge", .null),
            ("ultraSponsorsCollapsed", .string("true")), ("ultraSponsorsCollapsed", .int(1)), ("ultraSponsorsCollapsed", .null),
        ]
        for shape in ["migration", "steady state", "fresh adopt"] {
            for row in rows {
                let defaults = Self.isolatedDefaults()
                let settings = SettingsManager.withTestAccounts(defaults: defaults)
                let profile = "wrongType1b_\(UUID().uuidString)"
                var server = settings.asProfilePayload()
                switch shape {
                case "migration": settings.markProFirstSyncCompleted(profileName: profile)
                case "steady state": _ = Self.reconcile(settings, server, profile)      // a base exists first
                default: break
                }
                server[row.key] = row.remote

                for cycle in 1...3 {
                    let push = Self.reconcile(settings, server, profile)
                    let label = "[\(shape)] \(row.key) <- \(row.remote) cycle \(cycle)"
                    XCTAssertNil(defaults.object(forKey: row.key), "\(label): stayed unpicked")
                    XCTAssertNil(settings.asProfilePayload()[row.key], "\(label): and absent from the payload")
                    XCTAssertNil(push[row.key], "\(label): was pushed")
                    XCTAssertFalse(push.values.contains(.null), "\(label): a null went out")
                }
            }
        }
    }

    /// The other half of the rule above (part of the wrong-type translate fix): the base of an unpicked key follows the
    /// server's value as of the last sync, wrong type or null included, whatever the key. A listener's pick made after that sync is
    /// then a local change against an unchanged server row, so it goes out under every strategy; before, the stale base made it a
    /// conflict that the server's unreadable value won under `.ask` and `.serverWins`, so the pick was never sent.
    func test_anUnpickedKey_whoseServerValueIsUnreadable_stillPushesALaterPick_underEveryStrategy() {
        let rows: [(key: String, unreadable: [AnyCodableValue], pick: AnyCodableValue)] = [
            ("ultraTranscriptSource", [.int(3), .null], .string("publisher")),
            ("ultraChaptersSource", [.bool(true), .null], .string("publisher")),
            ("ultraInstantUnlock", [.string("yes"), .null], .bool(true)),
            ("ultraTopicJumpNote", [.int(0), .null], .bool(false)),
            ("ultraTopicJumpSound", [.array([]), .null], .bool(false)),
            ("ultraTopicNext", [.bool(true), .null], .string("item")),
            ("ultraGauge", [.string("yes"), .null], .bool(true)),
            ("ultraSponsorsCollapsed", [.string("yes"), .null], .bool(true)),
        ]
        for strategy in Self.strategies {
            for row in rows {
                for unreadable in row.unreadable {
                    let defaults = Self.isolatedDefaults()
                    let settings = SettingsManager.withTestAccounts(defaults: defaults)
                    settings.syncConflictStrategy = strategy
                    let profile = "unreadablePick_\(UUID().uuidString)"
                    var server = settings.asProfilePayload()
                    _ = Self.reconcile(settings, server, profile)               // a base exists, with no entry for the key
                    server[row.key] = unreadable
                    let tag = "[\(strategy)] \(row.key) <- \(unreadable)"
                    for cycle in 1...2 {
                        let push = Self.reconcile(settings, server, profile)
                        XCTAssertNil(defaults.object(forKey: row.key), "\(tag) cycle \(cycle): stays unpicked")
                        XCTAssertNil(push[row.key], "\(tag) cycle \(cycle): nothing pushed while unpicked")
                        XCTAssertFalse(push.values.contains(.null), "\(tag) cycle \(cycle): a null went out")
                    }
                    Self.write(settings, row.key, row.pick)
                    let push = Self.reconcile(settings, server, profile)
                    XCTAssertEqual(push[row.key], row.pick, "\(tag): the pick is pushed")
                    XCTAssertEqual(settings.asProfilePayload()[row.key], row.pick, "\(tag): and kept")
                }
            }
        }
    }

    /// A server null un-picks a picked key: the stored value is removed, so the key reads its default,
    /// leaves the payload, and is neither pushed nor read as a deletion. The server stores a global null and the web reads it as the
    /// default, so a device that kept its pick would disagree with it until the listener next changed the switch. The base settles on
    /// the null: no later cycle pushes anything for the key, and a new pick afterwards still goes out. (`ultraTopicNext` un-picks
    /// through its setter, the three Bool keys through their null lines in `applyServerValues`.) Server-apply path only: no setter
    /// takes a reset.
    func test_aServerNull_unpicksAPickedKey_andNothingIsPushed_acrossThreeCycles() {
        for shape in ["steady state: the base holds the pick", "fresh adopt: no base yet"] {
            for strategy in Self.strategies {
                for row in Self.unpickedRows {
                    for pick in [row.defaultValue, row.remote] {
                        let defaults = Self.isolatedDefaults()
                        let settings = SettingsManager.withTestAccounts(defaults: defaults)
                        settings.syncConflictStrategy = strategy
                        let profile = "nullUnpick_\(UUID().uuidString)"
                        Self.write(settings, row.key, pick)
                        var server = settings.asProfilePayload()
                        if shape.hasPrefix("steady") { _ = Self.reconcile(settings, server, profile) }   // a base holding the pick exists
                        server[row.key] = .null
                        XCTAssertNotNil(defaults.object(forKey: row.key), "precondition: \(row.key) is picked")

                        for cycle in 1...3 {
                            let push = Self.reconcile(settings, server, profile)
                            let label = "[\(shape), \(strategy)] \(row.key) picked \(pick), server null, cycle \(cycle)"
                            XCTAssertNil(defaults.object(forKey: row.key), "\(label): is unpicked")
                            XCTAssertNil(settings.asProfilePayload()[row.key], "\(label): and absent from the payload")
                            XCTAssertEqual(Self.read(settings, row.key), row.defaultValue, "\(label): and reads its default")
                            XCTAssertNil(push[row.key], "\(label): was pushed")
                            XCTAssertFalse(push.values.contains(.null), "\(label): a null went out")
                        }

                        Self.write(settings, row.key, pick)                              // the listener picks again
                        let afterwards = Self.reconcile(settings, server, profile)
                        XCTAssertEqual(afterwards[row.key], pick,
                                       "[\(shape), \(strategy)] \(row.key): a pick after the null goes out")
                    }
                }
            }
        }
    }

    /// The branches with no server view (free tier or offline) push through `customizedProfileKeys`, which compares against the
    /// factory default. The four keys are absent from that default, so an unpicked one stays out and a picked one goes out even when
    /// it equals the default: a choice is a choice. Fresh device (no base, never synced) and the legacy-migration branch.
    func test_noServerView_anUnpickedKeyStaysOut_andAPickedDefaultGoesOut() {
        for shape in ["fresh device", "migration: the first sync already completed"] {
            for row in Self.unpickedRows {
                for picked in [false, true] {
                    let settings = SettingsManager.withTestAccounts(defaults: Self.isolatedDefaults())
                    let profile = "noView1b_\(UUID().uuidString)"
                    if shape.hasPrefix("migration") { settings.markProFirstSyncCompleted(profileName: profile) }
                    if picked { Self.write(settings, row.key, row.defaultValue) }

                    let push = settings.applyFromProfileConfirmingPush(nil, profileName: profile)

                    let label = "[\(shape)] \(row.key) \(picked ? "picked at its default" : "unpicked")"
                    XCTAssertEqual(push[row.key], picked ? row.defaultValue : nil, "\(label)")
                    for other in Self.unpickedRows where other.key != row.key {
                        XCTAssertNil(push[other.key], "\(label): the unpicked \(other.key) beside it stays out")
                    }
                    XCTAssertFalse(push.values.contains(.null), "\(label): a null went out")
                }
            }
        }
    }

    /// Guard: the pre-pass table and `applyServerValues` are two places that each need a line per key, and `accepts(_:)` repeats the
    /// type test `applyServerValues` makes. A row added without its apply line would log "adopted" every cycle and adopt nothing.
    /// Every row must store a value of its own type, in both the pre-pass and the fresh-adopt branch, and read it back.
    func test_everyOmittedUntilPickedRow_actuallyAdoptsAValueOfItsOwnType() {
        XCTAssertFalse(SettingsManager.omittedUntilPicked.isEmpty, "the table is the thing under test")
        for row in SettingsManager.omittedUntilPicked {
            let samples: [AnyCodableValue]
            switch row {
            case .string: samples = [.string("item"), .string("zigzag")]
            case .bool: samples = [.bool(true), .bool(false)]
            case .integer(_, let range, _): samples = [.int(range.lowerBound), .int(range.upperBound)]
            }
            XCTAssertFalse(row.accepts(.null), "\(row.wireKey): a null is not a value of its own type")
            for sample in samples {
                XCTAssertTrue(row.accepts(sample), "\(row.wireKey): \(sample) is the row's own type")
                for shape in ["pre-pass: the migration branch", "fresh adopt"] {
                    let defaults = Self.isolatedDefaults()
                    let settings = SettingsManager.withTestAccounts(defaults: defaults)
                    let profile = "tableGuard_\(UUID().uuidString)"
                    if shape.hasPrefix("pre-pass") { settings.markProFirstSyncCompleted(profileName: profile) }
                    XCTAssertNil(defaults.object(forKey: row.wireKey), "precondition: \(row.wireKey) is unpicked")

                    let push = Self.reconcile(settings, [row.wireKey: sample], profile)

                    let label = "[\(shape)] \(row.wireKey) <- \(sample)"
                    XCTAssertNotNil(defaults.object(forKey: row.wireKey),
                                    "\(label): nothing was stored; the row needs its line in applyServerValues")
                    XCTAssertEqual(settings.asProfilePayload()[row.wireKey], sample, "\(label): and it is carried like a pick")
                    XCTAssertNil(push[row.wireKey], "\(label): and not pushed back")
                }
            }
            // The null leg: a picked row is un-picked by a server null, so a row added to the table without its null line
            // would keep the pick and push it back.
            let defaults = Self.isolatedDefaults()
            let settings = SettingsManager.withTestAccounts(defaults: defaults)
            let profile = "tableGuardNull_\(UUID().uuidString)"
            _ = Self.reconcile(settings, [row.wireKey: samples[0]], profile)
            XCTAssertNotNil(defaults.object(forKey: row.wireKey), "\(row.wireKey): precondition: the pick is stored")
            let push = Self.reconcile(settings, [row.wireKey: .null], profile)
            XCTAssertNil(defaults.object(forKey: row.wireKey), "\(row.wireKey): a server null un-picks it; the row needs its null line in applyServerValues")
            XCTAssertNil(settings.asProfilePayload()[row.wireKey], "\(row.wireKey): and it leaves the payload")
            XCTAssertNil(push[row.wireKey], "\(row.wireKey): and nothing is pushed back")
        }
    }

    // MARK: - A server null

    /// Scenario (a three-cycle null scenario, written against the code): another client stored a JSON null for every string key. The device reads null as
    /// unset (the raw is nil, and the payload holds no entry for the key: an unpicked key is absent) and, on every
    /// cycle, pushes nothing. One might expect "ultra" to be pushed once on the second cycle; it is not, because an unset key is
    /// never in the payload to be pushed, and it is never visited by the merge loop (its base entry only follows the server's null).
    func test_Scenario_aServerNull_readsAsUnset_andIsNeverPushedBack_acrossThreeCycles() throws {
        for strategy in [SyncStrategy.ask, .serverWins, .deviceWins] {
            let device = try Self.upgradedDevice(strategy: strategy, without: Self.everyKey)
            var server = device.server
            for key in Self.stringKeys { server[key] = .null }

            for cycle in 1...3 {
                let push = Self.reconcile(device.settings, server, device.profile)
                for key in Self.stringKeys {
                    XCTAssertNil(push[key], "[\(strategy)] cycle \(cycle): \(key) was pushed back over a server null")
                    XCTAssertNil(Self.raw(device.settings, key), "[\(strategy)] cycle \(cycle): a null reads as unset")
                    XCTAssertNil(device.settings.asProfilePayload()[key],
                                 "[\(strategy)] cycle \(cycle): an unset key emits nothing")
                }
            }
        }
    }

    // MARK: - A wrong type or an unknown word

    /// Scenario: the server row holds `ultraTopicJumpNote: "yes"`, `ultraTopicJumpSound: 0` and
    /// `ultraTopicNext: "zigzag"`, a wrong type twice and an unknown word. They read as the
    /// default and are never rewritten. Across three sync cycles, on a device that never recorded the keys
    /// and on one that did, under every strategy: the push carries none of the three keys, the toggles
    /// still read `true`, and Next still means "part" (`ultraTopicNextLeavesTopic == false`) while the
    /// unknown word itself is kept and re-emitted exactly as received.
    func test_Scenario_aWrongTypeOrUnknownWord_isNeverPushedBack_acrossThreeCycles() throws {
        for strategy in [SyncStrategy.ask, .serverWins, .deviceWins] {
            for shape in ["upgraded: no base entry for the keys", "seeded: a fresh sync's base",
                          "older build: the base holds each default"] {
                let device: UpgradedDevice
                if shape.hasPrefix("upgraded") {
                    device = try Self.upgradedDevice(strategy: strategy, without: Self.topicKeys)
                } else {
                    let defaults = Self.isolatedDefaults()
                    let fresh = SettingsManager.withTestAccounts(defaults: defaults)
                    fresh.syncConflictStrategy = strategy
                    let profile = "wrongType_\(UUID().uuidString)"
                    let seeded = fresh.asProfilePayload()
                    _ = Self.reconcile(fresh, seeded, profile)                // a fresh sync: no unpicked key is in the base
                    if shape.hasPrefix("older") {                             // what an older build's always-present default left in it
                        try Self.editBase(defaults, profile: profile) { base in
                            for row in Self.unpickedRows where Self.topicKeys.contains(row.key) { base[row.key] = row.defaultValue }
                        }
                    }
                    device = UpgradedDevice(settings: fresh, profile: profile, server: seeded)
                }
                let (settings, profile) = (device.settings, device.profile)
                var server = device.server
                server["ultraTopicJumpNote"] = .string("yes")
                server["ultraTopicJumpSound"] = .int(0)
                server["ultraTopicNext"] = .string("zigzag")

                for cycle in 1...3 {
                    let push = Self.reconcile(settings, server, profile)
                    let label = "[\(strategy), \(shape)] cycle \(cycle)"
                    for key in Self.topicKeys { XCTAssertNil(push[key], "\(label): \(key) was pushed back") }
                    XCTAssertTrue(settings.ultraTopicJumpNote, "\(label): a string reads as the default, on")
                    XCTAssertTrue(settings.ultraTopicJumpSound, "\(label): a number reads as the default, on")
                    XCTAssertFalse(settings.ultraTopicNextLeavesTopic, "\(label): an unknown word means the next part")
                    XCTAssertEqual(settings.ultraTopicNextRaw, "zigzag", "\(label): the unknown word is kept as received")
                    let payload = settings.asProfilePayload()
                    XCTAssertNil(payload["ultraTopicJumpNote"], "\(label): a wrong type is not adopted, so the key stays unpicked and absent")
                    XCTAssertNil(payload["ultraTopicJumpSound"], "\(label)")
                    XCTAssertEqual(payload["ultraTopicNext"], .string("zigzag"), "\(label): never rewritten")
                }
            }
        }
    }

    // MARK: - A wrong-type server value reads as the key's default (26.11.0; the web's rule per key)

    /// One row per Ultra global key. `wrongTypes` are values of another type, which un-pick the key; `outOfVocabulary` are strings
    /// the web cannot read for the key, which are stored raw (never rewritten) and read as the default by the real readers.
    /// `previous` and `pick` are values a listener writes through the key's setter; `validServer` is a readable, non-default value.
    private struct WrongTypeRow {
        let key: String
        let wrongTypes: [AnyCodableValue]
        let outOfVocabulary: [String]
        let previous: AnyCodableValue
        let pick: AnyCodableValue
        let validServer: AnyCodableValue
        let defaultValue: AnyCodableValue
        /// What the key reads as through the app's own readers (binding, getter), not through the raw stored value.
        let read: (SettingsManager) -> AnyCodableValue
        var unreadable: [AnyCodableValue] { wrongTypes + outOfVocabulary.map { .string($0) } }
    }

    private static func wrongTypeRows() -> [WrongTypeRow] {
        let notString: [AnyCodableValue] = [.bool(true), .int(3), .double(1.5), .array([.string("ultra")]), .object(["source": .string("ultra")])]
        let notBool: [AnyCodableValue] = [.string("true"), .string("false"), .string("yes"), .int(0), .int(1), .double(1.0),
                                          .array([.bool(false)]), .object(["on": .bool(false)])]
        func source(_ kind: UltraSourceKind) -> (SettingsManager) -> AnyCodableValue {
            { .string(UltraSourceSettings.globalBinding($0, kind: kind).wrappedValue.rawValue) }
        }
        return [
            WrongTypeRow(key: "ultraTranscriptSource", wrongTypes: notString, outOfVocabulary: ["zigzag", "Ultra", ""],
                         previous: .string("publisher"), pick: .string("mine"), validServer: .string("publisher"),
                         defaultValue: .string("ultra"), read: source(.transcript)),
            // `mine` is a transcript word only: on the chapters key it is a word the web cannot read, so it reads as the default.
            WrongTypeRow(key: "ultraChaptersSource", wrongTypes: notString, outOfVocabulary: ["zigzag", "mine", ""],
                         previous: .string("publisher"), pick: .string("ultra"), validServer: .string("publisher"),
                         defaultValue: .string("ultra"), read: source(.chapters)),
            WrongTypeRow(key: "ultraInstantUnlock", wrongTypes: notBool, outOfVocabulary: [],
                         previous: .bool(true), pick: .bool(false), validServer: .bool(true),
                         defaultValue: .bool(false), read: { .bool($0.ultraInstantUnlock) }),
            WrongTypeRow(key: "ultraTopicJumpNote", wrongTypes: notBool, outOfVocabulary: [],
                         previous: .bool(false), pick: .bool(true), validServer: .bool(false),
                         defaultValue: .bool(true), read: { .bool($0.ultraTopicJumpNote) }),
            WrongTypeRow(key: "ultraTopicJumpSound", wrongTypes: notBool, outOfVocabulary: [],
                         previous: .bool(false), pick: .bool(true), validServer: .bool(false),
                         defaultValue: .bool(true), read: { .bool($0.ultraTopicJumpSound) }),
            WrongTypeRow(key: "ultraTopicNext", wrongTypes: notString, outOfVocabulary: ["zigzag", "Item", ""],
                         previous: .string("item"), pick: .string("part"), validServer: .string("item"),
                         defaultValue: .string("part"), read: { .string(UltraTopicSettings.nextBinding($0).wrappedValue) }),
        ]
    }

    /// A device whose six keys are all picked (a previous value, not the default) and synced once, so each has a base entry.
    private static func syncedDevice(_ rows: [WrongTypeRow], strategy: SyncStrategy = .ask, baseline: Bool = true)
        -> (settings: SettingsManager, defaults: UserDefaults, profile: String, server: [String: AnyCodableValue]) {
        let defaults = isolatedDefaults()
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        settings.syncConflictStrategy = strategy
        for row in rows { write(settings, row.key, row.previous) }
        let profile = "wrongType26_11_\(UUID().uuidString)"
        let server = settings.asProfilePayload()
        if baseline {
            _ = reconcile(settings, server, profile)               // a fresh adopt: every pick is in the base
            _ = reconcile(settings, server, profile)               // steady state, converged
        }
        return (settings, defaults, profile, server)
    }

    /// The core contract: a picked key whose server value is of another type reads as its default on this sync and on every later
    /// one, is un-picked (nothing stored, out of the payload), and never has a value or a null pushed. The other five keys keep
    /// their picks. Both the steady-state merge and the first reconcile (fresh adopt) are covered.
    func test_wrongTypeFromTheServer_afterAPick_readsTheDefault_andNothingIsEverPushed() {
        let rows = Self.wrongTypeRows()
        for shape in ["steady state", "first reconcile"] {
            for row in rows {
                for wrong in row.wrongTypes {
                    let device = Self.syncedDevice(rows, baseline: shape == "steady state")
                    var server = device.server
                    server[row.key] = wrong
                    for cycle in 1...3 {
                        let push = Self.reconcile(device.settings, server, device.profile)
                        let tag = "[\(shape)] \(row.key) <- \(wrong) cycle \(cycle)"
                        XCTAssertNil(device.defaults.object(forKey: row.key), "\(tag): un-picked, the stored value is removed")
                        XCTAssertNil(device.settings.asProfilePayload()[row.key], "\(tag): and out of the payload")
                        XCTAssertEqual(row.read(device.settings), row.defaultValue, "\(tag): reads the default")
                        XCTAssertNil(push[row.key], "\(tag): no value pushed")
                        XCTAssertFalse(push.values.contains(.null), "\(tag): no null pushed")
                        for other in rows where other.key != row.key {
                            XCTAssertEqual(other.read(device.settings), other.previous, "\(tag): \(other.key) is untouched")
                        }
                    }
                }
            }
        }
    }

    /// A string outside the key's vocabulary is a string, so it is stored exactly as received (never rewritten) and re-emitted
    /// unchanged; the real readers (the picker's binding, the getter, `UltraSourceResolver`) fall back to the default, which is how
    /// the web reads it. Nothing is pushed, and a chapters `mine` reads as Ultra.
    func test_anOutOfVocabularyString_isKeptRaw_readsTheDefault_andNothingIsPushed() {
        let rows = Self.wrongTypeRows()
        for row in rows where !row.outOfVocabulary.isEmpty {
            for word in row.outOfVocabulary {
                let device = Self.syncedDevice(rows)
                var server = device.server
                server[row.key] = .string(word)
                for cycle in 1...3 {
                    let push = Self.reconcile(device.settings, server, device.profile)
                    let tag = "\(row.key) <- \(word.debugDescription) cycle \(cycle)"
                    XCTAssertEqual(device.defaults.string(forKey: row.key), word, "\(tag): stored as received")
                    XCTAssertEqual(device.settings.asProfilePayload()[row.key], .string(word), "\(tag): re-emitted unchanged")
                    XCTAssertEqual(row.read(device.settings), row.defaultValue, "\(tag): reads the default")
                    XCTAssertNil(push[row.key], "\(tag): not pushed back")
                    XCTAssertFalse(push.values.contains(.null), tag)
                }
            }
        }
        XCTAssertNil(UltraSourceResolver.value("mine", kind: .chapters))
        XCTAssertEqual(UltraSourceResolver.wanted(kind: .chapters, episodeChoice: nil, podcastOverride: nil, global: "mine"), .ultra)
    }

    /// `ultraTopicNext` ties the picker to what Next does: any non-`item` word, an unknown future one included, means the next part.
    func test_topicNext_anUnknownWordOrWrongType_meansThePart() {
        for unreadable in Self.wrongTypeRows().first(where: { $0.key == "ultraTopicNext" })?.unreadable ?? [] {
            let device = Self.syncedDevice(Self.wrongTypeRows())
            var server = device.server
            server["ultraTopicNext"] = unreadable
            _ = Self.reconcile(device.settings, server, device.profile)
            XCTAssertFalse(device.settings.ultraTopicNextLeavesTopic, "\(unreadable): Next goes to the next part")
            XCTAssertEqual(UltraTopicSettings.nextBinding(device.settings).wrappedValue, "part", "\(unreadable): and the picker shows it")
        }
    }

    /// A listener pick made while the server still holds an unreadable value (a wrong type, or a word the web cannot read) is a
    /// real edit and goes out under every strategy, including a pick of the default; once the server has it nothing more is sent.
    func test_unreadableServerValue_thenAPick_isPushed_underEveryStrategy() {
        let rows = Self.wrongTypeRows()
        for strategy in Self.strategies {
            for row in rows {
                for unreadable in row.unreadable {
                    let device = Self.syncedDevice(rows, strategy: strategy)
                    var server = device.server
                    server[row.key] = unreadable
                    let tag = "[\(strategy)] \(row.key) <- \(unreadable)"
                    for _ in 1...2 { _ = Self.reconcile(device.settings, server, device.profile) }
                    Self.write(device.settings, row.key, row.pick)
                    let push = Self.reconcile(device.settings, server, device.profile)
                    XCTAssertEqual(push[row.key], row.pick, "\(tag): the pick is pushed")
                    XCTAssertEqual(row.read(device.settings), row.pick, "\(tag): and kept")
                    XCTAssertFalse(push.values.contains(.null), tag)
                    server[row.key] = row.pick                                  // the server took it
                    XCTAssertNil(Self.reconcile(device.settings, server, device.profile)[row.key], "\(tag): nothing more once the server has it")
                }
            }
        }
    }

    /// A readable server value arriving after an unreadable one applies normally and is not pushed back.
    func test_unreadableServerValue_thenAValidOne_applies() {
        let rows = Self.wrongTypeRows()
        for row in rows {
            for unreadable in row.unreadable {
                let device = Self.syncedDevice(rows)
                var server = device.server
                server[row.key] = unreadable
                for _ in 1...2 { _ = Self.reconcile(device.settings, server, device.profile) }
                server[row.key] = row.validServer
                let push = Self.reconcile(device.settings, server, device.profile)
                let tag = "\(row.key) <- \(unreadable), then \(row.validServer)"
                XCTAssertEqual(row.read(device.settings), row.validServer, "\(tag): applied")
                XCTAssertEqual(device.settings.asProfilePayload()[row.key], row.validServer, "\(tag): and carried like a pick")
                XCTAssertNil(push[row.key], "\(tag): and not pushed back")
            }
        }
    }

    /// Part of the wrong-type translate fix. The migration branch (no base, or one that fails to decode) must record the
    /// server's unreadable value for an unpicked key, so a pick made BEFORE the next sync is a change against a server row that has
    /// not moved, and goes out under every strategy. The branch itself pushes nothing for the key.
    func test_migrationBranch_aPickBeforeTheNextSync_isPushed_underEveryStrategy() {
        let rows = Self.wrongTypeRows()
        for shape in ["the first sync was done and no base was kept", "the saved base fails to decode"] {
            for strategy in Self.strategies {
                for row in rows {
                    for wrong in row.wrongTypes {
                        let defaults = Self.isolatedDefaults()
                        let settings = SettingsManager.withTestAccounts(defaults: defaults)
                        settings.syncConflictStrategy = strategy
                        let profile = "wrongTypeMigration_\(UUID().uuidString)"
                        settings.markProFirstSyncCompleted(profileName: profile)
                        if shape.hasSuffix("decode") { defaults.set(Data("not json".utf8), forKey: "proSettingsBase_\(profile)") }
                        var server = settings.asProfilePayload()
                        server[row.key] = wrong
                        let tag = "[\(shape), \(strategy)] \(row.key) <- \(wrong)"

                        let migration = Self.reconcile(settings, server, profile)
                        XCTAssertNil(migration[row.key], "\(tag): the migration branch pushes nothing for the key")
                        XCTAssertFalse(migration.values.contains(.null), tag)
                        XCTAssertNil(defaults.object(forKey: row.key), "\(tag): stays unpicked")

                        Self.write(settings, row.key, row.pick)                 // before the next sync
                        let push = Self.reconcile(settings, server, profile)
                        XCTAssertEqual(push[row.key], row.pick, "\(tag): the pick made before the next sync is pushed")
                        XCTAssertEqual(row.read(settings), row.pick, "\(tag): and kept")
                    }
                }
            }
        }
    }

    // MARK: - Helpers (private to this file, as the repo's test doubles are)

    private struct UpgradedDevice {
        let settings: SettingsManager
        let profile: String
        let server: [String: AnyCodableValue]
    }

    /// A device that last synced on 26.10.0: its merge base and the server row hold every key except `keys`.
    private static func upgradedDevice(strategy: SyncStrategy, without keys: [String]) throws -> UpgradedDevice {
        let profile = "ultraUpgrade_\(UUID().uuidString)"
        let defaults = isolatedDefaults()
        let settings = SettingsManager.withTestAccounts(defaults: defaults)
        settings.syncConflictStrategy = strategy
        var server = settings.asProfilePayload()
        for key in keys { server.removeValue(forKey: key) }                   // the row as 26.10.0 devices left it
        try recordBase(without: keys, for: settings, defaults: defaults, profile: profile, server: server)
        return UpgradedDevice(settings: settings, profile: profile, server: server)
    }

    /// The profile base a device recorded before a key existed: everything it knew then, and no entry
    /// at all for the keys it did not. (Same shape as `VoiceBoostNormalizeSettingsTests.recordBase`.)
    private static func recordBase(without keys: [String], for settings: SettingsManager,
                                   defaults: UserDefaults, profile: String,
                                   server: [String: AnyCodableValue]) throws {
        _ = reconcile(settings, server, profile)
        let baseKey = "proSettingsBase_\(profile)"
        var base = try JSONDecoder().decode([String: AnyCodableValue].self,
                                            from: try XCTUnwrap(defaults.data(forKey: baseKey)))
        for key in keys {
            // An unpicked source key is not in the payload, so a base recorded from it never held the key.
            let carried = settings.asProfilePayload()[key] != nil
            let removed = base.removeValue(forKey: key)
            if carried { XCTAssertNotNil(removed, "precondition: \(key) was in the base") }
        }
        defaults.set(try JSONEncoder().encode(base), forKey: baseKey)
    }

    private static func reconcile(_ settings: SettingsManager, _ server: [String: AnyCodableValue],
                                  _ profile: String) -> [String: AnyCodableValue] {
        settings.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: profile, payload: server, updatedAt: nil), profileName: profile)
    }

    /// The raw stored word of a String key (`nil` = unset).
    private static func raw(_ settings: SettingsManager, _ key: String) -> String? {
        switch key {
        case "ultraTranscriptSource": settings.ultraTranscriptSourceRaw
        case "ultraChaptersSource": settings.ultraChaptersSourceRaw
        default: settings.ultraTopicNextRaw
        }
    }

    private static func setRaw(_ settings: SettingsManager, _ key: String, _ value: String?) {
        switch key {
        case "ultraTranscriptSource": settings.ultraTranscriptSourceRaw = value
        case "ultraChaptersSource": settings.ultraChaptersSourceRaw = value
        default: settings.ultraTopicNextRaw = value
        }
    }

    private static func bool(_ settings: SettingsManager, _ key: String) -> Bool {
        switch key {
        case "ultraInstantUnlock": settings.ultraInstantUnlock
        case "ultraTopicJumpNote": settings.ultraTopicJumpNote
        case "ultraGauge": settings.ultraGauge
        case "ultraSponsorsCollapsed": settings.ultraSponsorsCollapsed
        default: settings.ultraTopicJumpSound
        }
    }

    private static func setBool(_ settings: SettingsManager, _ key: String, _ value: Bool) {
        switch key {
        case "ultraInstantUnlock": settings.ultraInstantUnlock = value
        case "ultraTopicJumpNote": settings.ultraTopicJumpNote = value
        case "ultraGauge": settings.ultraGauge = value
        case "ultraSponsorsCollapsed": settings.ultraSponsorsCollapsed = value
        default: settings.ultraTopicJumpSound = value
        }
    }

    /// What the key reads as, its default when unpicked (a String key reads its word, `"part"` for Next).
    private static func read(_ settings: SettingsManager, _ key: String) -> AnyCodableValue {
        key == "ultraTopicNext" ? .string(settings.ultraTopicNextRaw ?? "part") : .bool(bool(settings, key))
    }

    /// Writes through the key's setter, as a picker does.
    private static func write(_ settings: SettingsManager, _ key: String, _ value: AnyCodableValue) {
        switch value {
        case .string(let word): setRaw(settings, key, word)
        case .bool(let flag): setBool(settings, key, flag)
        default: XCTFail("\(key): not a value a setter takes")
        }
    }

    private static func isolatedDefaults() -> UserDefaults {
        let suite = "SettingsSyncUltraKeysTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}
