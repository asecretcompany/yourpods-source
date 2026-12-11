import Foundation
import XCTest
@testable import YourPods

@MainActor
final class TranscriptExportGateRevisionTests: XCTestCase {
    func test_canonicalMacGrantRevocationAndReunlockInvalidateHeldExport() async throws {
        for transition in ["current", "revoked", "re-unlocked"] {
            for panelAlreadyShown in [false, true] {
                let suite = "test.transcript-export.mac-gate.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let apple = FakeAppStoreClient()
                let store = EntitlementStore(defaults: defaults, appStore: apple, channel: .appStore, build: "26.10.0(1)")
                let gate = MacFeatureGate(provider: store, debugOverride: false, isRunningTests: false)
                XCTAssertTrue(store.recordMacGrant(Self.grant("101", purchase: 100, observed: 200)))
                let initial = store.macUnlockRevision
                XCTAssertGreaterThan(initial, 0, "real canonical record mutation must produce an epoch")
                XCTAssertEqual(gate.macUnlockRevision, initial)
                XCTAssertTrue(gate.isMacUnlocked)
                let windowID = UUID()
                let entered = panelAlreadyShown ? nil : expectation(description: "canonical gate export entered \(transition) \(panelAlreadyShown)")
                let pause = ExportGateRevisionPause { entered?.fulfill() }
                let controller = TranscriptExportController(currentContext: {
                    var ownership = TranscriptExportOwnership(windowID: windowID)
                    ownership.gateRevision = gate.macUnlockRevision
                    return .init(ownership: ownership, isVisible: true, isUnlocked: gate.isMacUnlocked, record: Self.record())
                }, format: { _, _ in
                    if !panelAlreadyShown { await pause.wait() }
                    return Data("captured free text".utf8)
                })
                var presentationID: UUID?
                if panelAlreadyShown {
                    await controller.prepare(as: .plainText)
                    presentationID = controller.presentation?.id
                    XCTAssertNotNil(presentationID)
                    Self.transition(transition, store: store)
                } else {
                    let held = Task { await controller.prepare(as: .plainText) }
                    await fulfillment(of: [try XCTUnwrap(entered)], timeout: 2)
                    Self.transition(transition, store: store)
                    await pause.release()
                    await held.value
                    presentationID = controller.presentation?.id
                }
                XCTAssertEqual(gate.isMacUnlocked, transition != "revoked")
                if transition == "current" {
                    XCTAssertEqual(store.macUnlockRevision, initial)
                    XCTAssertNotNil(presentationID, "unchanged current work is the positive control")
                    if let presentationID {
                        controller.complete(presentationID: presentationID, result: .success([Self.destination]))
                    }
                    XCTAssertEqual(controller.outcome, .exported)
                } else {
                    XCTAssertGreaterThan(store.macUnlockRevision, initial)
                    XCTAssertEqual(gate.macUnlockRevision, store.macUnlockRevision)
                    if let presentationID {
                        controller.complete(presentationID: presentationID, result: .success([Self.destination]))
                    }
                    XCTAssertNil(controller.presentation)
                    XCTAssertNil(controller.outcome)
                }
                XCTAssertEqual(apple.state.withLock { $0.checkCount }, 0)
                XCTAssertEqual(apple.state.withLock { $0.purchaseCount }, 0)
                XCTAssertFalse(store.syncUnlocked, "independent Mac license transitions must not grant Sync")
                XCTAssertEqual(Self.record().cues.first?.text, "captured free text")
            }
        }
    }

