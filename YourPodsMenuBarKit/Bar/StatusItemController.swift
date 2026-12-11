import AppKit

/// Owns the status item; menu actions are injected from the shared panel model.
@MainActor final class StatusItemController: NSObject, MenuBarStatusVisibility {
    private(set) static var liveCount = 0
    private let item: NSStatusItem
    private let content = BarContentView()
    private var visibilityObserver: NSKeyValueObservation?
    private var invalidated = false
    let model: PanelModel
    var hotKeyChord: HotKeyChord?
    var onTogglePanel: (() -> Void)?
    var onVisibilityChange: ((Bool) -> Void)?
    var button: NSStatusBarButton? { item.button }
    var isVisible: Bool { item.isVisible }
    var anchorRect: CGRect? {
        guard let button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }
    private var presentedState: BarState?
    var state: BarState {
        get { content.state }
        set {
            let changes = Self.accessibilityChanges(from: presentedState, to: newValue)
            presentedState = newValue
            content.state = newValue
            if changes.label {
                button?.toolTip = newValue.status.accessibilityDescription
                button?.setAccessibilityLabel(newValue.status.accessibilityDescription)
            }
            if changes.value { button?.setAccessibilityValue(newValue.title) }
        }
    }

    /// Which of the button's accessibility properties a new state actually changes. The
    /// playback position moves twice a second and touches neither, so writing them
    /// regardless would be accessibility churn (and a redraw) for nothing.
    static func accessibilityChanges(from old: BarState?, to new: BarState) -> (label: Bool, value: Bool) {
        guard let old else { return (true, true) }
        return (new.status.accessibilityDescription != old.status.accessibilityDescription,
                new.title != old.title)
    }

    init(model: PanelModel) {
        self.model = model
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        Self.liveCount += 1
        item.autosaveName = "YourPodsMenuBarItem"
        item.behavior = .removalAllowed
        if let button {
            content.frame = button.bounds
            content.autoresizingMask = [.width, .height]
            // The actual NSStatusBarButton is the single accessible press target.
            // Its drawing child has no separate action, so VoiceOver cannot toggle twice.
            content.setAccessibilityElement(false)
            button.addSubview(content)
            button.target = self
            button.action = #selector(clicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        content.onWidthChange = { [weak self] width in self?.item.length = width }
        visibilityObserver = item.observe(\.isVisible, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      let visible = MenuBarController.visibilityForDelivery(active: !self.invalidated,
                          current: { self.item.isVisible }) else { return }
                self.onVisibilityChange?(visible)
            }
        }
    }

    /// The native autosave name remains the sole authority across launches and drag-out.
    func setVisible(_ visible: Bool) {
        guard !invalidated else { return }
        item.isVisible = visible
    }

    func setPanelOpen(_ value: Bool) { content.isPanelOpen = value }

    func invalidate() {
        guard !invalidated else { return }
        invalidated = true
        visibilityObserver?.invalidate()
        visibilityObserver = nil
        content.invalidate()
        content.removeFromSuperview()
        item.button?.target = nil
        NSStatusBar.system.removeStatusItem(item)
        Self.liveCount -= 1
    }

    isolated deinit { invalidate() }

    @objc private func clicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            item.menu = contextMenu()
            button?.performClick(nil)
            item.menu = nil
        } else if NSApp.currentEvent?.modifierFlags.contains(.option) == true {
            model.onTogglePlayPause?()
        } else { onTogglePanel?() }
    }

    @objc private func showPlayer() { onTogglePanel?() }
    @objc private func openYourPods() { model.onOpenYourPods?() }
    @objc private func openSettings() { model.onOpenSettings?() }
    @objc private func quit() { model.onQuit?() }

    func contextMenu() -> NSMenu {
        StatusItemMenuBuilder.make(target: self, hotKeyChord: hotKeyChord,
                                   showPlayerAction: #selector(showPlayer),
                                   openYourPodsAction: #selector(openYourPods),
                                   settingsAction: #selector(openSettings),
                                   quitAction: #selector(quit))
    }
}

/// Builds the status item's right-click menu independently of status-item lifecycle.
@MainActor enum StatusItemMenuBuilder {
    static func symbolName(for title: String) -> String? {
        switch title {
        case "Show Player": "play.rectangle"
        case "Open YourPods": "macwindow"
        case "Settings…": "gearshape"
        case "Quit YourPods": "power"
        default: nil
        }
    }

    static func make(target: AnyObject, hotKeyChord: HotKeyChord?, showPlayerAction: Selector,
                     openYourPodsAction: Selector, settingsAction: Selector, quitAction: Selector) -> NSMenu {
        let menu = NSMenu()
        let entries: [(String, Selector, HotKeyChord?)] = [
            ("Show Player", showPlayerAction, hotKeyChord),
            ("Open YourPods", openYourPodsAction, nil),
            ("Settings…", settingsAction, nil),
            ("Quit YourPods", quitAction, nil)
        ]
        for (title, action, chord) in entries {
            let localizedTitle = KitLocalization.text(title)
            let entry = menu.addItem(withTitle: localizedTitle, action: action,
                                     keyEquivalent: chord?.keyEquivalent ?? "")
            if let chord { entry.keyEquivalentModifierMask = chord.significantModifiers }
            entry.target = target
            if let symbol = symbolName(for: title),
               let image = NSImage(systemSymbolName: symbol, accessibilityDescription: localizedTitle) {
                image.isTemplate = true
                entry.image = image
                if #available(macOS 27.0, *) {
                    entry.preferredImageVisibility = .visible
                }
            }
        }
        return menu
    }
}
