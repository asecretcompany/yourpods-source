import Foundation

/// The user-facing failure sentences for playback, account and stats.
///
/// These exist as a type rather than as literals at the call sites for two
/// reasons, one of which is the bug that created them.
///
/// **Localization.** `errorMessage` is `String?`, not `LocalizedStringKey?`, and
/// is rendered with `Text(someString)`. A literal assigned to it is an ordinary
/// Swift `String`: nothing extracts it, the catalog never sees it, and it
/// renders as English bytes in every language. The English looks perfect
/// throughout, which is why it survived a whole localization pass. Going
/// through `String(localized:defaultValue:comment:)` puts the sentence in the
/// catalog and resolves it against the user's language at the point of use.
///
/// **One copy of each sentence.** Nine test methods across five files assert
/// these exact words — they are how "the user was told playback failed" is
/// checked. Before this type, each of those was its own literal, so the English
/// existed in ten places and could be edited in one. Now the tests read the
/// same accessor the production code writes, and editing the copy is a single
/// edit that the localization guard then requires translations for.
///
/// Comments here are the translator's only context: `LOCALIZED_STRING_CODE_COMMENTS`
/// carries them into `Localizable.xcstrings`. Say what failed, where the user
/// is when they read it, and what any argument holds.
enum PlaybackErrorCopy {

    /// The episode's audio address could not be parsed into a URL at all.
    static var invalidURL: String {
        String(localized: "player.error.invalidURL",
               defaultValue: "Invalid audio URL",
               comment: "Shown on the player when an episode's audio address is malformed and playback cannot even be attempted. Short — it appears where the podcast author's name normally sits, including on CarPlay and the Lock Screen.")
    }

    /// Offline, so the retry is deliberately not being spent. Playback resumes
    /// by itself when connectivity returns, and the sentence promises that.
    static var offlineWillRetry: String {
        String(localized: "player.error.offlineWillRetry",
               defaultValue: "No connection. Will retry when network returns.",
               comment: "Shown on the player, Lock Screen and CarPlay when playback stalled and the device is offline. The app resumes on its own once the network is back — the second sentence is a promise the app keeps, so do not weaken it into a suggestion that the user retry.")
    }

    /// Terminal: the retry budget is spent and the engine has stopped. The user
    /// has to act, which is why this one names a thing to check.
    static var playbackFailed: String {
        String(localized: "player.error.playbackFailed",
               defaultValue: "Playback failed. Check your connection.",
               comment: "Shown on the player, Lock Screen and CarPlay after playback has failed and all automatic retries are used up. Unlike the offline message, the app will not recover on its own here, so this one asks the user to do something.")
    }
}

/// Failures on the Change Password screen. All five are read inside a form the
/// user has just submitted, so they have room to be a full sentence.
enum AccountErrorCopy {

    /// No YourPods Sync client is configured, so there is no server to ask.
    ///
    /// Deliberately named for the condition rather than for the screen: the
    /// identical sentence is assigned in `ProfileSelectionView` too, and this
    /// key is meant to be reusable there.
    static var notConnected: String {
        String(localized: "account.error.notConnected",
               defaultValue: "Not connected to YourPods Sync. Please try again.",
               comment: "Shown when an account action needs the YourPods Sync server but no sync account is connected. 'YourPods Sync' is a product name and is never translated.")
    }

    /// The server rejected the current password the user typed.
    static var currentPasswordIncorrect: String {
        String(localized: "account.error.currentPasswordIncorrect",
               defaultValue: "Current password is incorrect.",
               comment: "Shown on the Change Password screen when the 'current password' the user typed does not match the account. Refers to the existing password, not the new one.")
    }

    // `account.error.sessionExpired` used to live here, read by
    // `ChangePasswordView`'s `case .unauthorized:` arm. That arm was removed
    // when `YourPodsProError.userMessage` became localized: a 401 now reaches
    // the screen through `error.userMessage`, which resolves to
    // `SyncErrorCopy.sessionExpired`. Deleted rather than kept, and rather than
    // re-adding a call site to justify it: the two sentences said the same thing
    // in five languages each, and the shorter one has to exist regardless —
    // `ProProfileForkWireFormatTests` pins it as what a 401 carries into the
    // fork handler. `PlaybackAndAccountErrorCopyGuardTests`' liveness layer is
    // what caught this one, and is why the next orphan cannot sit here unread.

