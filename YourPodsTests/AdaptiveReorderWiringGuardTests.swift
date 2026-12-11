import XCTest

final class AdaptiveReorderWiringGuardTests: XCTestCase {
    private struct WiringViolation: Equatable {
        let message: String
    }

    private func functionBody(named name: String, in source: [Character]) -> [Character]? {
        guard let start = SourceScanning.indices(of: "func \(name)", in: source).first,
              let open = source[(start + "func \(name)".count)..<source.count].firstIndex(of: "{").map({ source.distance(from: source.startIndex, to: $0) }),
              let close = SourceScanning.matching(source, open: open) else { return nil }
        return Array(source[(open + 1)..<close])
    }

    private func availabilityViolations(in adaptiveSource: String) -> [WiringViolation] {
        let source = SourceScanning.prepared(adaptiveSource)
        guard let body = functionBody(named: "adaptiveReorderable", in: source) else {
            return [WiringViolation(message: "adaptiveReorderable implementation is missing")]
        }
        guard let available = SourceScanning.indices(of: "#available(iOS 27, macOS 27, *)", in: body).first,
              let open = body[(available + "#available(iOS 27, macOS 27, *)".count)..<body.count].firstIndex(of: "{").map({ body.distance(from: body.startIndex, to: $0) }),
              let close = SourceScanning.matching(body, open: open) else {
            return [WiringViolation(message: "27 availability branch is missing")]
        }
        let modernBranch = String(body[(open + 1)..<close])
        let afterModern = SourceScanning.skipSpaces(body, close + 1)
        let elseRange = afterModern < body.count && String(body[afterModern...]).hasPrefix("else") ? afterModern : nil
        guard let elseRange,
              let elseOpen = body[(elseRange + 4)..<body.count].firstIndex(of: "{").map({ body.distance(from: body.startIndex, to: $0) }),
              let elseClose = SourceScanning.matching(body, open: elseOpen) else {
            return [WiringViolation(message: "legacy availability branch is missing")]
        }
        let legacyBranch = String(body[(elseOpen + 1)..<elseClose])
        var violations: [WiringViolation] = []
        if !modernBranch.contains(".reorderable()") { violations.append(WiringViolation(message: "27 branch must use .reorderable()")) }
        if !legacyBranch.contains(".onMove(perform: legacyMove)") { violations.append(WiringViolation(message: "earlier systems must retain .onMove(perform: legacyMove)")) }
        return violations
    }

    private func containerBranchViolations(in adaptiveSource: String) -> [WiringViolation] {
        let source = SourceScanning.prepared(adaptiveSource)
        guard let body = functionBody(named: "adaptiveReorderContainer", in: source) else {
            return [WiringViolation(message: "adaptiveReorderContainer implementation is missing")]
        }
        guard let available = SourceScanning.indices(of: "#available(iOS 27, macOS 27, *)", in: body).first,
              let open = body[(available + "#available(iOS 27, macOS 27, *)".count)..<body.count].firstIndex(of: "{").map({ body.distance(from: body.startIndex, to: $0) }),
              let close = SourceScanning.matching(body, open: open) else {
            return [WiringViolation(message: "container 27 availability branch is missing")]
        }
        let modernBranch = String(body[(open + 1)..<close])
        let afterModern = SourceScanning.skipSpaces(body, close + 1)
        let elseRange = afterModern < body.count && String(body[afterModern...]).hasPrefix("else") ? afterModern : nil
        guard let elseRange,
              let elseOpen = body[(elseRange + 4)..<body.count].firstIndex(of: "{").map({ body.distance(from: body.startIndex, to: $0) }),
              let elseClose = SourceScanning.matching(body, open: elseOpen) else {
            return [WiringViolation(message: "container legacy availability branch is missing")]
        }
        let legacyBranch = String(body[(elseOpen + 1)..<elseClose]).trimmingCharacters(in: .whitespacesAndNewlines)
        var violations: [WiringViolation] = []
        if !modernBranch.contains(".reorderContainer(") { violations.append(WiringViolation(message: "container 27 branch must call native .reorderContainer")) }
        if !modernBranch.contains("difference.sources") { violations.append(WiringViolation(message: "container 27 branch must forward native sources")) }
        if !modernBranch.contains("difference.destination") || !modernBranch.contains(".before") || !modernBranch.contains(".end") {
            violations.append(WiringViolation(message: "container 27 branch must forward before and end destinations"))
        }
        if !modernBranch.contains("move(") { violations.append(WiringViolation(message: "container 27 branch must invoke the move callback")) }
        if legacyBranch != "self" { violations.append(WiringViolation(message: "earlier systems must receive the original view unchanged")) }
        return violations
    }

