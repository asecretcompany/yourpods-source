import Foundation

/// Local bar appearance values. The app owns persistence and playback preferences.
nonisolated public enum TimeDisplay: String, Sendable, CaseIterable {
    case none = "None"
    case elapsed = "Elapsed"
    case remaining = "Remaining"
    case total = "Elapsed and total"

    /// Unreadable modes disable the time readout.
    public init(setting: String?) {
        let s = (setting ?? "").lowercased()
        if s.contains("remain") { self = .remaining }
        else if s.contains("total") { self = .total }
        else if s == "elapsed" { self = .elapsed }
        else { self = .none }
    }

    public var displayName: String { KitLocalization.text(rawValue) }
}

nonisolated public enum BarEdge: String, Sendable, CaseIterable {
    case left = "Left"
    case right = "Right"

    /// Parses the stored side; unknown values fall back to the right.
    public init(setting: String?) {
        self = (setting ?? "").lowercased() == "left" ? .left : .right
    }

    public var displayName: String { KitLocalization.text(rawValue) }
}

nonisolated public enum BarPreset: String, Sendable, CaseIterable {
    case minimal, title, everything

    public var displayName: String {
        switch self {
        case .minimal: KitLocalization.text("Minimal")
        case .title: KitLocalization.text("Title")
        case .everything: KitLocalization.text("Everything")
        }
    }

    public var summary: String {
        switch self {
        case .minimal: KitLocalization.text("Glyph only")
        case .title: KitLocalization.text("Glyph and scrolling title")
        case .everything: KitLocalization.text("Glyph, title, time, chomper and visualizer")
        }
    }
}

nonisolated public struct AppSettings: Sendable, Equatable {
    /// Creates local menu-bar appearance values; the app owns their persistence.
    public init(titleMode: TitleMode = .scroll, titleScrollExtent: TitleScrollExtent = .always,
                titleScrollSpeed: Double = AppSettings.defaultScrollSpeed, titleFontSize: Double = 0,
                maxWidth: Double = AppSettings.defaultMaxWidth,
                timeDisplay: TimeDisplay = .none, timePosition: BarEdge = .right,
                visualizerPosition: BarEdge = .right, showChomper: Bool = false,
                showVisualizer: Bool = false, visualizerMotion: VisualizerMotion = .brief,
                visualizerBars: Int = 9, visualizerBarThickness: Double = 2,
                hotKeyChord: HotKeyChord = .default, launchAtLogin: Bool = false) {
        self.titleMode = titleMode
        self.titleScrollExtent = titleScrollExtent
        self.titleScrollSpeed = titleScrollSpeed
        self.titleFontSize = titleFontSize
        self.maxWidth = maxWidth
        self.timeDisplay = timeDisplay
        self.timePosition = timePosition
        self.visualizerPosition = visualizerPosition
        self.showChomper = showChomper
        self.showVisualizer = showVisualizer
        self.visualizerMotion = visualizerMotion
        self.visualizerBars = visualizerBars
        self.visualizerBarThickness = visualizerBarThickness
        self.hotKeyChord = hotKeyChord
        self.launchAtLogin = launchAtLogin
    }

    /// The bar starts as a scrolling title at 25 points a second in at most
    /// 160 points (it was glyph only, at 30 and 180).
    public static let defaultScrollSpeed: Double = 25
    public static let defaultMaxWidth: Double = 160

    public var titleMode: TitleMode = .scroll
    public var titleScrollExtent: TitleScrollExtent = .always
    public var titleScrollSpeed: Double = Self.defaultScrollSpeed
    public var titleFontSize: Double = 0

    public var maxWidth: Double = Self.defaultMaxWidth

    public var timeDisplay: TimeDisplay = .none
    public var timePosition: BarEdge = .right
    public var visualizerPosition: BarEdge = .right
    public var showChomper = false
    public var showVisualizer = false
    public var visualizerMotion: VisualizerMotion = .brief
    public var visualizerBars = 9
    public var visualizerBarThickness: Double = 2
    public var hotKeyChord: HotKeyChord
    public var launchAtLogin: Bool

    public var clamped: AppSettings {
        var s = self
        s.titleScrollSpeed = Self.clamp(titleScrollSpeed, 5, 200, default: Self.defaultScrollSpeed)
        s.titleFontSize = titleFontSize.isFinite && titleFontSize > 0
            ? Self.clamp(titleFontSize, 9, 18, default: 0)
            : 0
        s.maxWidth = Self.clamp(maxWidth, 80, 480, default: Self.defaultMaxWidth)
        s.visualizerBars = BarLayout.visualizerBarCount(visualizerBars)
        s.visualizerBarThickness = Self.clamp(visualizerBarThickness, 2, 6, default: 2)
        return s
    }

    private static func clamp(_ value: Double, _ low: Double, _ high: Double,
                              default fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, low), high)
    }

    /// Applies a presentation preset while preserving other appearance values.
    public func applying(_ preset: BarPreset) -> AppSettings {
        var s = self
        switch preset {
        case .minimal:
            (s.titleMode, s.timeDisplay) = (.hidden, .none)
            (s.showChomper, s.showVisualizer) = (false, false)
        case .title:
            (s.titleMode, s.timeDisplay) = (.scroll, .none)
            (s.showChomper, s.showVisualizer) = (false, false)
        case .everything:
            (s.titleMode, s.timeDisplay) = (.scroll, .elapsed)
            (s.showChomper, s.showVisualizer) = (true, true)
        }
        return s
    }

    public var preset: BarPreset? {
        BarPreset.allCases.first { preset in
            let p = applying(preset)
            return p.titleMode == titleMode
                && p.timeDisplay == timeDisplay
                && p.showChomper == showChomper
                && p.showVisualizer == showVisualizer
        }
    }
}