    /// The server rejected the new password as too common or as matching the account's email.
    static var passwordTooWeak: String {
        String(localized: "account.error.passwordTooWeak",
               defaultValue: "Choose a stronger password. It can’t be a common password or match your email.",
               comment: "Shown on the Change Password screen when the server rejects the new password: it is too common, or it matches the account's email address.")
    }

    // `account.error.unexpected` used to live here, read by
    // `error.errorDescription ?? AccountErrorCopy.unexpected`. Every
    // `YourPodsProError` case returns a description, so the `??` never fired and
    // the key was unreachable from the day it was added. `userMessage` is now
    // non-optional, which removes the `??` and with it any way to reach the
    // sentence. Deleted rather than kept as a decorative fallback: an
    // unreachable key is the defect the audit found, not the fix for it.

    /// The catch-all when the underlying error *does* describe itself.
    ///
    /// The argument is a system or server message; it arrives in whatever
    /// language that source produced and is not translated here.
    static func unexpectedDetail(_ detail: String) -> String {
        String(localized: "account.error.unexpectedDetail",
               defaultValue: "An unexpected error occurred: \(detail)",
               comment: "Shown on the Change Password screen when the password change fails with a system error that describes itself. Argument 1 is that underlying message, supplied by the system or the server — it is not translated here and may arrive in any language.")
    }

    /// Permanent account deletion failed server-side. Nothing was deleted and
    /// the user is still signed in, so this one names a next step.
    static func deletionFailed(_ detail: String) -> String {
        String(localized: "account.error.deletionFailed",
               defaultValue: "Deletion failed: \(detail). Please try again or contact support.",
               comment: "Shown on the Edit Profile screen when permanently deleting the YourPods Sync account failed. Nothing was deleted and the user is still signed in. Argument 1 is the underlying error message from the system or the server; it is not translated here and may arrive in any language.")
    }

    /// The GDPR data export could not be produced or written.
    static func exportFailed(_ detail: String) -> String {
        String(localized: "account.export.failed",
               defaultValue: "Export failed: \(detail)",
               comment: "Shown under the Export My Data button on the Edit Profile screen when the export could not be produced. Argument 1 is the underlying error message from the system or the server; it is not translated here and may arrive in any language.")
    }

    /// Uploading this device's existing library to a new account failed.
    ///
    /// Sits five lines from `migration.result.summary`, the success sentence
    /// for the same operation, and should read as its counterpart.
    static func migrationFailed(_ detail: String) -> String {
        String(localized: "migration.error.failed",
               defaultValue: "Migration failed: \(detail)",
               comment: "Shown after a first-time connect when uploading this device's library to a YourPods Sync account failed. The success counterpart is 'migration.result.summary' — use the same verb for the operation as that string does. Argument 1 is the underlying error message from the system or the server; it is not translated here and may arrive in any language.")
    }

    /// Uploading the library was refused because the server has not yet heard that the YourPods Pro purchase went through.
    static var purchaseStillConfirming: String {
        String(localized: "syncSetup.error.purchaseStillConfirming",
               defaultValue: "Your purchase is still being confirmed. Try again in a minute.",
               comment: "Shown when a device's library could not be uploaded to a YourPods account right after a Pro purchase, because the server has not yet received the purchase from the App Store. Nothing was lost; the listener tries the same button again shortly. 'Try again' is the same action as the screen's Start button.")
    }
}

/// Every sentence `YourPodsProError` shows a user.
///
/// These lived as English literals inside `YourPodsProError.errorDescription`
/// and inside `translateNetworkError`'s `reason` switch. `errorDescription` is a
/// plain `String?`: `PodcastManager` assigns it to `lastSyncError` (the red sync
/// banner), `ChangePasswordView` renders it, and `ProfileSelectionView` shows
/// `error.localizedDescription` after a failed connect. All three are
/// `Text(someString)`, which does not localize — so a German user was told
/// "Could not connect to sync.yourpods.app. No internet connection." in English
/// on every one of those screens.
///
/// Localizing here rather than mapping the cases at one call site was the
/// deliberate choice: mapping in `ChangePasswordView`'s switch would have fixed
/// exactly one of the three surfaces, and the remaining two are the ones a user
/// sees most often.
///
/// `reason…` are the halves that get interpolated into `couldNotConnect`. They
/// have to be localized together with it: half a German sentence is worse than
/// an English one, because it reads like a bug rather than a limitation.
enum SyncErrorCopy {