    private func queueViolations(viewSource: String, adaptiveSource: String) -> [WiringViolation] {
        var violations = availabilityViolations(in: adaptiveSource) + containerBranchViolations(in: adaptiveSource)
        let code = SourceScanning.prepared(viewSource)
        let sectionStarts = SourceScanning.indices(of: "Section(", in: code)
        guard let currentRow = SourceScanning.indices(of: "NowPlayingQueueRow(", in: code).first,
              let currentSectionStart = sectionStarts.last(where: { $0 < currentRow }),
              let currentOpen = code[(currentSectionStart + "Section(".count)..<code.count].firstIndex(of: "{").map({ code.distance(from: code.startIndex, to: $0) }),
              let currentClose = SourceScanning.matching(code, open: currentOpen) else {
            return violations + [WiringViolation(message: "Now Playing section is missing or unbalanced")]
        }
        guard let upcomingLoop = SourceScanning.indices(of: "ForEach(upcoming)", in: code).first,
              let upcomingSectionStart = sectionStarts.first(where: { $0 > currentClose && $0 < upcomingLoop }),
              let upcomingOpen = code[(upcomingSectionStart + "Section(".count)..<code.count].firstIndex(of: "{").map({ code.distance(from: code.startIndex, to: $0) }),
              let upcomingClose = SourceScanning.matching(code, open: upcomingOpen) else {
            return violations + [WiringViolation(message: "Up Next section must follow Now Playing and contain its dynamic list")]
        }
        let upcomingSection = String(code[upcomingSectionStart...upcomingClose])
        guard let loopStart = SourceScanning.indices(of: "ForEach(upcoming)", in: Array(upcomingSection)).first,
              let loopOpen = Array(upcomingSection)[(loopStart + "ForEach(upcoming)".count)..<upcomingSection.count].firstIndex(of: "{").map({ Array(upcomingSection).distance(from: Array(upcomingSection).startIndex, to: $0) }),
              let loopClose = SourceScanning.matching(Array(upcomingSection), open: loopOpen) else {
            return violations + [WiringViolation(message: "Up Next dynamic list is unbalanced")]
        }
        let rowContent = String(Array(upcomingSection)[(loopOpen + 1)..<loopClose])
        if !rowContent.contains("UpNextQueueRow(") { violations.append(WiringViolation(message: "Up Next rows must stay in reorderable content")) }
        if rowContent.contains("NowPlayingQueueRow(") { violations.append(WiringViolation(message: "Now Playing must stay outside reorderable content")) }

        guard let delete = SourceScanning.indices(of: ".onDelete", in: Array(upcomingSection)).first,
              let adaptive = SourceScanning.indices(of: ".adaptiveReorderable(legacyMove:", in: Array(upcomingSection)).first else {
            return violations + [WiringViolation(message: "Up Next must retain deletion and adaptive reorder modifiers")]
        }
        if delete > adaptive { violations.append(WiringViolation(message: ".onDelete must precede adaptiveReorderable")) }

        guard let containerStart = SourceScanning.indices(of: ".adaptiveReorderContainer(", in: code).first,
              let containerClose = SourceScanning.matching(code, open: containerStart + ".adaptiveReorderContainer".count),
              let closureOpen = code[(containerClose + 1)..<code.count].firstIndex(of: "{").map({ code.distance(from: code.startIndex, to: $0) }),
              let closureClose = SourceScanning.matching(code, open: closureOpen) else {
            return violations + [WiringViolation(message: "QueueView must attach adaptiveReorderContainer")]
        }
        let containerBody = String(code[(closureOpen + 1)..<closureClose])
        let compactQueueCode = String(code.filter { !$0.isWhitespace })
        let compactContainerBody = String(containerBody.filter { !$0.isWhitespace })
        if !episodeDropCalls(in: containerBody).isEmpty {
            violations.append(WiringViolation(message: "The adaptive reorder callback must not consume or dispatch episode tokens"))
        }
        if !compactQueueCode.contains(".adaptiveReorderContainer(for:QueueItem.self,itemID:\\.id") {
            violations.append(WiringViolation(message: "queue container must use QueueItem.id"))
        }
        if !compactContainerBody.contains("letliveQueue=playerManager.audioManager.queue") {
            violations.append(WiringViolation(message: "modern callback must read the live audio queue"))
        }
        if compactContainerBody.contains("upcoming.map(\\.id)") {
            violations.append(WiringViolation(message: "modern callback must not use a captured queue snapshot"))
        }
        if !compactContainerBody.contains("IdentityReorder.arguments(moving:sourceIDs,before:destinationID,in:liveQueue.map(\\.id))") {
            violations.append(WiringViolation(message: "modern callback must resolve identities against the live queue"))
        }
        if !compactContainerBody.contains("moveQueueItems(from:move.from,to:move.to)") {
            violations.append(WiringViolation(message: "accepted moves must use AudioManager.moveQueueItems"))
        }
        return violations
    }

