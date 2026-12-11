#if os(iOS)
import UIKit

/// The app's `UIApplicationDelegate`. Its only job is the background-download
/// handshake — every other part of the lifecycle belongs to SwiftUI.
///
/// When a queued background download finishes while YourPods is not running, iOS
/// relaunches the process *into the background* (that is what
/// `sessionSendsLaunchEvents = true` in `DownloadManager` asks for) and calls
/// `application(_:handleEventsForBackgroundURLSession:completionHandler:)`. The app
/// must recreate the matching `URLSession` — `DownloadManager.init` does — let it
/// deliver its queued delegate events, and only once
/// `urlSessionDidFinishEvents(forBackgroundURLSession:)` fires call the system's
/// handler. Never calling it leaves iOS holding a background assertion for this
/// process and makes it progressively defer later background launches, which
/// defeats the point of asking for them.
///
/// Deliberately does **not** implement
/// `application(_:configurationForConnecting:options:)`: scene configuration stays
/// with SwiftUI and with `UIApplicationSceneManifest` in `Info.plist`, which is
/// where the CarPlay scene delegate is declared.
final class AppDelegate: NSObject, UIApplicationDelegate {
    /// The first point a `UIApplication` exists. `App.init` runs earlier, before
    /// `UIApplicationMain`, where `UIApplication.shared` is nil: a nil captured there made
    /// every later write lease decline, so every `safeSave` skipped its write.
    func application(
        _ application: UIApplication,
        willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        SuspensionGuard.installApplication(application)
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        DownloadManager.handleBackgroundSessionEvents(
            identifier: identifier,
            completionHandler: completionHandler
        )
    }
}
#endif
