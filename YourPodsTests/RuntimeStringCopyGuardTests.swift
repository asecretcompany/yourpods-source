import XCTest

/// `BareLiteralCatalogGuardTests` sees literals in a `LocalizedStringKey` position and
/// `LocalizedKeyCatalogGuardTests` sees `String(localized:)` calls. Neither sees English that travels as a
/// `String` — a `displayName`, an `errorDescription`, a `@State` message, a `String` view parameter — and
/// reaches `Text(_: some StringProtocol)`, `Label(String, …)` or `.navigationTitle(String)`, none of which
/// consult the catalog. That copy ships English to all five languages.
///
/// This guard scans the shipped sources for five shapes of that class (A–F below) and fails on any hit that
/// is neither in `baseline` (today's known offenders, each owned by the task that fixes it) nor in
/// `deliberatelyVerbatim`. A fixed call site must delete its rows: `test_everyBaselineRowStillOffends`
/// fails until it does. Rows are keyed by `(file, literal)`, never by file or function.
///
/// Shapes (comments stripped; literals inside `String(localized:`, `LocalizedStringResource(`,
/// `NSLocalizedString(`, `KitLocalization.text(` / `.format(`, directly after `[`, or in a `case` pattern are
/// skipped; a *copy literal* has two consecutive letters once `\(…)` is removed, and for B, C, E, F is not
/// an identifier/slug such as `yourpods-ios`):
/// - **A** copy producers: the body of `var|func` `displayName`, `label`, `title`, `subtitle`,
///   `errorDescription`, `failureReason`, `recoverySuggestion`, `statusTextForIdle`,
///   `queueStatusDescription` returning `String`/`String?`.
/// - **B** `@State`/`@Published` `String` state: literals assigned to it, or its initial value.
/// - **C** `String` view parameters: `V(P: "…")` where `struct V: View` declares `let P: String` and draws
///   `Text(P` / `Label(P`.
/// - **E** raw values drawn as text: `case x = "Copy"` in an `enum …: String`, in a file that draws
///   `Text(x.rawValue` / `Label(x.rawValue`.
/// - **F** fallbacks: `?? "…"` in the first argument of `Text(` / `Label(` (not `verbatim:`).
///
/// Raw (`#"…"#`) and multi-line (`"""`) literals are not scanned.
final class RuntimeStringCopyGuardTests: XCTestCase {

    /// One row per (file, literal) today's code shows as English. `owner` names the finding (and task) that
    /// deletes the row; `key` is the catalog key that call site must use (plan 15's table is authoritative;
    /// nil = the owner adds its own). `scanned: false` rows are listed for their key only: no shape sees them.
    struct Row { let file: String; let literal: String; let owner: String; let key: String?; let scanned: Bool }

    static let roots = ["YourPods/YourPods", "YourPodsWatch", "YourPodsWidgets", "YourPodsComplication", "YourPodsMenuBarKit"]

