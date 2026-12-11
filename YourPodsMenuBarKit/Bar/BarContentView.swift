import AppKit
import os

/// The status item's content, drawn by hand.
///
/// AppKit rather than SwiftUI for two verified reasons: `MenuBarExtra` cannot be
/// closed programmatically, which makes a hotkey-toggled panel unimplementable; and
/// SwiftUI animation hosted in a status item stutters on macOS 26 when the app has a
/// `ScrollView` or `List` anywhere in it — and our panel *is* a queue list.
///
/// So: no `TimelineView`, no SwiftUI, no second timer. One clock, one `draw(_:)`.
final class BarContentView: NSView {
    let animationEnabled: Bool
    init(frame: NSRect = .zero, animationEnabled: Bool = true) {
        self.animationEnabled = animationEnabled
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) {
        animationEnabled = true
        super.init(coder: coder)
    }


    var state = BarState() {
        didSet {
            guard state != oldValue else { return }
            // "3 times" is counted from each play, each pause and each new episode
            // — the three moments someone actually looks up at the bar.
            // Switching an animation on in Settings is a fresh reading too, or a title that had
            // already rested would keep it still until the next play, pause or hover.
            let (settings, old) = (state.settings, oldValue.settings)
            if state.isPlaying != oldValue.isPlaying || state.title != oldValue.title
                || settings.titleScrollExtent != old.titleScrollExtent
                || settings.titleMode != old.titleMode || settings.showChomper != old.showChomper
                || settings.showVisualizer != old.showVisualizer
                || settings.visualizerMotion != old.visualizerMotion {
                restartAnimation()
            }
            switch BarRefresh.after(oldValue, state) {
            case .none:
                break
            case .redraw:
                timeText = BarTimeLabel.text(state)
                requestRedraw()
            case .relayout:
                relayout()
            }
        }
    }
    var isPanelOpen = false { didSet { if isPanelOpen != oldValue { relayout() } } }

    /// Set by the tracking area. The `hover` mode is nothing but this.
    var isHovered = false {
        didSet {
            guard isHovered != oldValue else { return }
            // Coming under the pointer is a fresh reading, not a resumed one.
            if isHovered { restartAnimation() }
            updateClock()
            requestRedraw()
        }
    }

    /// Display wake and session unlock are independent: neither event can clear the
    /// other condition. A status item that cannot be seen has no reason to redraw.
    private var isDisplayAwake = true
    private var isSessionUnlocked = true
    private var isAnimationVisible: Bool { isDisplayAwake && isSessionUnlocked }

    /// Set by the controller so the view can ask for a new intrinsic width.
    var onWidthChange: ((Double) -> Void)? { didSet { reportedWidth = nil } }
    /// The width last handed to `onWidthChange`, so an unchanged width is not pushed to the
    /// status item (every item to its left would be re-laid out for nothing).
    private var reportedWidth: Double?

    private var clock: BarClock?
    private var elapsed: CFTimeInterval = 0
    /// Latched once a `.passes` title has spent its passes (`BarAnimation.marqueeSettled`).
    private var marqueeSettled = false

    /// Everything from here to `timeText` is a property of the *layout*, not of the
    /// frame: none of it changes as the marquee scrolls. It is recomputed in
    /// `relayout()` and only read by `draw(_:)`, which the clock calls 30 times a second
    /// and which must therefore do as close to nothing as it can.
    ///
    /// This is not a micro-optimisation. Measured 2026-08-31 on a 144 Hz display, a
    /// scrolling title held the app at ~62% CPU with nothing playing, and `sample` put
    /// 52% of the main thread inside `draw(_:)` — rebuilding these same values, frame
    /// after frame, from inputs that had not moved.
    private var clampedSettings = AppSettings().clamped
    private var titleFont: NSFont = .menuBarFont(ofSize: 0)
    private var timeFont: NSFont = .menuBarFont(ofSize: 0)
    private var naturalTitleWidth: Double = 0
    private var timeText = ""
    /// The room reserved for the time readout (`BarTimeLabel.slot`), not the width of the
    /// text on show: the item stays one width as the digits change.
    private var timeSlotWidth: Double = 0
    private var visualizerActive = false
    private var layout = BarLayout(.init(
        maxWidgetWidth: AppSettings.defaultMaxWidth, titleMode: .hidden, chomperActive: false, glyphWidth: 16,
        chomperSize: 18, visualizerActive: false, visualizerWidth: 0, timeWidth: 0,
        naturalLabelWidth: 0))

