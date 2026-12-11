import XCTest
@testable import YourPods

/// `completionRemainingSeconds` — "how near the end counts as finished", the third clause
/// of `EpisodeCompletionRule.effectiveCompletionThreshold`.
///
/// ## Why these run against an isolated `UserDefaults` suite
///
/// Around twenty test files write to `.standard`, so a default read there tells you what
/// some other class left behind, not what a fresh install does. The one assertion this
/// whole file exists to make — *an untouched device reports 60* — is exactly the assertion
/// `.standard` cannot make honestly. Every test here builds its own suite.
///
/// ## The default is 60, and reading it the obvious way returns the wrong number
///
/// Its neighbours `skipIntroSeconds` / `skipOutroSeconds` use `defaults.integer(forKey:)`,
/// which returns `0` for an absent key — correct for them, because `0` *is* their default
/// and also their "off" value. Here the two are different: `0` means "this clause is off,
/// only 95% and the outro apply" and `60` means "untouched". `integer(forKey:)` cannot tell
/// them apart, so this property reads through `object(forKey:) as? Int ?? 60` like
/// `skipForwardSeconds` does. Two tests below pin both halves of that distinction; either
/// one alone passes against the wrong implementation.
final class CompletionRemainingSettingTests: XCTestCase {

    // MARK: - The default

    func test_default_isSixtySeconds_whenNothingIsStored() {
        XCTAssertEqual(SettingsManager(defaults: Self.isolatedDefaults()).completionRemainingSeconds, 60,
                       "an untouched device counts an episode finished with a minute left")
    }

    /// EDGE: `0` is a meaningful value here — "off" — and must not read back as the default.
    ///
    /// This is the test that fails against `defaults.integer(forKey:)`: that reads an absent
    /// key and a stored `0` identically, so a user who turns the clause off gets it silently
    /// turned back on at 60 the next time the property is read.
    func test_anExplicitZero_survivesTheRoundTrip_ratherThanReadingAsTheDefault() {
        let settings = SettingsManager(defaults: Self.isolatedDefaults())
        settings.completionRemainingSeconds = 0
        XCTAssertEqual(settings.completionRemainingSeconds, 0,
                       "zero means the clause is off — an absent key is what means 60")
    }

    func test_roundTripsAStoredValue() {
        let settings = SettingsManager(defaults: Self.isolatedDefaults())
        for value in [15, 30, 60, 120, 600] {
            settings.completionRemainingSeconds = value
            XCTAssertEqual(settings.completionRemainingSeconds, value, "stored \(value)")
        }
    }

    // MARK: - Push

    /// The key is unconditional, like every other scalar in the payload.
    ///
    /// A payload that omits a key at its default value is indistinguishable, on the server,
    /// from a client too old to know the key — and the global settings path merges with a
    /// bare `||`, so omission never clears anything. Sending it always is what lets another
    /// device tell "this device wants 60" from "this device has never heard of the setting."
    func test_asProfilePayload_alwaysCarriesCompletionRemainingSec() {
        let settings = SettingsManager(defaults: Self.isolatedDefaults())

        XCTAssertEqual(settings.asProfilePayload()["completionRemainingSec"], .int(60),
                       "the default value is still sent — omitting it is not how a default is expressed here")

        settings.completionRemainingSeconds = 0
        XCTAssertEqual(settings.asProfilePayload()["completionRemainingSec"], .int(0),
                       "and zero is sent as zero, not dropped as falsy")
    }

    // MARK: - Pull

    /// Numeric keys tolerate either JSON encoding, as `applyServerValues` promises in its
    /// doc comment. A server or a web client that serialises `45` as `45.0` must still land.
    func test_applyFromProfile_adoptsTheServerValue_fromEitherNumericEncoding() {
        for encoded in [AnyCodableValue.int(45), .double(45)] {
            let settings = SettingsManager(defaults: Self.isolatedDefaults())
            settings.applyFromProfileConfirmingPush(
                ProProfileSettings(profileName: "default",
                                   payload: ["completionRemainingSec": encoded],
                                   updatedAt: nil),
                profileName: "default"
            )
            XCTAssertEqual(settings.completionRemainingSeconds, 45, "server sent \(encoded)")
        }
    }

    // MARK: - The three-way merge (plan step 2.5)

