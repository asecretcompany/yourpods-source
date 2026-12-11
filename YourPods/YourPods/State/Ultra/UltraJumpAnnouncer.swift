import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Speaks the jump's note to a screen reader.
@MainActor
protocol UltraJumpAnnouncing: AnyObject {
    /// Speaks `text` to a running screen reader. Returns when it has been spoken, after at most `limit`, when the
    /// calling task is cancelled, or at once when no screen reader runs, the app is not active, or the platform cannot
    /// tell when speech ends (the Mac: it posts the announcement and does not wait).
    func announce(_ text: String, limit: Duration) async
}

/// VoiceOver on the phone, NSAccessibility on the Mac.
///
/// On the phone it posts the announcement only while VoiceOver runs and the app is in the foreground, and then waits for
/// `announcementDidFinishNotification` for that text, at most `limit`. It never waits in the background: iOS speaks no
/// announcement there, and a silent paused app can be suspended. `isActive` is the app's own foreground check (the scene
/// phase), passed in so this type never reads `UIApplication` (it is nil during `App.init`).
@MainActor
final class UltraJumpAnnouncer: UltraJumpAnnouncing {
    private let isActive: @MainActor () -> Bool

    init(isActive: @escaping @MainActor () -> Bool) {
        self.isActive = isActive
    }

    func announce(_ text: String, limit: Duration) async {
        guard isActive() else { return }
        #if os(iOS)
        guard UIAccessibility.isVoiceOverRunning, !Task.isCancelled else { return }
        await AnnouncementWait().speak(text, limit: limit)
        #elseif os(macOS)
        // AppKit gives no signal for the end of speech, so the jump does not wait on the Mac.
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested,
                             userInfo: [.announcement: text,
                                        .priority: NSAccessibilityPriorityLevel.high.rawValue])
        #endif
    }
}

#if os(iOS)
/// One spoken announcement: posts it, then waits for its finish notification, the limit, or cancellation, whichever
/// comes first. The observer is registered before the post, so a fast announcement cannot be missed.
@MainActor
private final class AnnouncementWait {
    private var continuation: CheckedContinuation<Void, Never>?
    private var observer: (any NSObjectProtocol)?
    private var timeout: Task<Void, Never>?

    func speak(_ text: String, limit: Duration) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (waiting: CheckedContinuation<Void, Never>) in
                continuation = waiting
                // The notification block is Sendable and may run on any thread: read the user info there, then hop.
                observer = NotificationCenter.default.addObserver(
                    forName: UIAccessibility.announcementDidFinishNotification, object: nil, queue: .main
                ) { [weak self] note in
                    let spoken = note.userInfo?[UIAccessibility.announcementStringValueUserInfoKey] as? String
                    performOnMainActor { [weak self] in
                        if spoken == text { self?.finish() }
                    }
                }
                timeout = Task { [weak self] in
                    try? await Task.sleep(for: limit)
                    self?.finish()
                }
                UIAccessibility.post(notification: .announcement, argument: text)
            }
        } onCancel: {
            Task { @MainActor in self.finish() }
        }
    }

    private func finish() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        timeout?.cancel()
        timeout = nil
        let waiting = continuation
        continuation = nil
        waiting?.resume()
    }
}
#endif
