import XCTest
@testable import YourPods

/// Playback and account failures are the copy a user is most likely to be
/// reading in a hurry, and they were the copy most likely to be in the wrong
/// language.
///
/// The bug: `errorMessage` is `String`, not `LocalizedStringKey`,
/// so `errorMessage = "Playback failed. Check your connection."` assigns a raw
/// Swift literal. Nothing extracts it, the catalog never sees it, and
/// `Text(errorMessage)` renders the English bytes verbatim. A German user whose
/// entire app is German is told "Playback failed. Check your connection." — and
/// because the English still renders perfectly, nothing about that is visible
/// in English or in review.
///
/// Four layers, because each catches something the others cannot:
///
///   1. **Catalog** — every key exists, is translated into all five shipping
///      languages, and every translation carries English's format specifiers.
///      A key added to the code but never to the catalog silently falls back to
///      its `defaultValue`, which is English, which is the original bug.
///   2. **Source** — the raw English literals are gone from the production
///      files. Layer 1 passes just as happily with the key added *beside* the
///      old literal as with it added *instead of* the old literal.
///   3. **Accessor** — each accessor resolves to the catalog's English for the
///      key the guard names, and each accessor's source asks for that key by
///      name. The second half is not decoration: a misspelled key compiles and
///      returns correct-looking English, because `String(localized:defaultValue:)`
///      falls back to the `defaultValue` on a miss — and every `defaultValue`
///      here is byte-identical to the catalog English it is compared against.
///      No runtime comparison available in this process can tell those apart,
///      so the key itself is read off the source.
///   4. **Liveness** — every key is read by production code somewhere other
///      than its own definition. Layers 1–3 all start from this file's tables,
///      so they stay green for a sentence whose last call site was deleted:
///      that is how `account.error.sessionExpired` sat translated into five
///      languages and unreachable, guarded by three layers, until review found
///      it.
///
/// Note on layer 3: it compares a *resolved* string against catalog JSON, so it
/// is the one assertion here that a simulator with `NSDoubleLocalizedStrings`
/// enabled would fail spuriously (the resolved side doubles, the JSON side does
/// not). Recognition signature is a doubled value in the failure message. Check
/// `xcrun simctl spawn <udid> defaults read -g NSDoubleLocalizedStrings` before
/// reading such a failure as a source defect.
final class PlaybackAndAccountErrorCopyGuardTests: XCTestCase {

    private static let languages = ["de", "es", "fr", "it", "nl"]

