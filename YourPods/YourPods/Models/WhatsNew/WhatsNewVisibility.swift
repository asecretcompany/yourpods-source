import Foundation

/// When the What's New highlights show on Home.
///
/// An updater sees them once per marketing version until "Got it"; a fresh install never sees the version it installed (the marker
/// is set when onboarding completes); the switch in Settings › Home turns them off for good. Versions compare numerically per
/// dot-separated component, never as strings. A current version that can't be read hides them; a marker that can't be read counts
/// as no marker, so a corrupt marker can never hide them for good (an onboarded install sees them and "Got it" rewrites it).
///
/// Pure and unlogged: the caller reads its inputs from `SettingsManager` and logs its own decision.
enum WhatsNewVisibility {
    /// Whether the highlights for `currentVersion` show.
    /// - Parameters:
    ///   - currentVersion: this build's marketing version (`SettingsManager.bundleMarketingVersion`).
    ///   - lastSeenVersion: `SettingsManager.whatsNewLastSeenVersion`; nil when no version has been marked yet. An empty or
    ///     unparseable marker is read exactly as nil.
    ///   - showOnHome: `SettingsManager.showWhatsNewOnHome`; off hides them whatever the versions say.
    ///   - hasCompletedOnboarding: `SettingsManager.hasCompletedOnboarding`; with no marker, true means an existing install (show)
    ///     and false a fresh one (don't).
    static func showsHighlights(currentVersion: String, lastSeenVersion: String?, showOnHome: Bool, hasCompletedOnboarding: Bool) -> Bool {
        guard showOnHome, components(currentVersion) != nil else { return false }
        guard let lastSeenVersion, components(lastSeenVersion) != nil else { return hasCompletedOnboarding }
        // Only a marker older than this build shows them: the same version is seen, a newer one is a downgrade.
        return compare(lastSeenVersion, currentVersion) == .orderedAscending
    }

    /// Compares two marketing versions numerically, component by component, a missing component counting as zero
    /// (`26.11` == `26.11.0`, `26.9.0` < `26.11.0`). Surrounding whitespace is ignored. Nil when either side is not a dot-separated
    /// list of non-negative whole numbers.
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        guard let left = components(lhs), let right = components(rhs) else { return nil }
        for index in 0..<max(left.count, right.count) {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    /// The marker "Got it" writes: this build's marketing version.
    static func markerAfterGotIt(currentVersion: String) -> String {
        currentVersion
    }

    /// The marker to write when onboarding completes: this build's version on a fresh install (no readable marker yet: an empty or
    /// unparseable one counts as none, as in `showsHighlights`), so the version it installed is never announced to it; nil, meaning
    /// leave it alone, when a readable marker is already there, or when this build's version itself can't be read (a bundle with no
    /// `CFBundleShortVersionString` reads as ""): a marker `compare` cannot read is never stamped.
    static func markerWhenOnboardingCompletes(currentVersion: String, lastSeenVersion: String?) -> String? {
        guard components(currentVersion) != nil else { return nil }
        if let lastSeenVersion, components(lastSeenVersion) != nil { return nil }
        return currentVersion
    }

    /// The numeric components of `version`, or nil when any component is empty, not all ASCII digits, or too large for an `Int`.
    /// `Int("+1")` and `Int("-1")` parse, so digits are checked first.
    private static func components(_ version: String) -> [Int]? {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var numbers: [Int] = []
        for part in trimmed.split(separator: ".", omittingEmptySubsequences: false) {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(part) else { return nil }
            numbers.append(number)
        }
        return numbers
    }
}