    func test_existingGateProjectionAcceptsCurrentExportAndIgnoresUnrelatedLicenseState() async throws {
        let suite = "test.transcript-export.unrelated-gate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let apple = FakeAppStoreClient()
        let store = EntitlementStore(defaults: defaults, appStore: apple, channel: .appStore, build: "26.10.0(1)")
        let gate = MacFeatureGate(provider: store, debugOverride: false, isRunningTests: false)
        let grant = Self.grant("101", purchase: 100, observed: 200)
        XCTAssertTrue(store.recordMacGrant(grant))
        let before = store.macUnlockRevision
        XCTAssertGreaterThan(before, 0)
        let windowID = UUID()
        let controller = TranscriptExportController(currentContext: {
            var ownership = TranscriptExportOwnership(windowID: windowID)
            ownership.gateRevision = gate.macUnlockRevision
            return .init(ownership: ownership, isVisible: true, isUnlocked: gate.isMacUnlocked, record: Self.record())
        }, format: { _, _ in Data("current bytes".utf8) })
        await controller.prepare(as: .plainText)
        let shown = try XCTUnwrap(controller.presentation)
        for change in ["same grant", "new observation", "first launch", "Sync", "account", "Pro", "rejected Mac grant"] {
            switch change {
            case "same grant": XCTAssertTrue(store.recordMacGrant(grant))
            case "new observation": XCTAssertTrue(store.recordMacGrant(Self.grant("101", purchase: 100, observed: 250)))
            case "first launch": store.recordFirstLaunch(hasSyncProfile: false)
            case "Sync": store.record(.syncUnlock())
            case "account": store.recordAccountTier("sync", isPro: false, account: "fixture@example.com")
            case "Pro": store.recordAccountTier("pro", isPro: true, account: "fixture@example.com")
            default:
                XCTAssertFalse(store.recordMacGrant(MacUnlockGrant(productID: "other-product",
                    purchaseDate: Date(timeIntervalSince1970: 400), observedAt: Date(timeIntervalSince1970: 500),
                    environment: .production, verification: .verified, storeTransactionID: "202")))
            }
            XCTAssertEqual(store.macUnlockRevision, before, change)
            XCTAssertEqual(gate.macUnlockRevision, before, change)
            XCTAssertTrue(gate.isMacUnlocked, change)
            XCTAssertEqual(controller.presentation?.id, shown.id, change)
        }
        controller.complete(presentationID: shown.id, result: .success([Self.destination]))
        XCTAssertEqual(controller.outcome, .exported)
        XCTAssertNil(controller.presentation)
        XCTAssertEqual(apple.state.withLock { $0.checkCount }, 0)
        XCTAssertEqual(apple.state.withLock { $0.purchaseCount }, 0)
    }

    // MARK: - An Ultra transcript is never exported (ultra sources, task 9; parity doc C7)

    /// Ultra is the only source the export gate refuses outright, locked or unlocked. The rows prove both orderings: a hidden window is
    /// `.inactive` before it is anything else, and Ultra is `.ultraSource` before it can be `.locked` (never "locked behind Mac Extras")
    /// or `.noSelection` (an Ultra load has no record). The Ultra rows with a record show the gate rests on the flag, not on the record
    /// being absent. The publisher and generated rows are the unchanged controls.
    func test_anUltraTranscript_isNeverExportable_lockedOrUnlocked() {
        struct Row {
            let name: String
            let ultra: Bool
            let unlocked: Bool
            var visible = true
            var record: TranscriptRecord?
            let expected: TranscriptExportAvailability
        }
        let publisher = Self.record(source: .publisher)
        let generated = Self.record(source: .generatedOnThisMac)
        let rows: [Row] = [
            .init(name: "ultra, unlocked, no record (what an Ultra load gives)", ultra: true, unlocked: true, record: nil, expected: .ultraSource),
            .init(name: "ultra, locked, no record", ultra: true, unlocked: false, record: nil, expected: .ultraSource),
            .init(name: "ultra, unlocked, with a record", ultra: true, unlocked: true, record: publisher, expected: .ultraSource),
            .init(name: "ultra, locked, with a record", ultra: true, unlocked: false, record: generated, expected: .ultraSource),
            .init(name: "ultra, unlocked, window hidden", ultra: true, unlocked: true, visible: false, record: nil, expected: .inactive),
            .init(name: "ultra, locked, window hidden", ultra: true, unlocked: false, visible: false, record: publisher, expected: .inactive),
            .init(name: "publisher, unlocked", ultra: false, unlocked: true, record: publisher, expected: .available),
            .init(name: "publisher, locked", ultra: false, unlocked: false, record: publisher, expected: .locked),
            .init(name: "generated, unlocked", ultra: false, unlocked: true, record: generated, expected: .available),
            .init(name: "generated, locked", ultra: false, unlocked: false, record: generated, expected: .locked),
            .init(name: "no source, unlocked, no record", ultra: false, unlocked: true, record: nil, expected: .noSelection),
            .init(name: "publisher, unlocked, window hidden", ultra: false, unlocked: true, visible: false, record: publisher, expected: .inactive),
        ]
        XCTAssertEqual(TranscriptExportFormat.allCases.count, 4, "every format is in the table")
        for row in rows {
            let controller = TranscriptExportController(currentContext: {
                .init(ownership: .init(windowID: Self.windowID), isVisible: row.visible, isUnlocked: row.unlocked,
                      record: row.record, isUltraSource: row.ultra)
            }, format: { _, _ in Data("never formatted".utf8) }, timedFormatCheck: { _ in true })
            for format in TranscriptExportFormat.allCases {
                XCTAssertEqual(controller.availability(for: format), row.expected, "\(row.name): \(format)")
            }
        }
    }

