import Foundation

/// One transcript cue, as the export reads it. `speaker` is nil when the source carries none (SRT, plain text,
/// HTML); publisher JSON and WebVTT cues and Ultra transcripts carry one.
nonisolated struct EpisodeNoteCue: Sendable, Equatable {
    let start: Double
    let duration: Double
    let text: String
    let speaker: String?
}

/// One transcript paragraph. `text` is the joined cue text, UNESCAPED: the builder escapes it and adds the
/// timestamp link and the `**Speaker:** ` prefix. `start` is whole seconds, nil for an untimed transcript.
nonisolated struct EpisodeNoteParagraph: Sendable, Equatable {
    let start: Int?
    let speaker: String?
    let text: String
}

/// Transcript paragraphing. Pure; the same rules run on the web through the vectors.
nonisolated enum EpisodeNoteTranscript {
    /// A cue that arrives this long after its paragraph opened always starts a new paragraph.
    private static let forcedBreakSeconds = 90.0
    /// A cue that arrives this long after its paragraph opened starts a new one if the last cue ended a sentence.
    private static let sentenceBreakSeconds = 60.0

    private struct CleanCue {
        let start: Double
        let duration: Double
        /// The text as given, kept for the untimed split, which needs its blank lines.
        let rawText: String
        /// Trimmed, with its whitespace collapsed.
        let text: String
        let speaker: String?
    }

    /// Cleans, sorts and groups `cues` into paragraphs.
    ///
    /// - A cue whose text is empty after trimming, or whose start is negative or not finite, is dropped.
    /// - Cues are sorted by start; equal starts keep their source order (the sort does not rely on stability).
    /// - When no remaining cue has a usable timing (a start above 0 or a positive finite duration), each cue is
    ///   its own paragraph and `start` is nil. A cue whose text holds blank lines is first split into one
    ///   paragraph per blank-line-separated block, so a plain-text transcript that was parsed as
    ///   a single cue keeps its paragraphs.
    /// - Otherwise a cue opens a new paragraph when its speaker differs from the paragraph's, when it comes 90 s
    ///   or more after the paragraph's first cue, or when it comes 60 s or more after it and the previous cue
    ///   ended a sentence.
    static func paragraphs(_ cues: [EpisodeNoteCue]) -> [EpisodeNoteParagraph] {
        var clean: [CleanCue] = []
        for cue in cues {
            let text = EpisodeNoteText.collapseWhitespace(cue.text)
            guard !text.isEmpty, cue.start.isFinite, cue.start >= 0 else { continue }
            let speaker = cue.speaker.map(EpisodeNoteText.collapseWhitespace).flatMap { $0.isEmpty ? nil : $0 }
            clean.append(CleanCue(start: cue.start, duration: cue.duration, rawText: cue.text, text: text, speaker: speaker))
        }
        let ordered = clean.enumerated()
            .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
            .map(\.element)

        let isTimed = ordered.contains { $0.start > 0 || ($0.duration.isFinite && $0.duration > 0) }
        guard isTimed else {
            return ordered.flatMap { cue in
                blocks(of: cue.rawText).map { EpisodeNoteParagraph(start: nil, speaker: cue.speaker, text: $0) }
            }
        }

        var paragraphs: [EpisodeNoteParagraph] = []
        var open: (start: Double, speaker: String?, text: String)?
        var previousText = ""
        for cue in ordered {
            if let current = open,
               startsNewParagraph(cue, paragraphStart: current.start, paragraphSpeaker: current.speaker, previousText: previousText) {
                paragraphs.append(EpisodeNoteParagraph(start: EpisodeNoteText.wholeSeconds(current.start),
                                                       speaker: current.speaker, text: current.text))
                open = nil
            }
            if open == nil {
                open = (cue.start, cue.speaker, cue.text)
            } else {
                open?.text += " " + cue.text   // in place: no copy of the growing paragraph
            }
            previousText = cue.text
        }
        if let last = open {
            paragraphs.append(EpisodeNoteParagraph(start: EpisodeNoteText.wholeSeconds(last.start),
                                                   speaker: last.speaker, text: last.text))
        }
        return paragraphs
    }

    /// The blank-line-separated blocks of `text`, each trimmed with its whitespace collapsed to single spaces.
    /// Lines end at LF, CRLF or CR. A blank line is empty or holds only whitespace. Runs of blank
    /// lines, and blank lines at either end, make no empty block.
    private static func blocks(of text: String) -> [String] {
        var blocks: [String] = []
        var lines: [String] = []
        var line = String.UnicodeScalarView()
        var previousWasCR = false
        func endLine() {
            let finished = String(line)
            line = String.UnicodeScalarView()
            if EpisodeNoteText.collapseWhitespace(finished).isEmpty {
                if !lines.isEmpty { blocks.append(EpisodeNoteText.collapseWhitespace(lines.joined(separator: " "))) }
                lines = []
            } else {
                lines.append(finished)
            }
        }
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\r" {
                if !(scalar == "\n" && previousWasCR) { endLine() }
                previousWasCR = scalar == "\r"
            } else {
                line.append(scalar)
                previousWasCR = false
            }
        }
        endLine()
        endLine()   // the second call closes the last block
        return blocks
    }

    private static func startsNewParagraph(_ cue: CleanCue, paragraphStart: Double, paragraphSpeaker: String?,
                                           previousText: String) -> Bool {
        if let speaker = cue.speaker {
            // By scalars: Swift's `String ==` would join an NFC and an NFD spelling of one name, and the web splits them.
            guard let current = paragraphSpeaker, speaker.unicodeScalars.elementsEqual(current.unicodeScalars) else { return true }
        }
        let elapsed = cue.start - paragraphStart
        if elapsed >= forcedBreakSeconds { return true }
        return elapsed >= sentenceBreakSeconds && endsSentence(previousText)
    }

    /// True when `text`, after stripping trailing `"` `”` `’` `)` `]`, ends in `.` `?` `!` or `…`.
    private static func endsSentence(_ text: String) -> Bool {
        var scalars = Array(text.unicodeScalars)
        while let last = scalars.last, last == "\"" || last == "\u{201D}" || last == "\u{2019}" || last == ")" || last == "]" {
            scalars.removeLast()
        }
        guard let last = scalars.last else { return false }
        return last == "." || last == "?" || last == "!" || last == "\u{2026}"
    }
}
