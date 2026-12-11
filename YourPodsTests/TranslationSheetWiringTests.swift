import XCTest
@testable import YourPods

/// Source scans: translated text is display only, and only two files may name Apple's framework. A SwiftUI view cannot be built in a
/// test without the whole app behind it, so the wiring is read from the source, as `UltraSurfaceWiringTests` does. The rules the
/// page applies (which links open, when the translated notes draw) are pure and are tested for real in `TranslationSheetRulesTests`.
final class TranslationSheetWiringTests: XCTestCase {
    private static let sheet = "YourPods/YourPods/Views/EpisodeDetailSheet.swift"
    private static let adapter = "YourPods/YourPods/Services/Translation/AppleTranslation.swift"
    private static let bar = "YourPods/YourPods/Views/Translation/TranslationBar.swift"
    private static let chapters = "YourPods/YourPods/Views/Components/ChapterListSheet.swift"

    private func repoRoot() -> URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }
    private func source(_ path: String) throws -> String { try String(contentsOf: repoRoot().appendingPathComponent(path), encoding: .utf8) }
    private func productionSwiftFiles() throws -> [String] {
        let base = repoRoot().appendingPathComponent("YourPods/YourPods")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil))
        return enumerator.compactMap { ($0 as? URL)?.path }.filter { $0.hasSuffix(".swift") }.map { String($0.dropFirst(repoRoot().path.count + 1)) }
    }

    /// The two scans below are plain `contains`, comments included, so each has a matcher the positive controls can aim at.
    private static func namesAppleTranslation(_ text: String) -> Bool {
        text.contains("import Translation") || text.contains("TranslationSession") || text.contains("LanguageAvailability(")
    }
    private static func readsTranslatedText(_ text: String) -> Bool {
        text.contains("TranslationOverlay.") || text.contains("translation.translated")
    }

    // MARK: - The scans see the tree

    func test_theScan_coversTheProductionTree() throws {
        let files = try productionSwiftFiles()
        XCTAssertTrue(files.contains(Self.sheet), "the scan must reach the episode sheet")
        XCTAssertTrue(files.contains("YourPods/YourPods/Mac/MacSettingsWindow.swift"), "the scan must reach the Mac sources")
        XCTAssertGreaterThan(files.count, 300, "the scan found \(files.count) files; 451 are expected")
    }

    // MARK: - The job and the framework

    func test_theSheet_runsTheJobInsideTranslationTask_throughTheAdapter() throws {
        let sheet = try source(Self.sheet)
        XCTAssertTrue(sheet.contains(".translationTask(translationConfig)"))
        XCTAssertTrue(sheet.contains("AppleSessionTranslator(session: session)"))
        XCTAssertTrue(sheet.contains("session.prepareTranslation()"))
        XCTAssertTrue(sheet.contains(".task(id: translationTaskKey(for: subject)) { await loadTranslation(for: subject) }"),
                      "the body hands its one subject down; nothing else builds one")
    }

    func test_onlyTheAdapterAndTheSheet_nameAppleTranslation() throws {
        XCTAssertTrue(Self.namesAppleTranslation("import Translation"), "control: the matcher sees the import")
        XCTAssertTrue(Self.namesAppleTranslation("let s: TranslationSession"), "control: the matcher sees the session type")
        XCTAssertTrue(Self.namesAppleTranslation("LanguageAvailability()"), "control: the matcher sees the availability type")
        XCTAssertFalse(Self.namesAppleTranslation("// Apple's session"), "control: the matcher does not fire on the safe wording")
        let allowed: Set<String> = [Self.adapter, Self.sheet]
        let offenders = try productionSwiftFiles().filter { !allowed.contains($0) }.filter { path in
            Self.namesAppleTranslation(try source(path))
        }
        XCTAssertEqual(offenders, [])
    }

    // MARK: - Display only

    func test_translatedText_reachesOnlyTheScreen() throws {
        XCTAssertTrue(Self.readsTranslatedText("TranslationOverlay.title(a, b)"), "control: the matcher sees the overlay")
        XCTAssertTrue(Self.readsTranslatedText("let t = translation.translated"), "control: the matcher sees the model's text")
        XCTAssertFalse(Self.readsTranslatedText("let t = translation.chapterTitleOverlay"), "control: the stored overlays are not the text")
        let allowed: Set<String> = [
            Self.sheet, Self.bar, Self.chapters,
            "YourPods/YourPods/Services/Translation/TranslationOverlay.swift",
            "YourPods/YourPods/State/EpisodeTranslationModel.swift",
            // The All tab's chapter rows draw a chapter's translated title by its start, exactly as ChapterListSheet does. The one
            // lookup is `TranslationOverlay.chapterTitle(for:in:)` on the finished overlay the sheet hands down; nothing else of it is read.
            "YourPods/YourPods/Views/Ultra/UltraChaptersSection.swift",
        ]
        let offenders = try productionSwiftFiles().filter { !allowed.contains($0) }.filter { path in
            Self.readsTranslatedText(try source(path))
        }
        XCTAssertEqual(offenders, [])
    }

    func test_notesRunsClipsAndShares_keepTheOriginals() throws {
        let overlaid = #"UltraClip(QueueMenu|ShareButton)\([^\n]*overlay"#
        XCTAssertNotNil("UltraClipShareButton(run: UltraRun(topic: topic), overlay: o)".range(of: overlaid, options: .regularExpression),
                        "control: the pattern sees an overlay handed to a share button")
        let chapters = try source(Self.chapters)
        XCTAssertFalse(chapters.contains("chapterTitle: TranslationOverlay"), "a note records the chapter's own title")
        let topics = try source("YourPods/YourPods/Views/Ultra/UltraTopicsView.swift")
        let moments = try source("YourPods/YourPods/Views/Ultra/UltraMomentsView.swift")
        XCTAssertTrue(topics.contains("UltraRun(topic: topic)"), "a run is built from the original topic")
        for text in [topics, moments] {
            XCTAssertFalse(text.contains("UltraRun(topic: overlay") || text.contains("UltraRun(moment: overlay"))
            XCTAssertFalse(text.range(of: overlaid, options: .regularExpression) != nil, "Up Next rows and shares carry the original")
        }
    }

    func test_theDescription_isNeverParsedForChaptersFromTheTranslation() throws {
        let sheet = try source(Self.sheet)
        XCTAssertTrue(sheet.contains("description: episode.episodeDescription)"), "chapters come from the original notes")
        XCTAssertFalse(sheet.contains("description: translation"))
    }

    /// A note's quote is the line the listener saw (a translation when made on a translated line); shown verbatim, never re-derived.
    func test_aNotesQuote_isShownVerbatim_andNotCalledUntranslated() throws {
        let editor = try source("YourPods/YourPods/Views/Components/AddEditNoteSheet.swift")
        XCTAssertTrue(editor.contains("Text(verbatim: transcriptText)"))
        XCTAssertFalse(editor.contains("never translated"))
        XCTAssertTrue(editor.contains("The quoted line exactly as the listener saw it"), "the comment says what the quote is")
    }

    // MARK: - The model's stored overlays

    /// The sheet re-renders on every playback tick: it reads the model's stored overlays and builds none.
    func test_theSheet_readsTheModelsStoredOverlays_andNeverBuildsThem() throws {
        let sheet = try source(Self.sheet)
        XCTAssertTrue(sheet.contains("titleOverlay: translation.showsTranslation ? translation.chapterTitleOverlay : [:]"))
        XCTAssertTrue(sheet.contains(".environment(\\.ultraTextOverlay, translation.showsTranslation ? translation.ultraOverlay : nil)"))
        XCTAssertFalse(sheet.contains("TranslationOverlay.chapterTitles("), "the model builds the chapter overlay when its translation changes")
        XCTAssertFalse(sheet.contains("TranslationOverlay.ultra("), "the model builds the Ultra overlay when its translation changes")
        let title = "Text(translation.showsTranslation ? TranslationOverlay.title(episode.title, translation.translated) : episode.title)"
        XCTAssertTrue(sheet.contains(title), "the title is one cheap lookup that falls back to the episode's own")
    }

    func test_theChapterRows_lookUpTheStoredOverlay_andFallBackToTheirOwnTitle() throws {
        let chapters = try source(Self.chapters)
        XCTAssertTrue(chapters.contains("Text(TranslationOverlay.chapterTitle(for: chapter, in: titleOverlay) ?? chapter.title)"))
        XCTAssertFalse(chapters.contains("TranslationOverlay.chapterTitles("), "the list is handed the finished overlay")
        let overlay = try XCTUnwrap(chapters.range(of: "var titleOverlay: [Double: String] = [:]"), "the sheet's overlay member")
        let seek = try XCTUnwrap(chapters.range(of: "let onSeek: (Chapter) -> Void"))
        let note = try XCTUnwrap(chapters.range(of: "var noteEpisode: TranscriptEpisodeDescriptor? = nil"))
        XCTAssertLessThan(note.lowerBound, overlay.lowerBound, "after the members earlier plans added")
        XCTAssertLessThan(overlay.lowerBound, seek.lowerBound, "declared before onSeek, so the trailing closure still binds")
        XCTAssertTrue(chapters.contains("chapterTitle: chapter.title,"), "a note records the chapter's own title")
    }

    func test_theUltraViews_readTheOverlayThroughTheOptionalKey_andFallBackToTheOriginal() throws {
        let environment = try source("YourPods/YourPods/Views/Ultra/UltraEnvironment.swift")
        XCTAssertTrue(environment.contains("private struct UltraTextOverlayKey: EnvironmentKey"))
        XCTAssertTrue(environment.contains("static let defaultValue: UltraTextOverlay? = nil"))
        XCTAssertTrue(environment.contains("var ultraTextOverlay: UltraTextOverlay?"))
        let results = try source("YourPods/YourPods/Views/Ultra/UltraEpisodeResultsView.swift")
        let topics = try source("YourPods/YourPods/Views/Ultra/UltraTopicsView.swift")
        let moments = try source("YourPods/YourPods/Views/Ultra/UltraMomentsView.swift")
        let keyPoints = try source("YourPods/YourPods/Views/Ultra/UltraKeyPointsView.swift")
        for (name, text) in [("results", results), ("topics", topics), ("moments", moments), ("keyPoints", keyPoints)] {
            XCTAssertTrue(text.contains("@Environment(\\.ultraTextOverlay) private var overlay"), "\(name) reads the optional key")
            XCTAssertFalse(text.contains("TranslationOverlay.ultra("), "\(name) is handed the finished overlay")
        }
        XCTAssertTrue(results.contains("Text(overlay?.summary ?? summary)"))
        XCTAssertTrue(results.contains("Text(overlay?.keyPoint(at: index, of: keyPoints.count) ?? point)"))
        XCTAssertTrue(topics.contains("let title = overlay?.topicTitles[topic.id] ?? topic.title"))
        XCTAssertTrue(topics.contains("Text(overlay?.topicSummaries[topic.id] ?? summary)"))
        XCTAssertTrue(topics.contains("UltraRowPlayButton(state: state, kind: .topic, title: title)"))
        XCTAssertTrue(moments.contains("let title = overlay?.momentTitles[moment.id] ?? moment.title"))
        XCTAssertTrue(moments.contains("let topicTitle = overlay?.topicTitles[topic.id] ?? topic.title"))
        XCTAssertTrue(moments.contains("UltraRowPlayButton(state: mine, kind: .moment, title: title)"))
        XCTAssertTrue(moments.contains("UltraResultsCopy.hearWholeLabel(state: topicMine, title: topicTitle)"))
        XCTAssertTrue(moments.contains("Text(quote)"), "a moment's quote is the speaker's own words and is never translated")
    }

    // MARK: - The notes

    func test_theTranslatedNotes_areRenderedInATask_keyedByTheModelsRevision() throws {
        let sheet = try source(Self.sheet)
        XCTAssertTrue(sheet.contains(".task(id: translation.loadRevision) {"), "an Int that moves when the translation changes; never the notes' text")
        XCTAssertFalse(sheet.contains("id: translation.translated?.descriptionHtml"), "comparing the notes' HTML on every tick is avoidable")
        XCTAssertTrue(sheet.contains("EpisodeDetailSheetHelper.translatedNotes(html: translation.translated?.descriptionHtml)"))
        XCTAssertTrue(sheet.contains("$0.htmlAttributedString()"), "the WebKit-backed render happens in the task, never in the body")
    }

    func test_theTranslatedNotes_drawOnlyWhileTheEpisodeStillHasNotes() throws {
        // `hasNotes: hasShowNotes` also appears where the results are built, so the whole call is the needle.
        let squeezed = try source(Self.sheet).filter { !$0.isWhitespace }
        XCTAssertTrue(squeezed.contains("EpisodeDetailSheetHelper.translatedNotesToDraw(translatedDescription,showsTranslation:translation.showsTranslation,hasNotes:description.contains(where:{!$0.isWhitespace}))"),
                      "the description section asks the rule, and the episode's own notes decide; the check stops at the first visible character and copies nothing, since it runs on every tick")
    }

    func test_bothNotesTexts_openOnlyTheWebsLinkSchemes() throws {
        let sheet = try source(Self.sheet)
        XCTAssertEqual(sheet.components(separatedBy: ".environment(\\.openURL, Self.showNotesLinks)").count - 1, 2,
                       "the original notes and the translated notes both filter their links")
        // One action for the type, not a new closure-backed value on every body pass (the page re-renders with each playback tick).
        // Internal, not private: the show page's description opens its links through the same action (selectable text, 2026-12-06).
        XCTAssertTrue(sheet.contains("    static let showNotesLinks = OpenURLAction { url in"))
        XCTAssertFalse(sheet.contains("var showNotesLinks"), "a computed property builds a new action on every body evaluation")
        XCTAssertTrue(sheet.contains("EpisodeDetailSheetHelper.allowsShowNotesLink(url)"))
        XCTAssertTrue(sheet.contains("return .systemAction"))
        XCTAssertTrue(sheet.contains("return .discarded"))
    }

    /// The translated values live in locals (`title`, `topicTitle`), so the guard follows the locals as well as the word `overlay`: each may
    /// reach only its `Text`, the row's play button (which uses it for a VoiceOver label) and the whole-topic button's label. A run, an
    /// Up Next clip or a share built with one would put translated text where the original belongs.
    func test_theTranslatedLocalsAndOverlayReads_reachOnlyTheirTextAndLabels() throws {
        let topics = try source("YourPods/YourPods/Views/Ultra/UltraTopicsView.swift")
        let moments = try source("YourPods/YourPods/Views/Ultra/UltraMomentsView.swift")
        let results = try source("YourPods/YourPods/Views/Ultra/UltraEpisodeResultsView.swift")
        let keyPoints = try source("YourPods/YourPods/Views/Ultra/UltraKeyPointsView.swift")
        let topicRow = try XCTUnwrap(Self.body(of: "struct UltraTopicRow", in: topics))
        let momentRow = try XCTUnwrap(Self.body(of: "struct UltraMomentRow", in: moments))
        let card = try XCTUnwrap(Self.body(of: "struct UltraSourceCard", in: keyPoints))

        // Positive control: the same function, on a row that hands the translated title to a share button on a continuation line.
        let planted = """
        let title = overlay?.topicTitles[topic.id] ?? topic.title
        Text(title)
        UltraClipShareButton(run: UltraRun(topic: topic), source: source,
                             title: title)
        """
        XCTAssertEqual(Self.valueUses(of: "title", in: planted),
                       ["let title = overlay?.topicTitles[topic.id] ?? topic.title", "Text(title)", "title: title)"],
                       "control: a use on a continuation line is seen")
        XCTAssertEqual(Self.valueUses(of: "title", in: "// the title of the row\nlet x = topic.title\nUltraRowPlayButton(kind: .topic, title: topic.title)"), [],
                       "control: comments, members and argument labels are not uses of the local")

        XCTAssertEqual(Self.valueUses(of: "title", in: topicRow), [
            "let title = overlay?.topicTitles[topic.id] ?? topic.title",
            "Text(title)",
            "UltraRowPlayButton(state: state, kind: .topic, title: title) {",
        ], "the topic row's translated title reaches its Text and its play button only")
        XCTAssertEqual(Self.valueUses(of: "title", in: momentRow), [
            "let title = overlay?.momentTitles[moment.id] ?? moment.title",
            "Text(title)",
            "UltraRowPlayButton(state: mine, kind: .moment, title: title) {",
        ], "the moment row's translated title reaches its Text and its play button only")
        XCTAssertEqual(Self.valueUses(of: "topicTitle", in: momentRow), [
            "let topicTitle = overlay?.topicTitles[topic.id] ?? topic.title",
            ".accessibilityLabel(UltraResultsCopy.hearWholeLabel(state: topicMine, title: topicTitle))",
        ], "the translated topic title reaches the whole-topic button's label only")
        // A key point's source card: the translated clip title reaches only the card's Text and its play button's label, and the
        // translated topic title only the whole-topic button's label. The card's run, "+" and run source are built from the original model.
        XCTAssertEqual(Self.valueUses(of: "title", in: card), [
            "let title = switch clip {",
            "Text(title)",
            "UltraRowPlayButton(state: mine, kind: kind, title: title) {",
        ], "the card's translated title reaches its Text and its play button only")
        XCTAssertEqual(Self.valueUses(of: "topicTitle", in: card), [
            "let topicTitle = overlay?.topicTitles[topic.id] ?? topic.title",
            ".accessibilityLabel(UltraResultsCopy.hearWholeLabel(state: topicMine, title: topicTitle))",
        ], "the card's translated topic title reaches the whole-topic button's label only")
        // And every read of the overlay itself is one of the known display sites.
        XCTAssertEqual(Self.valueUses(of: "overlay", in: topics), [
            "@Environment(\\.ultraTextOverlay) private var overlay",
            "let title = overlay?.topicTitles[topic.id] ?? topic.title",
            "Text(overlay?.topicSummaries[topic.id] ?? summary)",
        ])
        XCTAssertEqual(Self.valueUses(of: "overlay", in: moments), [
            "@Environment(\\.ultraTextOverlay) private var overlay",
            "let title = overlay?.momentTitles[moment.id] ?? moment.title",
            "let topicTitle = overlay?.topicTitles[topic.id] ?? topic.title",
        ])
        XCTAssertEqual(Self.valueUses(of: "overlay", in: results), [
            "@Environment(\\.ultraTextOverlay) private var overlay",
            "let block = UltraResultsLayout.summaryBlock(tab: current, bottomLine: result.bottomLine, hasSummary: !(result.summary ?? \"\").isEmpty, summaryTranslated: overlay?.summary != nil)",
            "Text(overlay?.summary ?? summary)",
            "Text(overlay?.keyPoint(at: index, of: keyPoints.count) ?? point)",
        ])
        XCTAssertEqual(Self.valueUses(of: "overlay", in: keyPoints), [
            "@Environment(\\.ultraTextOverlay) private var overlay",
            "text: UltraResultsLayout.keyPointText(at: index, details: details, keyPoints: keyPoints, overlay: overlay),",
            "@Environment(\\.ultraTextOverlay) private var overlay",
            "case .moment(let moment, _): overlay?.momentTitles[moment.id] ?? moment.title",
            "case .topic(let topic, _): overlay?.topicTitles[topic.id] ?? topic.title",
            "let topicTitle = overlay?.topicTitles[topic.id] ?? topic.title",
        ], "the key points' text reads the overlay by position through the layout, and the card reads it for its titles")
    }

    /// The lines of `text`, comments dropped, that use `name` as a value: not as an argument label (`title:`), a member (`topic.title`) or
    /// part of a longer word.
    private static func valueUses(of name: String, in text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
            .filter { $0.range(of: "(?<![\\w.])\(name)(?![\\w:])", options: .regularExpression) != nil }
    }

    func test_pullDownOnMac_hasOneSharedDefinition_usedByBothMenus() throws {
        let definition = "func pullDownOnMac()"
        XCTAssertTrue("    func pullDownOnMac() -> some View {".contains(definition), "control: the needle sees a definition")
        let defining = try productionSwiftFiles().filter { try source($0).contains(definition) }
        XCTAssertEqual(defining, ["YourPods/YourPods/Utils/PlatformCompat.swift"], "one shared definition, beside the other Mac-safe modifiers")
        for user in [Self.bar, "YourPods/YourPods/Views/Ultra/UltraClipQueueMenu.swift"] {
            XCTAssertTrue(try source(user).contains(".pullDownOnMac()"), "\(user) uses it")
        }
    }

    func test_theEmptyTranslatedNotes_areLogged_beforeTheOriginalShows() throws {
        let helper = try source("YourPods/YourPods/Views/EpisodeDetailSheetHelper.swift")
        let rule = try XCTUnwrap(Self.body(of: "static func translatedNotes(html: String?", in: helper))
        XCTAssertEqual(rule.components(separatedBy: "translationLog.debug(").count - 1, 2,
                       "an empty string and a render with nothing to read each log before they return nil; a missing translation is the designed default")
        XCTAssertTrue(helper.contains(#"Logger(subsystem: "com.yourpods", category: "translation")"#))
    }

    // MARK: - The task, the session and the announcements

    func test_theTaskKey_isCheap_andTheLoadWaitsForTheText() throws {
        let sheet = try source(Self.sheet)
        let key = try XCTUnwrap(Self.body(of: "private func translationTaskKey(for subject: UltraSubject?) -> String", in: sheet))
        for part in ["textLoaded", "translationTarget", "settings.translateAuto", "generation", "shown.chapters.count", "shown.isUltra"] {
            XCTAssertTrue(key.contains(part), "the key names \(part)")
        }
        XCTAssertFalse(key.contains("currentPosition"), "no playback tick restarts the load")
        XCTAssertFalse(key.contains("hash"), "the key is a short string, never a hash")
        let load = try XCTUnwrap(Self.body(of: "private func loadTranslation(for subject: UltraSubject?) async", in: sheet))
        XCTAssertTrue(load.contains("guard textLoaded"), "nothing loads before the first task has the chapters and the notes")
        XCTAssertTrue(load.contains("translation.load(library: podcastManager.translations"))
        XCTAssertTrue(load.contains("EpisodeTextSource(episode: episode, chapters: shown.chapters"), "the shown chapters")
        XCTAssertTrue(sheet.contains("textLoaded = true"))
    }

    func test_theSession_isStartedFromTheRequest_andRestartedForTheSamePair() throws {
        let sheet = try source(Self.sheet)
        let start = try XCTUnwrap(Self.body(of: "private func startTranslationSession()", in: sheet))
        XCTAssertTrue(start.contains("translation.request"))
        let squeezed = start.filter { !$0.isWhitespace }
        XCTAssertTrue(squeezed.contains("current:translationConfig.map{EpisodeDetailSheetHelper.LanguagePair(source:$0.source,target:$0.target)}"),
                      "the current pair is the configuration's own")
        XCTAssertTrue(squeezed.contains("wanted:EpisodeDetailSheetHelper.LanguagePair(source:source,target:target)"), "the wanted pair is the request's")
        XCTAssertTrue(squeezed.contains("EpisodeDetailSheetHelper.configurationStep(current:"), "the pure rule decides")
        XCTAssertTrue(squeezed.contains("case.invalidate:translationConfig?.invalidate()case.replace:translationConfig=TranslationSession.Configuration(source:source,target:target)"),
                      "the same pair needs the engine told to run again; any other pair gets a new configuration")
        XCTAssertTrue(sheet.contains(".onChange(of: translation.requestCount) { _, _ in startTranslationSession() }"))
        XCTAssertTrue(sheet.contains(".onChange(of: translation.completedCount)"))
        XCTAssertTrue(sheet.contains("AccessibilityNotification.Announcement(TranslationCopy.done("))
        XCTAssertTrue(sheet.contains("AccessibilityNotification.Announcement(TranslationCopy.failed).post()"))
        XCTAssertTrue(sheet.contains("AccessibilityNotification.Announcement(TranslationCopy.unavailable).post()"))
    }

    func test_theBar_sitsRightAfterTheMetadata() throws {
        let sheet = try source(Self.sheet)
        let squeezed = sheet.filter { !$0.isWhitespace }
        XCTAssertTrue(squeezed.contains("metadataSectionifTranslationBar.hasContent(translation){TranslationBar(model:translation)}"),
                      "under the title and its credits, above the playback section, and absent (no gap) when there is nothing to show")
    }

    // MARK: - The bar

    func test_theBar_saysHowToMakeRoom_onlyAtTheTranslationLimit() throws {
        let bar = (try? source(Self.bar)) ?? ""
        XCTAssertTrue(bar.contains("if model.syncLimitReached"))
        XCTAssertTrue(bar.contains("TranslationCopy.syncLimit"))
    }

    func test_theBar_namesItsMenu_hintsItsButton_andDrawsNothingItDoesNotOwn() throws {
        let bar = (try? source(Self.bar)) ?? ""
        for needle in [".accessibilityLabel(TranslationCopy.options)", ".macTooltip(TranslationCopy.options)",
                       ".frame(width: 44, height: 44)", "Image(systemName: \"ellipsis.circle\")",
                       ".accessibilityHint(TranslationCopy.translateHint(TranslationCopy.languageName(model.target)))",
                       "Task { await model.translateTapped() }", "Task { await model.remove() }",
                       "if model.offersTranslate", "model.isOutOfDate", "model.showOriginal"] {
            XCTAssertTrue(bar.contains(needle), "the bar no longer contains `\(needle)`")
        }
        XCTAssertFalse(bar.contains("translation.translated"), "the bar reads the model's flags, never its text")
        XCTAssertFalse(bar.contains("TranslationSession"), "the bar never names Apple's framework")
    }

    // MARK: - Reading a function's body

    /// The text from `declaration` through the brace that closes it, braces in the parameter list skipped.
    private static func body(of declaration: String, in text: String) -> String? {
        guard let start = text.range(of: declaration) else { return nil }
        var depth = 0
        var opened = false
        var index = start.upperBound
        while index < text.endIndex {
            switch text[index] {
            case "{": depth += 1; opened = true
            case "}":
                depth -= 1
                if opened && depth == 0 { return String(text[start.lowerBound...index]) }
            default: break
            }
            index = text.index(after: index)
        }
        return nil
    }
}

/// The rules the episode page applies around translated text, tested for real (not read from source).
@MainActor
final class TranslationSheetRulesTests: XCTestCase {

    // MARK: - Links in the show notes (P7-M1)

    /// The web opens only `/^(?:https?|mailto):/i`; anything else in a feed's notes is discarded.
    func test_allowsShowNotesLink_matchesTheWebsSchemeList() {
        let rows: [(String, Bool)] = [
            ("http://example.com/a", true), ("https://example.com/a", true), ("HTTPS://example.com/a", true), ("Http://example.com", true),
            ("mailto:host@example.com", true), ("MAILTO:host@example.com", true),
            ("javascript:alert(1)", false), ("JavaScript:alert(1)", false), ("data:text/html;base64,AAAA", false),
            ("file:///etc/passwd", false), ("yourpods://episode/1", false), ("tel:+15551234567", false), ("ftp://example.com/a", false),
            ("itms-apps://apps.apple.com/app/id1", false), ("//example.com/a", false), ("example.com/a", false),
        ]
        for (text, expected) in rows {
            let url = URL(string: text)
            XCTAssertNotNil(url, text)
            XCTAssertEqual(url.map(EpisodeDetailSheetHelper.allowsShowNotesLink), expected, text)
        }
    }

    // MARK: - Translated notes that render to nothing

    func test_translatedNotes_readsAsAbsent_unlessTheRenderedNotesHaveText() {
        let rows: [(html: String?, text: String?, why: String)] = [
            (nil, nil, "no translated notes"),
            ("", nil, "an empty string is absent, as on the web"),
            ("<img src=\"a.png\">", nil, "notes that render to nothing"),
            ("<p> </p>", nil, "notes that render to white space only"),
            ("<p>Hallo</p>", "Hallo", "notes with text"),
        ]
        for row in rows {
            var rendered: [String] = []
            let notes = EpisodeDetailSheetHelper.translatedNotes(html: row.html) { html in
                rendered.append(html)
                return AttributedString(html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
            }
            XCTAssertEqual(notes.map { String($0.characters) }, row.text, row.why)
            if row.html == nil || row.html == "" {
                XCTAssertEqual(rendered, [], "\(row.why): WebKit is not asked to render nothing")
            }
        }
    }

    // MARK: - The engine's configuration

    /// The same pair needs `.translationTask` told to run again; any other pair, or no configuration yet, gets a new one.
    func test_configurationStep_invalidatesTheSamePair_andReplacesAnyOther() {
        typealias Pair = EpisodeDetailSheetHelper.LanguagePair
        let en = Locale.Language(identifier: "en"), nl = Locale.Language(identifier: "nl"), de = Locale.Language(identifier: "de")
        let rows: [(Pair?, Pair, EpisodeDetailSheetHelper.ConfigurationStep, String)] = [
            (Pair(source: en, target: nl), Pair(source: en, target: nl), .invalidate, "the same pair runs again"),
            (Pair(source: nil, target: nl), Pair(source: nil, target: nl), .invalidate, "the same pair with no declared source runs again"),
            (Pair(source: en, target: nl), Pair(source: de, target: nl), .replace, "another source"),
            (Pair(source: en, target: nl), Pair(source: en, target: de), .replace, "another target"),
            (Pair(source: nil, target: nl), Pair(source: en, target: nl), .replace, "a source now known"),
            (Pair(source: en, target: nl), Pair(source: nil, target: nl), .replace, "a source no longer known"),
            (nil, Pair(source: en, target: nl), .replace, "no configuration yet"),
        ]
        for (current, wanted, expected, why) in rows {
            XCTAssertEqual(EpisodeDetailSheetHelper.configurationStep(current: current, wanted: wanted), expected, why)
        }
    }

    // MARK: - Removed notes

    func test_translatedNotesToDraw_needsTheTranslationShown_andNotesOnTheEpisode() {
        let notes = AttributedString("Hallo")
        let rows: [(AttributedString?, Bool, Bool, AttributedString?, String)] = [
            (notes, true, true, notes, "shown, with notes: the translated notes draw"),
            (notes, false, true, nil, "Show original is on: the original draws"),
            (notes, true, false, nil, "the publisher removed the notes: stale translated notes must not draw"),
            (nil, true, true, nil, "nothing was rendered: the original draws"),
        ]
        for (translated, shows, hasNotes, expected, why) in rows {
            XCTAssertEqual(EpisodeDetailSheetHelper.translatedNotesToDraw(translated, showsTranslation: shows, hasNotes: hasNotes), expected, why)
        }
    }

    // MARK: - The bar has something to show

    func test_theBar_hasContent_onlyWhenThereIsSomethingToShowOrDo() async {
        func source(title: String, language: String?) -> EpisodeTextSource {
            EpisodeTextSource(title: title, descriptionHtml: "<p>Notes</p>", chapters: [], ultra: nil, sourceLanguage: language)
        }
        let nothing = EpisodeTextSource(title: "", descriptionHtml: nil, chapters: [], ultra: nil, sourceLanguage: "en")
        let rows: [(EpisodeTextSource, Bool, String)] = [
            (nothing, false, "no text to translate: the bar is left out"),
            (source(title: "Title", language: "nl"), false, "the text is already in the target language"),
            (source(title: "Title", language: "en"), true, "text in another language than the target offers Translate"),
        ]
        for (text, expected, why) in rows {
            let model = EpisodeTranslationModel(availability: FakeTranslationAvailability())
            await model.load(library: nil, ref: nil, source: text, target: "nl", auto: false)
            XCTAssertEqual(TranslationBar.hasContent(model), expected, why)
        }
        let unsupported = FakeTranslationAvailability()
        unsupported.answer = .unsupported
        let failed = EpisodeTranslationModel(availability: unsupported)
        await failed.load(library: nil, ref: nil, source: source(title: "Title", language: "en"), target: "nl", auto: false)
        await failed.translateTapped()
        XCTAssertEqual(failed.phase, .unavailable)
        XCTAssertTrue(TranslationBar.hasContent(failed), "a message about the pair keeps the bar")
    }

    // MARK: - Language names

    /// Every call site puts the name mid-sentence, so it is Foundation's own form: "néerlandais" in French, "Dutch" in English
    /// (English capitalizes language names, French and Spanish do not).
    func test_languageName_isTheLocalizedName_asFoundationSpellsIt_orTheTagItself() {
        let rows: [(String, String, String)] = [
            ("nl", "en", "Dutch"), ("nl", "de", "Niederländisch"), ("nl", "fr", "néerlandais"), ("en", "es", "inglés"),
            ("zz", "en", "zz"), ("", "en", ""),
        ]
        for (tag, locale, expected) in rows {
            XCTAssertEqual(TranslationCopy.languageName(tag, locale: Locale(identifier: locale)), expected, "\(tag) in \(locale)")
        }
    }

    // MARK: - The TranslationCopy strings: 15 for the episode page, 5 for Settings › Translation, 2 for the privacy row

    private static let keys: [String: String] = [
        "translation.translate": "Translate",
        "translation.translate.hint": "Translates this episode's text into %@ on this device.",
        "translation.label": "Translated on your device",
        "translation.showOriginal": "Show original",
        "translation.showTranslation": "Show translation",
        "translation.outOfDate": "May be out of date",
        "translation.translateAgain": "Translate again",
        "translation.downloading": "Downloading %@…",
        "translation.translating": "Translating…",
        "translation.unavailable": "Not available for this pair.",
        "translation.failed": "That didn't work. Try again.",
        "translation.remove": "Remove translation",
        "translation.options": "Translation options",
        "translation.done": "Translated into %@.",
        "translation.sync.limit": "Remove a translation you no longer need to sync new ones",
        "translation.settings.into": "Translate into",
        "translation.settings.into.hint": "The language episodes are translated into.",
        "translation.settings.always": "Always translate",
        "translation.settings.always.hint": "Translates an episode's text when you open it, if the language is already on this device.",
        "translation.settings.footer": "Translations are made on this device. With YourPods Pro they follow you to your other devices.",
        "translation.privacy.label": "Translations you make",
        "translation.privacy.detail": "The text your devices translate, with the podcast's feed address and the episode's identifier, so it shows on your other devices. Synced for Pro users only.",
    ]

    private func repoFile(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// No other guard reads these keys' German: *Folge*, never *Episode*; every language keeps the English specifiers.
    func test_everyTranslationCopyKey_isUsedOnce_andTranslatedIntoAllFiveLanguages() throws {
        let copy = try repoFile("YourPods/YourPods/Views/Translation/TranslationCopy.swift")
        let used = copy.matches(of: /String\(localized: "(translation\.[A-Za-z.]+)"/).map { String($0.1) }
        XCTAssertEqual(used.sorted(), Self.keys.keys.sorted(), "TranslationCopy has one String(localized:) per key and no other")

        let data = try XCTUnwrap(try repoFile("YourPods/YourPods/Localizable.xcstrings").data(using: .utf8))
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: [String: Any]])
        func value(_ key: String, _ language: String) -> String? {
            let locs = strings[key]?["localizations"] as? [String: [String: Any]]
            return (locs?[language]?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        func specifiers(_ text: String) -> [String] { text.matches(of: /%[0-9$]*[@dlf]+/).map { String($0.0) } }
        // The app's translation style: Dutch buttons are the imperative stem (Vertaal, Verwijder), never the infinitive.
        // The web's nl wording ("Origineel tonen") is an infinitive; the web is not an Apple platform, so the app's style wins.
        let dutchButtons = [
            "translation.translate": "Vertaal", "translation.translateAgain": "Vertaal opnieuw", "translation.remove": "Verwijder vertaling",
            "translation.showOriginal": "Toon origineel", "translation.showTranslation": "Toon vertaling",
        ]
        for (key, expected) in dutchButtons { XCTAssertEqual(value(key, "nl"), expected, "\(key): Dutch button register") }
        for (key, english) in Self.keys.sorted(by: { $0.key < $1.key }) {
            XCTAssertEqual(value(key, "en"), english, "\(key): English")
            XCTAssertFalse((strings[key]?["comment"] as? String ?? "").isEmpty, "\(key): a comment for the translator")
            for language in ["de", "es", "fr", "it", "nl"] {
                let text = value(key, language)
                XCTAssertNotNil(text, "\(key) in \(language)")
                XCTAssertFalse((text ?? "").isEmpty, "\(key) in \(language)")
                XCTAssertEqual(specifiers(text ?? ""), specifiers(english), "\(key) in \(language) keeps the English specifiers")
                if language == "de" {
                    XCTAssertNil((text ?? "").firstMatch(of: /Episode/), "\(key): German says Folge, never Episode")
                }
            }
        }
    }
}