    private func episodeDropCalls(in source: String) -> [String] {
        let compact = String(SourceScanning.prepared(source).filter { !$0.isWhitespace })
        return [".consume(", "acceptEpisodeDrop("].filter { compact.contains($0) }
    }

    func test_reorderAndEpisodeDropCallbacksRemainIndependent() {
        let valid = "audio.moveQueueItems(from: move.from, to: move.to)"
        XCTAssertEqual(episodeDropCalls(in: valid), [])
        for call in ["store.consume(tokens, profileID: profile)", "player.acceptEpisodeDrop(sources, before: id)"] {
            XCTAssertFalse(episodeDropCalls(in: valid + call).isEmpty)
            XCTAssertEqual(episodeDropCalls(in: valid + " // " + call), [])
            XCTAssertEqual(episodeDropCalls(in: valid + " let bait = \"" + call + "\""), [])
        }
    }

    private func productionSources() throws -> (queue: String, adaptive: String) {
        let repoRoot = SourceScanning.repoRoot(from: #filePath)
        let queueURL = repoRoot.appendingPathComponent("YourPods/YourPods/Views/QueueView.swift")
        let adaptiveURL = repoRoot.appendingPathComponent("YourPods/YourPods/Views/Components/AdaptiveReordering.swift")
        XCTAssertTrue(FileManager.default.fileExists(atPath: queueURL.path), "QueueView.swift missing at \(queueURL.path)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: adaptiveURL.path), "AdaptiveReordering.swift missing at \(adaptiveURL.path)")
        return (try String(contentsOf: queueURL, encoding: .utf8), try String(contentsOf: adaptiveURL, encoding: .utf8))
    }

    private func libraryViolations(in viewSource: String) -> [WiringViolation] {
        let code = SourceScanning.prepared(viewSource)
        guard let start = SourceScanning.indices(of: "var flatListView: some View", in: code).first,
              let open = code[(start + "var flatListView: some View".count)..<code.count].firstIndex(of: "{").map({ code.distance(from: code.startIndex, to: $0) }),
              let close = SourceScanning.matching(code, open: open) else {
            return [WiringViolation(message: "flat Library list is missing or unbalanced")]
        }
        let flat = Array(code[open...close])
        let compact = String(flat.filter { !$0.isWhitespace })
        var violations: [WiringViolation] = []
        if !compact.contains("ForEach(ordered,id:\\.url)") {
            violations.append(WiringViolation(message: "Library rows must use Podcast.url identity"))
        }
        if !compact.contains(".onDelete{") || !compact.contains(".adaptiveReorderable(legacyMove:") {
            violations.append(WiringViolation(message: "Library must retain delete and legacy move actions"))
        }
        guard let containerStart = SourceScanning.indices(of: ".adaptiveReorderContainer(", in: flat).first,
              let containerClose = SourceScanning.matching(flat, open: containerStart + ".adaptiveReorderContainer".count),
              let callbackOpen = flat[(containerClose + 1)..<flat.count].firstIndex(of: "{").map({ flat.distance(from: flat.startIndex, to: $0) }),
              let callbackClose = SourceScanning.matching(flat, open: callbackOpen) else {
            return violations + [WiringViolation(message: "flat Library list must attach adaptiveReorderContainer")]
        }
        let arguments = String(flat[containerStart...containerClose].filter { !$0.isWhitespace })
        let callback = String(flat[(callbackOpen + 1)..<callbackClose].filter { !$0.isWhitespace })
        if !arguments.contains("for:Podcast.self,itemID:\\.url") {
            violations.append(WiringViolation(message: "Library container must use Podcast.url"))
        }
        let conditions = ["settingsManager.librarySortOrder==.custom", "!isEpisodeSearchActive",
                          "!isSelectingForGroup", "filterMode != .groups".filter { !$0.isWhitespace }]
        for condition in conditions {
            if !arguments.contains(condition) {
                violations.append(WiringViolation(message: "Library container missing enabling condition \(condition)"))
            }
            if !callback.contains(condition) {
                violations.append(WiringViolation(message: "Library callback missing recheck \(condition)"))
            }
        }
        if !callback.contains("letordered=filteredSubscriptions") {
            violations.append(WiringViolation(message: "Library callback must read live filteredSubscriptions"))
        }
        if !callback.contains("IdentityReorder.arguments(moving:sourceIDs,before:destinationID,in:ordered.map(\\.url))") {
            violations.append(WiringViolation(message: "Library callback must resolve identities against live filtered list"))
        }
        if !callback.contains("reorderSubscriptions(from:move.from,to:move.to,filteredList:ordered)") {
            violations.append(WiringViolation(message: "Library callback must persist the same filtered list"))
        }
        if SourceScanning.indices(of: "reorderSubscriptions(", in: Array(callback)).count != 1 {
            violations.append(WiringViolation(message: "Library callback must persist exactly once"))
        }
        return violations
    }

    // MARK: - Playlist detail (saved lists)

    /// What the playlist detail screen must keep of Up Next's reorder wiring: the rows are `ForEach(list.items)`, `.onDelete`
    /// comes before `.adaptiveReorderable(legacyMove:`, the iOS 27 container resolves its sources against the LIVE items (never a
    /// snapshot taken when the body ran) and moves through the library, and the toolbar holds an `EditButton` under
    /// `#if os(iOS)`. Below iOS 27 the wrapper falls back to `.onMove`, which shows drag handles only in edit mode, so without
    /// the button an iOS 18 to 26 listener cannot reorder a playlist at all.
    private func playlistViolations(in viewSource: String) -> [WiringViolation] {
        var violations: [WiringViolation] = []
        let code = SourceScanning.prepared(viewSource)
        if !String(code.filter { !$0.isWhitespace }).contains("ForEach(list.items)") {
            violations.append(WiringViolation(message: "playlist rows must be ForEach(list.items)"))
        }
        let delete = SourceScanning.indices(of: ".onDelete", in: code).first
        let adaptive = SourceScanning.indices(of: ".adaptiveReorderable(legacyMove:", in: code).first
        if delete == nil || adaptive == nil {
            violations.append(WiringViolation(message: "playlist rows must retain deletion and adaptive reorder modifiers"))
        } else if let delete, let adaptive, delete > adaptive {
            violations.append(WiringViolation(message: ".onDelete must precede adaptiveReorderable"))
        }
        guard let containerStart = SourceScanning.indices(of: ".adaptiveReorderContainer(", in: code).first,
              let containerClose = SourceScanning.matching(code, open: containerStart + ".adaptiveReorderContainer".count),
              let callbackOpen = code[(containerClose + 1)..<code.count].firstIndex(of: "{").map({ code.distance(from: code.startIndex, to: $0) }),
              let callbackClose = SourceScanning.matching(code, open: callbackOpen) else {
            return violations + [WiringViolation(message: "playlist list must attach adaptiveReorderContainer")]
        }
        let arguments = String(code[containerStart...containerClose].filter { !$0.isWhitespace })
        let callback = String(code[(callbackOpen + 1)..<callbackClose].filter { !$0.isWhitespace })
        if !arguments.contains("for:SavedListItem.self,itemID:\\.id") {
            violations.append(WiringViolation(message: "playlist container must use SavedListItem.id"))
        }
        if !callback.contains("letliveIDs=library?.list(listId)?.items.map(\\.id)") {
            violations.append(WiringViolation(message: "playlist callback must read the live items"))
        }
        if callback.contains("list.items") {
            violations.append(WiringViolation(message: "playlist callback must not use the items captured when the body ran"))
        }
        if !callback.contains("IdentityReorder.arguments(moving:sourceIDs,before:destinationID,in:liveIDs)") {
            violations.append(WiringViolation(message: "playlist callback must resolve identities against the live items"))
        }
        if !callback.contains("library?.move(in:listId,fromOffsets:move.from,toOffset:move.to)") {
            violations.append(WiringViolation(message: "accepted playlist moves must use SavedListLibrary.move"))
        }
        return violations + editButtonViolations(in: viewSource)
    }

    /// The `EditButton` must sit in a `ToolbarItem` inside an `#if os(iOS)` arm (it does not exist on the Mac). Read from masked
    /// text, comments blanked but the `#if` lines kept: `prepared` would drop the very arm this checks.
    private func editButtonViolations(in viewSource: String) -> [WiringViolation] {
        let lines = String(SourceScanning.masked(viewSource)).components(separatedBy: "\n")
        guard let at = lines.firstIndex(where: { $0.contains("EditButton()") }) else {
            return [WiringViolation(message: "playlist toolbar must hold an EditButton: below iOS 27 .onMove shows drag handles only in edit mode")]
        }
        var open: [(condition: String, line: Int, inElse: Bool)] = []
        for (index, line) in lines[..<at].enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#if ") {
                open.append((trimmed.dropFirst(4).replacingOccurrences(of: " ", with: ""), index, false))
            } else if trimmed.hasPrefix("#elseif") || trimmed.hasPrefix("#else") {
                if !open.isEmpty { open[open.count - 1].inElse = true }
            } else if trimmed.hasPrefix("#endif") {
                if !open.isEmpty { open.removeLast() }
            }
        }
        guard let arm = open.last, arm.condition == "os(iOS)", !arm.inElse else {
            return [WiringViolation(message: "the EditButton must sit directly under #if os(iOS): it does not exist on the Mac")]
        }
        if !lines[arm.line...at].contains(where: { $0.contains("ToolbarItem(") }) {
            return [WiringViolation(message: "the EditButton must be a ToolbarItem")]
        }
        return []
    }