    /// A device sitting at the factory default must ADOPT a server value, not push over it.
    ///
    /// The mechanism is `factoryDefaultProfilePayload`, which builds its reference blob from
    /// a probe `SettingsManager` on a throwaway suite — so a newly added key acquires its
    /// factory default there automatically and reads as uncustomized without anyone
    /// maintaining a list. This test is what would notice if that ever stopped being true:
    /// the failure mode is a fleet of devices each shouting 60 at a server set to 30.
    func test_aDeviceAtTheDefault_adoptsTheServerValue_ratherThanPushingItsOwn() {
        let settings = SettingsManager(defaults: Self.isolatedDefaults())
        let profile = "merge_\(UUID().uuidString)"

        let push = settings.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: profile,
                               payload: ["completionRemainingSec": .int(30)],
                               updatedAt: nil),
            profileName: profile
        )

        XCTAssertEqual(settings.completionRemainingSeconds, 30, "the server view wins on a fresh adopt")
        XCTAssertNil(push["completionRemainingSec"],
                     "and nothing is pushed back — the server already has the value we just took")
    }

    /// The mirror case: a server that has never heard of the key gets seeded with ours, when this device set it.
    ///
    /// This is the mixed-version window. Until every device and the web client write the
    /// key, the server payload simply lacks it, and the first upgraded device supplies it. A device still on the
    /// built-in default supplies nothing: a fresh device never pushes a default.
    func test_aServerWithoutTheKey_isSeededFromThisDevice() {
        let settings = SettingsManager(defaults: Self.isolatedDefaults())
        let profile = "seed_\(UUID().uuidString)"
        settings.completionRemainingSeconds = 90

        let push = settings.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: profile, payload: ["skipOutroSec": .int(15)], updatedAt: nil),
            profileName: profile
        )

        XCTAssertEqual(push["completionRemainingSec"], .int(90),
                       "a key the server lacks is seeded from a value set here, so an older server converges")

        let untouched = SettingsManager(defaults: Self.isolatedDefaults())
        let untouchedPush = untouched.applyFromProfileConfirmingPush(
            ProProfileSettings(profileName: profile + "-default", payload: ["skipOutroSec": .int(15)], updatedAt: nil),
            profileName: profile + "-default"
        )
        XCTAssertNil(untouchedPush["completionRemainingSec"], "a built-in default is never seeded")
    }

    // MARK: - Stepper reachability

    /// The Stepper's own bounds, not just the underlying storage.
    ///
    /// `completionRemainingSeconds` itself round-trips any `Int` — see
    /// `test_roundTripsAStoredValue` above, which stores 600 with no clamp. The reachability
    /// constraint lives entirely in the `Stepper`'s `in:`/`step:` arguments in
    /// `SettingsView.swift`, which is why this reads the source rather than the property: a
    /// unit test against `SettingsManager` alone cannot see a UI-only bound.
    ///
    /// Web ships a free 0–999 integer with no step. iOS's Skip Intro / Skip Outro steppers,
    /// immediately above this one in the same view, already use `0...999, step: 5` — this
    /// stepper should match its neighbours rather than its own narrower `0...600, step: 15`,
    /// which leaves 601–999 unreachable from the UI and uses a coarser grid than either
    /// neighbour.
    func test_stepperRange_matchesItsNeighbours_notANarrowerGrid() throws {
        let source = try settingsViewSource()

        guard let stepperStart = source.range(of: "get: { settings.completionRemainingSeconds }") else {
            return XCTFail("completionRemainingSeconds Stepper not found in SettingsView.swift — this scan is misrooted")
        }
        guard let boundsEnd = source.range(of: ") {", range: stepperStart.upperBound..<source.endIndex) else {
            return XCTFail("could not find the end of the completionRemainingSeconds Stepper's bounds")
        }
        let bounds = String(source[stepperStart.upperBound..<boundsEnd.lowerBound])

        XCTAssertTrue(bounds.contains("in: 0...999"),
                      "completionRemainingSeconds Stepper must accept 0...999, matching Skip Intro/Outro and "
                      + "the web client's free 0-999 range. Bounds were: \(bounds)")
        XCTAssertTrue(bounds.contains("step: 5"),
                      "completionRemainingSeconds Stepper must step by 5, matching Skip Intro/Outro's grid. "
                      + "Bounds were: \(bounds)")
    }

    // MARK: - Helpers

    private static func isolatedDefaults() -> UserDefaults {
        let suite = "CompletionRemainingSettingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func settingsViewSource() throws -> String {
        var repoRoot = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/ThisFile.swift
        repoRoot.deleteLastPathComponent()               // …/YourPodsTests
        repoRoot.deleteLastPathComponent()               // repo root
        let url = repoRoot.appendingPathComponent("YourPods/YourPods/Views/SettingsView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)

        // Positive control: a mistyped path would otherwise "pass" by finding nothing.
        XCTAssertGreaterThan(source.count, 10_000,
                             "SettingsView.swift not found at \(url.path) — this scan is misrooted")
        XCTAssertTrue(source.contains("completionRemainingSeconds"),
                      "SettingsView.swift no longer mentions completionRemainingSeconds — this scan is misrooted")
        return source
    }
}