    /// `baseUrl` could not be parsed into a URL.
    static var invalidServerURL: String {
        String(localized: "syncError.invalidServerURL",
               defaultValue: "Invalid server URL",
               comment: "Sync failure shown in the sync error banner when the configured server address is not a usable URL. Short — it sits on one line in a banner.")
    }

    /// The server answered with something that is not an HTTP response.
    static var invalidResponse: String {
        String(localized: "syncError.invalidResponse",
               defaultValue: "Unexpected response format",
               comment: "Sync failure shown in the sync error banner when the server's reply was not in the form the app expects. Short — it sits on one line in a banner.")
    }

    /// HTTP 401 — the sign-in token is no longer valid.
    ///
    /// The only "session expired" sentence in the app. `AccountErrorCopy` used
    /// to carry a longer variant for the Change Password screen; that screen now
    /// reads this one through `YourPodsProError.userMessage`, and the longer one
    /// was deleted. This wording is what `ProProfileForkWireFormatTests` pins as
    /// the sentence a 401 carries into the fork handler's log.
    static var sessionExpired: String {
        String(localized: "syncError.sessionExpired",
               defaultValue: "Session expired. Please sign in again.",
               comment: "Sync failure when the sign-in is no longer valid server-side. Nothing was changed; the user must sign in again. Shorter than the Change Password screen's version of this sentence because it appears in a one-line banner.")
    }

    /// HTTP 403 — the account exists but is not entitled.
    static var notAuthorized: String {
        String(localized: "syncError.notAuthorized",
               defaultValue: "YourPods Sync is not authorized for this account. Your subscription may have lapsed.",
               comment: "Sync failure when the server accepts who the user is but refuses the sync. 'YourPods Sync' is a product name and is never translated. 'Subscription' here is the PAID YourPods Sync plan, not a podcast subscription — use the money word (it: abbonamento), not the podcast one.")
    }

    /// HTTP 403 `{"error":"account pending"}` — our server says this YourPods account's sync is locked.
    static var accountLocked: String {
        String(localized: "syncError.accountLocked",
               defaultValue: "Sync is paused for this YourPods account.",
               comment: "Sync failure when our server says this YourPods account's sync is locked, in the one-line sync banner. Nothing was deleted: sync is only paused. 'YourPods' is a product name and is never translated.")
    }

    /// The gate refused a sync client on this device: sync is not unlocked here.
    static var syncLocked: String {
        String(localized: "syncError.syncLocked",
               defaultValue: "Sync is locked on this device. Unlock sync to continue.",
               comment: "Shown when an action that needs sync is refused because the Sync Unlock has not been bought or restored on this device. Nothing was changed or deleted. 'Unlock sync' is the action of buying the one-time Sync Unlock: match the wording of the unlock sheet's title and its Buy button.")
    }

    /// HTTP 402 — payment required.
    static var subscriptionRequired: String {
        String(localized: "syncError.subscriptionRequired",
               defaultValue: "YourPods Sync subscription required.",
               comment: "Sync failure when the account has no paid plan. 'YourPods Sync' is a product name and is never translated. 'Subscription' is the PAID plan, not a podcast subscription — use the money word (it: abbonamento).")
    }

    /// HTTP 402 `requiredTier: "ultra"` — the account's Ultra flag is off. Not the loss of Pro: the same
    /// account's Pro routes keep working.
    static var ultraRequired: String {
        String(localized: "syncError.ultraRequired",
               defaultValue: "YourPods Ultra isn't active on this account.",
               comment: "Sync failure shown when the server says this account does not have YourPods Ultra switched on. It is not about payment and not about YourPods Pro, which keeps working. 'YourPods Ultra' is a product name and is never translated. Short: it can sit on one line in a banner.")
    }

    /// HTTP 402 `reason: "credits_exhausted"` — unlocking this episode would use more allowance than is
    /// left. Date-free on purpose: the card beside it says when the allowance renews.
    static var ultraAllowance: String {
        String(localized: "syncError.ultraAllowance",
               defaultValue: "Not enough of your Ultra allowance is left for this episode.",
               comment: "Shown for one episode when unlocking it would use more of the account's YourPods Ultra allowance than is left. 'Ultra' is a product name and is never translated. 'Allowance' is how much Ultra processing the account may use each period. It renews, and it is not money, so use no money or points word. Use the same word as the rest of the Ultra screens: de Kontingent, es asignación, fr quota, it disponibilità, nl bundel. No date: the card beside it says when the allowance renews.")
    }

