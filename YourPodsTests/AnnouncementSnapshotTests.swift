import XCTest
@testable import YourPods

/// The What's New snapshot bundled in the build: `whats-new.snapshot.<code>.json`, where the
/// code is the app's language folded to en, de, fr, it, es or nl, falling back to English, then to none. A missing or undecodable
/// file is no snapshot. No snapshot ships yet (the release text is not approved), so the feature must work with none.
final class AnnouncementSnapshotTests: XCTestCase {

    private static func file(_ version: String) -> Data {
        Data((#"{"schema":1,"locale":"x","releases":[{"version":""# + version + #"","url":"https://yourpods.app/whats-new/","#
            + #""highlights":[]}]}"#).utf8)
    }
    private static let garbage = Data("not json".utf8)

    func test_picksTheAppLanguage_elseEnglish_elseNone() {
        let rows: [(why: String, language: String, files: [String: Data], expected: Data?)] = [
            ("German", "de", ["de": Self.file("1"), "en": Self.file("2")], Self.file("1")),
            ("a region folds to its language", "de-AT", ["de": Self.file("1"), "en": Self.file("2")], Self.file("1")),
            ("an underscore region folds too", "fr_CA", ["fr": Self.file("3"), "en": Self.file("2")], Self.file("3")),
            ("each shipping language", "nl", ["nl": Self.file("4"), "en": Self.file("2")], Self.file("4")),
            ("a language the app does not ship reads English", "pt-BR", ["pt": Self.file("5"), "en": Self.file("2")], Self.file("2")),
            ("its own file missing: English", "it", ["en": Self.file("2")], Self.file("2")),
            ("its own file undecodable: English", "es", ["es": Self.garbage, "en": Self.file("2")], Self.file("2")),
            ("English", "en-GB", ["en": Self.file("2"), "de": Self.file("1")], Self.file("2")),
            ("no file at all: none", "de", [:], nil),
            ("English undecodable and no other: none", "en", ["en": Self.garbage], nil),
            ("only another language's file: none", "fr", ["de": Self.file("1")], nil),
        ]
        for row in rows {
            var asked: [String] = []
            let data = AnnouncementSnapshot.data(forLanguage: row.language) { name in
                asked.append(name)
                return row.files.first { "whats-new.snapshot.\($0.key)" == name }?.value
            }
            XCTAssertEqual(data, row.expected, row.why)
            XCTAssertTrue(asked.allSatisfy { $0.hasPrefix("whats-new.snapshot.") }, "\(row.why): asked \(asked)")
        }
    }

    /// Read from a real bundle the way `TrackingURLStripper` reads its JSON (`url(forResource:withExtension:)`).
    func test_readsTheResourceFromABundle_andAnEmptyBundleGivesNone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AnnouncementSnapshotTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let full = root.appendingPathComponent("Full.bundle")
        let empty = root.appendingPathComponent("Empty.bundle")
        try FileManager.default.createDirectory(at: full, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try Self.file("9").write(to: full.appendingPathComponent("whats-new.snapshot.de.json"))
        let fullBundle = try XCTUnwrap(Bundle(url: full))
        let emptyBundle = try XCTUnwrap(Bundle(url: empty))
        XCTAssertEqual(AnnouncementSnapshot.data(forLanguage: "de", in: fullBundle), Self.file("9"))
        XCTAssertNil(AnnouncementSnapshot.data(forLanguage: "fr", in: fullBundle), "no fr and no en file")
        XCTAssertNil(AnnouncementSnapshot.data(forLanguage: "de", in: emptyBundle))
    }

    /// With no snapshot and no fetch, the store serves nothing: no highlights, so no card.
    @MainActor
    func test_withNoSnapshot_theStoreServesNoWhatsNew() throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("AnnouncementSnapshotTests-\(UUID().uuidString).bundle")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        let bundle = try XCTUnwrap(Bundle(url: empty))
        let closed = AnnouncementGateInputs(firebaseSignedIn: false, ultraOnlyModeStored: false, activeServerHost: nil,
                                            newsFromYourPodsOptIn: false)
        let store = AnnouncementStore(gateInputs: { closed }, languageCode: { "de" }, transport: FakeAnnouncementTransport(),
                                      cache: AnnouncementCache(directory: empty.appendingPathComponent("cache")),
                                      snapshot: { _ in AnnouncementSnapshot.data(forLanguage: "de", in: bundle) }, appVersion: "26.11.0")
        XCTAssertNil(store.whatsNew)
        XCTAssertNil(store.news)
    }
}
