import Foundation

/// Formatting and signed offsets for intervals injected by the app.
nonisolated public enum SkipInterval {

    public enum Direction: Sendable {
        case forward, backward
    }

    public static let defaultForwardSeconds = 30
    public static let defaultBackwardSeconds = 15

    private static let numbered: Set<Int> = [5, 10, 15, 30, 45, 60, 75, 90]

    /// Computes symbolName from presentation values.
    public static func symbolName(_ seconds: Int, _ direction: Direction) -> String {
        let base = direction == .forward ? "goforward" : "gobackward"
        return numbered.contains(seconds) ? "\(base).\(seconds)" : base
    }

    /// Computes label from presentation values.
    public static func label(_ seconds: Int, _ direction: Direction) -> String {
        let singular = seconds == 1 || seconds == -1
        let key: String
        switch (direction, singular) {
        case (.forward, true): key = "Skip forward %lld second"
        case (.forward, false): key = "Skip forward %lld seconds"
        case (.backward, true): key = "Skip back %lld second"
        case (.backward, false): key = "Skip back %lld seconds"
        }
        return KitLocalization.format(key, Int64(seconds))
    }

    /// Computes offset from presentation values.
    public static func offset(_ seconds: Int, _ direction: Direction) -> Double {
        direction == .forward ? Double(seconds) : -Double(seconds)
    }
}