    /// Plan 15's consolidated table (2026-11-10 audit), one row per (file, literal). Owners: finding (task).
    /// Rows 104–110 have `key: nil` (the owner adds its own key, or the row is under owner review).
    static let baseline: [Row] = [
        Row(file: "YourPods/YourPods/Views/HistoryView.swift", literal: #"\(stats.currentStreak) days"#, owner: "VIEWA-11 (11.23)", key: "stats.streak.days", scanned: true),
        Row(file: "YourPods/YourPods/Views/HistoryView.swift", literal: #"\(stats.longestStreak) days"#, owner: "VIEWA-11 (11.23)", key: "stats.streak.days", scanned: true),
        Row(file: "YourPods/YourPods/Views/ProfileSelectionView.swift", literal: #"Vault Mode activated ✓"#, owner: "VIEWB-10 (11.25)", key: "profiles.status.vaultActivated", scanned: true),
        Row(file: "YourPods/YourPods/Views/ProfileSelectionView.swift", literal: #"Syncing subscriptions..."#, owner: "VIEWB-10 (11.25)", key: "profiles.status.syncing", scanned: true),
        Row(file: "YourPods/YourPods/Views/ProfileSelectionView.swift", literal: #"Syncing \(progress.completed) of \(progress.total) subscriptions..."#, owner: "VIEWB-10 (11.25)", key: "profiles.status.syncProgress", scanned: true),
        Row(file: "YourPods/YourPods/Views/ProfileSelectionView.swift", literal: #"Sync failed: \(failure)"#, owner: "VIEWB-10 (11.25)", key: "profiles.status.syncFailed", scanned: true),
        Row(file: "YourPods/YourPods/Views/ProfileSelectionView.swift", literal: #"Sync complete ✓"#, owner: "VIEWB-10 (11.25)", key: "profiles.status.syncComplete", scanned: true),
        Row(file: "YourPods/YourPods/Views/PodcastSearchView.swift", literal: #"Failed to subscribe: \(error.localizedDescription)"#, owner: "VIEWB-11 (11.26)", key: "search.subscribe.failed", scanned: true),
        Row(file: "YourPods/YourPods/Views/NotesView.swift", literal: #"❌ Nextcloud credentials not found"#, owner: "VIEWB-11 (11.26)", key: "notes.sync.nextcloud.missingCredentials", scanned: true),
        Row(file: "YourPods/YourPods/Views/EpisodeRow.swift", literal: #"S\(seasonNum)E\($0)"#, owner: "VIEWA-9 (11.22)", key: "episode.badge.seasonEpisode", scanned: false),
        Row(file: "YourPods/YourPods/Views/EpisodeDetailSheet.swift", literal: #"S\(seasonNum)E\($0)"#, owner: "VIEWA-9 (11.22)", key: "episode.badge.seasonEpisode", scanned: false),
        Row(file: "YourPods/YourPods/Views/EpisodeRow.swift", literal: #"S\(seasonNum)"#, owner: "VIEWA-9 (11.22)", key: "episode.badge.season.short", scanned: false),
        Row(file: "YourPods/YourPods/Views/EpisodeRow.swift", literal: #"Ep \(epNum)"#, owner: "VIEWA-9 (11.22)", key: "episode.badge.episode.short", scanned: true),
        Row(file: "YourPods/YourPods/Views/EpisodeDetailSheet.swift", literal: #"Season \(seasonNum)"#, owner: "VIEWA-9 (11.22)", key: "episode.badge.season.long", scanned: false),
        Row(file: "YourPods/YourPods/Views/EpisodeDetailSheet.swift", literal: #"Episode \(epNum)"#, owner: "VIEWA-9 (11.22)", key: "episode.badge.episode.long", scanned: true),
        Row(file: "YourPods/YourPods/Views/LibraryView.swift", literal: #"Ungrouped"#, owner: "VIEWA-12 (11.24)", key: "Ungrouped", scanned: false),
        Row(file: "YourPods/YourPods/Services/SubscriptionManager.swift", literal: #"No subscription product is currently available. Please try again later."#, owner: "SVC-11 (10.10)", key: nil, scanned: true),
        Row(file: "YourPods/YourPods/Services/SubscriptionManager.swift", literal: #"Sign in to your YourPods account to buy or restore a subscription."#, owner: "SVC-11 (10.10)", key: nil, scanned: true),
        Row(file: "YourPods/YourPods/Views/PodcastDetailView.swift", literal: #"LIVE"#, owner: "VIEWB-11 (11.26)", key: nil, scanned: true),
        Row(file: "YourPods/YourPods/Views/PodcastDetailView.swift", literal: #"Support This Show"#, owner: "VIEWB-11 (11.26)", key: nil, scanned: true),
        Row(file: "YourPods/YourPods/State/PodcastManager.swift", literal: #"Profile not found. Please restart the app and try again."#, owner: "R15.9 (review)", key: nil, scanned: true),
        Row(file: "YourPods/YourPods/Utilities/ModelContext+SafeSave.swift", literal: #"The database store is unhealthy. Save was skipped to prevent a crash."#, owner: "R15.9 (review)", key: nil, scanned: true),
        Row(file: "YourPodsWatch/WatchSessionManager.swift", literal: #"Not Playing"#, owner: "R15.8 (review)", key: nil, scanned: true),
    ]

    /// Permanent exemptions, `"file|literal"` → reason.
    static let deliberatelyVerbatim: [String: String] = [
        #"YourPodsMenuBarKit/Model/SkipInterval.swift|Skip forward %lld second"#: "Kit catalog key handed to KitLocalization.format(key, …): looked up, never shown as is.",
        #"YourPodsMenuBarKit/Model/SkipInterval.swift|Skip forward %lld seconds"#: "Kit catalog key handed to KitLocalization.format(key, …): looked up, never shown as is.",
        #"YourPodsMenuBarKit/Model/SkipInterval.swift|Skip back %lld second"#: "Kit catalog key handed to KitLocalization.format(key, …): looked up, never shown as is.",
        #"YourPodsMenuBarKit/Model/SkipInterval.swift|Skip back %lld seconds"#: "Kit catalog key handed to KitLocalization.format(key, …): looked up, never shown as is.",
        #"YourPods/YourPods/Services/NextcloudNotesAPIService.swift|Invalid Nextcloud Notes API URL"#: "Wire-critical file (LocalizationWireBoundaryGuardTests bans localization APIs here); the text goes to SyncResult.errors and the log, which no view renders.",
        #"YourPods/YourPods/Services/NextcloudNotesAPIService.swift|Failed to list notes (HTTP \(status))"#: "Wire-critical file (LocalizationWireBoundaryGuardTests bans localization APIs here); the text goes to SyncResult.errors and the log, which no view renders.",
        #"YourPods/YourPods/Services/NextcloudNotesAPIService.swift|Failed to create note (HTTP \(status))"#: "Wire-critical file (LocalizationWireBoundaryGuardTests bans localization APIs here); the text goes to SyncResult.errors and the log, which no view renders.",
        #"YourPods/YourPods/Services/NextcloudNotesAPIService.swift|Failed to update note (HTTP \(status))"#: "Wire-critical file (LocalizationWireBoundaryGuardTests bans localization APIs here); the text goes to SyncResult.errors and the log, which no view renders.",
        #"YourPods/YourPods/Services/NextcloudNotesService.swift|Nextcloud credentials not found"#: "Wire-critical file (LocalizationWireBoundaryGuardTests bans localization APIs here); the text goes to SyncResult.errors and the log, which no view renders.",
        #"YourPods/YourPods/Services/NextcloudNotesService.swift|Invalid WebDAV URL: \(path)"#: "Wire-critical file (LocalizationWireBoundaryGuardTests bans localization APIs here); the text goes to SyncResult.errors and the log, which no view renders.",
        #"YourPods/YourPods/Services/NextcloudNotesService.swift|Failed to create directory \(path) (HTTP \(status))"#: "Wire-critical file (LocalizationWireBoundaryGuardTests bans localization APIs here); the text goes to SyncResult.errors and the log, which no view renders.",
        #"YourPods/YourPods/Services/NextcloudNotesService.swift|Failed to upload file (HTTP \(status))"#: "Wire-critical file (LocalizationWireBoundaryGuardTests bans localization APIs here); the text goes to SyncResult.errors and the log, which no view renders.",
    ]

    // MARK: - Repository walk

    private func scanRepository() throws -> (hits: [Hit], files: Int) {
        let root = LocalizationCatalogFixture.repositoryRoot
        var hits: [Hit] = []
        var files = 0
        for sub in Self.roots {
            let walker = try XCTUnwrap(FileManager.default.enumerator(at: root.appendingPathComponent(sub),
                                                                      includingPropertiesForKeys: nil), sub)
            for case let file as URL in walker where file.pathExtension == "swift" {
                let relative = file.path.replacingOccurrences(of: root.path + "/", with: "")
                let source = try String(contentsOf: file, encoding: .utf8)
                files += 1
                hits += Self.hits(in: source, file: relative)
            }
        }
        return (hits, files)
    }

    // MARK: - Invariants

    func test_noNewEnglishCopyReachesTextAsAString() throws {
        let (hits, files) = try scanRepository()
        XCTAssertGreaterThan(files, 400, "the walk is not reaching the sources")
        let known = Set(Self.baseline.filter(\.scanned).map { "\($0.file)|\($0.literal)" }).union(Self.deliberatelyVerbatim.keys)
        let new = Set(hits.map { "\($0.file)|\($0.literal)" }).subtracting(known).sorted()
        XCTAssertTrue(new.isEmpty, "English reaches Text as a String (localize the value with String(localized:)):\n  " + new.joined(separator: "\n  "))
    }

    func test_everyBaselineRowStillOffends() throws {
        let found = Set(try scanRepository().hits.map { "\($0.file)|\($0.literal)" })
        let fixed = Self.baseline.filter(\.scanned).map { "\($0.file)|\($0.literal)" }.filter { !found.contains($0) }
        XCTAssertTrue(fixed.isEmpty, "Fixed — delete these rows from RuntimeStringCopyGuardTests.baseline:\n  " + fixed.joined(separator: "\n  "))
        XCTAssertTrue(Set(Self.deliberatelyVerbatim.keys).isSubset(of: found), "an exemption no longer matches anything")
    }

    /// Every key the baseline names exists in its target's catalog in all five languages (task 15.3).
    /// Whichever call-site task deletes the last keyed row (rows 1–103) deletes this test in the same commit.
    func test_everyPlannedKey_isInItsTargetCatalogInEveryLanguage() throws {
        var missing: [String] = []
        var checked = 0
        for row in Self.baseline {
            guard let key = row.key else { continue }
            let catalog = row.file.hasPrefix("YourPodsWatch/") ? "YourPodsWatch/Localizable.xcstrings"
                                                                 : "YourPods/YourPods/Localizable.xcstrings"
            let strings = LocalizationCatalogFixture.strings(in: try LocalizationCatalogFixture.load(catalog))
            checked += 1
            let languages = Set(((strings[key] as? [String: Any])?["localizations"] as? [String: Any] ?? [:]).keys)
            let absent = Set(["de", "es", "fr", "it", "nl"]).subtracting(languages)
            if strings[key] == nil || !absent.isEmpty {
                missing.append("\(catalog): \(key) (row \(row.file)|\(row.literal)) missing \(absent.sorted())")
            }
        }
        XCTAssertGreaterThan(checked, 0, "no baseline row names a key")
        XCTAssertTrue(missing.isEmpty, "Planned keys not in the catalog:\n  " + missing.sorted().joined(separator: "\n  "))
    }

    func test_scanner_selfChecks() {
        let cases: [(String, [String], String)] = [
            ("var displayName: String { switch self { case .a: return \"Wi-Fi Only\" } }", ["Wi-Fi Only"], "A"),
            ("var displayName: String { String(localized: \"k\", defaultValue: \"Wi-Fi Only\") }", [], "A wrapped"),
            ("var errorDescription: String? { switch self { case .x: return \"Invalid server URL\" } }", ["Invalid server URL"], "A optional"),
            ("var systemImage: String { \"wifi\" }", [], "not a producer"),
            ("var label: String { switch raw { case \"play\": return \"Played\" } }", ["Played"], "case pattern skipped"),
            ("@State private var m: String?\nfunc f() { m = \"Sync complete ✓\" }", ["Sync complete ✓"], "B"),
            ("@State private var m: String?\nfunc f() { m = String(localized: \"k\") }", [], "B wrapped"),
            ("@Published var t: String = \"Not Playing\"", ["Not Playing"], "B initialiser"),
            ("@Published var t: String = \"\"\nfunc f() { t = info[\"title\"] as? String ?? \"\" }", [], "subscript key"),
            ("@State var deviceId: String = \"yourpods-ios\"", [], "slug"),
            ("private struct Card: View { let title: String\n var body: some View { Text(title) } }\nlet c = Card(title: \"Listen Time\")", ["Listen Time"], "C"),
            ("private struct Card: View { let title: LocalizedStringKey\n var body: some View { Text(title) } }\nlet c = Card(title: \"Listen Time\")", [], "C keyed"),
            ("enum S: String { case recent = \"Recent\" }\nlet v = Text(order.rawValue)", ["Recent"], "E"),
            ("enum S: String { case recent = \"Recent\" }", [], "E needs Text(x.rawValue)"),
            ("let v = Text(e.display ?? \"Ep \\(n)\")", ["Ep \\(n)"], "F"),
            ("let v = Text(verbatim: e.display ?? \"Ep 1\")", [], "F verbatim"),
        ]
        for (source, expected, why) in cases {
            XCTAssertEqual(Self.hits(in: source, file: "t.swift").map(\.literal).sorted(), expected.sorted(), why)
        }
    }

    // MARK: - Scanner

    struct Hit: Hashable { let file: String; let literal: String; let shape: Character }

    /// Producers whose `String` body is copy (shape A).
    static let producerNames = ["displayName", "label", "title", "subtitle", "errorDescription", "failureReason",
                                "recoverySuggestion", "statusTextForIdle", "queueStatusDescription"]

    /// Calls whose argument lists are already localized (or are catalog lookups): literals inside are skipped.
    static let localizingCalls = [#"\bString\(\s*localized\s*:"#, #"\bLocalizedStringResource\("#,
                                  #"\bNSLocalizedString\("#, #"\bKitLocalization\.text\("#,
                                  #"\bKitLocalization\.format\("#]

    private struct Literal { let start: Int; let end: Int; let raw: String }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        guard let r = try? NSRegularExpression(pattern: pattern) else { preconditionFailure("bad pattern \(pattern)") }
        return r
    }

    /// Matches of `pattern` in `text`, as (character offset of match start, character offset of match end, groups).
    /// Offsets are in `Character`s so they index the same array the delimiter walk uses.
    private static func matches(_ pattern: String, in text: String) -> [(start: Int, end: Int, groups: [String])] {
        let ns = text as NSString
        let utf16ToChar = characterOffsets(text)
        return regex(pattern).matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
            let groups = (1..<max(m.numberOfRanges, 1)).map { i -> String in
                let r = m.range(at: i)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
            return (utf16ToChar[m.range.location], utf16ToChar[m.range.location + m.range.length], groups)
        }
    }

    /// For every UTF-16 offset (and one past the end), the index of the `Character` that contains it.
    private static func characterOffsets(_ text: String) -> [Int] {
        var map: [Int] = []
        map.reserveCapacity(text.utf16.count + 1)
        for (index, c) in text.enumerated() {
            for _ in 0..<c.utf16.count { map.append(index) }
        }
        map.append(text.count)
        return map
    }

    /// Every top-level string literal (not nested inside another literal's interpolation). Raw (`#"…"#`) and
    /// multi-line (`"""`) literals are skipped: neither carries user-facing copy in these shapes.
    private static func literals(_ chars: [Character]) -> [Literal] {
        var out: [Literal] = []
        var i = 0
        while i < chars.count {
            guard chars[i] == "\"" else { i += 1; continue }
            if i + 2 < chars.count, chars[i + 1] == "\"", chars[i + 2] == "\"" {
                var j = i + 3
                while j + 2 < chars.count, !(chars[j] == "\"" && chars[j + 1] == "\"" && chars[j + 2] == "\"") { j += 1 }
                i = j + 3
                continue
            }
            if i > 0, chars[i - 1] == "#" {
                var j = i + 1
                while j + 1 < chars.count, !(chars[j] == "\"" && chars[j + 1] == "#") { j += 1 }
                i = j + 2
                continue
            }
            guard let end = BareLiteralCatalogGuardTests.endOfStringLiteral(chars, start: i) else { break }
            out.append(Literal(start: i, end: end, raw: String(chars[(i + 1)..<(end - 1)])))
            i = end
        }
        return out
    }

    /// Index of the `}` closing `chars[open] == "{"`, skipping string literals.
    private static func matchingBraceEnd(_ chars: [Character], open: Int) -> Int? {
        var depth = 0
        var i = open
        while i < chars.count {
            switch chars[i] {
            case "\"":
                guard let end = BareLiteralCatalogGuardTests.endOfStringLiteral(chars, start: i) else { return nil }
                i = end
                continue
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return i }
            default: break
            }
            i += 1
        }
        return nil
    }

    /// The literal's text with every `\(…)` removed.
    static func withoutInterpolations(_ raw: String) -> String {
        let chars = Array(raw)
        var out: [Character] = []
        var i = 0
        while i < chars.count {
            if chars[i] == "\\", i + 1 < chars.count {
                if chars[i + 1] == "(", let close = BareLiteralCatalogGuardTests.matchingParenEnd(chars, openParen: i + 1) {
                    i = close + 1
                    continue
                }
                out.append(chars[i]); out.append(chars[i + 1])
                i += 2
                continue
            }
            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    /// Copy: two consecutive letters once interpolations are removed. `strict` also rejects identifiers,
    /// slugs and sample values (`yourpods-ios`, `title`).
    static func isCopy(_ raw: String, strict: Bool) -> Bool {
        let text = Array(withoutInterpolations(raw))
        guard zip(text, text.dropFirst()).contains(where: { $0.isLetter && $1.isLetter }) else { return false }
        if strict, String(text).range(of: #"^[a-z0-9]+([-_.][a-z0-9]+)*$"#, options: .regularExpression) != nil {
            return false
        }
        return true
    }

    static func hits(in rawSource: String, file: String) -> [Hit] {
        let source = BareLiteralCatalogGuardTests.stripComments(rawSource)
        let chars = Array(source)
        let all = literals(chars)

        // Skip: inside a localizing call's argument list.
        var localized: [ClosedRange<Int>] = []
        for pattern in localizingCalls {
            for m in matches(pattern, in: source) {
                guard let open = (m.start..<m.end).last(where: { chars[$0] == "(" }),
                      !all.contains(where: { $0.start < open && open < $0.end }),
                      let close = BareLiteralCatalogGuardTests.matchingParenEnd(chars, openParen: open) else { continue }
                localized.append(open...close)
            }
        }
        let casePattern = regex(#"\bcase\s+("(?:[^"\\]|\\.)*"\s*,\s*)*$"#)
        func skipped(_ lit: Literal) -> Bool {
            if localized.contains(where: { $0.contains(lit.start) }) { return true }
            if let prev = chars[..<lit.start].lastIndex(where: { !$0.isWhitespace }), chars[prev] == "[" { return true }
            let lineStart = chars[..<lit.start].lastIndex(of: "\n").map { $0 + 1 } ?? 0
            let prefix = String(chars[lineStart..<lit.start])
            return casePattern.firstMatch(in: prefix, range: NSRange(location: 0, length: (prefix as NSString).length)) != nil
        }
        func copyLiterals(in range: Range<Int>, strict: Bool) -> [Literal] {
            all.filter { range.contains($0.start) && !skipped($0) && isCopy($0.raw, strict: strict) }
        }
        func lineEnd(after index: Int) -> Int {
            chars[index...].firstIndex(of: "\n") ?? chars.count
        }

        var found: [Hit] = []
        func add(_ lits: [Literal], _ shape: Character) {
            found += lits.map { Hit(file: file, literal: $0.raw, shape: shape) }
        }

        // A — copy producers.
        let names = producerNames.joined(separator: "|")
        for m in matches(#"\b(?:var|func)\s+(?:"# + names + #")\b[^{=]*?(?::|->)\s*String\??\s*\{"#, in: source) {
            guard !all.contains(where: { $0.start < m.start && m.start < $0.end }),
                  let close = matchingBraceEnd(chars, open: m.end - 1) else { continue }
            add(copyLiterals(in: (m.end - 1)..<close, strict: false), "A")
        }

        // B — @State / @Published String state.
        for m in matches(#"@(?:State|Published)\b[^\n]*?\bvar\s+(\w+)\s*:\s*String\??(?![\w\]>?])"#, in: source) {
            let name = m.groups[0]
            if let eq = chars[m.end..<lineEnd(after: m.end)].firstIndex(of: "=") {
                add(copyLiterals(in: eq..<lineEnd(after: eq), strict: true), "B")
            }
            for a in matches(#"(?<![\w$])"# + NSRegularExpression.escapedPattern(for: name) + #"\s*=(?!=)"#, in: source) {
                if a.start > 0, chars[a.start - 1] == "." {
                    guard a.start >= 5, String(chars[(a.start - 5)..<a.start]) == "self.",
                          a.start == 5 || !isIdent(chars[a.start - 6]) else { continue }
                }
                if all.contains(where: { $0.start < a.start && a.start < $0.end }) { continue }
                add(copyLiterals(in: a.end..<lineEnd(after: a.end), strict: true), "B")
            }
        }

        // C — String view parameters.
        for m in matches(#"\bstruct\s+(\w+)\s*:[^{]*\bView\b[^{]*\{"#, in: source) {
            let view = m.groups[0]
            guard let close = matchingBraceEnd(chars, open: m.end - 1) else { continue }
            let body = String(chars[(m.end - 1)...close])
            let params = matches(#"\blet\s+(\w+)\s*:\s*String(?![\w?\]>])"#, in: body).map { $0.groups[0] }
                .filter { p in body.range(of: #"\b(?:Text|Label)\("# + p + #"\b"#, options: .regularExpression) != nil }
            for call in matches(#"(?<![\w.])"# + view + #"\("#, in: source) {
                let open = call.end - 1
                guard let end = BareLiteralCatalogGuardTests.matchingParenEnd(chars, openParen: open) else { continue }
                for p in params {
                    let args = String(chars[open...end])
                    for a in matches(#"(?<![\w.])"# + p + #"\s*:\s*""#, in: args) {
                        let quote = open + a.end - 1
                        add(copyLiterals(in: quote..<(quote + 1), strict: true), "C")
                    }
                }
            }
        }

        // E — enum raw values drawn as text.
        if source.range(of: #"\b(?:Text|Label)\(\w+\.rawValue\b"#, options: .regularExpression) != nil {
            for m in matches(#"\benum\s+\w+\s*:\s*String\b[^{]*\{"#, in: source) {
                guard let close = matchingBraceEnd(chars, open: m.end - 1) else { continue }
                let bodyStart = m.end - 1
                let body = String(chars[bodyStart...close])
                for c in matches(#"\bcase\s+\w+\s*=\s*""#, in: body) {
                    let quote = bodyStart + c.end - 1
                    add(copyLiterals(in: quote..<(quote + 1), strict: true).filter {
                        $0.raw.contains(" ") || ($0.raw.first?.isUppercase ?? false)
                    }, "E")
                }
            }
        }

        // F — `?? "…"` fallbacks in the first argument of Text( / Label(.
        for m in matches(#"(?<![\w.])(?:Text|Label)\("#, in: source) {
            let open = m.end - 1
            if all.contains(where: { $0.start < open && open < $0.end }) { continue }
            guard let end = BareLiteralCatalogGuardTests.matchingParenEnd(chars, openParen: open),
                  let firstEnd = firstArgumentEnd(chars, open: open, close: end) else { continue }
            let first = String(chars[(open + 1)..<firstEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            if first.hasPrefix("verbatim:") || first.hasPrefix("\"") { continue }
            let firstText = String(chars[open..<firstEnd])
            for q in matches(#"\?\?\s*""#, in: firstText) {
                let quote = open + q.end - 1
                add(copyLiterals(in: quote..<(quote + 1), strict: true), "F")
            }
        }

        var seen = Set<Hit>()
        return found.filter { seen.insert($0).inserted }
    }

    private static func isIdent(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }

    /// Index of the first top-level `,` in the call `chars[open…close]`, or `close` when there is one argument.
    private static func firstArgumentEnd(_ chars: [Character], open: Int, close: Int) -> Int? {
        var depth = 0
        var i = open + 1
        while i < close {
            switch chars[i] {
            case "\"":
                guard let end = BareLiteralCatalogGuardTests.endOfStringLiteral(chars, start: i) else { return nil }
                i = end
                continue
            case "(", "[", "{": depth += 1
            case ")", "]", "}": depth -= 1
            case "," where depth == 0: return i
            default: break
            }
            i += 1
        }
        return close
    }
}