    func test_playlistDetailKeepsTheQueuesReorderWiring_andAnEditButtonOnIOS() throws {
        let url = SourceScanning.repoRoot(from: #filePath)
            .appendingPathComponent("YourPods/YourPods/Views/SavedLists/SavedListDetailView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let violations = playlistViolations(in: source)
        XCTAssertEqual(violations, [], violations.map(\.message).joined(separator: "\n"))
    }

    func test_playlistScannerRejectsEachMissingPiece() {
        func detail(delete: String = ".onDelete { _ in }\n.adaptiveReorderable(legacyMove: { _, _ in })",
                    callbackLiveLine: String = "let liveIDs = library?.list(listId)?.items.map(\\.id) ?? []",
                    toolbar: String = "#if os(iOS)\nToolbarItem(placement: .primaryAction) { EditButton() }\n#endif") -> String {
            """
            ForEach(list.items) { item in SavedListItemRow(item: item) }
            \(delete)
            .adaptiveReorderContainer(for: SavedListItem.self, itemID: \\.id, isEnabled: true) { sourceIDs, destinationID in
                \(callbackLiveLine)
                guard let move = IdentityReorder.arguments(moving: sourceIDs, before: destinationID, in: liveIDs) else { return }
                library?.move(in: listId, fromOffsets: move.from, toOffset: move.to)
            }
            .toolbar {
            \(toolbar)
            }
            """
        }
        XCTAssertEqual(playlistViolations(in: detail()), [], "the planted valid source is clean")

        let rows: [(why: String, source: String, expected: String)] = [
            ("no EditButton", detail(toolbar: ""), "must hold an EditButton"),
            ("an EditButton only in a comment", detail(toolbar: "// EditButton()"), "must hold an EditButton"),
            ("an EditButton under the Mac arm", detail(toolbar: "#if os(macOS)\nToolbarItem(placement: .primaryAction) { EditButton() }\n#endif"), "directly under #if os(iOS)"),
            ("an EditButton with no #if (a Mac compile error)", detail(toolbar: "ToolbarItem(placement: .primaryAction) { EditButton() }"), "directly under #if os(iOS)"),
            ("an EditButton in the else arm", detail(toolbar: "#if os(iOS)\n#else\nToolbarItem(placement: .primaryAction) { EditButton() }\n#endif"), "directly under #if os(iOS)"),
            ("an EditButton that is no toolbar item", detail(toolbar: "#if os(iOS)\nEditButton()\n#endif"), "must be a ToolbarItem"),
            ("delete after reorder", detail(delete: ".adaptiveReorderable(legacyMove: { _, _ in })\n.onDelete { _ in }"), "must precede adaptiveReorderable"),
            ("a snapshot callback", detail(callbackLiveLine: "let liveIDs = list.items.map(\\.id)"), "must read the live items"),
        ]
        for row in rows {
            let messages = playlistViolations(in: row.source).map(\.message)
            XCTAssertTrue(messages.contains { $0.contains(row.expected) }, "\(row.why): \(messages)")
        }
    }

    func test_libraryModernReorderHasLiveIdentityAndGating() throws {
        let root = SourceScanning.repoRoot(from: #filePath)
        let url = root.appendingPathComponent("YourPods/YourPods/Views/LibraryView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let violations = libraryViolations(in: source)
        XCTAssertEqual(violations, [], violations.map(\.message).joined(separator: "\n"))
    }

    func test_libraryScannerRejectsEachMissingEnablingCondition() {
        let conditions = ["settingsManager.librarySortOrder == .custom", "!isEpisodeSearchActive",
                          "!isSelectingForGroup", "filterMode != .groups"]
        let allConditions = conditions.joined(separator: " && ")
        let valid = #"""
        var flatListView: some View {
            ForEach(ordered, id: \.url) { podcast in podcastRow(podcast) }
            .onDelete { _ in }
            .adaptiveReorderable(legacyMove: { _, _ in })
            .adaptiveReorderContainer(for: Podcast.self, itemID: \.url, isEnabled: \#(allConditions)) { sourceIDs, destinationID in
                guard \#(allConditions) else { return }
                let ordered = filteredSubscriptions
                guard let move = IdentityReorder.arguments(moving: sourceIDs, before: destinationID, in: ordered.map(\.url)) else { return }
                podcastManager.reorderSubscriptions(from: move.from, to: move.to, filteredList: ordered)
            }
        }
        """#
        XCTAssertEqual(libraryViolations(in: valid), [])
        for condition in conditions {
            let removal = condition == conditions[0] ? "\(condition) && " : " && \(condition)"
            let missingAtAttachment = valid.replacingOccurrences(of: removal, with: "", range: valid.range(of: "isEnabled: \(allConditions)"))
            XCTAssertTrue(libraryViolations(in: missingAtAttachment).contains { $0.message.contains("enabling condition") }, condition)
            let missingAtAction = valid.replacingOccurrences(of: removal, with: "", range: valid.range(of: "guard \(allConditions)"))
            XCTAssertTrue(libraryViolations(in: missingAtAction).contains { $0.message.contains("recheck") }, condition)
        }
    }

    func test_scannerIgnoresCommentsAndStringBait() {
        let adaptive = #"""
        func adaptiveReorderable(legacyMove: Move) -> some View {
            // #available(iOS 27, macOS 27, *) { self.reorderable() } else { self.onMove(perform: legacyMove) }
            let decoy = "#available(iOS 27, macOS 27, *) { .reorderable() } .onMove(perform: legacyMove)"
            return self
        }
        """#
        let violations = availabilityViolations(in: adaptive).map(\.message)
        XCTAssertTrue(violations.contains { $0.contains("availability branch") }, "\(violations)")

        let view = #"""
        Section("Now Playing") { NowPlayingQueueRow(item: current) }
        Section("Up Next") {
            ForEach(upcoming) { item in UpNextQueueRow(item: item) }
            .onDelete { _ in }
            .adaptiveReorderable(legacyMove: { _, _ in })
        }
        .adaptiveReorderContainer(for: QueueItem.self, itemID: \.id) { sourceIDs, destinationID in
            let decoy = "let liveQueue = playerManager.audioManager.queue"
            IdentityReorder.arguments(moving: sourceIDs, before: destinationID, in: upcoming.map(\.id))
        }
        """#
        let queueMessages = queueViolations(viewSource: view, adaptiveSource: adaptive).map(\.message)
        XCTAssertTrue(queueMessages.contains { $0.contains("27 availability branch") }, "\(queueMessages)")
        XCTAssertTrue(queueMessages.contains { $0.contains("live audio queue") }, "\(queueMessages)")
        XCTAssertTrue(queueMessages.contains { $0.contains("captured queue snapshot") }, "\(queueMessages)")
    }

    func test_scannerRejectsSelfOnlyModernContainerBranch() {
        let adaptive = """
        func adaptiveReorderContainer<Item, ID>(for item: Item.Type, itemID: KeyPath<Item, ID>, isEnabled: Bool, move: Move) -> some View {
            if #available(iOS 27, macOS 27, *) { self }
            else { self }
        }
        """
        let violations = containerBranchViolations(in: adaptive).map(\.message)
        XCTAssertTrue(violations.contains { $0.contains("native .reorderContainer") }, "\(violations)")
        XCTAssertTrue(violations.contains { $0.contains("native sources") }, "\(violations)")
        XCTAssertTrue(violations.contains { $0.contains("before and end") }, "\(violations)")
    }

    func test_scannerDetectsMissingFallbackAndUnsafeQueueSnapshots() {
        let adaptive = """
        func adaptiveReorderable(legacyMove: Move) -> some View {
            if #available(iOS 27, macOS 27, *) { self.reorderable() }
            else { self }
        }
        """
        let view = #"""
        Section("Now Playing") { NowPlayingQueueRow(item: current) }
        Section("Up Next") {
            ForEach(upcoming) { item in
                NowPlayingQueueRow(item: item)
            }
            .onDelete { _ in }
            .adaptiveReorderable(legacyMove: { _, _ in })
        }
        .adaptiveReorderContainer(for: QueueItem.self, itemID: \.id) { sourceIDs, destinationID in
            IdentityReorder.arguments(moving: sourceIDs, before: destinationID, in: upcoming.map(\.id))
        }
        """#
        let violations = queueViolations(viewSource: view, adaptiveSource: adaptive).map(\.message)
        XCTAssertTrue(violations.contains { $0.contains(".onMove") }, "\(violations)")
        XCTAssertTrue(violations.contains { $0.contains("Now Playing") }, "\(violations)")
        XCTAssertTrue(violations.contains { $0.contains("live audio queue") }, "\(violations)")
        XCTAssertTrue(violations.contains { $0.contains("captured queue snapshot") }, "\(violations)")
    }

    func test_macUpNextEpisodeAndClipRowsExposeASeparateReorderGrip() throws {
        let source = SourceScanning.prepared(try productionSources().queue)
        for row in ["UpNextQueueRow", "UpNextClipRow"] {
            let declaration = "struct \(row): View {"
            let start = try XCTUnwrap(SourceScanning.indices(of: declaration, in: source).first)
            let open = start + declaration.count - 1
            let close = try XCTUnwrap(SourceScanning.matching(source, open: open))
            let body = String(source[(open + 1)..<close].filter { !$0.isWhitespace })
            XCTAssertTrue(body.contains(".modifier(MacQueueReorderGrip(isVisible:!isFirst||!isLast))"),
                          "\(row) needs a drag surface beside its playback button on the Mac")
        }
    }

    func test_queueViewAndAdaptiveWrapperPreserveRequiredWiring() throws {
        let sources = try productionSources()
        let violations = queueViolations(viewSource: sources.queue, adaptiveSource: sources.adaptive)
        XCTAssertEqual(violations, [], violations.map(\.message).joined(separator: "\n"))
    }
}
