import AppKit
import Observation

/// The retained status item's native visibility; also permits read-only hosted fakes.
@MainActor protocol MenuBarStatusVisibility: AnyObject {
    var isVisible: Bool { get }
    func setVisible(_ visible: Bool)
}

/// Owns one status item and panel; the app supplies snapshots and every action.
@MainActor @Observable public final class MenuBarController {
    public private(set) var isVisible = false
    public private(set) var state: BarState
    public private(set) var content: PanelContent
    public let model: PanelModel
    public private(set) var isOpeningPanel = false
    public var isKeyPanel: Bool { panel?.isKey == true }
    public var isPanelOpen: Bool { panel?.isOpen == true }
    public static var liveStatusItemCount: Int { StatusItemController.liveCount }
    @ObservationIgnored public var onPanelRefocus: (() -> Void)?
    @ObservationIgnored private var status: StatusItemController?
    @ObservationIgnored private var panel: PanelController?
    @ObservationIgnored private var appearance: NSAppearance?
    @ObservationIgnored private var hotKeyChord: HotKeyChord?

    /// Creates a dormant presentation owner. Visibility is explicitly enabled by the app gate.
    public init(state: BarState, content: PanelContent, model: PanelModel, settings: AppSettings) {
        self.model = model
        self.state = state
        self.content = content
        self.state.settings = settings
        model.content = content
    }
    /// Applies changed value snapshots without loading, publishing or controlling playback.
    public func update(state: BarState, content: PanelContent) {
        if self.state != state { self.state = state; status?.state = state }
        if self.content != content {
            self.content = content
            // A closed panel is not rebuilt for nobody: it is caught up in `present`, as it
            // opens. With no panel at all (not yet shown, or hosted tests) the model simply follows.
            if panel?.isOpen != false { model.content = content }
        }
    }
    /// Shows or closes the existing utility panel without opening a main window.
    ///
    /// The panel outlives the status item while the item is hidden or dragged out of the menu
    /// bar, so the global shortcut keeps working then: it is "the way back" (spec 5.6), and a
    /// chord that stays registered but opens nothing would swallow the keystroke from every
    /// other app without a word. With no item showing, the panel opens at the fallback corner.
    public func togglePanel() {
        guard let panel else { return }
        if panel.isOpen { panel.close(); return }
        isOpeningPanel = true
        defer { isOpeningPanel = false }
        onPanelRefocus?()
        present(panel, anchor: Self.panelAnchor(isStatusVisible: isVisible, statusAnchor: status?.anchorRect))
    }
    /// Where the panel hangs: under the status item while it is showing, otherwise nowhere
    /// in particular (the top-right fallback).
    static func panelAnchor(isStatusVisible: Bool, statusAnchor: CGRect?) -> CGRect? {
        isStatusVisible ? statusAnchor : nil
    }
    /// The panel is shown with the latest content in hand.
    func present(_ panel: PanelController, anchor: CGRect?) {
        if model.content != content { model.content = content }
        panel.show(anchor: anchor)
    }
    /// Lets a hosted test stand a panel with a fake presentation driver in for the native one.
    func attachPanelForTesting(_ panel: PanelController) { self.panel = panel }
    /// Closes the utility panel while leaving the app player and main window intact.
    public func closePanel() { panel?.close() }
    static func applyRequestedVisibility(_ requested: Bool, to status: (any MenuBarStatusVisibility)?) -> Bool? {
        guard let status else { return nil }
        status.setVisible(requested)
        return status.isVisible
    }
    static func visibilityForDelivery(active: Bool, current: () -> Bool) -> Bool? {
        active ? current() : nil
    }
    static func statusForShowing<Item: MenuBarStatusVisibility>(retained: Item?,
        restoringSavedVisibility: Bool, make: () -> Item) -> Item {
        let status = retained ?? make()
        if !restoringSavedVisibility {
            _ = Self.applyRequestedVisibility(true, to: status)
        }
        return status
    }

    /// An explicit Show action changes native visibility, including after an Off disposal.
    public func setVisible(_ visible: Bool) {
        setVisible(visible, restoringSavedVisibility: false)
    }
    /// Initial app availability creates resources while honoring native autosaved visibility.
    public func restoreVisibility() {
        setVisible(true, restoringSavedVisibility: true)
    }
    /// Both paths share one resource owner; hosted XCTest never creates native resources.
    private func setVisible(_ visible: Bool, restoringSavedVisibility: Bool) {
        guard NSClassFromString("XCTestCase") == nil else { return }
        if visible {
            let status = Self.statusForShowing(retained: status, restoringSavedVisibility: restoringSavedVisibility) {
                // A panel parked by an earlier hide is reused: it may even be open, opened
                // from the global shortcut while the item was away.
                let panel = self.panel ?? PanelController(model: model)
                panel.appearance = appearance
                let status = StatusItemController(model: model)
                status.state = state
                status.hotKeyChord = hotKeyChord
                status.onTogglePanel = { [weak self] in self?.togglePanel() }
                status.onVisibilityChange = { [weak self] value in self?.isVisible = value }
                panel.statusAnchor = { [weak status] in status?.isVisible == true ? status?.anchorRect : nil }
                panel.onOpenChange = { [weak status] value in status?.setPanelOpen(value) }
                status.setPanelOpen(panel.isOpen)
                self.status = status
                self.panel = panel
                return status
            }
            isVisible = status.isVisible
        } else {
            // An explicit user hide updates native autosave visibility before disposal.
            _ = Self.applyRequestedVisibility(false, to: status)
            // The panel is parked (closed), not discarded: the global shortcut stays registered
            // while the item is hidden and opens it. `invalidate()` below is what ends it.
            panel?.close()
            panel?.statusAnchor = nil
            panel?.onOpenChange = nil
            status?.invalidate(); status = nil
            isVisible = false
        }
    }
    /// Follows the app-owned light/dark/system setting without changing global appearance.
    public func setAppearance(_ appearance: NSAppearance?) {
        self.appearance = appearance
        panel?.appearance = appearance
    }
    /// Reflects the chord that actually registered. Registration stays with the app owner.
    public func setHotKey(_ chord: HotKeyChord?) {
        hotKeyChord = chord
        model.hotKeyDisplay = chord?.displayString
        status?.hotKeyChord = chord
    }
    /// Releases the status item, display link, panel, monitors and callbacks.
    public func invalidate() {
        setHotKey(nil)
        panel?.invalidate(); panel = nil
        status?.invalidate(); status = nil
        onPanelRefocus = nil
        isOpeningPanel = false
        isVisible = false
    }
    isolated deinit { invalidate() }
}
