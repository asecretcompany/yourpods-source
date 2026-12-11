import Foundation

/// The state of one seek slider: a drag that seeks once when it ends, and a keyboard or VoiceOver
/// increment that seeks at once.
///
/// A `Slider` reports a drag as `onEditingChanged(true)`, a stream of value changes, then
/// `onEditingChanged(false)`. The full player committed the seek only at the end, which is right
/// for a drag. A keyboard arrow or a VoiceOver increment on a macOS slider changes the value with no
/// editing session, so waiting for an end that never came left the position frozen. When no drag is
/// in progress a changed value is therefore a step and seeks now. The unit is the slider's own:
/// seconds for the full player, a 0...1 fraction for the detail sheet.
struct SeekScrubber: Equatable {
    /// What the view does after an event.
    enum Effect: Equatable {
        case none
        case seek(Double)
    }

    /// True between `editingChanged(true, …)` and `editingChanged(false, …)`.
    private(set) var isEditing = false
    private var value: Double = 0
    private var moved = false

    /// A drag began (`true`) or ended (`false`). An end commits only if the value moved.
    mutating func editingChanged(_ editing: Bool, current: Double) -> Effect {
        if editing {
            isEditing = true
            value = current
            moved = false
            return .none
        }
        guard isEditing else { return .none }
        isEditing = false
        return moved ? .seek(value) : .none
    }

    /// The slider's value changed. During a drag it is held; otherwise this is a keyboard or
    /// VoiceOver step and seeks immediately.
    mutating func valueChanged(_ newValue: Double) -> Effect {
        guard isEditing else { return .seek(newValue) }
        value = newValue
        moved = true
        return .none
    }

    /// The held drag position, or playback when no drag is in progress.
    func displayed(current: Double) -> Double { isEditing ? value : current }
}