    /// HTTP 5xx. The code is a bare identifier, not a quantity — it is passed
    /// as a string so no language has to pluralise it.
    static func serverError(_ code: String) -> String {
        String(localized: "syncError.serverError",
               defaultValue: "Server error (\(code))",
               comment: "Sync failure when the server itself failed. Argument 1 is the HTTP status code (for example 503) shown for support purposes — it is an identifier, never a quantity, so it needs no plural agreement.")
    }

    /// Any other non-2xx. Same reasoning as `serverError` for the argument.
    static func requestFailed(_ code: String) -> String {
        String(localized: "syncError.requestFailed",
               defaultValue: "Request failed (\(code))",
               comment: "Sync failure when the server refused the request for a reason with no specific message. Argument 1 is the HTTP status code (for example 418) shown for support purposes — it is an identifier, never a quantity.")
    }

    /// A URLSession-level failure. `reason` is one of the `reason…` sentences
    /// below, or — for codes the app does not classify — the system's own
    /// already-localized description.
    static func couldNotConnect(host: String, reason: String) -> String {
        String(localized: "syncError.couldNotConnect",
               defaultValue: "Could not connect to \(host). \(reason)",
               comment: "Sync failure when the network request never reached the server. Argument 1 is the host name (for example sync.yourpods.app) and is never translated. Argument 2 is a second sentence explaining why, already translated — keep the two as separate sentences.")
    }

    /// The request was cancelled by an app lifecycle transition. Deliberately
    /// neutral: nothing failed.
    static var interrupted: String {
        String(localized: "syncError.interrupted",
               defaultValue: "Sync was interrupted.",
               comment: "Shown when a sync was cut short because the app moved to the background. Nothing went wrong and nothing was lost, so keep it neutral — this must not read like a failure the user has to act on.")
    }

    /// HTTP 429. The count governs "seconds" and needs plural rules.
    static func rateLimited(retryAfterSec: Int) -> String {
        String(localized: "syncError.rateLimited",
               defaultValue: "Server is busy. Please try again in \(retryAfterSec) seconds.",
               comment: "Sync failure when the server asked the app to slow down. Argument 1 is how many seconds to wait before retrying, supplied by the server's Retry-After header; it governs 'seconds' and needs your language's plural rules.")
    }

    /// HTTP 409 on the CAS queue push. Informational — the app retries itself.
    static var queueConflict: String {
        String(localized: "syncError.queueConflict",
               defaultValue: "Queue changed on another device. Re-syncing.",
               comment: "Shown when the Up Next queue was changed on another device while this one was pushing. The app resolves it automatically, so the second sentence is a statement of what is happening, not an instruction. 'Queue' is the Up Next list.")
    }

    /// The conflict the user answered no longer exists server-side — something else
    /// resolved it first. Informational: the app refreshes the list rather than retrying.
    static var conflictStale: String {
        String(localized: "syncError.conflictStale",
               defaultValue: "That conflict is out of date. Refreshing.",
               comment: "Shown when the user answers a sync conflict question that another device has already resolved. 'That conflict' refers to the question they were just asked. The app reloads the list by itself, so the second sentence states what is happening, not an instruction.")
    }

    // MARK: - Why the connection failed
    //
    // Interpolated into `couldNotConnect` as its second sentence.

    static var reasonTLS: String {
        String(localized: "syncError.reason.tls",
               defaultValue: "A TLS/SSL error occurred. The server certificate may be invalid or the server may not be reachable.",
               comment: "Second sentence of a connection failure, explaining that the secure connection could not be established. 'TLS/SSL' is a protocol name and stays as it is.")
    }

    static var reasonOffline: String {
        String(localized: "syncError.reason.offline",
               defaultValue: "No internet connection.",
               comment: "Second sentence of a connection failure, explaining that the device is offline.")
    }

    static var reasonTimedOut: String {
        String(localized: "syncError.reason.timedOut",
               defaultValue: "The connection timed out.",
               comment: "Second sentence of a connection failure, explaining that the server did not answer in time.")
    }

    static var reasonHostNotFound: String {
        String(localized: "syncError.reason.hostNotFound",
               defaultValue: "The server could not be found. Check that sync.yourpods.app is running.",
               comment: "Second sentence of a connection failure, explaining that the server's address did not resolve. 'sync.yourpods.app' is a host name and is never translated. The second sentence is aimed at self-hosters.")
    }
}