    override var isFlipped: Bool { false }
    override var intrinsicContentSize: NSSize {
        NSSize(width: layout.totalWidth, height: NSView.noIntrinsicMetric)
    }

    func invalidate() {
        clock?.stop()
        clock = nil
        for token in screenObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
            DistributedNotificationCenter.default().removeObserver(token)
        }
        screenObservers.removeAll()
    }

    // MARK: - Metrics

    /// The menu bar is 30.0 pt on macOS 26. `NSStatusBar.system.thickness` still
    /// reports 22.0 and must not be used as the bar height.
    static let menuBarHeight: Double = 30
    /// SF Symbols render at 12×13 and look undersized beside system items without an
    /// explicit configuration.
    private static let symbolPointSize: Double = 15

    // MARK: - Lifecycle

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if animationEnabled, NSClassFromString("XCTestCase") == nil, clock == nil {
            clock = BarClock(view: self) { [weak self] t in
                guard let self else { return }
                observeElapsed(t)
                // A stint runs out mid-tick, and `relayout()` only runs when the *state*
                // changes — settling is a change in nothing but the time, so the clock
                // has to be asked again from here or it would never stop.
                if !marqueeIsMoving || !visualizerIsMoving { updateClock() }
                requestRedraw()
            }
            observeScreenSleep()
        }
        relayout()
    }

    /// Whether the label is actually travelling right now — the marquee's own condition,
    /// with no opinion about whether the view has a window. `shouldRunClock` adds that.
    var isMarqueeMovingForTesting: Bool { marqueeIsMoving }
    private var marqueeIsMoving: Bool {
        guard layout.needsScroll, !isPanelOpen, isAnimationVisible else { return false }
        return BarAnimation.marqueeHasMoreToShow(
            extent: clampedSettings.titleScrollExtent,
            passesCompleted: marqueePassesCompleted,
            isHovered: isHovered, settled: marqueeSettled)
    }

    private var marqueePassesCompleted: Double {
        BarAnimation.marqueePassesCompleted(
            elapsed: elapsed, clipWidth: layout.labelWidth,
            labelWidth: naturalTitleWidth,
            pointsPerSecond: clampedSettings.titleScrollSpeed)
    }

    /// The one way the clock's time reaches the view, so the verdict that the title has
    /// rested is taken from the clip width the passes were actually counted against.
    private func observeElapsed(_ time: CFTimeInterval) {
        elapsed = time
        latchMarqueeRest()
    }

    private func latchMarqueeRest() {
        guard layout.needsScroll else { return }
        marqueeSettled = BarAnimation.marqueeSettled(
            extent: clampedSettings.titleScrollExtent,
            passesCompleted: marqueePassesCompleted, wasSettled: marqueeSettled)
    }

    /// Whether the cluster is still wobbling. Same shape as `marqueeIsMoving`, and it
    /// reads the same shared `elapsed`, so the two can never disagree about when the
    /// last change was.
    var isVisualizerMovingForTesting: Bool { visualizerIsMoving }
    private var visualizerIsMoving: Bool {
        guard visualizerActive, state.isPlaying, isAnimationVisible else { return false }
        return BarAnimation.visualizerKeepsMoving(
            motion: clampedSettings.visualizerMotion,
            secondsSinceRestart: elapsed,
            isHovered: isHovered)
    }

    /// One place decides whether the clock runs, because three now ask: a layout change,
    /// a tick that spends the last pass, and the pointer arriving or leaving.
    private func updateClock() {
        clock?.setRunning(shouldRunClock(isWindowVisible: window != nil && !(window?.isMiniaturized ?? true)))
    }

    func shouldRunClock(isWindowVisible: Bool) -> Bool {
        guard animationEnabled else { return false }
        return BarAnimation.shouldRunClock(
            titleNeedsScroll: layout.needsScroll,
            visualizerActive: visualizerActive,
            isPlaying: state.isPlaying,
            isOnScreen: isWindowVisible && isAnimationVisible,
            isPanelOpen: isPanelOpen,
            marqueeHasMoreToShow: marqueeIsMoving,
            visualizerKeepsMoving: visualizerIsMoving)
    }

    nonisolated enum VisibilityEvent: Sendable {
        case displaySleep, displayWake, sessionLock, sessionUnlock
    }

    func receiveVisibility(_ event: VisibilityEvent) {
        let wasVisible = isAnimationVisible
        switch event {
        case .displaySleep: isDisplayAwake = false
        case .displayWake: isDisplayAwake = true
        case .sessionLock: isSessionUnlocked = false
        case .sessionUnlock: isSessionUnlocked = true
        }
        guard isAnimationVisible != wasVisible else { return }
        if isAnimationVisible { restartAnimation() }
        updateClock()
    }

    /// Reads the title from the top again and sets the cluster going. One call, because
    /// there is one clock: both count from the moment it restarted.
    private func restartAnimation() {
        elapsed = 0
        marqueeSettled = false
        clock?.restart()
    }

    var marqueePassDurationForTesting: Double {
        BarAnimation.marqueeDuration(clipWidth: layout.labelWidth,
                                     labelWidth: naturalTitleWidth,
                                     pointsPerSecond: clampedSettings.titleScrollSpeed)
    }
    var marqueeOffsetForTesting: Double { marqueeOffset }
    var chomperChewsForTesting: Bool {
        BarAnimation.chomperChews(titleNeedsScroll: marqueeIsMoving,
                                  isPlaying: state.isPlaying, isPanelOpen: isPanelOpen)
    }

    /// Zero while the title is parked, which shows it from its beginning — the same
    /// place a `.static` title sits, so resting looks deliberate rather than stalled.
    private var marqueeOffset: Double {
        guard marqueeIsMoving else { return 0 }
        return BarAnimation.marqueeOffset(
            elapsed: elapsed, clipWidth: layout.labelWidth, labelWidth: naturalTitleWidth,
            pointsPerSecond: clampedSettings.titleScrollSpeed)
    }

    private var screenObservers: [NSObjectProtocol] = []

    /// A locked Mac on someone's desk was scrolling a title nobody could see. The lock
    /// notification is distributed rather than a workspace one, and both are needed:
    /// locking does not sleep the display, and sleeping does not lock.
    private func observeScreenSleep() {
        guard screenObservers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()

        func watch(_ center: NotificationCenter, _ name: Notification.Name, event: VisibilityEvent) {
            screenObservers.append(center.addObserver(forName: name, object: nil,
                                                      queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.receiveVisibility(event) }
            })
        }
        func watchDistributed(_ name: String, event: VisibilityEvent) {
            screenObservers.append(distributed.addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.receiveVisibility(event) }
            })
        }

        watch(workspace, NSWorkspace.screensDidSleepNotification, event: .displaySleep)
        watch(workspace, NSWorkspace.screensDidWakeNotification, event: .displayWake)
        watchDistributed("com.apple.screenIsLocked", event: .sessionLock)
        watchDistributed("com.apple.screenIsUnlocked", event: .sessionUnlock)
    }

    /// `isolated deinit` (Swift 6.2) for the same reason `BarClock` needs one: the
    /// tokens are main-actor state and a nonisolated deinit may not read them.
    isolated deinit {
        for token in screenObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
            DistributedNotificationCenter.default().removeObserver(token)
        }
    }

    /// The `hover` mode needs to know where the pointer is, and `.activeAlways` because
    /// a menu bar item is hovered precisely when this app is *not* the frontmost one.
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .activeAlways,
                                            .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    private func relayout() {
        // Before the layout (and with it the clip width) moves: a title that has rested
        // by the old measure is rested, whatever the new one would say.
        latchMarqueeRest()
        clampedSettings = state.settings.clamped
        let s = clampedSettings

        // `ofSize: 0` is not a placeholder — it is how `NSFont.menuBarFont` asks for the
        // system's own menu bar size, which is exactly what `titleFontSize == 0` means in
        // the settings. So the setting feeds straight through.
        titleFont = .menuBarFont(ofSize: s.titleFontSize)
        // Monospaced digits: every digit is one width, so the readout does not breathe.
        timeFont = .monospacedDigitSystemFont(ofSize: max(9, titleFont.pointSize - 3), weight: .regular)

        let glyphWidth = glyphSize().width
        let chomperSize = (titleFont.pointSize * 1.5).rounded()
        timeText = BarTimeLabel.text(state)
        timeSlotWidth = measure(BarTimeLabel.slot(state), font: timeFont)
        naturalTitleWidth = measure(state.title, font: titleFont)
        titleMeasureCountForTesting += 1
        // Drawn whenever an episode is loaded, so the item does not change width on
        // pause; the bars simply settle to their resting line.
        visualizerActive = s.showVisualizer && state.status.hasEpisode

        layout = BarLayout(.init(
            maxWidgetWidth: s.maxWidth,
            titleMode: s.titleMode,
            chomperActive: s.showChomper,
            glyphWidth: glyphWidth,
            chomperSize: chomperSize,
            visualizerActive: visualizerActive,
            visualizerWidth: BarLayout.visualizerWidth(count: s.visualizerBars,
                                                      barWidth: s.visualizerBarThickness),
            timeWidth: timeText.isEmpty ? 0 : timeSlotWidth,
            naturalLabelWidth: naturalTitleWidth))

        updateClock()

        if reportedWidth != layout.totalWidth {
            reportedWidth = layout.totalWidth
            invalidateIntrinsicContentSize()
            onWidthChange?(layout.totalWidth)
        }
        requestRedraw()
    }

    /// How often the bar has asked to be drawn again. A playback tick that moves nothing
    /// visible must not move this.
    private(set) var redrawCountForTesting = 0
    private func requestRedraw() {
        redrawCountForTesting += 1
        needsDisplay = true
    }

    /// How often the title has been laid out. The clock must never move this.
    private(set) var titleMeasureCountForTesting = 0

    /// A test host has no display link, so a test drives the one value the clock feeds.
    func advanceForTesting(elapsed: CFTimeInterval) {
        observeElapsed(elapsed)
        requestRedraw()
    }

    /// `CTLine` by way of `NSAttributedString`, not a port of Qt's `TextMetrics`.
    private func measure(_ text: String, font: NSFont) -> Double {
        guard !text.isEmpty else { return 0 }
        return NSAttributedString(string: text, attributes: [.font: font]).size().width
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        let s = clampedSettings
        // Inside a status item button the effective appearance is vibrant dark/light,
        // which is exactly why template art and `labelColor` tint themselves correctly
        // and a fixed colour would not.
        let tint = state.status.appearsDisabled
            ? NSColor.labelColor.withAlphaComponent(0.45)
            : NSColor.labelColor

        var x = BarLayout.outerPadding / 2
        let mid = bounds.midY

        // Transport: the chomper ring replaces the plain glyph, never joins it.
        if s.showChomper {
            let size = (titleFont.pointSize * 1.5).rounded()
            let rect = NSRect(x: x, y: mid - size / 2, width: size, height: size)
            drawChomper(in: rect, tint: tint)
            x += size + BarLayout.gap
        } else {
            let size = glyphSize()
            let rect = NSRect(x: x, y: mid - size.height / 2,
                              width: size.width, height: size.height)
            drawGlyph(in: rect, tint: tint)
            x += size.width + BarLayout.gap
        }

        if s.showVisualizer && state.status.hasEpisode && s.visualizerPosition == .left {
            x = drawVisualizer(at: x, tint: tint)
        }

        if !timeText.isEmpty && s.timePosition == .left {
            drawText(timeText, font: timeFont, at: x, color: tint.withAlphaComponent(0.75))
            x += timeSlotWidth + BarLayout.gap
        }

        if layout.showsLabel {
            drawTitle(at: x, tint: tint)
            x += layout.labelWidth + BarLayout.gap
        }

        if !timeText.isEmpty && s.timePosition == .right {
            drawText(timeText, font: timeFont, at: x, color: tint.withAlphaComponent(0.75))
            x += timeSlotWidth + BarLayout.gap
        }

        if s.showVisualizer && state.status.hasEpisode && s.visualizerPosition == .right {
            _ = drawVisualizer(at: x, tint: tint)
        }
    }

    /// Kept, for the same reason `BrandMark.template` is loaded once:
    /// `NSImage(systemSymbolName:)` plus a `SymbolConfiguration` is real work, and both
    /// `glyphSize()` and the glyph cache ask for it.
    private var symbolCache: (name: String, image: NSImage)?

    private func symbolImage() -> NSImage? {
        guard let name = state.status.symbolName else { return nil }
        if let symbolCache, symbolCache.name == name { return symbolCache.image }
        let config = NSImage.SymbolConfiguration(pointSize: Self.symbolPointSize,
                                                 weight: .regular)
        guard let base = NSImage(systemSymbolName: name,
                                 accessibilityDescription: state.status.accessibilityDescription)
        else { return nil }
        let image = base.withSymbolConfiguration(config) ?? base
        image.isTemplate = true
        symbolCache = (name, image)
        return image
    }

    /// The brand mark is squarer and a shade taller than an SF Symbol at the same
    /// nominal size, and its badge overhangs, so the two are measured separately.
    private func glyphSize() -> NSSize {
        if state.status.usesBrandMark {
            let height = BrandMark.preferredHeight
            return NSSize(width: BrandMark.width(forHeight: height,
                                                 badge: state.status.badge),
                          height: height)
        }
        guard let image = symbolImage() else { return NSSize(width: 16, height: 16) }
        return image.size
    }

    /// One place where the glyph is put on screen, because there are two of them —
    /// the standalone glyph and the one riding inside the chomper ring — and they were
    /// drawn differently once already.
    ///
    /// Rendered once and replayed. `BarInk.drawTinted` composites through a CoreGraphics
    /// transparency layer, which measured 2026-08-31 was **74% of the cost of a frame**
    /// — and it spent that producing the same few pixels every time, because nothing it
    /// depends on changes while the marquee scrolls. Only the ring around it moves.
    private func drawGlyph(in rect: NSRect, tint: NSColor) {
        guard let image = renderedGlyph(size: rect.size, tint: tint) else { return }
        image.draw(in: rect)
    }

    /// Everything the glyph's pixels depend on. Appearance is in here because
    /// `labelColor` is a different colour in each one, and alpha because a disabled bar
    /// dims the whole mark.
    private struct GlyphKey: Hashable {
        var symbol: String?
        var brandMark: Bool
        var badge: BrandMark.Badge
        var size: NSSize
        var alpha: Double
        var appearance: String
    }

    /// Keyed rather than a single slot, and this is not defensiveness: a second menu bar
    /// renders the item under *its* appearance, so AppKit alternates between two keys and
    /// one slot misses on every frame — measured 2026-08-31, 40 re-tints in 40 frames.
    /// The set of live keys is tiny and bounded (an appearance and an alpha), so it is
    /// cleared wholesale rather than aged.
    private var glyphCache: [GlyphKey: NSImage] = [:]

    /// How often the glyph has actually been rasterised. A marquee that drives this up
    /// once per frame is the regression this cache exists to prevent.
    private(set) var glyphRenderCountForTesting = 0

    private func renderedGlyph(size: NSSize, tint: NSColor) -> NSImage? {
        let key = GlyphKey(symbol: state.status.symbolName,
                           brandMark: state.status.usesBrandMark,
                           badge: state.status.badge,
                           size: size,
                           alpha: tint.alphaComponent,
                           appearance: effectiveAppearance.name.rawValue)
        if let cached = glyphCache[key] { return cached }

        let scale = window?.backingScaleFactor ?? 2
        let wide = Int((size.width * scale).rounded())
        let high = Int((size.height * scale).rounded())
        guard wide > 0, high > 0,
              let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: wide, pixelsHigh: high,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        // Sized **before** the context is made, never after. `NSGraphicsContext(
        // bitmapImageRep:)` fixes its CTM from the rep's size at the moment it is
        // created, and a rep built with `bitmapDataPlanes: nil` starts out sized in
        // *pixels* — so a context made first draws one unit to one pixel, and artwork
        // laid out in points lands at 1/scale size in the bottom-left corner of the box.
        // Measured 2026-08-31: a 20 pt glyph box covered 400 of its 1600 pixels, which
        // in the menu bar was a half-size icon sagging towards the bottom of the bar.
        rep.size = size
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }

        // `labelColor` resolves against the *current* appearance and an offscreen bitmap
        // has none of its own, so the view's is made current for the duration. Without
        // this the glyph would be tinted for plain Aqua and come out dark on a dark menu
        // bar — which is precisely the bug `BarTintTests` pins down.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            drawGlyphDirectly(in: NSRect(origin: .zero, size: size), tint: tint)
            NSGraphicsContext.restoreGraphicsState()
        }

        let image = NSImage(size: size)
        image.addRepresentation(rep)
        // A status glyph that changed size or symbol leaves its old renditions behind,
        // and nothing else ever grows this.
        if glyphCache.count >= 8 { glyphCache.removeAll(keepingCapacity: true) }
        glyphCache[key] = image
        glyphRenderCountForTesting += 1
        return image
    }

    private func drawGlyphDirectly(in rect: NSRect, tint: NSColor) {
        if state.status.usesBrandMark {
            // Attention uses the undimmed brand mark and a separately tinted badge.
            // Dimming the only prompt on screen is the opposite of what it is for.
            let square = NSRect(x: rect.minX, y: rect.minY,
                                width: rect.height, height: rect.height)
            BrandMark.draw(in: square, tint: tint, badge: state.status.badge,
                           badgeTint: NSColor.labelColor)
            return
        }
        guard let image = symbolImage() else { return }
        BarInk.drawTinted(image, in: rect, tint: tint)
    }

    @discardableResult
    private func drawText(_ text: String, font: NSFont, at x: Double, color: NSColor) -> Double {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let string = NSAttributedString(string: text, attributes: attrs)
        let size = string.size()
        string.draw(at: NSPoint(x: x, y: bounds.midY - size.height / 2))
        return x + size.width
    }

    /// The title is clipped and the *label* moves under the clip, rather than the text
    /// being re-laid out every frame.
    private func drawTitle(at x: Double, tint: NSColor) {
        let clip = NSRect(x: x, y: 0, width: layout.labelWidth, height: bounds.height)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: clip).setClip()

        drawText(state.title, font: titleFont, at: x + marqueeOffset, color: tint)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A stroked ring with a mouth, deliberately not a filled disc: a solid circle with
    /// a wedge cut out of it is a well-known character's silhouette, and the shape is
    /// what makes that recognisable, not the colour. A ring reads as a transport button
    /// that happens to chew, and its open middle leaves the transport glyph legible.
    private func drawChomper(in rect: NSRect, tint: NSColor) {
        let stroke = max(1.25, rect.width / 8)
        // Fed the marquee's own condition, not just `needsScroll`, so a parked title can
        // never leave the jaw chewing beside it.
        let chews = BarAnimation.chomperChews(titleNeedsScroll: marqueeIsMoving,
                                              isPlaying: state.isPlaying,
                                              isPanelOpen: isPanelOpen)
        let natural = naturalTitleWidth
        let offset = chews ? marqueeOffset : 0
        let advance = BarAnimation.chompAdvance(clipWidth: layout.labelWidth, offset: offset)
        // The bar font is proportional here rather than monospaced, so the average
        // advance is the measured width over the glyph count.
        let perChar = natural / Double(max(1, state.title.count))
        let mouth = chews
            ? Model.chompAngle(advancePx: advance, pxPerChar: perChar, maxAngle: 60)
            : 0

        // Angle 0 is 3 o'clock, so the gap faces the title arriving from the right.
        let path = NSBezierPath()
        path.appendArc(withCenter: NSPoint(x: rect.midX, y: rect.midY),
                       radius: (rect.width - stroke) / 2,
                       startAngle: mouth / 2,
                       endAngle: 360 - mouth / 2)
        path.lineWidth = stroke
        path.lineCapStyle = .round
        tint.setStroke()
        path.stroke()

        // The transport icon rides inside the ring, so the control stays obvious.
        let side = max(7, (rect.width * 0.7).rounded())
        let inner = NSRect(x: rect.midX - side / 2, y: rect.midY - side / 2,
                           width: side, height: side)
        drawGlyph(in: inner, tint: tint)
    }

    private func drawVisualizer(at x: Double, tint: NSColor) -> Double {
        let s = clampedSettings
        // Playback state, not an audio level: a streamed episode can never provide one
        // (see `BarAnimation.activityLevel`). The motion comes from the clock.
        // Settling lands on the same static line a paused cluster shows, rather than
        // freezing mid-wobble — one resting shape, reached two ways.
        let moving = visualizerIsMoving
        let heights = Model.visualizerBars(
            level: BarAnimation.activityLevel(isPlaying: state.isPlaying && moving),
            count: s.visualizerBars, tick: moving ? elapsed : 0)
        let barWidth = s.visualizerBarThickness
        let maxHeight = titleFont.pointSize
        tint.setFill()
        var cursor = x
        for h in heights {
            let height = max(1, h * maxHeight)
            NSBezierPath(roundedRect: NSRect(x: cursor, y: bounds.midY - height / 2,
                                             width: barWidth, height: height),
                         xRadius: barWidth / 2, yRadius: barWidth / 2).fill()
            cursor += barWidth + BarLayout.visualizerBarGap
        }
        return x + BarLayout.visualizerWidth(count: s.visualizerBars,
                                             barWidth: barWidth) + BarLayout.gap
    }

    // MARK: - Appearance

    /// The bar follows **menu bar vibrancy**, not the app's Light/Dark preference, and
    /// it must never pin an appearance of its own. Every colour is resolved inside
    /// `draw(_:)` against the current appearance, so following an auto switch is
    /// entirely a matter of redrawing when AppKit says the appearance changed.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: - Accessibility

    // NSStatusBarButton owns the unique status label and press action.
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { state.status.accessibilityDescription }
    override func accessibilityValue() -> Any? { state.title.isEmpty ? nil : state.title }
}
