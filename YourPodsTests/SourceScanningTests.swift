import XCTest

/// The scanner every source guard shares. It is the whole test: a masker that leaks a string's
/// text, or an arm dropper that keeps an iOS arm, makes each guard built on it pass or fail for
/// the wrong reason. So its own behaviour is a table.
final class SourceScanningTests: XCTestCase {

    func test_masked_blanksCommentsAndStringText_butKeepsCodeAndLength() {
        let rows: [(why: String, source: String, present: [String], absent: [String])] = [
            ("a control name inside a string is not code", #"let s = "Button { }"; Menu {"#, ["Menu {"], ["Button"]),
            ("a line comment is blanked", #"Text("x") // Button {"#, ["Text("], ["Button"]),
            ("a nested block comment is blanked", "/* a /* Button */ b */ Link(", ["Link("], ["Button"]),
            ("an escaped quote doesn't end the string", #"Text("say \"Button\""); Toggle("#, ["Toggle("], ["Button"]),
            ("interpolated code stays, its nested literal doesn't", #"Text("n \(Image(systemName: "gear"))")"#,
             ["Image(systemName:"], ["gear"]),
            ("a // inside a string isn't a comment", #"let u = "https://a"; NavigationLink("#, ["NavigationLink("], ["https"]),
        ]
        for row in rows {
            let masked = String(SourceScanning.masked(row.source))
            for text in row.present { XCTAssertTrue(masked.contains(text), "\(row.why): \(text) missing from \(masked)") }
            for text in row.absent { XCTAssertFalse(masked.contains(text), "\(row.why): \(text) leaked into \(masked)") }
            XCTAssertEqual(masked.count, row.source.count, "\(row.why): length changed")
        }
    }

    func test_masked_keepsNewlines() {
        let source = "a\n// c\nb \"x\ny\"\n"
        XCTAssertEqual(SourceScanning.masked(source).filter { $0 == "\n" }.count, source.filter { $0 == "\n" }.count)
    }

    func test_masked_withKeepStrings_keepsTheWordsButStillBlanksComments() {
        let masked = String(SourceScanning.masked(#"Text("Tap to play") // Tap"#, keepStrings: true))
        XCTAssertTrue(masked.contains("Tap to play"))
        XCTAssertEqual(masked.components(separatedBy: "Tap").count - 1, 1, "the comment's Tap must be blanked")
    }

    func test_dropIOSOnlyArms_keepsWhatTheMacCompiles() {
        let rows: [(why: String, source: String, kept: [String], dropped: [String])] = [
            ("iOS arm dropped, else kept", "#if os(iOS)\nA\n#else\nB\n#endif", ["B"], ["A"]),
            ("macOS arm kept, else dropped", "#if os(macOS)\nA\n#else\nB\n#endif", ["A"], ["B"]),
            ("!os(macOS) is iOS", "#if !os(macOS)\nA\n#endif", [], ["A"]),
            ("canImport(UIKit) is iOS", "#if canImport(UIKit)\nA\n#endif", [], ["A"]),
            ("an unknown condition keeps both arms", "#if DEBUG\nA\n#else\nB\n#endif", ["A", "B"], []),
            ("an iOS arm nested in a macOS arm", "#if os(macOS)\n#if os(iOS)\nA\n#endif\nB\n#endif", ["B"], ["A"]),
            ("an elseif arm is kept", "#if canImport(UIKit)\nA\n#elseif os(macOS)\nB\n#endif", ["B"], ["A"]),
        ]
        for row in rows {
            let result = SourceScanning.dropIOSOnlyArms(Array(row.source))
            let text = String(result)
            for kept in row.kept { XCTAssertTrue(text.contains(kept), "\(row.why): \(kept) was dropped") }
            for dropped in row.dropped { XCTAssertFalse(text.contains(dropped), "\(row.why): \(dropped) was kept") }
            XCTAssertEqual(result.filter { $0 == "\n" }.count, row.source.filter { $0 == "\n" }.count, "\(row.why): line count changed")
        }
    }

    func test_matching_findsTheClosingDelimiterThroughNesting() {
        let text = Array("a(b(c){d}[e])f")
        XCTAssertEqual(SourceScanning.matching(text, open: 1), 12)   // a( … )
        XCTAssertEqual(SourceScanning.matching(text, open: 3), 5)    // b( … )
        XCTAssertEqual(SourceScanning.matching(text, open: 6), 8)    // { … }
        XCTAssertEqual(SourceScanning.matching(text, open: 9), 11)   // [ … ]
        XCTAssertNil(SourceScanning.matching(Array("(("), open: 0))
    }

    func test_wordEnd_wantsAWholeWordThatIsNotAMember() {
        let text = Array("Button .Button ButtonStyle xButton")
        XCTAssertEqual(SourceScanning.wordEnd(text, at: 0, "Button"), 6)
        XCTAssertNil(SourceScanning.wordEnd(text, at: 8, "Button"), "a member")
        XCTAssertNil(SourceScanning.wordEnd(text, at: 15, "Button"), "a longer identifier")
        XCTAssertNil(SourceScanning.wordEnd(text, at: 28, "Button"), "inside an identifier")
    }

    func test_line_andIndices() {
        let text = Array("a\nb\n.onTapGesture")
        XCTAssertEqual(SourceScanning.indices(of: ".onTapGesture", in: text), [4])
        XCTAssertEqual(SourceScanning.line(of: 4, in: text), 3)
    }

    func test_masked_blanksCommentsInsideInterpolation_andPreservesFollowingExpression() {
        let prefix = #"Text("n \(value "#
        let suffix = #" + realExpression + String("live"))")"#
        let rows: [(why: String, source: String)] = [
            ("line comment with a quote and parenthesis", prefix + "// Button { \"ignored )\"\n" + suffix),
            ("block comment with a quote and parenthesis", prefix + #"/* Button { "ignored )" */"# + suffix),
            ("nested block comment with quotes and parentheses", prefix + #"/* outer /* Button { ) */ "ignored )" */"# + suffix),
        ]

        for row in rows {
            for keepStrings in [false, true] {
                let masked = String(SourceScanning.masked(row.source, keepStrings: keepStrings))
                XCTAssertFalse(masked.contains("Button"), "\(row.why), keepStrings=\(keepStrings): comment text leaked")
                XCTAssertFalse(masked.contains("ignored"), "\(row.why), keepStrings=\(keepStrings): quoted comment text leaked")
                XCTAssertTrue(masked.contains("realExpression"), "\(row.why), keepStrings=\(keepStrings): following expression was lost")
                XCTAssertEqual(masked.count, row.source.count, "\(row.why), keepStrings=\(keepStrings): length changed")
                if keepStrings {
                    XCTAssertTrue(masked.contains(#""live""#), "\(row.why): expression literal was lost")
                } else {
                    XCTAssertFalse(masked.contains("live"), "\(row.why): nested literal text leaked")
                }
            }
        }
    }
}