    /// key → the English it must carry, byte for byte.
    ///
    /// The English is pinned here as well as in the catalog on purpose: these
    /// sentences are asserted verbatim by nine test methods across five other
    /// files (`CarPlayOfflineNowPlayingTests`, `NetworkAwareRecoveryTests`, …),
    /// which now reach them through the accessors. If the English is edited,
    /// this table is the one place that says what it used to be.
    static let expected: [String: String] = [
        // AudioManager — surfaced on the player, the lock screen and CarPlay.
        "player.error.invalidURL": "Invalid audio URL",
        "player.error.offlineWillRetry": "No connection. Will retry when network returns.",
        "player.error.playbackFailed": "Playback failed. Check your connection.",
        // ChangePasswordView.
        "account.error.notConnected": "Not connected to YourPods Sync. Please try again.",
        "account.error.currentPasswordIncorrect": "Current password is incorrect.",
        "account.error.passwordTooWeak": "Choose a stronger password. It can’t be a common password or match your email.",
        "account.error.unexpectedDetail": "An unexpected error occurred: %@",
        // ProStatsView / the Edit Profile screen's account actions.
        "account.error.deletionFailed": "Deletion failed: %@. Please try again or contact support.",
        "account.export.failed": "Export failed: %@",
        "migration.error.failed": "Migration failed: %@",
        "stats.error.requiresAccount": "Listening stats require a YourPods Sync account.",
        // YourPodsProError — read by the sync error banner (PodcastManager's
        // `lastSyncError`), by ChangePasswordView and by ProfileSelectionView's
        // failed-connect message. `syncError.rateLimited` is deliberately absent:
        // it is pluralised, so it has no flat `stringUnit` for these three layers
        // to compare. `test_theRateLimitedSentenceIsPluralised` covers it instead.
        "syncError.invalidServerURL": "Invalid server URL",
        "syncError.invalidResponse": "Unexpected response format",
        "syncError.sessionExpired": "Session expired. Please sign in again.",
        "syncError.notAuthorized": "YourPods Sync is not authorized for this account. Your subscription may have lapsed.",
        "syncError.subscriptionRequired": "YourPods Sync subscription required.",
        "syncError.accountLocked": "Sync is paused for this YourPods account.",
        "syncError.syncLocked": "Sync is locked on this device. Unlock sync to continue.",
        "syncError.serverError": "Server error (%@)",
        "syncError.requestFailed": "Request failed (%@)",
        "syncError.couldNotConnect": "Could not connect to %@. %@",
        "syncError.interrupted": "Sync was interrupted.",
        "syncError.queueConflict": "Queue changed on another device. Re-syncing.",
        "syncError.reason.tls": "A TLS/SSL error occurred. The server certificate may be invalid or the server may not be reachable.",
        "syncError.reason.offline": "No internet connection.",
        "syncError.reason.timedOut": "The connection timed out.",
        "syncError.reason.hostNotFound": "The server could not be found. Check that sync.yourpods.app is running.",
        // NetworkErrorCopy — the gPodder, feed, sign-in and Nextcloud Login Flow
        // errors, read through `localizedDescription` by the sync banner, Add by
        // Link, the sign-in form and the Nextcloud form.
        "gpodder.error.invalidCredentials": "Invalid username or password",
        "feed.error.invalidURL": "Invalid feed URL",
        "feed.error.authRequired": "Feed requires authentication",
        "feed.error.requestFailed": "Feed request failed (%@)",
        "feed.error.parseFailed": "Failed to parse feed: %@",
        "feed.error.empty": "Feed returned no content",
        "account.auth.notSignedIn": "Not signed in. Please sign in to your YourPods Sync account.",
        "account.auth.invalidCredentials": "Invalid email or password. Please try again.",
        "account.auth.invalidEmail": "Please enter a valid email address.",
        "account.auth.emailInUse": "An account with this email already exists. Try signing in instead.",
        "account.auth.networkError": "Network error: %@",
        "account.auth.unavailableInBuild": "YourPods Sync is not available in this build. Please download YourPods from the App Store.",
        "account.auth.weakPassword": "Password is too weak. Please use at least 6 characters.",
        "loginFlow.error.serverRejected": "Server does not support automatic login. Use an app password instead.",
        "loginFlow.error.invalidResponse": "Unexpected response from server.",
        "loginFlow.error.timeout": "Login timed out. Please try again.",
    ]

