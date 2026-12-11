import XCTest
@testable import YourPods

/// Runs the text-rule vectors against `EpisodeNoteText` and `EpisodeNoteLinkBase`, then pins the
/// rules the vectors do not cover.
final class EpisodeExportTextRulesTests: XCTestCase {

    // MARK: - Vector shapes

    private struct VectorFile: Decodable {
        let version: Int
        let sanitize: [SanitizeVector]
        let exportFileName: [ExportFileNameVector]
        let firstFreeName: [FirstFreeNameVector]
        let yamlString: [TextVector]
        let escapeBody: [TextVector]
        let escapeHeading: [TextVector]
        let timestamp: [TimestampVector]
        let duration: [DurationVector]
        let link: [LinkVector]
        let trim: [TextVector]
    }

    private struct SanitizeVector: Decodable { let name: String; let input: String; let fallback: String; let expected: String }
    private struct ExportFileNameVector: Decodable { let name: String; let podcast: String; let episode: String; let expected: String }
    private struct FirstFreeNameVector: Decodable { let name: String; let base: String; let existing: [String]; let expected: String }
    private struct TextVector: Decodable { let name: String; let input: String; let expected: String }
    private struct TimestampVector: Decodable { let name: String; let input: Double; let expected: String }
    private struct DurationVector: Decodable { let name: String; let input: Int; let expected: String }
    /// `expected` is the query without the base: the full link is `prefix + expected`.
    private struct LinkVector: Decodable {
        let name: String; let feed: String; let guid: String?; let audio: String?; let t: Int?; let expected: String
    }

    private func vectors() throws -> VectorFile { try EpisodeExportVectors.decode(VectorFile.self) }

    // MARK: - The file itself

    func test_vectorsFile_isVersion1_andEveryGroupIsFilled() throws {
        let file = try vectors()
        XCTAssertEqual(file.version, 1)
        // Exact sizes. They catch a decoder that silently reads nothing (a test with no vectors cannot fail), and
        // they fail when a vector is deleted from the file the web vendors. Adding a vector means updating its number.
        XCTAssertEqual(file.sanitize.count, 89)
        XCTAssertEqual(file.exportFileName.count, 17)
        XCTAssertEqual(file.firstFreeName.count, 23)
        XCTAssertEqual(file.yamlString.count, 35)
        XCTAssertEqual(file.escapeBody.count, 131)
        XCTAssertEqual(file.escapeHeading.count, 37)
        XCTAssertEqual(file.timestamp.count, 40)
        XCTAssertEqual(file.duration.count, 12)
        XCTAssertEqual(file.link.count, 22)
        XCTAssertEqual(file.trim.count, 16)
    }

    func test_vectorNames_areUniqueWithinEachGroup() throws {
        let file = try vectors()
        let groups: [(String, [String])] = [
            ("sanitize", file.sanitize.map(\.name)), ("exportFileName", file.exportFileName.map(\.name)),
            ("firstFreeName", file.firstFreeName.map(\.name)),
            ("yamlString", file.yamlString.map(\.name)), ("escapeBody", file.escapeBody.map(\.name)),
            ("escapeHeading", file.escapeHeading.map(\.name)), ("timestamp", file.timestamp.map(\.name)),
            ("duration", file.duration.map(\.name)), ("link", file.link.map(\.name)), ("trim", file.trim.map(\.name)),
        ]
        for (group, names) in groups {
            XCTAssertEqual(names.count, Set(names).count, "[\(group)] vector names must be unique so a failure names its vector")
        }
    }

    // MARK: - Names

    func test_sanitize_vectors() throws {
        for vector in try vectors().sanitize {
            assertSameBytes(EpisodeNoteText.sanitize(vector.input, fallback: vector.fallback), vector.expected,
                            "[sanitize] \(vector.name)")
        }
    }

    func test_sanitize_titleOfOnlyBannedCharactersOrDots_isNeverEmptyAndNeverHidden() {
        let controls = (UInt32(0x00)...0x1F).compactMap { Unicode.Scalar($0) } + [Unicode.Scalar(UInt8(0x7F))]
        let banned = Array("/\\:*?\"<>|#^[]".unicodeScalars) + controls
        var titles = banned.map { String(String.UnicodeScalarView(repeating: $0, count: 3)) }
        titles += ["...", ". . .", "?.?", " . ", "", "   ", "\u{00A0}"]
        titles += banned.map { "." + String($0) + "." }
        for title in titles {
            let name = EpisodeNoteText.sanitize(title, fallback: EpisodeNoteText.episodeFallback)
            XCTAssertEqual(name, EpisodeNoteText.episodeFallback, "EDGE: \(title.debugDescription) must sanitize to the fallback")
            XCTAssertFalse((name + ".md").hasPrefix("."), "EDGE: \(title.debugDescription) must not make a hidden file")
        }
    }

