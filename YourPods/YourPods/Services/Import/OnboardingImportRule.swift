import Foundation

/// When onboarding offers "Bring your podcasts". Pure, so its table is tested.
enum OnboardingImportRule {
    /// After Vault or a sign-in, and only while the library is empty. A gPodder or YourPods account that already
    /// has shows filled the library in its first sync, so it isn't offered (P19).
    static func shouldOffer(finish: SyncSetupFinish, libraryCount: Int) -> Bool {
        switch finish {
        case .vault, .connected: return libraryCount == 0
        // Onboarding never reaches the Ultra choice (no profile is active yet).
        case .cancelled, .ultraOnly: return false
        }
    }

    /// Whether onboarding shows its import step: the offer, or an import already under way. Held input is released the
    /// moment sign-in activates the profile, before `finishSetup` runs, so by then it is usually an open review rather than
    /// held input, and an account that already has shows gets no offer. Either one means the listener's file is waiting.
    static func shouldShowImportStep(offer: Bool, hasReview: Bool, hasHeld: Bool) -> Bool {
        offer || hasReview || hasHeld
    }
}
