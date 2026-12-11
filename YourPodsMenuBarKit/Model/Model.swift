import Foundation

/// Internal rendering arithmetic and label fallbacks from the approved reference.
nonisolated enum Model {

    static func toNumber(_ value: Any?) -> Double {
        guard let value else { return 0 }
        if value is Bool { return 0 }
        switch value {
        case let d as Double: return finite(d)
        case let i as Int: return Double(i)
        case let f as Float: return finite(Double(f))
        case let n as NSNumber: return finite(n.doubleValue)
        case let s as String: return finite(parseFloat(s))
        default: return 0
        }
    }

    private static func finite(_ d: Double) -> Double {
        d.isFinite ? d : 0
    }

    private static func parseFloat(_ s: String) -> Double {
        Scanner(string: s).scanDouble() ?? .nan
    }

    private static func string(_ value: Any) -> String {
        switch value {
        case let s as String: return s
        case let b as Bool: return b ? "true" : "false"
        case let i as Int: return String(i)
        case let d as Double where d.isFinite && d == d.rounded(): return String(Int(d))
        case let d as Double: return String(d)
        default: return String(describing: value)
        }
    }

    static func formatTime(_ seconds: Any?) -> String {
        let raw = (toNumber(seconds)).rounded(.down)
        let total = raw > 0 ? Int(min(raw, 359_999_999)) : 0
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        let ss = s < 10 ? "0\(s)" : String(s)
        if h > 0 {
            let mm = m < 10 ? "0\(m)" : String(m)
            return "\(h):\(mm):\(ss)"
        }
        return "\(m):\(ss)"
    }

    static func progressFraction(position: Any?, duration: Any?) -> Double {
        let d = toNumber(duration)
        if d <= 0 { return 0 }
        let p = toNumber(position)
        if p <= 0 { return 0 }
        if p >= d { return 1 }
        return p / d
    }

    static func remainingLabel(position: Any?, duration: Any?) -> String {
        let d = toNumber(duration)
        if d <= 0 { return "" }
        let left = Int((d - toNumber(position)).rounded())
        if left <= 0 { return KitLocalization.text("finished") }
        let hours = left / 3600
        let minutes = Int((Double(left % 3600) / 60).rounded())
        if hours > 0 && minutes > 0 { return KitLocalization.format("%lld hr %lld min left", Int64(hours), Int64(minutes)) }
        if hours > 0 { return KitLocalization.format("%lld hr left", Int64(hours)) }
        if minutes > 0 { return KitLocalization.format("%lld min left", Int64(minutes)) }
        return KitLocalization.text("less than a minute left")
    }

    static func timeLabel(mode: String?, position: Any?, duration: Any?) -> String {
        let m = (mode ?? "").lowercased()
        if m.contains("none") { return "" }          // readout switched off entirely
        let dur = toNumber(duration)
        if dur <= 0 { return "" }
        let pos = toNumber(position)
        if m.contains("remain") {
            return "-" + formatTime(max(0, dur - pos))
        }
        if m.contains("total") {
            return formatTime(pos) + " / " + formatTime(dur)
        }
        return formatTime(pos)
    }

    static func truncate(_ text: Any?, max: Any?) -> String {
        guard let text else { return "" }
        let s = string(text)
        let limit = Int(toNumber(max).rounded(.down))
        if limit <= 0 { return "" }
        if s.count <= limit { return s }
        return String(s.prefix(limit - 1)) + "…"
    }

    static func episodeLabel(_ item: QueueItem?) -> String {
        guard let item else { return KitLocalization.text("Untitled episode") }
        let title = (item.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        let url = (item.episodeUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !url.isEmpty {
            let stripped = url.split(separator: "?", maxSplits: 1)[0]
                .split(separator: "#", maxSplits: 1)[0]
            if let base = stripped.split(separator: "/").last, !base.isEmpty {
                return String(base)
            }
        }
        return KitLocalization.text("Untitled episode")
    }

    static func sortQueue(_ items: [QueueItem]?) -> [QueueItem] {
        guard let items else { return [] }
        return items.enumerated()
            .sorted { a, b in
                let av = toNumber(a.element.sortOrder)
                let bv = toNumber(b.element.sortOrder)
                if av != bv { return av < bv }
                return a.offset < b.offset
            }
            .map(\.element)
    }

    static func isNowPlayingLeak(_ item: QueueItem?, _ current: NowPlaying?) -> Bool {
        guard let item, let current else { return false }
        let guid = current.guid ?? ""
        let guidMatches = !guid.isEmpty && (item.episodeGuid ?? "") == guid
        // A clip row, or a clip part playing, carries its episode's audio address without being that episode: only
        // the id tells the two apart.
        if item.isClip || current.isClip { return guidMatches }
        let url = current.url ?? ""
        if !url.isEmpty, (item.episodeUrl ?? "") == url { return true }
        return guidMatches
    }

    static func selectUpNext(_ items: [QueueItem]?, current: NowPlaying?) -> [QueueItem] {
        guard let items else { return [] }
        guard let current else { return items }
        return items.filter { !isNowPlayingLeak($0, current) }
    }

    static func errorCopy(_ kind: String?) -> String {
        switch kind ?? "" {
        case "rate_limited": KitLocalization.text("Too many requests — retrying shortly")
        case "offline": KitLocalization.text("Can't reach YourPods")
        case "timeout": KitLocalization.text("YourPods took too long to answer")
        case "": ""
        default: KitLocalization.text("Something went wrong")
        }
    }

    static func visualizerBars(level: Any?, count: Any?, tick: Any?) -> [Double] {
        var n = Int(toNumber(count).rounded(.down))
        if n < 1 { n = 1 }
        var lv = toNumber(level)
        lv = min(max(lv, 0), 1)
        let t = toNumber(tick)

        let rest = 0.06
        return (0..<n).map { i in
            let shape = 0.6 + 0.4 * sin(.pi * (Double(i) + 0.5) / Double(n))
            let wobble = 0.72 + 0.28 * sin(t * 0.9 + Double(i) * 1.7)
            return min(max(lv * shape * wobble, rest), 1)
        }
    }

    static func chompAngle(advancePx: Any?, pxPerChar: Any?, maxAngle: Any?) -> Double {
        let per = toNumber(pxPerChar)
        let max = toNumber(maxAngle)
        if per <= 0 || max <= 0 { return 0 }
        var phase = toNumber(advancePx).truncatingRemainder(dividingBy: per) / per
        if phase < 0 { phase += 1 }              // the marquee starts off to the right
        return max * sin(phase * .pi)            // shut, wide, shut — once per glyph
    }
}
