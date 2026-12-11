import XCTest
@testable import YourPods

/// Runs the paragraphing vectors against `EpisodeNoteTranscript`.
final class EpisodeExportTranscriptTests: XCTestCase {

    // MARK: - Vector shapes

    private struct VectorFile: Decodable { let paragraphs: [ParagraphVector] }

    private struct ParagraphVector: Decodable {
        let name: String
        let cues: [CueVector]
        let expected: [ExpectedParagraph]
    }

    /// `duration` and `speaker` may be absent (0 and none). `start` and `duration` may be the strings
    /// "NaN", "Infinity" or "-Infinity", because JSON has no such numbers.
    private struct CueVector: Decodable {
        let start: Double
        let duration: Double?
        let text: String
        let speaker: String?

        var cue: EpisodeNoteCue { EpisodeNoteCue(start: start, duration: duration ?? 0, text: text, speaker: speaker) }
    }

    /// `start` is null for an untimed transcript.
    private struct ExpectedParagraph: Decodable { let start: Int?; let speaker: String?; let text: String }

    // MARK: - Vectors

    func test_paragraphs_vectors() throws {
        let vectors = try EpisodeExportVectors.decode(VectorFile.self).paragraphs
        XCTAssertEqual(vectors.count, 76, "the paragraphs group holds 76 vectors: a lost vector must not go unnoticed")
        XCTAssertEqual(vectors.count, Set(vectors.map(\.name)).count, "vector names must be unique so a failure names its vector")
        for vector in vectors {
            let label = "[paragraphs] \(vector.name)"
            let actual = EpisodeNoteTranscript.paragraphs(vector.cues.map(\.cue))
            XCTAssertEqual(actual.count, vector.expected.count, "\(label): paragraph count")
            for (index, (got, want)) in zip(actual, vector.expected).enumerated() {
                XCTAssertEqual(got.start, want.start, "\(label): paragraph \(index) start")
                XCTAssertEqual(got.speaker, want.speaker, "\(label): paragraph \(index) speaker")
                // Swift's `==` treats an NFC and an NFD spelling as equal, so pin the speaker's scalars too.
                XCTAssertEqual(got.speaker?.unicodeScalars.map(\.value), want.speaker?.unicodeScalars.map(\.value),
                               "\(label): paragraph \(index) speaker scalars")
                assertSameBytes(got.text, want.text, "\(label): paragraph \(index) text")
            }
        }
    }

    // MARK: - Beyond the vectors

    func test_paragraphs_noCues_isEmpty() {
        XCTAssertEqual(EpisodeNoteTranscript.paragraphs([]), [])
    }

    func test_paragraphs_manyEqualStarts_keepSourceOrder() {
        // 200 cues at one start. The sort breaks ties by source index, so the joined text is the source order.
        let texts = (0..<200).map { "c\($0)" }
        let cues = texts.map { EpisodeNoteCue(start: 5, duration: 1, text: $0, speaker: nil) }
        XCTAssertEqual(EpisodeNoteTranscript.paragraphs(cues), [EpisodeNoteParagraph(start: 5, speaker: nil, text: texts.joined(separator: " "))])
    }

    func test_paragraphs_untimedTranscript_neverMergesIntoOneGiantParagraph() {
        let cues = (0..<500).map { EpisodeNoteCue(start: 0, duration: 0, text: "line \($0)", speaker: nil) }
        let paragraphs = EpisodeNoteTranscript.paragraphs(cues)
        XCTAssertEqual(paragraphs.count, 500, "EDGE: every cue at start 0 stays its own paragraph")
        XCTAssertTrue(paragraphs.allSatisfy { $0.start == nil }, "EDGE: an untimed paragraph has no timestamp")
    }

    func test_paragraphs_untimedSingleCue_splitsEveryBlankLineSeparatedBlock() {
        // A plain-text transcript without timestamps parses to ONE cue (amendment A8).
        let blocks = (0..<5_000).map { "block \($0) line one\nblock \($0) line two" }
        let cue = EpisodeNoteCue(start: 0, duration: 0, text: blocks.joined(separator: "\n\n"), speaker: nil)
        let paragraphs = EpisodeNoteTranscript.paragraphs([cue])
        XCTAssertEqual(paragraphs.count, 5_000)
        XCTAssertEqual(paragraphs.first, EpisodeNoteParagraph(start: nil, speaker: nil, text: "block 0 line one block 0 line two"))
        XCTAssertEqual(paragraphs.last?.text, "block 4999 line one block 4999 line two")
        XCTAssertTrue(paragraphs.allSatisfy { $0.start == nil })
    }

    func test_paragraphs_nonFiniteAndNegativeStarts_neverTrap() {
        let bad: [Double] = [.nan, .infinity, -.infinity, -1, -0.5]
        let cues = bad.map { EpisodeNoteCue(start: $0, duration: .nan, text: "x", speaker: nil) }
            + [EpisodeNoteCue(start: 3, duration: .infinity, text: "kept", speaker: nil)]
        XCTAssertEqual(EpisodeNoteTranscript.paragraphs(cues), [EpisodeNoteParagraph(start: 3, speaker: nil, text: "kept")])
    }
}
