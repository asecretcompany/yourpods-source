import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

extension AttributedString {
    /// The same text with a link on every bare web or mail address that has none, such as an `https://…`, `www.…` or email address a
    /// feed wrote without an `<a>`. A link the feed did write is left exactly as it was, and an address whose scheme the show notes
    /// may not open (`EpisodeDetailSheetHelper.allowsShowNotesLink`) stays plain text. Text over the show notes' import limit comes
    /// back unchanged, so megabytes of notes never get a detector pass. Logs nothing: the text is the listener's notes.
    nonisolated func linkingBareAddresses() -> AttributedString {
        let string = String(characters)
        guard string.utf8.count <= String.showNotesImportByteLimit, let detector = Self.bareAddressDetector else { return self }
        let matches = detector.matches(in: string, range: NSRange(string.startIndex..., in: string))
        guard !matches.isEmpty else { return self }
        var linked = self
        for match in matches {
            guard let url = match.url, EpisodeDetailSheetHelper.allowsShowNotesLink(url),
                  let found = Range(match.range, in: string) else { continue }
            // Unicode-scalar offsets, which the string and the attributed string share exactly, so text before the address (accents,
            // emoji) cannot shift the link.
            let lower = linked.unicodeScalars.index(
                linked.startIndex, offsetBy: string.unicodeScalars.distance(from: string.startIndex, to: found.lowerBound))
            let upper = linked.unicodeScalars.index(
                lower, offsetBy: string.unicodeScalars.distance(from: found.lowerBound, to: found.upperBound))
            guard !linked[lower..<upper].runs.contains(where: { $0.link != nil }) else { continue }
            linked[lower..<upper].link = url
            // The HTML import colors and underlines only `<a>` runs, so without this a bare address would keep the body's look and
            // read as plain text.
            #if canImport(UIKit)
            linked[lower..<upper].uiKit.foregroundColor = Self.showNotesLinkColor
            linked[lower..<upper].uiKit.underlineStyle = .single
            #elseif canImport(AppKit)
            linked[lower..<upper].appKit.foregroundColor = Self.showNotesLinkColor
            linked[lower..<upper].appKit.underlineStyle = .single
            #endif
        }
        return linked
    }

    /// The same text without the HTML import's fixed font on any run, or its body color outside links, so the view's own font (with
    /// Dynamic Type) and foreground style draw it. Links keep their color and underline.
    nonisolated func withoutImportedTextStyle() -> AttributedString {
        var restyled = self
        for run in runs where run.link == nil {
            #if canImport(UIKit)
            restyled[run.range].uiKit.foregroundColor = nil
            #elseif canImport(AppKit)
            restyled[run.range].appKit.foregroundColor = nil
            #endif
        }
        #if canImport(UIKit)
        restyled.uiKit.font = nil
        return restyled
        #elseif canImport(AppKit)
        // `appKit.font = nil` needs a Sendable value and NSFont isn't one, so the font comes off on the NSAttributedString side,
        // after the loop above, whose run ranges index this string's copy.
        let unfonted = NSMutableAttributedString(restyled)
        unfonted.removeAttribute(.font, range: NSRange(location: 0, length: unfonted.length))
        return AttributedString(unfonted)
        #endif
    }

    /// The link color the notes' CSS gives a written link (`a { color: #007AFF; }` in `String.htmlAttributedString`).
    #if canImport(UIKit)
    private static var showNotesLinkColor: UIColor { UIColor(red: 0, green: 122 / 255, blue: 1, alpha: 1) }
    #elseif canImport(AppKit)
    private static var showNotesLinkColor: NSColor { NSColor(srgbRed: 0, green: 122 / 255, blue: 1, alpha: 1) }
    #endif

    /// Built once: a detector is costly to make, and each show's notes would otherwise make their own.
    private static let bareAddressDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
}
