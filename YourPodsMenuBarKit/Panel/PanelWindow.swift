import AppKit

/// An `NSPanel`, not an `NSPopover` — a popover will not show over another app's
/// full-screen space, which is exactly when someone reaches for a podcast queue.
final class PanelWindow: NSPanel {

    var onKey: ((PanelKey) -> Void)?
    var onResignKey: (() -> Void)?

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 200),
            // `.nonactivatingPanel` is what stops a click yanking the user out of the
            // app they were working in. `.titled` + `.fullSizeContentView` gets the
            // system's rounded corners and shadow without a title bar to hide.
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered,
            defer: false)

        isFloatingPanel = true
        level = .popUpMenu
        // Dismissal is ours: AppKit hiding the panel the instant the user clicked
        // back into their editor would close it before they could use it.
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.isHidden = true
        }

        // Liquid Glass comes from the SwiftUI content; an opaque window background
        // would sit in front of it as a grey rectangle.
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true

        isMovableByWindowBackground = false
        animationBehavior = .utilityWindow
        // A menu bar agent has no windows to restore.
        isRestorable = false
    }

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown, let key = PanelController.keyAction(keyCode: event.keyCode,
            characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags,
            isKey: isKeyWindow) else { super.sendEvent(event); return }
        // Auto-repeat of a key that should act once is swallowed here. Passing it on would
        // make every repeat beep, as nothing else in the window handles it.
        guard !event.isARepeat || key.repeatsWhileHeld else { return }
        onKey?(key)
    }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }

    /// Without this a `.nonactivatingPanel` receives no `keyDown` at all, and every
    /// key the panel handles — arrows, Enter, Esc — would be dead.
    override var canBecomeKey: Bool { true }

    /// Still a panel, though: it must never become the app's main window.
    override var canBecomeMain: Bool { false }
}
