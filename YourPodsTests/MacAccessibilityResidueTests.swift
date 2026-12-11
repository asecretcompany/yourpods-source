import XCTest

/// Source pins for the Mac accessibility residue. Each pins a structure; whether VoiceOver or the keyboard then
/// behaves is a real-Mac check.
final class MacAccessibilityResidueTests: XCTestCase {

    /// The Mac-compiled text of `suffix` (a path ending), string contents kept.
    private func text(_ suffix: String) throws -> String {
        let files = try SourceScanning.swiftSources(under: ["YourPods/YourPods"])
        let file = try XCTUnwrap(files.first { $0.path.hasSuffix(suffix) }, "\(suffix) not found")
        return String(SourceScanning.prepared(file.text, keepStrings: true))
    }

    /// The part of `text` after the first `marker`, or the whole text if there is none.
    private func after(_ marker: String, in text: String) -> String {
        text.components(separatedBy: marker).dropFirst().first ?? ""
    }

    func test_sheetsThatHadNoDismissControl_haveDoneOnTheMac() throws {
        let rows: [(file: String, marker: String)] = [
            ("Views/Components/NowPlayingBar.swift", "private struct SpeedPickerSheet"),
            ("Views/PlayerView.swift", "private struct SpeedPickerView"),
            ("Views/Import/ImportSourceView.swift", "struct ImportSourceView"),
            ("Views/Import/ImportAttentionView.swift", "struct ImportAttentionView"),
        ]
        for row in rows {
            let sheet = Self.sheetBody(after: row.marker, in: try text(row.file))
            XCTAssertTrue(Self.hasMacDoneDismissControl(in: sheet),
                          "\(row.file): a sheet with no Done leaves Esc as the only way out on the Mac")
        }
    }

