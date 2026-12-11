import Foundation

/// Builds the exported Markdown note from plain values.
///
/// Pure and nonisolated: no SwiftData, no clock, no file access, and no localization API. The wording is
/// injected as `EpisodeNoteWording`, and the text rules live in `EpisodeNoteText`,
/// `EpisodeNoteHTML` and `EpisodeNoteTranscript`. This file is on the wire-boundary guard's list: the bytes
/// it returns must not depend on the device's language, only on the wording it is handed.
///
/// The rules below are what a second client (the web) must copy:
/// - line endings in any input are read as `\n`;
/// - a stored tag is *plain* when it is non-empty, does not start with `-`, and every scalar is a letter, a mark, a
///   number, `_`, `-` or `/`; a plain tag is `#tag` in the body. In the YAML it is written bare only when its first
///   scalar is a letter and it is not `y n yes no on off true false null` in any ASCII case, because YAML would read
///   it as another type; every other tag is quoted there. A tag that is not plain is escaped text with no `#` in the
///   body. An empty tag is left out of both, and a blank one of the body;
/// - the one whitespace set of `EpisodeNoteText` trims everything that shapes the note's bytes;
/// - every comparison and split that shapes the note's bytes reads Unicode scalars, never characters or canonical
///   equivalence, because the web compares code units: tags are distinct by their scalars (an NFC and an NFD
///   spelling are two tags), and line endings, whitespace runs, the http(s) check and trailing blanks look at the
///   scalars too;
/// - single-line fields (titles, chapter names, quotes, key points) have whitespace runs collapsed to one
///   space and are trimmed; multi-line fields (note text, summaries) are trimmed per line and keep at most
///   one blank line in a row;
/// - a text is escaped line by line, so the first line of a note's text is escaped as a line start;
/// - a field that is empty after that is treated as absent;
/// - the last steps remove spaces and tabs from the end of every line, then put a zero-width space between the `<`
///   and the `%` of every `<%` in the note, so that no text, from a feed or from the listener, can open a
///   Templater tag.
nonisolated enum EpisodeNoteBuilder {

    /// Builds the whole note for one episode: the front matter, the title and header line, then the ticked sections
    /// in note order, then the translations.
    ///
    /// - Parameters:
    ///   - sections: the sections the listener ticked. A ticked section with no content is still omitted.
    ///   - linkBase: `EpisodeNoteLinkBase.app` on iOS and macOS.
    ///   - exportedOn: the export instant. Only its calendar date is written.
    ///   - timeZone: the exporting device's zone, used for `exported` alone. `published` is always read in UTC.
    static func build(_ content: EpisodeNoteContent, sections: Set<EpisodeNoteSection>, wording: EpisodeNoteWording,
                      linkBase: EpisodeNoteLinkBase, exportedOn: Date, timeZone: TimeZone) -> String {
        let writer = NoteWriter(content: content, wording: wording, linkBase: linkBase)
        let notes = sections.contains(.myNotes) ? writer.sortedNotes() : []

        // The AI note goes once, under the heading of the first Ultra section the note actually contains.
        var ultra = [
            sections.contains(.summary) ? writer.summaryBlocks() : [],
            sections.contains(.topics) ? writer.topicsBlocks() : [],
            sections.contains(.moments) ? writer.momentsBlocks() : [],
        ]
        let hasOriginalUltra = ultra.contains { !$0.isEmpty }
        if let first = ultra.firstIndex(where: { !$0.isEmpty }) {
            ultra[first].insert(writer.aiNoteBlock, at: 1)
        }

        var blocks = [writer.frontMatter(tags: writer.firstSeenTags(in: notes), exportedOn: exportedOn, timeZone: timeZone)]
        blocks += writer.titleBlocks()
        blocks += writer.myNotesBlocks(notes)
        blocks += ultra.joined()
        if sections.contains(.chapters) { blocks += writer.chaptersBlocks() }
        if sections.contains(.showNotes) { blocks += writer.showNotesBlocks() }
        if sections.contains(.transcript) { blocks += writer.transcriptBlocks() }
        if sections.contains(.translations) { blocks += writer.translationBlocks(needsAINote: !hasOriginalUltra) }

        return Prose.defusingTemplater(Prose.withoutTrailingBlanks(blocks.joined(separator: "\n\n") + "\n"))
    }
}

// MARK: - Writer

private struct NoteWriter {
    let content: EpisodeNoteContent
    let wording: EpisodeNoteWording
    let linkBase: EpisodeNoteLinkBase

    // MARK: Links