    func test_sanitize_neverStartsOrEndsWithASpaceOrDot_andNeverExceedsTheCodePointAndByteCaps() {
        let samples = ["  a  ", "a.", ".a", "a . ", String(repeating: "ab ", count: 80), String(repeating: "x.", count: 90),
                       "?" + String(repeating: "z", count: 130) + "?", String(repeating: "\u{65E5}", count: 120),
                       String(repeating: "\u{1F399}", count: 120), String(repeating: "\u{65E5}", count: 79) + "ab. c"]
        for sample in samples {
            let name = EpisodeNoteText.sanitize(sample, fallback: "F")
            XCTAssertLessThanOrEqual(name.unicodeScalars.count, EpisodeNoteText.maxNameCodePoints, "EDGE: \(sample.debugDescription)")
            XCTAssertLessThanOrEqual(name.utf8.count, EpisodeNoteText.maxNameBytes, "EDGE: \(sample.debugDescription)")
            XCTAssertFalse(name.hasPrefix(" ") || name.hasPrefix(".") || name.hasSuffix(" ") || name.hasSuffix("."),
                           "EDGE: \(sample.debugDescription) gave \(name.debugDescription)")
        }
    }

    func test_exportFileName_vectors() throws {
        for vector in try vectors().exportFileName {
            assertSameBytes(EpisodeNoteText.exportFileName(podcast: vector.podcast, episode: vector.episode), vector.expected,
                            "[exportFileName] \(vector.name)")
        }
    }

    func test_exportFileName_isAlwaysAnMdFileUnderTheByteLimit_andNeverHasADanglingSeparator() {
        let long = String(repeating: "\u{65E5}", count: 120)
        let pairs = [("Hard Fork", "The AI Election"), ("", ""), ("???", "..."), (long, long), (String(repeating: "\u{1F399}", count: 120), long),
                     (String(repeating: "\u{65E5}", count: 79) + "a", "x"), (String(repeating: "\u{65E5}", count: 79), "x"),
                     ("a", String(repeating: "\u{65E5}", count: 80)), ("Show -", "-"), ("-", "-")]
        for (podcast, episode) in pairs {
            let name = EpisodeNoteText.exportFileName(podcast: podcast, episode: episode)
            let stem = String(name.dropLast(3))
            XCTAssertTrue(name.hasSuffix(".md"), "EDGE: \(podcast.debugDescription) / \(episode.debugDescription)")
            XCTAssertLessThanOrEqual(stem.utf8.count, EpisodeNoteText.maxNameBytes, "EDGE: \(podcast.debugDescription) / \(episode.debugDescription)")
            XCTAssertLessThanOrEqual((stem + " 99.md").utf8.count, 255, "EDGE: room for a numeric suffix and the extension")
            XCTAssertFalse(stem.hasSuffix(" ") || stem.hasSuffix(".") || stem.hasSuffix(" -"),
                           "EDGE: \(podcast.debugDescription) / \(episode.debugDescription) gave \(name.debugDescription)")
            XCTAssertFalse(stem.isEmpty, "EDGE: never a bare .md")
        }
    }

    func test_firstFreeName_vectors() throws {
        for vector in try vectors().firstFreeName {
            assertSameBytes(EpisodeNoteText.firstFreeName(base: vector.base, existing: Set(vector.existing)), vector.expected,
                            "[firstFreeName] \(vector.name)")
        }
    }

    // MARK: - YAML and escapers

    func test_yamlString_vectors() throws {
        for vector in try vectors().yamlString {
            assertSameBytes(EpisodeNoteText.yamlString(vector.input), vector.expected, "[yamlString] \(vector.name)")
        }
    }

    func test_escapeBody_vectors() throws {
        for vector in try vectors().escapeBody {
            assertSameBytes(EpisodeNoteText.escapeBody(vector.input), vector.expected, "[escapeBody] \(vector.name)")
        }
    }

