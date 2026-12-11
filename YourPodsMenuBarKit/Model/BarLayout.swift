import Foundation

/// The menu-bar width budget; fixed chrome leaves the remaining width to the title.
nonisolated public enum TitleMode: String, Sendable, CaseIterable {
    case scroll, `static`, hidden

    /// Parses title mode using the retained reference fallback to scrolling.
    public init(setting: String?) {
        switch (setting ?? "").lowercased() {
        case "hidden": self = .hidden
        case "static": self = .static
        default: self = .scroll
        }
    }
}

nonisolated public enum TitleScrollExtent: String, Sendable, CaseIterable {
    case passes
    case hover
    case always

    /// Unknown values rest after a few passes.
    public init(setting: String?) {
        self = TitleScrollExtent(rawValue: (setting ?? "").lowercased()) ?? .passes
    }
}

nonisolated public enum VisualizerMotion: String, Sendable, CaseIterable {
    case brief
    case hover
    case always

    /// Unknown values settle the visualizer after a short interval.
    public init(setting: String?) {
        self = VisualizerMotion(rawValue: (setting ?? "").lowercased()) ?? .brief
    }
}

nonisolated public struct BarLayout: Sendable {

    public static let gap: Double = 6
    public static let outerPadding: Double = 14
    public static let visualizerBarGap: Double = 1
    public static let minimumReadableLabel: Double = 12

    public struct Input: Sendable {
        public var maxWidgetWidth: Double
        public var titleMode: TitleMode
        public var chomperActive: Bool
        public var glyphWidth: Double
        public var chomperSize: Double
        public var visualizerActive: Bool
        public var visualizerWidth: Double
        public var timeWidth: Double
        public var naturalLabelWidth: Double
    }

    public let ceiling: Double
    public let chromeWidth: Double
    public let labelBudget: Double
    public let labelWidth: Double
    public let needsScroll: Bool

    /// Computes fixed chrome and the remaining title width without touching AppKit.
    public init(_ input: Input) {
        ceiling = max(80, input.maxWidgetWidth)

        var w: Double = 0
        var gaps: Double = 0
        if input.chomperActive { w += input.chomperSize } else { w += input.glyphWidth }
        gaps += 1
        if input.visualizerActive { w += input.visualizerWidth; gaps += 1 }
        if input.timeWidth != 0 { w += input.timeWidth; gaps += 1 }
        chromeWidth = w + gaps * Self.gap

        labelBudget = max(0, ceiling - Self.outerPadding - chromeWidth)

        if input.titleMode == .hidden {
            labelWidth = 0
            needsScroll = false
        } else {
            let width = min(input.naturalLabelWidth, labelBudget)
            labelWidth = width
            needsScroll = input.titleMode == .scroll && input.naturalLabelWidth > width
        }
    }

    public var showsLabel: Bool { labelWidth > Self.minimumReadableLabel }

    public var overflowsCeiling: Bool { totalWidth > ceiling }

    public var totalWidth: Double { chromeWidth + labelWidth + Self.outerPadding }

    /// Computes visualizerBarCount from presentation values.
    public static func visualizerBarCount(_ requested: Int) -> Int {
        min(24, max(3, requested))
    }

    /// Computes visualizerWidth from presentation values.
    public static func visualizerWidth(count: Int, barWidth: Double) -> Double {
        let n = Double(max(0, count))
        return n * barWidth + max(0, n - 1) * visualizerBarGap
    }
}