    func link(_ seconds: Int?) -> String {
        linkBase.link(feed: content.feed, guid: content.guid, audio: content.audio, t: seconds)
    }

    /// `[m:ss](link)` for whole seconds.
    func stamp(_ seconds: Int) -> String {
        let t = max(0, seconds)
        return "[\(EpisodeNoteText.timestamp(Double(t)))](\(link(t)))"
    }

    /// `[m:ss](link)` for a fractional position, rounded down.
    func stamp(at seconds: Double) -> String { stamp(EpisodeNoteText.wholeSeconds(seconds)) }

    var aiNoteBlock: String { "> [!info] \(Prose.oneLine(wording.aiNote))" }

    // MARK: Front matter and title

    func frontMatter(tags: [String], exportedOn: Date, timeZone: TimeZone) -> String {
        var lines = ["---"]
        func add(_ key: String, _ value: String) { lines.append("\(key): \(value)") }

        let podcast = Prose.oneLine(content.podcastTitle)
        let episode = Prose.oneLine(content.episodeTitle)
        if !podcast.isEmpty { add("podcast", EpisodeNoteText.yamlString(podcast)) }
        if !episode.isEmpty { add("episode", EpisodeNoteText.yamlString(episode)) }
        if let published = content.published { add("published", EpisodeNoteText.isoDate(published, timeZone: .gmt)) }
        if let seconds = content.durationSeconds, seconds > 0 {
            add("duration", EpisodeNoteText.yamlString(EpisodeNoteText.duration(seconds)))
        }
        if let season = content.season, season != 0 { add("season", String(season)) }
        if let number = content.episodeNumber, number != 0 { add("episode_number", String(number)) }
        if let page = content.link, Prose.isHTTP(page) { add("link", EpisodeNoteText.yamlString(page)) }
        if let audio = content.audio, !audio.isEmpty { add("audio", EpisodeNoteText.yamlString(audio)) }
        if !content.feed.isEmpty { add("feed", EpisodeNoteText.yamlString(content.feed)) }
        if let cover = content.cover, Prose.isHTTP(cover) { add("cover", EpisodeNoteText.yamlString(cover)) }
        add("yourpods", EpisodeNoteText.yamlString(link(nil)))
        if !tags.isEmpty {
            lines.append("tags:")
            lines += tags.map { "  - \(Prose.yamlTag($0))" }
        }
        add("exported", EpisodeNoteText.isoDate(exportedOn, timeZone: timeZone))
        lines.append("---")
        return lines.joined(separator: "\n")
    }

    /// `# Title`, then `**Podcast** · date · duration · [Open in YourPods](link)`.
    func titleBlocks() -> [String] {
        var blocks: [String] = []
        let title = Prose.oneLine(content.episodeTitle)
        if !title.isEmpty { blocks.append("# \(EpisodeNoteText.escapeHeading(title))") }

        var parts: [String] = []
        let podcast = Prose.oneLine(content.podcastTitle)
        if !podcast.isEmpty { parts.append("**\(EpisodeNoteText.escapeBody(podcast))**") }
        if let published = content.published { parts.append(EpisodeNoteText.isoDate(published, timeZone: .gmt)) }
        if let seconds = content.durationSeconds, seconds > 0 { parts.append(EpisodeNoteText.duration(seconds)) }
        parts.append("[\(Prose.oneLine(wording.openIn))](\(link(nil)))")
        blocks.append(parts.joined(separator: " \u{00B7} "))
        return blocks
    }

    // MARK: My notes

