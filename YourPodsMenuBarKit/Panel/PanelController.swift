import AppKit
import SwiftUI
import os

/// Owns only presentation, monitors and geometry; all actions belong to its injected model.
@MainActor final class PanelController {
    private static let logger = Logger(subsystem: "com.yourpods", category: "menu-bar")
    /// Internal window operations keep hosted characterization read-only. The native
    /// path still refuses presentation under XCTest before creating any window.
    struct PresentationDriver {
        var permitsPresentation: () -> Bool
        var isVisible: (PanelWindow) -> Bool
        var present: (PanelWindow) -> Void
        var dismiss: (PanelWindow) -> Void
        var installsMonitors: Bool

        static let native = PresentationDriver(
            permitsPresentation: { NSClassFromString("XCTestCase") == nil },
            isVisible: { $0.isVisible },
            present: { $0.orderFrontRegardless(); $0.makeKey() },
            dismiss: { $0.orderOut(nil) }, installsMonitors: true)
    }

    private let presentation: PresentationDriver
    let model: PanelModel
    private(set) var window: PanelWindow?
    private var lastAnchor: CGRect?
    private var isFitting = false
    private var isShowing = false
    private var isClosing = false
    private var mouseMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    var statusAnchor: (() -> CGRect?)?
    var onOpenChange: ((Bool) -> Void)?
    var appearance: NSAppearance? { didSet { window?.appearance = appearance } }
    var isOpen: Bool { window.map(presentation.isVisible) ?? false }
    var isKey: Bool { window?.isKeyWindow == true }

    init(model: PanelModel, presentation: PresentationDriver = .native) {
        self.presentation = presentation
        self.model = model
        model.onContentChange = { [weak self] in
            guard self?.isOpen == true else { return }
            Task { @MainActor [weak self] in self?.fitToContent() }
        }
    }

    static func keyAction(keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags,
                          isKey: Bool) -> PanelKey? {
        guard isKey, modifiers.intersection([.command, .control, .option]).isEmpty else { return nil }
        return PanelKey.from(keyCode: keyCode, characters: characters)
    }

    static func shouldDismissForClick(insidePanel: Bool, insideStatusItem: Bool) -> Bool {
        !insidePanel && !insideStatusItem
    }

    static func isStatusClick(eventType: NSEvent.EventType?, insideStatusItem: Bool) -> Bool {
        guard insideStatusItem, let eventType else { return false }
        return [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp].contains(eventType)
    }

    static func shouldCloseOnFocusLoss(isOpen: Bool, isShowing: Bool,
                                      isClosing: Bool, clickingStatusItem: Bool) -> Bool {
        isOpen && !isShowing && !isClosing && !clickingStatusItem
    }
    static func routeFocusLoss(isOpen: Bool, isShowing: Bool, isClosing: Bool,
                              clickingStatusItem: Bool, close: () -> Void) {
        if shouldCloseOnFocusLoss(isOpen: isOpen, isShowing: isShowing,
            isClosing: isClosing, clickingStatusItem: clickingStatusItem) { close() }
    }

    func show(anchor: CGRect?) {
        guard presentation.permitsPresentation(), !isOpen else { return }
        isShowing = true
        defer { isShowing = false }
        let panel = window ?? makeWindow()
        window = panel
        lastAnchor = anchor
        model.prepareForDisplay()
        fitToContent()
        position(panel, anchor: anchor)
        presentation.present(panel)
        installMonitors()
        onOpenChange?(true)
        Self.logger.info("⟦menu-panel⟧ open key=\(panel.isKeyWindow) appActive=\(NSApp.isActive)")
    }

    func close() {
        guard let window, isOpen else { return }
        guard !isClosing else { return }
        isClosing = true
        defer { isClosing = false }
        presentation.dismiss(window)
        teardownMonitors()
        model.prepareForDisplay()
        onOpenChange?(false)
        Self.logger.info("⟦menu-panel⟧ closed")
    }

    func invalidate() {
        close()
        teardownMonitors()
        window?.onKey = nil
        window?.onResignKey = nil
        window = nil
        model.onContentChange = nil
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
    }

    isolated deinit { invalidate() }

    private func makeWindow() -> PanelWindow {
        let panel = PanelWindow()
        panel.appearance = appearance
        panel.onKey = { [weak model] key in model?.handle(key) }
        panel.onResignKey = { [weak self] in self?.didLoseFocus() }
        let hosting = NSHostingView(rootView: PanelView(model: model))
        hosting.sizingOptions = [.intrinsicContentSize]
        panel.contentView = hosting
        return panel
    }

    private func fitToContent() {
        guard !isFitting, let window, let hosting = window.contentView else { return }
        isFitting = true
        defer { isFitting = false }
        hosting.layoutSubtreeIfNeeded()
        let wanted = hosting.fittingSize
        guard wanted.width > 0, wanted.height > 0,
            abs(window.frame.width - wanted.width) > 0.5 || abs(window.frame.height - wanted.height) > 0.5 else { return }
        window.setContentSize(wanted)
        position(window, anchor: lastAnchor)
    }

    private func position(_ window: PanelWindow, anchor: CGRect?) {
        guard let origin = PanelPlacement.origin(size: window.frame.size, anchor: anchor,
            mouse: NSEvent.mouseLocation, frames: NSScreen.screens.map(\.frame),
            visibleFrames: NSScreen.screens.map(\.visibleFrame)) else { return }
        window.setFrameOrigin(origin)
    }

    private func didLoseFocus() {
        // Only a mouse event inside the actual status button gets the exclusion.
        // Leaving the pointer there must not suppress Command-backtick/key focus moves.
        let statusClick = Self.isStatusClick(eventType: NSApp.currentEvent?.type,
            insideStatusItem: statusAnchor?()?.contains(NSEvent.mouseLocation) == true)
        Self.routeFocusLoss(isOpen: isOpen, isShowing: isShowing, isClosing: isClosing,
            clickingStatusItem: statusClick, close: { close() })
    }

    private func dismissOutside() {
        guard let window, isOpen else { return }
        let point = NSEvent.mouseLocation
        let insideStatus = statusAnchor?()?.contains(point) == true
        if Self.shouldDismissForClick(insidePanel: window.frame.contains(point), insideStatusItem: insideStatus) { close() }
    }

    private func installMonitors() {
        guard presentation.installsMonitors, mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in self?.dismissOutside() }
        }
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.close() }
            })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.screenParametersDidChange() }
            })
    }

    /// A display was attached, detached or rearranged while the panel is open. The panel
    /// stays under the status item it was opened from. The anchor is read live, because the
    /// item itself may have moved with the layout change.
    func screenParametersDidChange() {
        guard let window, isOpen else { return }
        position(window, anchor: statusAnchor?() ?? lastAnchor)
    }

    private func teardownMonitors() {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
    }
}