    /// The production files the literals used to live in, and which of them each
    /// file must no longer contain. Written per-file rather than as one flat
    /// list so a literal moving between files is a failure, not a wash.
    static let formerLiterals: [String: [String]] = [
        "YourPods/YourPods/Audio/AudioManager.swift": [
            "Invalid audio URL",
            "No connection. Will retry when network returns.",
            "Playback failed. Check your connection.",
        ],
        "YourPods/YourPods/Views/ChangePasswordView.swift": [
            "Not connected to YourPods Sync. Please try again.",
            "Current password is incorrect.",
            // Kept after `account.error.sessionExpired` was deleted: the key is
            // gone, so re-adding the `.unauthorized` arm would most likely
            // re-add the raw literal, which is the shape this layer exists for.
            // A 401 reaches this screen through `error.userMessage` now.
            "Your session has expired. Please sign in again.",
            "Password must be at least 6 characters.",
            // Two entries, not one. `:157`'s fallback ends in a period and
            // `:161`'s interpolated form continues with a colon, so they
            // diverge at index 28 and neither is a prefix of the other: the
            // period entry gives the interpolated site no coverage at all.
            // Missing the second one left the one site whose literal is
            // interpolated — the only shape layer 1 and layer 3 cannot see
            // either — unguarded at all three layers.
            "An unexpected error occurred.",
            "An unexpected error occurred: ",
        ],
        "YourPods/YourPods/Views/ProStatsView.swift": [
            "Listening stats require a YourPods Sync account.",
        ],
        // Every sentence YourPodsProError shows a user, plus the four `reason`
        // halves that get interpolated into the connection failure. These were
        // English literals inside `errorDescription` and `translateNetworkError`,
        // and `errorDescription` reaches three different screens.
        "YourPods/YourPods/Networking/YourPodsProClient.swift": [
            "Invalid server URL",
            "Unexpected response format",
            "Session expired. Please sign in again.",
            "YourPods Sync is not authorized for this account. Your subscription may have lapsed.",
            "YourPods Sync subscription required.",
            "Sync is paused for this YourPods account.",
            "Sync is locked on this device. Unlock sync to continue.",
            // Interpolated sites: the entry is the fixed prefix, because the
            // literal in the source continues into `\(…)` and never closes where
            // the sentence does.
            "Server error (",
            "Request failed (",
            "Could not connect to ",
            "Sync was interrupted.",
            "Server is busy. Please try again in ",
            "Queue changed on another device. Re-syncing.",
            "A TLS/SSL error occurred. The server certificate may be invalid or the server may not be reachable.",
            "No internet connection.",
            "The connection timed out.",
            "The server could not be found. Check that sync.yourpods.app is running.",
        ],
        // The account/GDPR/migration failures on the Edit Profile and Add
        // Profile sheets. "Not connected to YourPods Sync." is listed without
        // its "Please try again." continuation on purpose: the shorter string is
        // a prefix of the longer, so this one entry catches both former sites,
        // and both are now the single reused `account.error.notConnected`.
        "YourPods/YourPods/Views/ProfileSelectionView.swift": [
            "Not connected to YourPods Sync.",
            "Deletion failed: ",
            "Export failed: ",
            "Migration failed: ",
        ],
        // The Networking error types' sentences (NET-7). GPodderError's and
        // LoginFlowError's URL/response/status sentences reuse SyncErrorCopy.
        "YourPods/YourPods/Networking/GPodderClient.swift": [
            "Invalid server URL", "Unexpected response format", "Invalid username or password",
            "Server error (", "Request failed (",
        ],
        "YourPods/YourPods/Networking/RSSService.swift": [
            "Invalid feed URL", "Feed requires authentication", "Feed request failed (",
            "Failed to parse feed: ", "Feed returned no content",
        ],
        "YourPods/YourPods/Networking/AuthProvider.swift": [
            "Not signed in.", "Invalid email or password.", "Please enter a valid email address.",
            "An account with this email already exists.", "Network error: ",
        ],
        "YourPods/YourPods/Networking/FirebaseAuthProvider.swift": [
            "YourPods Sync is not available in this build.", "Password is too weak.",
        ],
        "YourPods/YourPods/Networking/LoginFlowClient.swift": [
            "Invalid server URL.", "Server does not support automatic login.",
            "Unexpected response from server.", "Login timed out.",
        ],
    ]

    // MARK: - Layer 1: the catalog

    func test_everyErrorKeyIsInTheCatalogWithTheExpectedEnglish() throws {
        let strings = try catalogStrings()
        for (key, english) in Self.expected.sorted(by: { $0.key < $1.key }) {
            guard let entry = strings[key] as? [String: Any] else {
                XCTFail("'\(key)' is not in Localizable.xcstrings — the message it carries renders as its English defaultValue in every language")
                continue
            }
            let comment = (entry["comment"] as? String) ?? ""
            XCTAssertFalse(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "'\(key)' has no translator comment — say what fails, where the user sees it, and what any argument is")

            let localizations = (entry["localizations"] as? [String: Any]) ?? [:]
            guard let en = value(of: localizations["en"]) else {
                XCTFail("'\(key)' has no English localization")
                continue
            }
            XCTAssertEqual(en, english,
                "'\(key)' English drifted from the literal it replaced. Every re-pointed test asserts the old wording.")
        }
    }