    /// The listener switches to Ultra while the export is being formatted, or after the system panel opened: the held work is dropped, and
    /// no panel shows or completes. The record stays the same through the switch, so only the Ultra flag can drop it. The unchanged run is
    /// the positive control.
    func test_switchingToUltra_whileFormatting_cancelsTheExport() async throws {
        for panelAlreadyShown in [false, true] {
            for switchToUltra in [false, true] {
                let label = "panelAlreadyShown=\(panelAlreadyShown) switchToUltra=\(switchToUltra)"
                let entered = panelAlreadyShown ? nil : expectation(description: "formatting entered \(label)")
                let pause = ExportGateRevisionPause { entered?.fulfill() }
                var isUltra = false
                let controller = TranscriptExportController(currentContext: {
                    .init(ownership: .init(windowID: Self.windowID), isVisible: true, isUnlocked: true,
                          record: Self.record(), isUltraSource: isUltra)
                }, format: { _, _ in
                    if !panelAlreadyShown { await pause.wait() }
                    return Data("captured text".utf8)
                })
                var presentationID: UUID?
                if panelAlreadyShown {
                    await controller.prepare(as: .plainText)
                    presentationID = controller.presentation?.id
                    XCTAssertNotNil(presentationID, label)
                    isUltra = switchToUltra
                } else {
                    let held = Task { await controller.prepare(as: .plainText) }
                    await fulfillment(of: [try XCTUnwrap(entered)], timeout: 2)
                    XCTAssertTrue(controller.isFormatting, "the export is held in the formatter: \(label)")
                    isUltra = switchToUltra
                    await pause.release()
                    await held.value
                    presentationID = controller.presentation?.id
                }
                if !panelAlreadyShown {
                    // Held in the formatter when the listener switched: the panel is never built for it.
                    XCTAssertEqual(presentationID != nil, !switchToUltra, "a panel appears only for the unchanged export: \(label)")
                }
                if let presentationID {
                    controller.complete(presentationID: presentationID, result: .success([Self.destination]))
                }
                XCTAssertFalse(controller.isFormatting, label)
                XCTAssertNil(controller.presentation, label)
                let expectedOutcome: TranscriptExportOutcome? = switchToUltra ? nil : .exported
                XCTAssertEqual(controller.outcome, expectedOutcome,
                               "an Ultra transcript's held export ends with nothing reported; the unchanged one completes: \(label)")
            }
        }
    }

    /// The controls say it plainly and offer nothing to buy: the Ultra check heads the chain, ahead of the locked branch with its Mac Extras
    /// button, and its branch holds only the explanation as plain text. The locked branch is read the same way as the positive control, so
    /// the words this test forbids in the Ultra branch are words it can see.
    func test_theControls_sayUltraCannotBeExported_andOfferNoMacExtras() throws {
        let path = "YourPods/YourPods/Views/Components/TranscriptExportControls.swift"
        let source = try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent(path), encoding: .utf8)
        let blank = SourceScanning.masked(source)
        let kept = SourceScanning.masked(source, keepStrings: true)
        func squeezed(_ range: Range<Int>) -> String { String(kept[range]).filter { !$0.isWhitespace } }
        /// The squeezed text between the braces of the `if` whose condition starts with `condition`, and where that block ends.
        func block(_ condition: String) throws -> (text: String, end: Int) {
            let hits = SourceScanning.indices(of: condition, in: blank)
            XCTAssertEqual(hits.count, 1, "exactly one `\(condition)` in \(path)")
            let start = try XCTUnwrap(hits.first)
            let open = try XCTUnwrap((start..<blank.count).first { blank[$0] == "{" })
            let close = try XCTUnwrap(SourceScanning.matching(blank, open: open))
            return (squeezed((open + 1)..<close), close)
        }

