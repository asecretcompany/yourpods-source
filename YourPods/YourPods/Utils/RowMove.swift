import Foundation

enum RowMove {
    enum Direction: Equatable, CaseIterable { case up, down }

    /// The `(from, to)` pair that moves the row at `index` one place, or nil at the end of the list
    /// (or for an index that isn't in it).
    static func arguments(at index: Int, _ direction: Direction, count: Int) -> (from: IndexSet, to: Int)? {
        guard index >= 0, index < count else { return nil }
        switch direction {
        case .up:
            return index > 0 ? (IndexSet(integer: index), index - 1) : nil
        case .down:
            return index < count - 1 ? (IndexSet(integer: index), index + 2) : nil
        }
    }

    /// The directions the row at `index` can move in.
    static func available(at index: Int, count: Int) -> [Direction] {
        Direction.allCases.filter { arguments(at: index, $0, count: count) != nil }
    }
}