/// The user-facing failure sentences of the `Networking/` error types:
/// `GPodderError`, `RSSError`, `AuthProviderError` and `LoginFlowError`.
///
/// Same reason as `SyncErrorCopy`: each `errorDescription` reaches the screen as a
/// `String` (the sync banner, Add by Link, the sign-in form, the Nextcloud form),
/// and `Text(String)` does not localize. Sentences identical to a `SyncErrorCopy`
/// one reuse it rather than adding a second key.
enum NetworkErrorCopy {

    /// gPodder or Nextcloud rejected the saved username or password (HTTP 401).
    static var gpodderInvalidCredentials: String {
        String(localized: "gpodder.error.invalidCredentials",
               defaultValue: "Invalid username or password",
               comment: "Error when a gPodder or Nextcloud server rejects the saved username or password, on the add-server form and in the sync error banner. Short — it can sit on one line in a banner.")
    }

    /// The feed address is not a usable URL.
    static var feedInvalidURL: String {
        String(localized: "feed.error.invalidURL",
               defaultValue: "Invalid feed URL",
               comment: "Error when adding a podcast by link and the text is not a usable feed address. 'Feed' is the podcast's RSS document.")
    }

    /// The feed answered 401: it needs a username and password.
    static var feedAuthRequired: String {
        String(localized: "feed.error.authRequired",
               defaultValue: "Feed requires authentication",
               comment: "Error when a podcast feed asks for a username and password.")
    }

    /// Any other non-2xx from a feed. The code is an identifier, passed as a string so no language has to pluralise it.
    static func feedRequestFailed(_ code: String) -> String {
        String(localized: "feed.error.requestFailed",
               defaultValue: "Feed request failed (\(code))",
               comment: "Error when a podcast feed's server refused the request. Argument 1 is the HTTP status code (for example 404), an identifier shown for support, never a quantity.")
    }

    /// The feed body could not be parsed. `reason` is the parser's technical message.
    static func feedParseFailed(_ reason: String) -> String {
        String(localized: "feed.error.parseFailed",
               defaultValue: "Failed to parse feed: \(reason)",
               comment: "Error when a podcast feed could not be read. Argument 1 is the parser's technical reason, not translated.")
    }

    /// The feed answered with an empty body.
    static var feedEmpty: String {
        String(localized: "feed.error.empty",
               defaultValue: "Feed returned no content",
               comment: "Error when a podcast feed's server answered with an empty document.")
    }

    /// An account action needs a signed-in YourPods Sync account.
    static var authNotSignedIn: String {
        String(localized: "account.auth.notSignedIn",
               defaultValue: "Not signed in. Please sign in to your YourPods Sync account.",
               comment: "Error on the sign-in form when an account action needs a signed-in YourPods Sync account. 'YourPods Sync' is a product name and is never translated.")
    }

    /// Sign-in refused the email or password.
    static var authInvalidCredentials: String {
        String(localized: "account.auth.invalidCredentials",
               defaultValue: "Invalid email or password. Please try again.",
               comment: "Error on the YourPods Sync sign-in form when the email or password is wrong.")
    }

    /// The email address is malformed.
    static var authInvalidEmail: String {
        String(localized: "account.auth.invalidEmail",
               defaultValue: "Please enter a valid email address.",
               comment: "Error on the YourPods Sync sign-in and create-account forms when the email address is malformed.")
    }

    /// Create-account found an existing account for the email.
    static var authEmailInUse: String {
        String(localized: "account.auth.emailInUse",
               defaultValue: "An account with this email already exists. Try signing in instead.",
               comment: "Error on the YourPods Sync create-account form when the email already has an account.")
    }

    /// The auth request did not reach the server. `detail` is the system's error description.
    static func authNetworkError(_ detail: String) -> String {
        String(localized: "account.auth.networkError",
               defaultValue: "Network error: \(detail)",
               comment: "Error on the YourPods Sync sign-in form when the request did not reach the server. Argument 1 is the system's error description.")
    }

    /// A build with no account service configured.
    static var authUnavailableInBuild: String {
        String(localized: "account.auth.unavailableInBuild",
               defaultValue: "YourPods Sync is not available in this build. Please download YourPods from the App Store.",
               comment: "Error on the YourPods Sync sign-in form in a developer build that has no account service configured. 'YourPods Sync', 'YourPods' and 'App Store' are names and are never translated.")
    }

