import SwiftUI
#if os(iOS)
import UIKit
import os

/// A weak origin that resolves its current window only when sharing is ready to present.
@MainActor
final class SharePresentationAnchor {
    weak var viewController: UIViewController?
    private static let log = Logger(subsystem: "com.yourpods", category: "share")

    func resolvePresenter() -> UIViewController? {
        guard let window = viewController?.viewIfLoaded?.window,
              let root = window.rootViewController else {
            Self.log.info("Share cancelled: originating view is detached")
            return nil
        }
        var top = root
        while true {
            if let presented = top.presentedViewController {
                top = presented
            } else if let navigation = top as? UINavigationController, let visible = navigation.visibleViewController {
                top = visible
            } else if let tabs = top as? UITabBarController, let selected = tabs.selectedViewController {
                top = selected
            } else {
                return top
            }
        }
    }
}

/// Attach to stable host content, so menu dismissal cannot remove the origin.
struct SharePresentationAnchorView: UIViewControllerRepresentable {
    let anchor: SharePresentationAnchor

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        controller.view.accessibilityElementsHidden = true
        anchor.viewController = controller
        return controller
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        anchor.viewController = controller
    }
}

/// Presents from the originating host's current local window after menu dismissal.
@MainActor
enum SharePresenter {
    /// Opens the share sheet for the items, or tells the listener why nothing was shared.
    static func present(_ outcome: sending ShareOutcome, from anchor: SharePresentationAnchor) {
        switch outcome {
        case .items(let items): present(items: items, from: anchor)
        case .refusedPrivateFeed: presentRefusal(from: anchor)
        case .itemsWithNotice(let items, let notice): present(items: items, from: anchor, notice: notice)
        }
    }

    /// A private or paid feed's refused share: an alert in place of the share sheet, from the same origin after the same
    /// delay. A system alert, so VoiceOver moves to it and reads its title and message.
    private static func presentRefusal(from anchor: SharePresentationAnchor) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard let presenter = anchor.resolvePresenter() else { return }
            let alert = UIAlertController(title: ShareRefusalCopy.title, message: ShareRefusalCopy.message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default))
            presenter.present(alert, animated: true)
        }
    }

    /// An Enhanced share that went out plain: the line, once the share sheet has completed a share, never after a
    /// cancelled one. A system alert, so VoiceOver moves to it and reads it.
    private static let noticeLog = Logger(subsystem: "com.yourpods", category: "share")

    private static func presentNotice(_ notice: EnhancedShareNotice, from anchor: SharePresentationAnchor, attempts: Int = 20) {
        DispatchQueue.main.async {
            guard let presenter = anchor.resolvePresenter() else { return }
            // The sheet's completion can run while the sheet is still leaving; UIKit drops a present from a controller in transition.
            if presenter.isBeingDismissed || presenter.isBeingPresented || presenter.transitionCoordinator != nil {
                guard attempts > 0 else {
                    noticeLog.error("⟦ULTRA⟧ enhanced share notice dropped: the presenter stayed in transition")
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { presentNotice(notice, from: anchor, attempts: attempts - 1) }
                return
            }
            let alert = UIAlertController(title: nil, message: notice.text, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default))
            presenter.present(alert, animated: true)
        }
    }

    /// The origin remains weak; a removed host cancels rather than borrowing another scene. `notice`, when given, is shown after the
    /// sheet completes a share.
    private static func present(items: sending [Any], from anchor: SharePresentationAnchor, notice: EnhancedShareNotice? = nil) {
        guard !items.isEmpty else { return }

        // Retain the existing delay so SwiftUI Menu/popover dismissal can finish.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard let presenter = anchor.resolvePresenter() else { return }
            let activityVC = UIActivityViewController(
                activityItems: items,
                applicationActivities: nil
            )

            // Preserve the iPad popover anchor inside the local presenter's bounds.
            activityVC.popoverPresentationController?.sourceView = presenter.view
            activityVC.popoverPresentationController?.sourceRect = CGRect(
                x: presenter.view.bounds.midX,
                y: presenter.view.bounds.maxY - 50,
                width: 0, height: 0
            )
            activityVC.popoverPresentationController?.permittedArrowDirections = .down
            if let notice {
                activityVC.completionWithItemsHandler = { _, completed, _, _ in
                    guard completed else { return }
                    presentNotice(notice, from: anchor)
                }
            }

            presenter.present(activityVC, animated: true)
        }
    }
}
#endif

#if os(macOS)
import AppKit

/// macOS equivalent of SharePresenter using NSSharingServicePicker.
enum SharePresenter {

    /// Opens the share picker for the items, or tells the listener why nothing was shared.
    static func present(_ outcome: sending ShareOutcome) {
        switch outcome {
        case .items(let items): present(items: items)
        case .refusedPrivateFeed: presentRefusal()
        case .itemsWithNotice(let items, let notice): present(items: items, notice: notice)
        }
    }

    /// A private or paid feed's refused share: an alert in place of the share picker, as a sheet on the key window when
    /// there is one. A system alert, so VoiceOver reads its title and message.
    private static func presentRefusal() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            let alert = NSAlert()
            alert.messageText = ShareRefusalCopy.title
            alert.informativeText = ShareRefusalCopy.message
            alert.addButton(withTitle: String(localized: "OK"))
            if let window = NSApplication.shared.keyWindow {
                alert.beginSheetModal(for: window, completionHandler: nil)
            } else {
                _ = alert.runModal()
            }
        }
    }

    /// Present the system share picker with the given items. `notice`, when given, is shown once the chosen service reports the
    /// items shared, never when the picker is dismissed or the service fails.
    private static func present(items: sending [Any], notice: EnhancedShareNotice? = nil) {
        guard !items.isEmpty else { return }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            guard let window = NSApplication.shared.keyWindow,
                  let contentView = window.contentView else { return }
            
            let picker = NSSharingServicePicker(items: items)
            if let notice {
                let watcher = ShareNoticeWatcher(notice: notice)
                ShareNoticeWatcher.live = watcher
                picker.delegate = watcher
            }
            let rect = CGRect(
                x: contentView.bounds.midX,
                y: contentView.bounds.midY,
                width: 0, height: 0
            )
            picker.show(relativeTo: rect, of: contentView, preferredEdge: .minY)
        }
    }
}

/// Shows an Enhanced share's "sent as a plain link" line once the service the listener chose reports the share done.
/// The picker holds its delegate weakly, so the one live watcher is kept here until the share ends either way.
@MainActor
private final class ShareNoticeWatcher: NSObject, @MainActor NSSharingServicePickerDelegate, @MainActor NSSharingServiceDelegate {
    static var live: ShareNoticeWatcher?
    private let notice: EnhancedShareNotice

    init(notice: EnhancedShareNotice) { self.notice = notice }

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker,
                              delegateFor sharingService: NSSharingService) -> (any NSSharingServiceDelegate)? { self }

    func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        if service == nil, Self.live === self { Self.live = nil }
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        if Self.live === self { Self.live = nil }
        let alert = NSAlert()
        alert.messageText = notice.text
        alert.addButton(withTitle: String(localized: "OK"))
        if let window = NSApplication.shared.keyWindow {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            _ = alert.runModal()
        }
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        if Self.live === self { Self.live = nil }
    }
}
#endif
