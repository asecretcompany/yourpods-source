import Foundation

/// Pure animation decisions; no clock runs until the controller requests one.
nonisolated public enum BarAnimation {

    /// Computes shouldRunClock from presentation values.
    public static func shouldRunClock(
        titleNeedsScroll: Bool,
        visualizerActive: Bool,
        isPlaying: Bool,
        isOnScreen: Bool,
        isPanelOpen: Bool,
        marqueeHasMoreToShow: Bool = true,
        visualizerKeepsMoving: Bool = true
    ) -> Bool {
        guard isOnScreen else { return false }
        let marquee = titleNeedsScroll && !isPanelOpen && marqueeHasMoreToShow
        let visualizer = visualizerActive && isPlaying && visualizerKeepsMoving
        return marquee || visualizer
    }

    public static let restAfterPasses = 3

    /// Computes marqueeHasMoreToShow from presentation values. `settled` is the sticky
    /// verdict from `marqueeSettled`: a `.passes` marquee that has rested stays at rest.
    public static func marqueeHasMoreToShow(
        extent: TitleScrollExtent, passesCompleted: Double, isHovered: Bool, settled: Bool = false
    ) -> Bool {
        switch extent {
        case .always: true
        case .hover: isHovered
        case .passes: !settled && passesCompleted < Double(restAfterPasses)
        }
    }

    /// Whether a `.passes` title has spent its passes, and stays spent. The pass count is
    /// `elapsed / duration`, and the duration moves with the clip width, so a bar that
    /// recomputed it later (the time label narrowing, a setting changing) would find the
    /// same elapsed time worth fewer passes and wake a rested title up again. Resting is
    /// therefore decided once, when the passes are observed spent, and only a restart
    /// (play, pause, a new episode, the pointer arriving, a changed extent) clears it.
    public static func marqueeSettled(
        extent: TitleScrollExtent, passesCompleted: Double, wasSettled: Bool
    ) -> Bool {
        guard extent == .passes else { return false }
        return wasSettled || passesCompleted >= Double(restAfterPasses)
    }

    public static let visualizerMotionSeconds: Double = 5

    /// Computes visualizerKeepsMoving from presentation values.
    public static func visualizerKeepsMoving(
        motion: VisualizerMotion, secondsSinceRestart: Double, isHovered: Bool
    ) -> Bool {
        switch motion {
        case .always: true
        case .hover: isHovered
        case .brief: secondsSinceRestart < visualizerMotionSeconds
        }
    }

    /// Computes marqueePassesCompleted from presentation values.
    public static func marqueePassesCompleted(
        elapsed: Double, clipWidth: Double, labelWidth: Double, pointsPerSecond: Double
    ) -> Double {
        let duration = marqueeDuration(clipWidth: clipWidth, labelWidth: labelWidth,
                                       pointsPerSecond: pointsPerSecond)
        guard duration > 0, elapsed > 0 else { return 0 }
        return elapsed / duration
    }

    /// Computes chomperChews from presentation values.
    public static func chomperChews(titleNeedsScroll: Bool, isPlaying: Bool, isPanelOpen: Bool) -> Bool {
        titleNeedsScroll && !isPanelOpen && isPlaying
    }

    /// Computes marqueeTravel from presentation values.
    public static func marqueeTravel(clipWidth: Double, labelWidth: Double) -> Double {
        max(0, clipWidth) + max(0, labelWidth)
    }

    /// Computes marqueeDuration from presentation values.
    public static func marqueeDuration(
        clipWidth: Double, labelWidth: Double, pointsPerSecond: Double
    ) -> Double {
        let speed = pointsPerSecond > 0 ? pointsPerSecond : 30
        return max(1, marqueeTravel(clipWidth: clipWidth, labelWidth: labelWidth) / speed)
    }

    /// Computes marqueeOffset from presentation values.
    public static func marqueeOffset(
        elapsed: Double, clipWidth: Double, labelWidth: Double, pointsPerSecond: Double
    ) -> Double {
        let travel = marqueeTravel(clipWidth: clipWidth, labelWidth: labelWidth)
        guard travel > 0 else { return 0 }
        let duration = marqueeDuration(clipWidth: clipWidth, labelWidth: labelWidth,
                                       pointsPerSecond: pointsPerSecond)
        var phase = elapsed.truncatingRemainder(dividingBy: duration) / duration
        if phase < 0 { phase += 1 }
        return clipWidth - phase * travel
    }

    /// Computes chompAdvance from presentation values.
    public static func chompAdvance(clipWidth: Double, offset: Double) -> Double {
        clipWidth - offset
    }

    /// Computes activityLevel from presentation values.
    public static func activityLevel(isPlaying: Bool) -> Double {
        isPlaying ? 0.8 : 0
    }
}