    func test_escapeHeading_vectors() throws {
        for vector in try vectors().escapeHeading {
            assertSameBytes(EpisodeNoteText.escapeHeading(vector.input), vector.expected, "[escapeHeading] \(vector.name)")
        }
    }

    /// The one trim of every text that shapes the note's bytes: the whitespace set of
    /// `isWhitespace(_:)`, so a trailing U+0085 and a leading U+FEFF are kept.
    func test_trim_vectors() throws {
        for vector in try vectors().trim {
            assertSameBytes(EpisodeNoteText.trimmingWhitespace(vector.input), vector.expected, "[trim] \(vector.name)")
        }
    }

    func test_escapeBody_isTheInlinePassThenTheLineStartPassOnEachLine() {
        // The HTML converter builds a line from escaped text plus Markdown markup, so it calls the two
        // passes separately. They must compose into exactly the body escaper.
        for text in ["- a", "1. b", "x # y #z", "a\n+ b\n> c\n3. d", "*_`[]<>\\", "x < y <z>", "",
                     "# a", "$5 and $6", "1) b", "---\n===\n~~~ c", "  - d\n    - e"] {
            let composed = text.components(separatedBy: "\n")
                .map { EpisodeNoteText.escapeLineStart(EpisodeNoteText.escapeInline($0)) }.joined(separator: "\n")
            XCTAssertEqual(composed, EpisodeNoteText.escapeBody(text), "EDGE: \(text.debugDescription)")
        }
    }

    func test_whitespace_isTheIntersectionOfUnicodeAndJavaScriptWhitespace() throws {
        let inSet: [UInt32] = [0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2000, 0x2005, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000]
        let outOfSet: [UInt32] = [0x00, 0x08, 0x0E, 0x1F, 0x21, 0x85, 0x180E, 0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF, 0x41]
        for value in inSet {
            let scalar = try XCTUnwrap(Unicode.Scalar(value))
            XCTAssertTrue(EpisodeNoteText.isWhitespace(scalar), "U+\(String(value, radix: 16, uppercase: true))")
            XCTAssertEqual(EpisodeNoteText.trimmingWhitespace("\(scalar)a\(scalar)"), "a", "trim: U+\(String(value, radix: 16, uppercase: true))")
        }
        for value in outOfSet {
            let scalar = try XCTUnwrap(Unicode.Scalar(value))
            XCTAssertFalse(EpisodeNoteText.isWhitespace(scalar), "U+\(String(value, radix: 16, uppercase: true))")
            XCTAssertEqual(EpisodeNoteText.trimmingWhitespace("\(scalar)a\(scalar)"), "\(scalar)a\(scalar)", "trim: U+\(String(value, radix: 16, uppercase: true))")
        }
        XCTAssertEqual(EpisodeNoteText.collapseWhitespace(" \u{00A0}a \t\n b\u{3000}"), "a b")
        XCTAssertEqual(EpisodeNoteText.collapseWhitespace(" \n "), "")
    }

    // MARK: - Times and dates

    func test_timestamp_vectors() throws {
        for vector in try vectors().timestamp {
            assertSameBytes(EpisodeNoteText.timestamp(vector.input), vector.expected, "[timestamp] \(vector.name)")
        }
    }

    func test_timestamp_matchesTheAppsDurationFormatting_forEveryVectorUpToTheAppsInt32Clamp() throws {
        // `DurationFormatting.timestamp` clamps at Int32.max seconds (the 32-bit Watch), so parity holds only up to there.
        let appClamp = Double(Int32.max)
        let all = try vectors().timestamp
        for vector in all where vector.input <= appClamp {
            XCTAssertEqual(EpisodeNoteText.timestamp(vector.input), DurationFormatting.timestamp(vector.input),
                           "[timestamp] \(vector.name): this must match DurationFormatting.timestamp up to the app's clamp")
        }
        // Above the app's clamp the export keeps its own, unclamped value (up to its 1e12 ceiling): the shared vectors decide.
        let above = all.filter { $0.input > appClamp }
        XCTAssertFalse(above.isEmpty, "coverage: at least one vector must exceed Int32.max")
        for vector in above {
            XCTAssertEqual(EpisodeNoteText.timestamp(vector.input), vector.expected, "[timestamp] \(vector.name): the export does not clamp at Int32.max")
        }
    }