    func test_everyErrorKeyIsTranslatedIntoEveryShippingLanguage() throws {
        let strings = try catalogStrings()
        var missing: [String] = []
        for key in Self.expected.keys.sorted() {
            let localizations = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any]) ?? [:]
            for language in Self.languages {
                guard let translated = value(of: localizations[language]),
                      !translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    missing.append("\(key) [\(language)]")
                    continue
                }
            }
        }
        XCTAssertTrue(missing.isEmpty, """
        These error messages render English in the languages they are missing,
        with nothing on screen to say so:

          \(missing.joined(separator: "\n  "))
        """)
    }

    /// A dropped or retyped specifier is a crash, in one language only.
    ///
    /// Deliberately calls `LocalizationCatalogGuardTests`' scanner rather than
    /// re-deriving the rule: a second copy of "what counts as parity" drifts
    /// from the first and keeps passing while the first rots.
    func test_everyErrorTranslation_carriesEnglishsFormatSpecifiers() throws {
        let strings = try catalogStrings()
        var findings: [String] = []
        var comparisons = 0

        for key in Self.expected.keys.sorted() {
            let localizations = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any]) ?? [:]
            guard let english = value(of: localizations["en"]) else { continue }
            for language in Self.languages {
                guard let translated = value(of: localizations[language]) else { continue }
                comparisons += 1
                for failure in LocalizationCatalogGuardTests.parityFailures(english: english, translated: translated) {
                    findings.append("\(key) [\(language)]: \(failure)")
                }
            }
        }

        XCTAssertEqual(comparisons, Self.expected.count * Self.languages.count,
            "only \(comparisons) translations compared — the walk is broken, not the catalog clean")
        XCTAssertTrue(findings.isEmpty, """
        Format specifiers do not match English. This crashes in that language
        and nowhere else:

          \(findings.joined(separator: "\n  "))
        """)
    }

    // MARK: - Layer 2: the source

    /// Adding the key beside the literal instead of instead of it passes layer 1
    /// and ships the bug. Comment lines are excluded: two of these sentences are
    /// quoted in `AudioManager`'s explanatory comments, where they are prose
    /// about the copy rather than the copy itself.
    func test_theRawEnglishLiteralsAreGoneFromTheProductionFiles() throws {
        var findings: [String] = []
        for (path, literals) in Self.formerLiterals.sorted(by: { $0.key < $1.key }) {
            let code = try Self.executableLines(of: path)
            for literal in literals where code.contains("\"\(literal)") {
                findings.append("\(path): \"\(literal)\"")
            }
        }
        XCTAssertTrue(findings.isEmpty, """
        Raw English still assigned to a String-typed error field. `Text(String)`
        does not localize, so this renders English in all five languages:

          \(findings.joined(separator: "\n  "))
        """)
    }

    // MARK: - Layer 3: the accessors

    /// Ties each accessor to the key this file names. A misspelled key still
    /// compiles and still returns correct-looking English, because
    /// `String(localized:defaultValue:)` falls back to the default when the
    /// lookup misses — so nothing else here would notice it. Only comparing the
    /// resolved string against the catalog entry for the key we *claim* it uses
    /// can catch that.
    ///
    /// `unexpectedDetail` is resolved with `"%@"` as its argument, so the
    /// formatted result is the catalog template itself.
    func test_everyAccessorResolvesToTheCatalogEnglishForItsKey() throws {
        let strings = try catalogStrings()
        let resolved: [String: String] = [
            "player.error.invalidURL": PlaybackErrorCopy.invalidURL,
            "player.error.offlineWillRetry": PlaybackErrorCopy.offlineWillRetry,
            "player.error.playbackFailed": PlaybackErrorCopy.playbackFailed,
            "account.error.notConnected": AccountErrorCopy.notConnected,
            "account.error.currentPasswordIncorrect": AccountErrorCopy.currentPasswordIncorrect,
            "account.error.passwordTooWeak": AccountErrorCopy.passwordTooWeak,
            "account.error.unexpectedDetail": AccountErrorCopy.unexpectedDetail("%@"),
            "account.error.deletionFailed": AccountErrorCopy.deletionFailed("%@"),
            "account.export.failed": AccountErrorCopy.exportFailed("%@"),
            "migration.error.failed": AccountErrorCopy.migrationFailed("%@"),
            "stats.error.requiresAccount": StatsErrorCopy.requiresAccount,
            "syncError.invalidServerURL": SyncErrorCopy.invalidServerURL,
            "syncError.invalidResponse": SyncErrorCopy.invalidResponse,
            "syncError.sessionExpired": SyncErrorCopy.sessionExpired,
            "syncError.notAuthorized": SyncErrorCopy.notAuthorized,
            "syncError.subscriptionRequired": SyncErrorCopy.subscriptionRequired,
            "syncError.accountLocked": SyncErrorCopy.accountLocked,
            "syncError.syncLocked": SyncErrorCopy.syncLocked,
            "syncError.serverError": SyncErrorCopy.serverError("%@"),
            "syncError.requestFailed": SyncErrorCopy.requestFailed("%@"),
            "syncError.couldNotConnect": SyncErrorCopy.couldNotConnect(host: "%@", reason: "%@"),
            "syncError.interrupted": SyncErrorCopy.interrupted,
            "syncError.queueConflict": SyncErrorCopy.queueConflict,
            "syncError.reason.tls": SyncErrorCopy.reasonTLS,
            "syncError.reason.offline": SyncErrorCopy.reasonOffline,
            "syncError.reason.timedOut": SyncErrorCopy.reasonTimedOut,
            "syncError.reason.hostNotFound": SyncErrorCopy.reasonHostNotFound,
            "gpodder.error.invalidCredentials": NetworkErrorCopy.gpodderInvalidCredentials,
            "feed.error.invalidURL": NetworkErrorCopy.feedInvalidURL,
            "feed.error.authRequired": NetworkErrorCopy.feedAuthRequired,
            "feed.error.requestFailed": NetworkErrorCopy.feedRequestFailed("%@"),
            "feed.error.parseFailed": NetworkErrorCopy.feedParseFailed("%@"),
            "feed.error.empty": NetworkErrorCopy.feedEmpty,
            "account.auth.notSignedIn": NetworkErrorCopy.authNotSignedIn,
            "account.auth.invalidCredentials": NetworkErrorCopy.authInvalidCredentials,
            "account.auth.invalidEmail": NetworkErrorCopy.authInvalidEmail,
            "account.auth.emailInUse": NetworkErrorCopy.authEmailInUse,
            "account.auth.networkError": NetworkErrorCopy.authNetworkError("%@"),
            "account.auth.unavailableInBuild": NetworkErrorCopy.authUnavailableInBuild,
            "account.auth.weakPassword": NetworkErrorCopy.authWeakPassword,
            "loginFlow.error.serverRejected": NetworkErrorCopy.loginFlowServerRejected,
            "loginFlow.error.invalidResponse": NetworkErrorCopy.loginFlowInvalidResponse,
            "loginFlow.error.timeout": NetworkErrorCopy.loginFlowTimeout,
        ]

        XCTAssertEqual(Set(resolved.keys), Set(Self.expected.keys),
            "the accessor table and the key table disagree — one of them was edited alone")

        for (key, text) in resolved.sorted(by: { $0.key < $1.key }) {
            let localizations = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any]) ?? [:]
            XCTAssertEqual(text, value(of: localizations["en"]),
                "the accessor for '\(key)' does not resolve to that key's catalog English. Either the key is misspelled at the call site — and the defaultValue is masking it — or the catalog English moved.")
        }
    }

    /// The half of layer 3 that can actually fail for a typo.
    ///
    /// `test_everyAccessorResolvesToTheCatalogEnglishForItsKey` compares a
    /// resolved string against catalog JSON, and on a lookup miss the resolved
    /// string is the `defaultValue` — which is the same English the catalog
    /// holds. So it stays green with the key misspelled, in every language,
    /// while de/es/fr/it/nl all render English. (Demonstrated on the sibling
    /// guard: planting `profile.syncName.invalidCharactres` left all six of
    /// `SyncProfileNameSanitizationTests` passing.) A typo is a source fact.
    func test_everyAccessorAsksForTheKeyThisFileNames() throws {
        let source = try Self.executableLines(of: "YourPods/YourPods/Utils/ErrorCopy.swift")
        var missing: [String] = []
        for key in Set(Self.expected.keys).union(["syncError.rateLimited"]).sorted()
        where !source.contains("localized: \"\(key)\"") {
            missing.append(key)
        }

        XCTAssertTrue(missing.isEmpty, """
        No accessor in ErrorCopy.swift asks for these keys. A misspelled key
        compiles, resolves to its English defaultValue, and passes every other
        assertion in this file — the only visible symptom is English text in
        five languages:

          \(missing.joined(separator: "\n  "))
        """)
    }

    // MARK: - Layer 4: liveness
    //
    // The three layers above all start from this file's own tables, so a key
    // whose last production reader is deleted keeps every one of them green:
    // the catalog entry is still there, the literal is still absent, and the
    // accessor still resolves — because this file is the thing calling it. That
    // is exactly how `account.error.sessionExpired` became a five-language
    // orphan in the same commit that removed `account.error.unexpected` for
    // being one.

    /// key → the source token a production file must contain for the sentence to
    /// be reachable at all. Function accessors carry their `(` so a same-prefix
    /// property could not stand in for them.
    static let accessorReads: [String: String] = [
        "player.error.invalidURL": "PlaybackErrorCopy.invalidURL",
        "player.error.offlineWillRetry": "PlaybackErrorCopy.offlineWillRetry",
        "player.error.playbackFailed": "PlaybackErrorCopy.playbackFailed",
        "account.error.notConnected": "AccountErrorCopy.notConnected",
        "account.error.currentPasswordIncorrect": "AccountErrorCopy.currentPasswordIncorrect",
        "account.error.passwordTooWeak": "AccountErrorCopy.passwordTooWeak",
        "account.error.unexpectedDetail": "AccountErrorCopy.unexpectedDetail(",
        "account.error.deletionFailed": "AccountErrorCopy.deletionFailed(",
        "account.export.failed": "AccountErrorCopy.exportFailed(",
        "migration.error.failed": "AccountErrorCopy.migrationFailed(",
        "stats.error.requiresAccount": "StatsErrorCopy.requiresAccount",
        "syncError.invalidServerURL": "SyncErrorCopy.invalidServerURL",
        "syncError.invalidResponse": "SyncErrorCopy.invalidResponse",
        "syncError.sessionExpired": "SyncErrorCopy.sessionExpired",
        "syncError.notAuthorized": "SyncErrorCopy.notAuthorized",
        "syncError.subscriptionRequired": "SyncErrorCopy.subscriptionRequired",
        "syncError.accountLocked": "SyncErrorCopy.accountLocked",
        "syncError.syncLocked": "SyncErrorCopy.syncLocked",
        "syncError.serverError": "SyncErrorCopy.serverError(",
        "syncError.requestFailed": "SyncErrorCopy.requestFailed(",
        "syncError.couldNotConnect": "SyncErrorCopy.couldNotConnect(",
        "syncError.interrupted": "SyncErrorCopy.interrupted",
        "syncError.queueConflict": "SyncErrorCopy.queueConflict",
        // Covered by its own pair of tests rather than by `expected`, but its
        // liveness is no different from any other key's.
        "syncError.rateLimited": "SyncErrorCopy.rateLimited(",
        "syncError.reason.tls": "SyncErrorCopy.reasonTLS",
        "syncError.reason.offline": "SyncErrorCopy.reasonOffline",
        "syncError.reason.timedOut": "SyncErrorCopy.reasonTimedOut",
        "syncError.reason.hostNotFound": "SyncErrorCopy.reasonHostNotFound",
        "gpodder.error.invalidCredentials": "NetworkErrorCopy.gpodderInvalidCredentials",
        "feed.error.invalidURL": "NetworkErrorCopy.feedInvalidURL",
        "feed.error.authRequired": "NetworkErrorCopy.feedAuthRequired",
        "feed.error.requestFailed": "NetworkErrorCopy.feedRequestFailed(",
        "feed.error.parseFailed": "NetworkErrorCopy.feedParseFailed(",
        "feed.error.empty": "NetworkErrorCopy.feedEmpty",
        "account.auth.notSignedIn": "NetworkErrorCopy.authNotSignedIn",
        "account.auth.invalidCredentials": "NetworkErrorCopy.authInvalidCredentials",
        "account.auth.invalidEmail": "NetworkErrorCopy.authInvalidEmail",
        "account.auth.emailInUse": "NetworkErrorCopy.authEmailInUse",
        "account.auth.networkError": "NetworkErrorCopy.authNetworkError(",
        "account.auth.unavailableInBuild": "NetworkErrorCopy.authUnavailableInBuild",
        "account.auth.weakPassword": "NetworkErrorCopy.authWeakPassword",
        "loginFlow.error.serverRejected": "NetworkErrorCopy.loginFlowServerRejected",
        "loginFlow.error.invalidResponse": "NetworkErrorCopy.loginFlowInvalidResponse",
        "loginFlow.error.timeout": "NetworkErrorCopy.loginFlowTimeout",
    ]

    /// Every sentence in the tables above must be read by production code
    /// somewhere other than its own definition. A key with no reader costs five
    /// translations, occupies a translator's attention, and can never appear on
    /// screen — and no other assertion in this file can tell the difference.
    func test_everyErrorSentenceIsReadBySomeProductionCode() throws {
        XCTAssertEqual(
            Set(Self.accessorReads.keys),
            Set(Self.expected.keys).union(["syncError.rateLimited"]),
            "the liveness table and the key table disagree — a key was added to one of them alone"
        )

        let sources = try Self.productionSources(excluding: ["YourPods/YourPods/Utils/ErrorCopy.swift"])
        var orphans: [String] = []
        for (key, token) in Self.accessorReads.sorted(by: { $0.key < $1.key })
        where !sources.contains(where: { $0.code.contains(token) }) {
            orphans.append("\(key) (no production call to \(token))")
        }

        XCTAssertTrue(orphans.isEmpty, """
        These sentences are translated into five languages and cannot be shown to
        anyone — nothing outside ErrorCopy.swift reads them. Either restore the
        call site that used to read them, or delete the accessor, the catalog
        entry and this file's rows together:

          \(orphans.joined(separator: "\n  "))
        """)
    }

    /// A liveness scan that finds a call anywhere would be satisfied by this
    /// test file's own `resolved` table, which is how the orphan survived.
    /// Prove the scan reads production code only.
    func test_theLivenessScan_doesNotCountThisTestFilesOwnCalls() throws {
        let sources = try Self.productionSources(excluding: ["YourPods/YourPods/Utils/ErrorCopy.swift"])
        XCTAssertFalse(sources.isEmpty, "the production scan found no files — every liveness row would pass vacuously")
        XCTAssertFalse(
            sources.contains(where: { $0.path.contains("YourPodsTests") }),
            "the scan reached the test target; a key kept alive only by its own guard would look live"
        )
        XCTAssertFalse(
            sources.contains(where: { $0.path.hasSuffix("Utils/ErrorCopy.swift") }),
            "the scan reached the definitions file, where every accessor names itself"
        )
    }

    // MARK: - The one key the three layers cannot hold

    /// `syncError.rateLimited` carries a count that governs "seconds", so its
    /// English is `variations.plural` and it has no flat `stringUnit` for the
    /// three tables above to read. Rather than leave it uncovered — the fate of
    /// every string that does not fit an existing table — it gets the assertions
    /// that actually apply to it.
    func test_theRateLimitedSentenceIsPluralised_inEveryLanguage() throws {
        let strings = try catalogStrings()
        let entry = try XCTUnwrap(
            strings["syncError.rateLimited"] as? [String: Any],
            "'syncError.rateLimited' is not in the catalog — the 429 message renders English in every language"
        )
        let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any])

        for language in ["en"] + Self.languages {
            let plural = ((localizations[language] as? [String: Any])?["variations"] as? [String: Any])?["plural"] as? [String: Any]
            guard let plural else {
                XCTFail("""
                '\(language)' has no plural rules for syncError.rateLimited. Without them \
                the sentence reads "try again in 1 seconds" — the bug is visible in English \
                before a single translation exists.
                """)
                continue
            }
            for category in ["one", "other"] {
                let value = ((plural[category] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
                XCTAssertTrue(
                    (value ?? "").contains("%lld"),
                    "'\(language)' plural category '\(category)' must keep the %lld count. Got: \(value ?? "<missing>")"
                )
            }
            XCTAssertNotEqual(
                ((plural["one"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String,
                ((plural["other"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String,
                "'\(language)' singular and plural are identical, which is a plural rule that does nothing"
            )
        }
    }

    /// And the accessor really goes through those rules rather than formatting
    /// a fixed sentence. Reads as a pair with the catalog assertion above:
    /// either alone passes while the other half is broken.
    func test_theRateLimitedAccessor_resolvesThePluralRules() {
        XCTAssertNotEqual(
            SyncErrorCopy.rateLimited(retryAfterSec: 1),
            SyncErrorCopy.rateLimited(retryAfterSec: 2),
            "one second and two seconds resolve to the same sentence — the accessor is not reaching the catalog's plural rules"
        )
        XCTAssertTrue(SyncErrorCopy.rateLimited(retryAfterSec: 1).contains("1"),
                      "the retry-after value must appear in the sentence")
        // The discriminator. The Swift `defaultValue` is the plural form only,
        // so a lookup that misses — a misspelled key, a key never added to the
        // catalog — still differs between 1 and 2 and still contains its number.
        // Only the singular form proves the catalog's plural rules were reached.
        XCTAssertFalse(SyncErrorCopy.rateLimited(retryAfterSec: 1).contains("1 seconds"),
                       "one second renders the plural form — the accessor fell back to its English defaultValue instead of the catalog's plural rules")
        XCTAssertTrue(SyncErrorCopy.rateLimited(retryAfterSec: 42).contains("42"),
                      "the retry-after value must appear in the sentence")
    }

    // MARK: - Self-check
    //
    // A guard that cannot fail is not a guard.

    func test_theSourceScanner_wouldCatchAReintroducedLiteral() {
        let regressed = #"        errorMessage = "Playback failed. Check your connection.""#
        XCTAssertTrue(regressed.contains("\"Playback failed. Check your connection."),
                      "the pattern layer 2 scans for must match the shape of the original bug")
        XCTAssertFalse(Self.stripComments("// put \"Playback failed. Check your connection.\" and a Retry")
                        .contains("\"Playback failed"),
                       "a comment quoting the copy is prose about it, not an assignment of it")
    }

    /// The interpolated site is the one the scan is easiest to get wrong, and
    /// did get wrong: the entry for it must be the *fixed prefix*, because the
    /// literal in the source continues into `\(…)` and never closes where the
    /// sentence does. Review found this missing, so it is pinned here rather
    /// than left to the table being read carefully next time.
    func test_theSourceScanner_catchesAnInterpolatedLiteralByItsFixedPrefix() {
        let regressed = #"            errorMessage = "An unexpected error occurred: \(error.localizedDescription)""#
        let entries = Self.formerLiterals["YourPods/YourPods/Views/ChangePasswordView.swift"] ?? []

        XCTAssertTrue(entries.contains(where: { regressed.contains("\"\($0)") }),
            "no entry matches the interpolated assignment, so reverting it would pass all three layers")

        // And specifically not by luck: the period-terminated sibling must not
        // be what matches, or removing the prefix entry would look harmless.
        XCTAssertFalse(regressed.contains("\"An unexpected error occurred."),
            "the two 'unexpected error' entries diverge at the punctuation; if this ever matched, one entry would be masking the other")
        XCTAssertTrue(entries.contains("An unexpected error occurred: "),
            "the interpolated site is covered only by its fixed prefix, including the trailing space")
    }

    // MARK: - Helpers

    private func catalogStrings() throws -> [String: Any] {
        let parsed = try LocalizationCatalogFixture.load("YourPods/YourPods/Localizable.xcstrings")
        return LocalizationCatalogFixture.strings(in: parsed)
    }

    private func value(of localization: Any?) -> String? {
        ((localization as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
    }

    static func stripComments(_ source: String) -> String {
        source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    static func executableLines(of relativePath: String) throws -> String {
        let url = LocalizationCatalogFixture.repositoryRoot.appendingPathComponent(relativePath)
        return stripComments(try String(contentsOf: url, encoding: .utf8))
    }

    /// Every Swift file of the iOS app module, comment-stripped, minus the paths
    /// named. Deliberately rooted at `YourPods/YourPods` rather than at the repo
    /// root: the test target is the one place a dead accessor still has callers.
    static func productionSources(excluding excludedPaths: [String]) throws -> [(path: String, code: String)] {
        let root = LocalizationCatalogFixture.repositoryRoot.appendingPathComponent("YourPods/YourPods")
        guard let walk = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil
        ) else { return [] }

        let excluded = Set(excludedPaths)
        var sources: [(path: String, code: String)] = []
        for case let url as URL in walk where url.pathExtension == "swift" {
            let relative = url.path.replacingOccurrences(
                of: LocalizationCatalogFixture.repositoryRoot.path + "/", with: ""
            )
            guard !excluded.contains(relative) else { continue }
            sources.append((relative, stripComments(try String(contentsOf: url, encoding: .utf8))))
        }
        return sources
    }
}