        let ultra = try block("if controller.availability(for: .plainText) == .ultraSource")
        let locked = try block("controller.availability(for: .plainText) == .locked")
        XCTAssertLessThan(ultra.end, locked.end, "the Ultra check comes first")
        XCTAssertTrue(squeezed((ultra.end + 1)..<blank.count).hasPrefix("elseifcontroller.availability(for:.plainText)==.locked{"),
                      "an Ultra transcript never reaches the locked branch or the menu: it is one chain, Ultra first")
        XCTAssertTrue(ultra.text.hasPrefix("Text(String(localized:\"transcript.export.ultraUnavailable\""), ultra.text)
        XCTAssertTrue(ultra.text.contains("defaultValue:\"Ultratranscriptscan'tbeexported.\""), ultra.text)
        XCTAssertTrue(ultra.text.hasSuffix(".font(.caption).foregroundStyle(.secondary)"), "plain caption text, as the unlock note: \(ultra.text)")
        XCTAssertEqual(ultra.text.components(separatedBy: "Text(").count - 1, 1, "only the explanation: \(ultra.text)")
        let purchaseOffer = ["Button(", "requestMacUnlock", "macUnlock.title", "transcript.export.unlock"]
        for offer in purchaseOffer {
            XCTAssertTrue(locked.text.contains(offer), "positive control: the locked branch does hold `\(offer)`")
        }
        for offer in purchaseOffer + ["Menu(", "a11y.transcript.export", "prepare(as:"] {
            XCTAssertFalse(ultra.text.contains(offer), "an Ultra transcript is offered no `\(offer)`: \(ultra.text)")
        }
        XCTAssertEqual(source.components(separatedBy: ".ultraSource").count - 1, 1, "one place decides it")
    }

    private static let windowID = UUID()
    private static let destination = URL(fileURLWithPath: "/fixture-only/export.txt")
    private static func transition(_ transition: String, store: EntitlementStore) {
        guard transition != "current" else { return }
        store.recordMacRevocation(.init(transactionID: "101", revocationDate: Date(timeIntervalSince1970: 300)))
        if transition == "re-unlocked" {
            XCTAssertTrue(store.recordMacGrant(grant("202", purchase: 400, observed: 500)))
        }
    }
    private static func grant(_ id: String, purchase: Double, observed: Double) -> MacUnlockGrant {
        .init(productID: MacUnlockPolicy.macUnlockProductID, purchaseDate: Date(timeIntervalSince1970: purchase),
            observedAt: Date(timeIntervalSince1970: observed), environment: .production,
            verification: .verified, storeTransactionID: id)
    }
    private static func record(source: TranscriptRecordSource = .publisher) -> TranscriptRecord {
        TranscriptRecord(source: source, episode: .init(id: .init(feedURL: "https://fixture.example/feed", guid: "one"),
            episodeTitle: "Episode", podcastTitle: "Show", feedLanguage: nil, audioURL: "https://fixture.example/audio.mp3",
            transcriptURL: nil, transcriptType: nil, durationSeconds: nil, publishedAt: nil, artworkURL: nil),
            createdAt: Date(timeIntervalSince1970: 1), languageIdentifier: nil,
            cues: [.init(text: "captured free text", start: 0, duration: 0)])
    }
}

private actor ExportGateRevisionPause {
    private let onEnter: @Sendable () -> Void
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    init(_ onEnter: @escaping @Sendable () -> Void) { self.onEnter = onEnter }
    func wait() async {
        onEnter()
        if !released { await withCheckedContinuation { continuation = $0 } }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
