import Foundation

/// Export containers offered for a saved transcript.
enum TranscriptExportFormat: String, CaseIterable, Sendable {
    case srt
    case vtt
    case markdown
    case plainText

    var fileExtension: String {
        switch self {
        case .srt: "srt"
        case .vtt: "vtt"
        case .markdown: "md"
        case .plainText: "txt"
        }
    }
}

/// Pure formatting over copied transcript values. Permanent records are never rewritten.
enum TranscriptExportFormatter {
    static func canExportTimedFormats(_ cues: [TranscriptCue]) -> Bool {
        guard !cues.isEmpty else { return false }
        for cue in cues {
            guard !Task.isCancelled, range(for: cue) != nil else { return false }
        }
        return true
    }

    static func format(_ transcript: Transcript, as format: TranscriptExportFormat,
                       episodeTitle: String, podcastTitle: String) -> String? {
        var cues: [TranscriptCue] = []
        cues.reserveCapacity(transcript.items.count)
        for item in transcript.items {
            guard !Task.isCancelled else { return nil }
            cues.append(TranscriptCue(item: item))
        }
        if format == .srt || format == .vtt {
            guard canExportTimedFormats(cues) else { return nil }
        }
        var blocks: [String] = []
        blocks.reserveCapacity(cues.count)
        for (index, cue) in cues.enumerated() {
            guard !Task.isCancelled else { return nil }
            let text = normalize(cue.text)
            switch format {
            case .plainText: blocks.append(text)
            case .markdown:
                let prefix: String
                if range(for: cue) != nil, let seconds = integerSeconds(cue.start) {
                    prefix = "[\(clock(seconds: seconds))] "
                } else { prefix = "" }
                blocks.append(prefix + text)
            case .srt, .vtt:
                guard let timing = range(for: cue) else { return nil }
                let separator = format == .srt ? "," : "."
                let times = "\(timestamp(timing.start, separator: separator)) --> \(timestamp(timing.end, separator: separator))"
                var payload = subtitlePayload(text)
                if format == .vtt {
                    payload = payload.replacingOccurrences(of: "&", with: "&amp;")
                        .replacingOccurrences(of: "<", with: "&lt;")
                        .replacingOccurrences(of: ">", with: "&gt;")
                }
                blocks.append((format == .srt ? "\(index + 1)\n" : "") + times + "\n" + payload)
            }
        }
        guard !Task.isCancelled else { return nil }
        let body = blocks.joined(separator: "\n\n")
        switch format {
        case .srt, .plainText: return body
        case .vtt: return "WEBVTT\n\n" + body
        case .markdown: return "# \(heading(episodeTitle))\n\n## \(heading(podcastTitle))\n\n" + body
        }
    }

    private static func range(for cue: TranscriptCue) -> (start: Int64, end: Int64)? {
        guard cue.start.isFinite, cue.duration.isFinite, cue.start >= 0, cue.duration > 0,
              let start = milliseconds(cue.start), let end = milliseconds(cue.start + cue.duration), end > start else { return nil }
        return (start, end)
    }

    private static func milliseconds(_ seconds: Double) -> Int64? {
        let value = (seconds * 1000).rounded(.toNearestOrAwayFromZero)
        // Int64.max rounds upward when represented as Double: use the strict bound before conversion.
        guard value.isFinite, value >= 0, value < Double(Int64.max) else { return nil }
        return Int64(value)
    }

    private static func integerSeconds(_ seconds: Double) -> Int64? {
        let value = seconds.rounded(.toNearestOrAwayFromZero)
        guard value.isFinite, value >= 0, value < Double(Int64.max) else { return nil }
        return Int64(value)
    }

    private static func clock(seconds: Int64) -> String {
        String(format: "%02lld:%02lld:%02lld", seconds / 3600, (seconds / 60) % 60, seconds % 60)
    }

    private static func timestamp(_ milliseconds: Int64, separator: String) -> String {
        clock(seconds: milliseconds / 1000) + separator + String(format: "%03lld", milliseconds % 1000)
    }

    private static func normalize(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    private static func subtitlePayload(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        var first = 0
        var end = lines.count
        // Boundary blank lines would terminate a subtitle block before or after its payload.
        while first < end, lines[first].allSatisfy({ $0 == " " || $0 == "\t" }) { first += 1 }
        while end > first, lines[end - 1].allSatisfy({ $0 == " " || $0 == "\t" }) { end -= 1 }
        return lines[first..<end].joined(separator: "\n")
            .replacingOccurrences(of: "\n(?:[ \\t]*\n)+", with: "\n", options: .regularExpression)
    }

    private static func heading(_ title: String) -> String {
        var result = normalize(title).replacingOccurrences(of: "\n", with: " ")
        for character in ["\\", "*", "_", "[", "]", "`", "<", ">"] {
            result = result.replacingOccurrences(of: character, with: "\\" + character)
        }
        if result.hasPrefix("#") { result = "\\" + result }
        // A trailing whitespace-prefixed hash group is an ATX heading delimiter unless escaped.
        if let closingHashes = result.range(of: "(?<=[ \\t])#+(?=[ \\t]*$)", options: .regularExpression) {
            let escaped = result[closingHashes].map { _ in "\\#" }.joined()
            result.replaceSubrange(closingHashes, with: escaped)
        }
        return result
    }
}