    func test_timestamp_andWholeSeconds_neverTrap_onNegativeNonFiniteOrHugeInput() {
        for value in [-5, -0.0, -1e300, Double.nan, Double.infinity, -Double.infinity] as [Double] {
            XCTAssertEqual(EpisodeNoteText.timestamp(value), "0:00", "EDGE: \(value)")
            XCTAssertEqual(EpisodeNoteText.wholeSeconds(value), 0, "EDGE: \(value)")
        }
        XCTAssertEqual(EpisodeNoteText.wholeSeconds(12.99), 12)
        XCTAssertEqual(EpisodeNoteText.wholeSeconds(1e300), EpisodeNoteText.maxWholeSeconds, "EDGE: beyond the ceiling clamps instead of trapping")
        XCTAssertEqual(EpisodeNoteText.maxWholeSeconds, 1_000_000_000_000, "1e12 is exact in a JavaScript Number and in an Int")
        XCTAssertEqual(EpisodeNoteText.wholeSeconds(1e12), 1_000_000_000_000)
        XCTAssertEqual(EpisodeNoteText.wholeSeconds((1e12 as Double).nextUp), 1_000_000_000_000, "EDGE: just above the ceiling")
        XCTAssertFalse(EpisodeNoteText.timestamp(1e300).isEmpty)
    }

    func test_duration_vectors() throws {
        for vector in try vectors().duration {
            assertSameBytes(EpisodeNoteText.duration(vector.input), vector.expected, "[duration] \(vector.name)")
        }
        XCTAssertEqual(EpisodeNoteText.duration(-30), "0:00:00", "EDGE: negative clamps to zero")
    }

    func test_isoDate_usesTheGivenTimeZone_onTheGregorianCalendar() throws {
        let instant = Date(timeIntervalSince1970: 1_792_020_600)   // 2026-10-14T23:30:00Z
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))   // UTC-7 in October: 16:30 on the 14th
        let auckland = try XCTUnwrap(TimeZone(identifier: "Pacific/Auckland"))        // UTC+13 in October: 12:30 on the 15th
        XCTAssertEqual(EpisodeNoteText.isoDate(instant, timeZone: utc), "2026-10-14")
        XCTAssertEqual(EpisodeNoteText.isoDate(instant, timeZone: losAngeles), "2026-10-14")
        XCTAssertEqual(EpisodeNoteText.isoDate(instant, timeZone: auckland), "2026-10-15")
        XCTAssertEqual(EpisodeNoteText.isoDate(Date(timeIntervalSince1970: 0), timeZone: utc), "1970-01-01")
        XCTAssertEqual(EpisodeNoteText.isoDate(Date(timeIntervalSince1970: 0), timeZone: losAngeles), "1969-12-31",
                       "EDGE: published uses UTC and exported uses local, so the zone must be honoured")
        XCTAssertEqual(EpisodeNoteText.isoDate(Date(timeIntervalSince1970: 951_782_400), timeZone: utc), "2000-02-29")
    }

    // MARK: - Links

    func test_link_vectors_withTheAppBaseAndTheWebBase() throws {
        let web = EpisodeNoteLinkBase(prefix: "https://pro.yourpods.app/episode?")
        for vector in try vectors().link {
            let label = "[link] \(vector.name)"
            assertSameBytes(EpisodeNoteLinkBase.app.link(feed: vector.feed, guid: vector.guid, audio: vector.audio, t: vector.t),
                            "yourpods://episode?" + vector.expected, label)
            assertSameBytes(web.link(feed: vector.feed, guid: vector.guid, audio: vector.audio, t: vector.t),
                            "https://pro.yourpods.app/episode?" + vector.expected, label + " (web base)")
        }
    }

    func test_percentEncode_keepsExactlyTheUnreservedASCII_andNeverEmitsAPlus() throws {
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".unicodeScalars)
        for value in UInt32(0)...0x7F {
            let scalar = try XCTUnwrap(Unicode.Scalar(value))
            let expected = unreserved.contains(scalar) ? String(scalar) : "%" + (value < 16 ? "0" : "") + String(value, radix: 16, uppercase: true)
            XCTAssertEqual(EpisodeNoteText.percentEncode(String(scalar)), expected, "EDGE: U+\(String(value, radix: 16, uppercase: true))")
        }
        XCTAssertEqual(EpisodeNoteText.percentEncode(" "), "%20")
        XCTAssertEqual(EpisodeNoteText.percentEncode("é"), "%C3%A9")
    }
}
