import SwiftUI

/// What the system's Reduce Motion setting does to this app's movement. The decisions are pure so a
/// table pins them; the modifiers below read `\.accessibilityReduceMotion` and apply them, the way
/// `resolveGlassStyle` and `YourPodsGlassModifier` split the glass decision.
///
/// Movement is routed here: `MotionGuardTests` fails on a raw `.transition(.move …)` or
/// `.transition(.scale …)`, a `.symbolEffect(.pulse)` with no off switch, and an animated
/// `scrollTo`. Plain fades and small state animations (`withAnimation { flag.toggle() }`) are not
/// movement and stay as they are.
enum MotionPreference {
    /// `animation`, or nil (jump, don't animate) when Reduce Motion is on.
    static func animation(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }

    /// The transition itself, or a plain fade when Reduce Motion is on: a slide or a scale is
    /// movement, a cross-fade is not.
    static func transition(_ full: AnyTransition, reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : full
    }

    /// Whether an effect that repeats (a pulse) may run.
    static func allowsLoopingEffects(reduceMotion: Bool) -> Bool { !reduceMotion }
}

private struct MotionTransitionModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let full: AnyTransition

    func body(content: Content) -> some View {
        content.transition(MotionPreference.transition(full, reduceMotion: reduceMotion))
    }
}

private struct MotionPulseModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.symbolEffect(.pulse, isActive: MotionPreference.allowsLoopingEffects(reduceMotion: reduceMotion))
    }
}

extension View {
    /// `.transition(full)` that becomes a plain fade under Reduce Motion. Use it instead of a raw
    /// `.transition(.move …)` or `.transition(.scale …)`.
    func motionTransition(_ full: AnyTransition) -> some View {
        modifier(MotionTransitionModifier(full: full))
    }

    /// A pulsing symbol that holds still under Reduce Motion.
    func motionPulse() -> some View {
        modifier(MotionPulseModifier())
    }
}

extension ScrollViewProxy {
    /// Scrolls to `id`, animated unless Reduce Motion is on.
    func scrollTo<ID: Hashable>(_ id: ID, anchor: UnitPoint?, reduceMotion: Bool) {
        if let animation = MotionPreference.animation(.easeInOut(duration: 0.3), reduceMotion: reduceMotion) {
            withAnimation(animation) { scrollTo(id, anchor: anchor) }
        } else {
            scrollTo(id, anchor: anchor)
        }
    }
}
