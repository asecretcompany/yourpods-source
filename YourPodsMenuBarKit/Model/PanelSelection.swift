import Foundation

/// A read-only queue cursor: first arrow reveals it, later arrows clamp.
nonisolated public struct PanelSelection: Sendable, Equatable {
    /// Starts with no keyboard selection.
    public init() {}

    public private(set) var index = 0
    public private(set) var isActive = false

    /// Reveals or clamps the read-only queue cursor.
    public mutating func move(by delta: Int, count: Int) {
        guard count > 0 else { return }
        guard isActive else { isActive = true; return }
        index = max(0, min(count - 1, index + delta))
    }

    /// Returns the highlighted row only while it remains in the current queue.
    public func activatableIndex(count: Int) -> Int? {
        guard isActive, index < count else { return nil }
        return index
    }

    /// Clears the keyboard cursor.
    public mutating func reset() {
        index = 0
        isActive = false
    }
}