    func test_doneDismissDetector_recognizesLiveMacControls_withoutAcceptingOtherActions() {
        let rows: [(why: String, source: String, expected: Bool)] = [
            ("existing plain text Done", #"Button("Done") { dismiss() }"#, true),
            ("adaptive close keeps Done text on Mac", #"AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { dismiss() }"#, true),
            ("Mac-only plain Done", "#if os(macOS)\nButton(\"Done\") { dismiss() }\n#endif", true),
            ("multiline adaptive arguments", "AdaptiveToolbarButton(\n  \"Done\",\n  systemImage: \"xmark\",\n  semantic: .close\n) { dismiss() }", true),
            ("confirmation role is not the close control", #"AdaptiveToolbarButton("Done", systemImage: "checkmark", semantic: .confirm) { dismiss() }"#, false),
            ("Cancel does not supply Done", #"AdaptiveToolbarButton("Cancel", systemImage: "xmark", semantic: .cancel) { dismiss() }"#, false),
            ("plain Done with no dismiss", #"Button("Done") { save() }"#, false),
            ("adaptive Done with no dismiss", #"AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { }"#, false),
            ("comment is not a control", #"// Button("Done") { dismiss() }"#, false),
            ("string example is not a control", #"let example = "Button(\"Done\") { dismiss() }""#, false),
            ("iOS-only Done does not serve Mac", "#if os(iOS)\nButton(\"Done\") { dismiss() }\n#endif", false),
        ]
        for row in rows {
            XCTAssertEqual(Self.hasMacDoneDismissControl(in: row.source), row.expected, row.why)
        }
    }

    func test_doneDismissDetector_doesNotBorrowDoneFromAnotherSheet() {
        let source = #"""
        struct MissingDoneSheet: View { Text("Import") }
        struct OtherSheet: View { Button("Done") { dismiss() } }
        """#
        let missing = Self.sheetBody(after: "struct MissingDoneSheet", in: source)
        XCTAssertFalse(Self.hasMacDoneDismissControl(in: missing))
        let other = Self.sheetBody(after: "struct OtherSheet", in: source)
        XCTAssertTrue(Self.hasMacDoneDismissControl(in: other))
    }

    func test_adaptiveDone_keepsMacTextAction_andImportReviewKeepsItsEscapeGuard() throws {
        let helper = try text("Views/Components/AdaptiveToolbarButton.swift")
        XCTAssertTrue(helper.contains("private let title: LocalizedStringResource"))
        XCTAssertTrue(helper.contains("textButton"))
        XCTAssertTrue(helper.contains("Button(title, role: semantic == .cancel ? .cancel : nil, action: action)"),
                      "The Mac close must retain the original text and caller action")
        XCTAssertFalse(helper.contains("Button(role: .close"), "The iOS icon branch must not replace Mac Done text")
        XCTAssertFalse(helper.contains("dismiss()"), "Only the caller may perform dismissal")
        let source = try text("Views/Import/ImportSourceView.swift")
        XCTAssertTrue(source.contains(".interactiveDismissDisabled(presentation == .onboarding || importer.review != nil)"),
                      "Esc must remain disabled while onboarding or an import review owns unfinished choices")
    }

    /// Recognize the two actual Done/dismiss spellings after removing iOS-only code and examples.
    /// The helper's real Mac text/action forwarding is pinned separately above.
    private static func hasMacDoneDismissControl(in source: String) -> Bool {
        let text = SourceScanning.prepared(source, keepStrings: true)
        let code = SourceScanning.masked(String(text))
        for name in ["Button", "AdaptiveToolbarButton"] {
            for start in SourceScanning.indices(of: name, in: code) {
                guard let end = SourceScanning.wordEnd(code, at: start, name),
                      let open = code[end...].firstIndex(where: { !$0.isWhitespace }), code[open] == "(",
                      let close = SourceScanning.matching(code, open: open) else { continue }
                let args = String(text[(open + 1)..<close]).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard args.split(separator: ",", maxSplits: 1).first == #""Done""#,
                      name == "Button" || args.hasSuffix("semantic: .close"),
                      let action = code[(close + 1)...].firstIndex(where: { !$0.isWhitespace }), code[action] == "{",
                      let actionEnd = SourceScanning.matching(code, open: action) else { continue }
                let body = String(code[(action + 1)..<actionEnd]).filter { !$0.isWhitespace }
                if body == "dismiss()" { return true }
            }
        }
        return false
    }

    /// Scope the Done requirement to the named sheet, rather than a later sibling declaration.
    private static func sheetBody(after marker: String, in source: String) -> String {
        let code = SourceScanning.masked(source)
        guard let start = SourceScanning.indices(of: marker, in: code).first,
              let open = code[start...].firstIndex(of: "{"),
              let close = SourceScanning.matching(code, open: open) else { return "" }
        return String(Array(source)[open...close])
    }

    func test_banners_keepTheirButtonOutsideTheMessageElement() throws {
        let banners = try text("Views/Components/OfflineBanner.swift")
        let parts = banners.components(separatedBy: "struct PlaybackErrorBanner")
        XCTAssertEqual(parts.count, 2, "OfflineBanner.swift no longer holds both banners")
        for (name, part) in [("OfflineBanner", parts[0]), ("PlaybackErrorBanner", parts[1])] {
            let ignore = try XCTUnwrap(part.range(of: ".accessibilityElement(children: .ignore)"), "\(name): no ignored message")
            let retry = try XCTUnwrap(part.range(of: "if let onRetry"), "\(name): no Retry")
            XCTAssertLessThan(ignore.lowerBound, retry.lowerBound,
                              "\(name): the ignored element comes after Retry, so it swallows the button")
        }
        let home = after("struct SyncErrorBanner", in: try text("Views/HomeView.swift"))
        let element = try XCTUnwrap(home.range(of: ".accessibilityElement("), "SyncErrorBanner: no accessibility element")
        let dismiss = try XCTUnwrap(home.range(of: "onDismiss()"), "SyncErrorBanner: no Dismiss")
        XCTAssertLessThan(element.lowerBound, dismiss.lowerBound,
                          "SyncErrorBanner: its element comes after Dismiss, so it swallows the button")
    }

    func test_currentChapterAndTranscriptLine_areMarkedSelected() throws {
        for file in ["Views/Components/ChapterListSheet.swift", "Views/Components/TranscriptListSheet.swift"] {
            XCTAssertTrue(try text(file).contains(".accessibilityAddTraits(isCurrent ? .isSelected : [])"),
                          "\(file): the current row is bold, tinted and glyphed — colour VoiceOver cannot see")
        }
    }

    func test_homeNowPlayingCard_offersChaptersAsAnAction() throws {
        XCTAssertTrue(try text("Views/Home/NowPlayingSection.swift").contains(#"Button("Chapters")"#),
                      "the Home card's chapters are mouse long-press only")
    }

    func test_addByLinkField_submitsOnReturn() throws {
        let search = try text("Views/PodcastSearchView.swift")
        let field = after(#"TextField("RSS feed URL""#, in: search)
        XCTAssertTrue(field.contains(".onSubmit {"), "Return in the feed URL field does nothing")
    }

    func test_feedCacheSlider_isNamed_andStatCardsAreOneElement() throws {
        XCTAssertTrue(try text("Views/SettingsView.swift").contains(#".accessibilityLabel("Cache Duration: \(settings.feedCacheDurationHours) hours")"#),
                      "the Feed Cache slider has no name")
        let history = try text("Views/HistoryView.swift")
        XCTAssertTrue(after("private struct StatCard", in: history).contains(".accessibilityElement(children: .combine)"),
                      "a stat card reads as three separate elements")
        XCTAssertTrue(history.contains(".accessibilityAddTraits(.isHeader)"), "Top Podcasts is not a heading")
    }
}
