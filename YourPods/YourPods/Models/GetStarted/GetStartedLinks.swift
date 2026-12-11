import Foundation

/// The fixed destinations the "Get started" checklist opens, and the flag that keeps the Mac out of its copy.
enum GetStartedLinks {
    /// The web page of the Ultra example episode, opened with the system `openURL` and nothing else.
    static let ultraExample: URL? = URL(string: "https://share.yourpods.app/s/fZN9sx6923")
    /// YourPods on the App Store.
    static let appStore: URL? = URL(string: "https://apps.apple.com/app/id6757721236")
    /// Whether the Mac build is on the App Store listing; until it is, the checklist's copy leaves the Mac out.
    static let macIsOnTheAppStore = false
}
