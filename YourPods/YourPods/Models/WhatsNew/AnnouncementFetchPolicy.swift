import Foundation

/// Whether the app may download What's New and News from yourpods.app on its own.
///
/// Only a listener with a YourPods account, or one who switched on News from YourPods, is fetched for. Everyone else gets the
/// snapshot bundled in the build and the app makes no request of any kind. The rule is the mirror of the Get Started isolation note
/// (`GetStartedIsolationNote.shows`): wherever that note promises no contact and the opt-in is off, this answers false, and the
/// opt-in on hides the note. `AnnouncementFetchPolicyTests` pins that over the full cross product of their inputs.
///
/// Pure and unlogged: the caller reads its inputs from the same sources the Get Started card uses and logs its own decision.
enum AnnouncementFetchPolicy {
    /// True when a YourPods account is present (a Firebase user is signed in, an Ultra-only account is stored, or the active sync
    /// host is ours per `GetStartedIsolationNote.isOurHost`); otherwise true only when the listener turned on News from YourPods.
    /// - Parameters:
    ///   - firebaseSignedIn: `SettingsManager.hasSignedInFirebaseUser`.
    ///   - ultraOnlyModeStored: `SettingsManager.ultraOnlyProfileID != nil`.
    ///   - activeServerHost: `UltraAccountResolver.host(of: settings.activeProfile?.baseUrl)`, as stored; read through `isOurHost`.
    ///   - newsFromYourPodsOptIn: `SettingsManager.newsFromYourPodsOptIn`.
    static func mayFetch(firebaseSignedIn: Bool, ultraOnlyModeStored: Bool, activeServerHost: String?,
                         newsFromYourPodsOptIn: Bool) -> Bool {
        if firebaseSignedIn || ultraOnlyModeStored || GetStartedIsolationNote.isOurHost(activeServerHost) { return true }
        return newsFromYourPodsOptIn
    }

    /// Whether Settings shows the News from YourPods switch: only with no YourPods account (no Firebase user, no stored Ultra-only
    /// account, an active host that is not ours), whatever the switch says, so it can always be turned off again. With an account the
    /// files come anyway (`mayFetch`), so there is nothing to ask.
    static func showsNewsSwitch(_ inputs: AnnouncementGateInputs) -> Bool {
        !(inputs.firebaseSignedIn || inputs.ultraOnlyModeStored || GetStartedIsolationNote.isOurHost(inputs.activeServerHost))
    }
}