    /// Create-account refused a password shorter than six characters.
    static var authWeakPassword: String {
        String(localized: "account.auth.weakPassword",
               defaultValue: "Password is too weak. Please use at least 6 characters.",
               comment: "Error on the YourPods Sync create-account form when the password is shorter than six characters.")
    }

    /// The server does not offer Nextcloud Login Flow v2.
    static var loginFlowServerRejected: String {
        String(localized: "loginFlow.error.serverRejected",
               defaultValue: "Server does not support automatic login. Use an app password instead.",
               comment: "Error on the Nextcloud add-server form when the server does not offer Nextcloud's browser sign-in (Login Flow). 'App password' is a Nextcloud term: use the same words as the app's 'App Password' field.")
    }

    /// The Login Flow reply could not be decoded.
    static var loginFlowInvalidResponse: String {
        String(localized: "loginFlow.error.invalidResponse",
               defaultValue: "Unexpected response from server.",
               comment: "Error on the Nextcloud add-server form when the server's sign-in reply could not be read.")
    }

    /// The browser sign-in was not completed before the poll gave up.
    static var loginFlowTimeout: String {
        String(localized: "loginFlow.error.timeout",
               defaultValue: "Login timed out. Please try again.",
               comment: "Error on the Nextcloud add-server form when the browser sign-in was not completed in time.")
    }
}

/// Failures on the listening-statistics screen.
enum StatsErrorCopy {

    /// Statistics are computed server-side, so there is nothing to show without
    /// an account. Not a paywall — a Free YourPods Sync account is enough.
    static var requiresAccount: String {
        String(localized: "stats.error.requiresAccount",
               defaultValue: "Listening stats require a YourPods Sync account.",
               comment: "Shown in place of the listening statistics when the user has no YourPods Sync account. Statistics are computed on the server, so there is nothing to show locally. 'YourPods Sync' is a product name and is never translated. This is not a paid-tier message — any YourPods Sync account works.")
    }
}

/// What the user reads when our server refuses a Sync Unlock purchase proof.
///
/// Localized through `String(localized:defaultValue:comment:)` for the reason `PlaybackErrorCopy` gives: the
/// callers assign the sentence to a `String` error message, which `Text` would not look up in the catalog.
enum SyncUnlockProofCopy {

    /// 409: the Apple purchase is already linked to the most accounts it can unlock.
    static var limitReached: String {
        String(localized: "syncUnlock.proof.limitReached",
               defaultValue: "This purchase is already linked to the most YourPods accounts it can unlock. Contact support for help.",
               comment: "Shown when our server refuses a Sync Unlock purchase proof because that Apple purchase is already linked to the most YourPods accounts it can unlock (three). Appears under the sign-in form or the paused Sync row. 'YourPods' is a product name and is never translated. The user has done nothing wrong: send them to support.")
    }

    /// 422: the server refused the proof. One sentence for every reason; the reason goes to the log only.
    static var rejected: String {
        String(localized: "syncUnlock.proof.rejected",
               defaultValue: "We couldn't verify your purchase. Try again later.",
               comment: "Shown when our server refuses a Sync Unlock purchase proof, for every reason (the reason is only logged). Appears under the sign-in form or the paused Sync row. The purchase is safe with Apple; the user can try again later.")
    }

    /// The paused row's sentence when the proof did not unlock the account (not delivered, or the server still says
    /// pending). Sync stays paused and the proof is sent again the next time the app opens.
    static var notDelivered: String {
        String(localized: "syncUnlock.proof.notDelivered",
               defaultValue: "Sync stays paused for now, and we'll try again the next time you open YourPods.",
               comment: "Shown under the 'Unlock Sync' button of the paused Sync row when the purchase proof did not unlock the YourPods account: our server could not be reached, or it has not unlocked the account yet. The purchase is safe with Apple; sync stays paused and the app sends the proof again the next time it opens. 'YourPods' is a product name and is never translated.")
    }

    /// The sentence for a refused proof, or nil when the proof needs none (a verdict, including "still pending").
    static func message(for result: SyncUnlockProofResult) -> String? {
        switch result {
        case .limitReached: limitReached
        case .rejected: rejected
        case .tier: nil
        }
    }
}
