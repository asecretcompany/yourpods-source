import Foundation

/// The HTTP `User-Agent` YourPods sends, and the rule for which one goes where.
///
/// **Third parties get a string frozen at 1.0, permanently.** Podcast hosts,
/// the user's own gPodder/Nextcloud server, artwork CDNs and the search APIs
/// all see the same `1.0` no matter which build is running. A User-Agent that
/// moves with every release is a fingerprinting surface — it narrows a listener
/// to a cohort of "people on build N" — so the version here is deliberately
/// *not* wired to `MARKETING_VERSION`. Do not "fix" it to track the app version.
///
/// **`yourpods.app` gets the version and the build.** A third party never sees
/// our API traffic, so precision costs no privacy there, and the backend needs
/// to answer "which build produced this request?".
///
/// Call sites use ``forURL(_:)``. There are deliberately not two constants for
/// a caller to choose between: the destination picks the string, so a call site
/// added in a hurry cannot leak the versioned one to a podcast host.
enum HTTPUserAgent {

    static let product = "YourPods"
    static let siteURL = "https://yourpods.app/"

    /// Frozen. This is a privacy decision, not a stale constant — see the note
    /// above before changing it.
    static let frozenVersion = "1.0"

    /// The only host whose traffic may carry the build number.
    private static let firstPartyHost = "yourpods.app"

    /// `iOS podcast app`, `macOS podcast app` or `Apple Watch podcast app`.
    ///
    /// iPad folds into iOS. Both the native Mac app and the iOS app running on
    /// Apple silicon report macOS — to a host they are the same client.
    static var platformDescriptor: String {
        #if os(watchOS)
        return "Apple Watch podcast app"
        #elseif os(macOS)
        return "macOS podcast app"
        #else
        return ProcessInfo.processInfo.isiOSAppOnMac ? "macOS podcast app" : "iOS podcast app"
        #endif
    }

    /// Frozen at 1.0. Everything that is not `yourpods.app`.
    static var thirdParty: String {
        "\(product)/\(frozenVersion) (+\(siteURL); \(platformDescriptor))"
    }

    /// Carries `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`.
    /// `yourpods.app` only.
    static var firstParty: String {
        "\(product)/\(marketingVersion) (\(buildNumber)) (+\(siteURL); \(platformDescriptor))"
    }

    /// **The entry point.** Picks the string from the destination.
    ///
    /// A `nil` or host-less URL is an unknown destination, and an unknown
    /// destination is a third-party destination.
    static func forURL(_ url: URL?) -> String {
        isFirstParty(url) ? firstParty : thirdParty
    }

    /// Exact match on `yourpods.app`, or a subdomain of it on a label
    /// boundary. A `contains("yourpods.app")` check would hand the build
    /// number to `yourpods.app.evil.com`.
    private static func isFirstParty(_ url: URL?) -> Bool {
        guard let host = url?.host()?.lowercased() else { return false }
        return host == firstPartyHost || host.hasSuffix(".\(firstPartyHost)")
    }

    private static var marketingVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? frozenVersion
    }

    private static var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }
}

extension URLRequest {
    /// Sets `User-Agent` for this request's own destination.
    mutating func applyYourPodsUserAgent() {
        setValue(HTTPUserAgent.forURL(url), forHTTPHeaderField: "User-Agent")
    }
}