    /// By position, then creation time, then input order.
    func sortedNotes() -> [EpisodeNoteContent.Note] {
        content.notes.enumerated().sorted { a, b in
            let (x, y) = (Prose.sortKey(a.element.seconds), Prose.sortKey(b.element.seconds))
            if x != y { return x < y }
            if a.element.createdAt != b.element.createdAt { return a.element.createdAt < b.element.createdAt }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// The distinct tags of the notes, in first-seen order. Distinct means different Unicode scalars: `Set<String>`
    /// and `==` treat an NFC and an NFD spelling as one tag, and the web compares code units.
    func firstSeenTags(in notes: [EpisodeNoteContent.Note]) -> [String] {
        var seen = Set<[UInt32]>()
        var ordered: [String] = []
        for tag in notes.flatMap(\.tags) where !tag.isEmpty && seen.insert(tag.unicodeScalars.map(\.value)).inserted {
            ordered.append(tag)
        }
        return ordered
    }

    func myNotesBlocks(_ notes: [EpisodeNoteContent.Note]) -> [String] {
        guard !notes.isEmpty else { return [] }
        return ["## \(wording.myNotes)", notes.map(noteItem).joined(separator: "\n")]
    }

    private func noteItem(_ note: EpisodeNoteContent.Note) -> String {
        var lines = Prose.escapedLines(Prose.paragraphs(note.text)).components(separatedBy: "\n")
        if lines == [""] { lines = [] }

        var first = "- \(stamp(at: note.seconds))"
        if !lines.isEmpty { first += " " + lines.removeFirst() }
        let chapter = Prose.oneLine(note.chapter)
        if !chapter.isEmpty { first += " \u{00B7} *\(EpisodeNoteText.escapeBody(chapter))*" }

        var item = [first] + lines.map { $0.isEmpty ? "" : "  " + $0 }
        let quote = Prose.oneLine(note.quote)
        if !quote.isEmpty { item.append("  > \"\(EpisodeNoteText.escapeBody(quote))\"") }
        let tags = note.tags.filter { !$0.isEmpty }.compactMap(Prose.bodyTag)
        if !tags.isEmpty { item.append("  " + tags.joined(separator: " ")) }
        return item.joined(separator: "\n")
    }

    // MARK: Ultra sections (the caller places the AI note)

    func summaryBlocks() -> [String] {
        let text = Prose.paragraphs(content.summary)
        let points = content.keyPoints.map(Prose.oneLine).filter { !$0.isEmpty }
        guard !text.isEmpty || !points.isEmpty else { return [] }
        var blocks = ["## \(wording.summary)"]
        if !text.isEmpty { blocks.append(Prose.escapedLines(text)) }
        if !points.isEmpty {
            blocks.append("**\(wording.keyPoints)**")
            blocks.append(points.map { "- " + EpisodeNoteText.escapeBody($0) }.joined(separator: "\n"))
        }
        return blocks
    }

    func topicsBlocks() -> [String] {
        var body: [String] = []
        for topic in content.topics {
            let title = EpisodeNoteText.escapeHeading(Prose.oneLine(topic.title))
            let ranges = topic.parts.map { "\(stamp($0.start))\u{2013}\(stamp($0.end))" }.joined(separator: ", ")
            let heading = [title, ranges].filter { !$0.isEmpty }.joined(separator: " \u{00B7} ")
            guard !heading.isEmpty else { continue }
            body.append("### \(heading)")
            let summary = Prose.paragraphs(topic.summary)
            if !summary.isEmpty { body.append(Prose.escapedLines(summary)) }
        }
        return body.isEmpty ? [] : ["## \(wording.topics)"] + body
    }

    func momentsBlocks() -> [String] {
        let items = content.moments.enumerated().sorted { a, b in
            a.element.start != b.element.start ? a.element.start < b.element.start : a.offset < b.offset
        }.map { entry -> String in
            let moment = entry.element
            let title = Prose.oneLine(moment.title)
            let quote = Prose.oneLine(moment.quote)
            var line = "- \(stamp(moment.start))"
            if !title.isEmpty { line += " **\(EpisodeNoteText.escapeBody(title))**" }
            if !quote.isEmpty { line += (title.isEmpty ? " " : ": ") + "\"\(EpisodeNoteText.escapeBody(quote))\"" }
            return line
        }
        return items.isEmpty ? [] : ["## \(wording.moments)", items.joined(separator: "\n")]
    }

    // MARK: Chapters, show notes

    func chaptersBlocks() -> [String] {
        let items = content.chapters.enumerated().sorted { a, b in
            let (x, y) = (Prose.sortKey(a.element.start), Prose.sortKey(b.element.start))
            return x != y ? x < y : a.offset < b.offset
        }.map { entry -> String in
            let chapter = entry.element
            let title = Prose.oneLine(chapter.title)
            var line = "- \(stamp(at: chapter.start))"
            if let raw = chapter.url, Prose.isHTTP(raw) {
                let url = Prose.linkDestination(raw)
                line += " [\(EpisodeNoteText.escapeBody(title.isEmpty ? url : title))](\(url))"
            } else if !title.isEmpty {
                line += " " + EpisodeNoteText.escapeBody(title)
            }
            return line
        }
        return items.isEmpty ? [] : ["## \(wording.chapters)", items.joined(separator: "\n")]
    }

    func showNotesBlocks() -> [String] {
        guard let html = content.showNotesHTML else { return [] }
        let markdown = Prose.convertedDescription(html)
        return markdown.isEmpty ? [] : ["## \(wording.showNotes)", markdown]
    }

    // MARK: Transcript

    func transcriptBlocks() -> [String] {
        let lines = paragraphLines(content.transcriptCues)
        guard !lines.isEmpty else { return [] }
        var blocks = ["## \(wording.transcript)"]
        if let source = content.transcriptSource { blocks.append("*\(Prose.oneLine(sourceLine(source)))*") }
        return blocks + lines
    }

    private func sourceLine(_ source: EpisodeNoteTranscriptSource) -> String {
        switch source {
        case .publisher: wording.sourcePublisher
        case .device: wording.sourceDevice
        case .ultra: wording.sourceUltra
        }
    }

    /// One block per paragraph: `[m:ss](link) **Speaker:** text`. `EpisodeNoteTranscript` hands back raw
    /// text and speakers, so the escaping happens here.
    private func paragraphLines(_ cues: [EpisodeNoteCue]) -> [String] {
        EpisodeNoteTranscript.paragraphs(cues).map { paragraph in
            var parts: [String] = []
            if let start = paragraph.start { parts.append(stamp(start)) }
            let speaker = Prose.oneLine(paragraph.speaker)
            if !speaker.isEmpty { parts.append("**\(EpisodeNoteText.escapeBody(speaker)):**") }
            parts.append(EpisodeNoteText.escapeBody(paragraph.text))
            return parts.joined(separator: " ")
        }
    }

    // MARK: Translations

    /// After every original section, in original-section order; languages keep their input order.
    ///
    /// `needsAINote` is true when no original Ultra block is in the note: the AI note then goes under the first translated
    /// summary, topics or moments heading, so the disclosure never depends on the original rows being ticked or loaded.
    func translationBlocks(needsAINote: Bool) -> [String] {
        var blocks: [String] = []
        var aiNotePending = needsAINote
        for section in EpisodeNoteSection.allCases where section != .translations {
            for translation in content.translations where translation.section == section {
                let body = translatedBody(translation)
                guard !body.isEmpty else { continue }
                let language = Prose.oneLine(wording.languageName(translation.languageCode))
                blocks.append("## \(heading(for: section)) (\(language))")
                if aiNotePending, [.summary, .topics, .moments].contains(section) {
                    blocks.append(aiNoteBlock)
                    aiNotePending = false
                }
                blocks += body
            }
        }
        return blocks
    }

    private func heading(for section: EpisodeNoteSection) -> String {
        switch section {
        case .myNotes: wording.myNotes
        case .summary: wording.summary
        case .topics: wording.topics
        case .moments: wording.moments
        case .chapters: wording.chapters
        case .showNotes: wording.showNotes
        case .transcript: wording.transcript
        case .translations: ""
        }
    }

    /// A translated transcript uses the transcript's paragraphs and has no source line. Translated show notes
    /// go through the same converter as the original. Every other section is escaped plain paragraphs.
    private func translatedBody(_ translation: EpisodeNoteContent.Translation) -> [String] {
        if translation.section == .transcript, let cues = translation.cues {
            return paragraphLines(cues)
        }
        guard let text = translation.text else { return [] }
        if translation.section == .showNotes {
            let markdown = Prose.convertedDescription(text)
            return markdown.isEmpty ? [] : [markdown]
        }
        let paragraphs = Prose.paragraphs(text)
        return paragraphs.isEmpty ? [] : [Prose.escapedLines(paragraphs)]
    }
}

// MARK: - Text helpers

private enum Prose {
    /// `\r\n` and `\r` read as `\n`, one pass over the scalars. A search for `\r` would not find one that is followed
    /// by a combining mark, because Foundation's non-literal search compares composed character sequences.
    static func unixNewlines(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var afterCR = false
        for scalar in text.unicodeScalars {
            defer { afterCR = scalar == "\r" }
            if scalar == "\n", afterCR { continue }
            out.append(scalar == "\r" ? "\n" : scalar)
        }
        return String(out)
    }

    /// One trimmed line: every run of spaces, tabs and newlines becomes a single space. A no-break space is
    /// text, not whitespace, and stays. A space that is followed by a combining mark is still a space here, though
    /// it is one character with the mark.
    static func oneLine(_ text: String?) -> String {
        guard let text else { return "" }
        var out = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in unixNewlines(text).unicodeScalars {
            if scalar == " " || scalar == "\t" || scalar == "\n" {
                pendingSpace = !out.isEmpty
            } else {
                if pendingSpace { out.append(" ") }
                pendingSpace = false
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// Trimmed lines with at most one blank line in a row and none at either end.
    static func paragraphs(_ text: String?) -> String {
        guard let text else { return "" }
        var lines: [String] = []
        for raw in unixNewlines(text).split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            if line.isEmpty && (lines.last?.isEmpty ?? true) { continue }
            lines.append(line)
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// The body escaper applied to each line, so a line start is always a line start.
    static func escapedLines(_ text: String) -> String {
        text.components(separatedBy: "\n").map(EpisodeNoteText.escapeBody).joined(separator: "\n")
    }

    static func convertedDescription(_ html: String) -> String {
        EpisodeNoteText.trimmingWhitespace(unixNewlines(EpisodeNoteHTML.markdown(from: html)))
    }

    /// A sort key that never poisons the ordering with NaN.
    static func sortKey(_ seconds: Double) -> Double { seconds.isFinite ? seconds : 0 }

    /// A stored tag is normalised by the app, but a synced note can carry any string, so a tag is not trusted to
    /// be a plain YAML scalar or an Obsidian tag. It is *plain* when it is non-empty, does not
    /// start with `-`, and every scalar is a letter, a mark or a number (Unicode general category L, M or N) or
    /// one of `_`, `-` and `/`.
    static func isPlainTag(_ tag: String) -> Bool {
        guard let first = tag.unicodeScalars.first, first != "-" else { return false }
        return tag.unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .nonspacingMark, .spacingMark, .enclosingMark,
                 .decimalNumber, .letterNumber, .otherNumber:
                return true
            default:
                return scalar == "_" || scalar == "-" || scalar == "/"
            }
        }
    }

    /// The YAML writes a plain tag bare only when YAML reads it back as the same string: its first scalar is a letter
    /// (a digit or `_` can start a number, a date or another literal) and it is not one of the words that YAML 1.1
    /// reads as a boolean or null, compared with ASCII letters case-insensitively. Every other plain tag, and any tag
    /// that is not plain, goes through `yamlString`. The body still writes `#tag`.
    static func yamlTag(_ tag: String) -> String {
        isBareYAMLTag(tag) ? tag : EpisodeNoteText.yamlString(tag)
    }

    private static let yamlReservedWords = ["y", "n", "yes", "no", "on", "off", "true", "false", "null"]

    private static func isBareYAMLTag(_ tag: String) -> Bool {
        guard isPlainTag(tag), let first = tag.unicodeScalars.first else { return false }
        switch first.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: break
        default: return false
        }
        let folded = tag.unicodeScalars.map(EpisodeNoteText.asciiLowercased)
        return !yamlReservedWords.contains { folded.elementsEqual($0.unicodeScalars) }
    }

    /// A plain tag is `#tag` in the body. Any other is escaped text on one line, with no `#`, so it is never a
    /// tag; one that is empty after the whitespace is collapsed is left out.
    static func bodyTag(_ tag: String) -> String? {
        if isPlainTag(tag) { return "#" + tag }
        let text = oneLine(tag)
        return text.isEmpty ? nil : EpisodeNoteText.escapeBody(text)
    }

    /// `http://` or `https://`, ASCII letters in any case, read on the scalars (`EpisodeNoteText.httpSchemeLength`).
    static func isHTTP(_ url: String) -> Bool { EpisodeNoteText.httpSchemeLength(of: url.unicodeScalars) != nil }

    /// A URL as a Markdown link destination, encoded with the same rule as a show
    /// notes link, because a chapter URL comes from the feed too.
    static func linkDestination(_ url: String) -> String { EpisodeNoteHTML.encodedDestination(url) }

    /// Templater runs the `<% … %>` it finds in a new file as JavaScript, whatever Markdown makes of the text. So
    /// the note never holds `<%`: a zero-width space goes between the two characters, in the YAML, the headings,
    /// the text, code spans, fenced blocks and the listener's own notes alike. The search is
    /// literal, by UTF-16 code unit, so a `<%` followed by a combining mark is found too.
    static func defusingTemplater(_ note: String) -> String {
        note.replacingOccurrences(of: "<%", with: "<\u{200B}%", options: .literal)
    }

    /// Spaces and tabs removed from the end of every line. The last scalar decides, not the last character: a space
    /// that follows a prepend scalar such as U+0600 is part of a longer character.
    static func withoutTrailingBlanks(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var blanks: [Unicode.Scalar] = []   // held back until a scalar that is not a blank follows
        for scalar in text.unicodeScalars {
            switch scalar {
            case " ", "\t":
                blanks.append(scalar)
            case "\n":
                blanks.removeAll(keepingCapacity: true)
                out.append(scalar)
            default:
                // One scalar at a time: `UnicodeScalarView.append(contentsOf:)` copies all of `out` on every call.
                for blank in blanks { out.append(blank) }
                blanks.removeAll(keepingCapacity: true)
                out.append(scalar)
            }
        }
        return String(out)
    }
}
