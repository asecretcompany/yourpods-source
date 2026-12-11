import SwiftUI
import XCTest
@testable import YourPods

/// The pickers that choose which version of a transcript or of chapters opens first: Ultra's, the publisher's or the listener's
/// own. Part A is one podcast's override (`PodcastSettings.ultraTranscriptSource` / `ultraChaptersSource`, nil
/// = Global Setting); Part B is the global setting (`SettingsManager.ultraTranscriptSourceRaw` / `ultraChaptersSourceRaw`). Each is
/// driven through the very binding its picker uses.
///
/// The rules from the key semantics:
/// - An unknown stored word reads as "not set" (Global Setting per podcast, Ultra globally) and is NEVER rewritten: showing a picker is
///   a read, and only the listener's pick writes.
/// - `mine` is a transcript value only: on chapters it reads as unset, and the chapters picker never lists it.
/// - Choosing Global Setting on a podcast clears the override, and after a confirmed push that goes out as an explicit `null`, which
///   deletes the key. A GLOBAL null is a stored value, not a delete, so Part B never writes one.
@MainActor
final class UltraSourceSettingsTests: XCTestCase {

    // MARK: - Helpers

    /// A settings value held outside the binding, as the sheet holds `podcast.effectiveSettings`.
    private final class Holder {
        var settings: PodcastSettings
        init(_ settings: PodcastSettings = PodcastSettings()) { self.settings = settings }
        var binding: Binding<PodcastSettings> { Binding(get: { self.settings }, set: { self.settings = $0 }) }
    }

    private static func raw(_ kind: UltraSourceKind, in settings: PodcastSettings) -> String? {
        kind == .transcript ? settings.ultraTranscriptSource : settings.ultraChaptersSource
    }

    private static func holder(_ kind: UltraSourceKind, raw: String?) -> Holder {
        var settings = PodcastSettings()
        if kind == .transcript { settings.ultraTranscriptSource = raw } else { settings.ultraChaptersSource = raw }
        return Holder(settings)
    }

    private static func isolatedDefaults() -> (defaults: UserDefaults, suite: String) {
        let suite = "UltraSourceSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private static func storedKeys(_ defaults: UserDefaults, _ suite: String) -> Set<String> {
        Set((defaults.persistentDomain(forName: suite) ?? [:]).keys)
    }

    private static func globalRaw(_ kind: UltraSourceKind, in settings: SettingsManager) -> String? {
        kind == .transcript ? settings.ultraTranscriptSourceRaw : settings.ultraChaptersSourceRaw
    }

    private static func setGlobalRaw(_ kind: UltraSourceKind, _ value: String?, in settings: SettingsManager) {
        if kind == .transcript { settings.ultraTranscriptSourceRaw = value } else { settings.ultraChaptersSourceRaw = value }
    }

    private static let globalKey: [UltraSourceKind: String] = [.transcript: "ultraTranscriptSource", .chapters: "ultraChaptersSource"]
    private static let kinds: [UltraSourceKind] = [.transcript, .chapters]
    /// What a picker of each kind lists, spelled out here so the loops below drive real choices even if `choices(for:)` were empty.
    private static let choicesOf: [UltraSourceKind: [UltraSource]] = [.transcript: [.ultra, .publisher, .mine], .chapters: [.ultra, .publisher]]

    // MARK: - Part A: the choices a picker lists

    func test_choices_transcriptHasMine_chaptersDoesNot() {
        XCTAssertEqual(UltraSourceSettings.choices(for: .transcript), [.ultra, .publisher, .mine],
                       "the transcript can be the listener's own: a device makes one")
        XCTAssertEqual(UltraSourceSettings.choices(for: .chapters), [.ultra, .publisher],
                       "a device makes no chapters, so the chapters picker never offers mine")
    }

    // MARK: - Part A: what the per-podcast picker shows

    /// An unknown word shows as Global Setting, and showing it leaves the stored word exactly as it was: a later
    /// build may add a value, and this one must not rewrite it.
    func test_podcastBinding_showsAnUnknownRawAsGlobalSetting_andNeverRewritesIt() {
        let rows: [(raw: String?, transcript: UltraSource?, chapters: UltraSource?)] = [
            (nil, nil, nil),
            ("ultra", .ultra, .ultra),
            ("publisher", .publisher, .publisher),
            ("someFuture", nil, nil),
            ("both", nil, nil),                       // the web's own example of an unknown value
            ("Ultra", nil, nil),                      // another case of a known word is not that word
            (" publisher", nil, nil),
            ("", nil, nil),
        ]
        for kind in Self.kinds {
            for row in rows {
                let holder = Self.holder(kind, raw: row.raw)
                let before = holder.settings
                let shown = UltraSourceSettings.podcastBinding(holder.binding, kind: kind).wrappedValue
                let name = "\(kind) raw = \(String(describing: row.raw))"
                XCTAssertEqual(shown, kind == .transcript ? row.transcript : row.chapters, name)
                XCTAssertEqual(Self.raw(kind, in: holder.settings), row.raw, "\(name): a read left the stored word as it was")
                XCTAssertEqual(holder.settings, before, "\(name): and nothing else changed")
            }
        }
    }

    func test_podcastBinding_chaptersMine_readsAsGlobalSetting() {
        let chapters = Self.holder(.chapters, raw: "mine")
        XCTAssertNil(UltraSourceSettings.podcastBinding(chapters.binding, kind: .chapters).wrappedValue,
                     "a chapters `mine` is a value the key does not know")
        XCTAssertEqual(chapters.settings.ultraChaptersSource, "mine", "and it stays stored: another platform may read it")
        let transcript = Self.holder(.transcript, raw: "mine")
        XCTAssertEqual(UltraSourceSettings.podcastBinding(transcript.binding, kind: .transcript).wrappedValue, .mine,
                       "the control: for the transcript `mine` is a value")
    }

    func test_podcastBinding_writesTheRawValue_andGlobalSettingClears() {
        for kind in Self.kinds {
            let other: UltraSourceKind = kind == .transcript ? .chapters : .transcript
            for choice in Self.choicesOf[kind] ?? [] {
                let holder = Self.holder(other, raw: "publisher")      // the other kind's override must survive
                let binding = UltraSourceSettings.podcastBinding(holder.binding, kind: kind)

                binding.wrappedValue = choice
                XCTAssertEqual(Self.raw(kind, in: holder.settings), choice.rawValue, "\(kind) <- \(choice): the wire word is stored")
                XCTAssertEqual(binding.wrappedValue, choice, "\(kind) <- \(choice): and the picker shows it")
                XCTAssertEqual(Self.raw(other, in: holder.settings), "publisher", "\(kind) <- \(choice): the other kind is not touched")

                binding.wrappedValue = nil
                XCTAssertNil(Self.raw(kind, in: holder.settings), "\(kind): Global Setting clears the override")
                XCTAssertNil(binding.wrappedValue)
                XCTAssertEqual(Self.raw(other, in: holder.settings), "publisher", "\(kind): clearing leaves the other kind alone")
            }
        }
    }

    /// A pick replaces an unknown word, which is how a listener moves off a value this build does not know.
    func test_podcastBinding_aPickReplacesAnUnknownWord() {
        let holder = Self.holder(.transcript, raw: "someFuture")
        UltraSourceSettings.podcastBinding(holder.binding, kind: .transcript).wrappedValue = .publisher
        XCTAssertEqual(holder.settings.ultraTranscriptSource, "publisher")
    }

    /// Choosing Global Setting after a push the server confirmed must reach the server as `null`, through the real
    /// push-payload rule and the real settings encoder. Both kinds, and the control: a pick after a confirmed push is a value, not a null.
    func test_aResetAfterAConfirmedPush_sendsNull() {
        for kind in Self.kinds {
            let key = Self.globalKey[kind] ?? ""
            let holder = Self.holder(kind, raw: "mine")
            let confirmed: [String: AnyCodableValue] = [key: .string("mine")]
            let binding = UltraSourceSettings.podcastBinding(holder.binding, kind: kind)

            binding.wrappedValue = nil
            XCTAssertEqual(PodcastSettingsPushPayload.forPush(current: holder.settings.toServerPayload(), lastPushed: confirmed,
                                                              clearable: PodcastSettings.syncedWireKeys),
                           [key: .null], "\(kind): a reset to Global Setting is an explicit null, which deletes the key")

            binding.wrappedValue = .publisher
            XCTAssertEqual(PodcastSettingsPushPayload.forPush(current: holder.settings.toServerPayload(), lastPushed: confirmed,
                                                              clearable: PodcastSettings.syncedWireKeys),
                           [key: .string("publisher")], "\(kind): the control: a pick goes out as its word")
        }
    }

    // MARK: - Part B: what the global picker shows

    /// The web's `ultraSourceValue(raw, kind) ?? 'ultra'`: nil, an unknown word and a chapters `mine` all show Ultra, and the read writes
    /// nothing, so the raw is exactly what was stored (nil stays nil, a future word stays that word).
    func test_globalBinding_showsUltraForNilUnknownAndChaptersMine_andNeverRewritesTheRaw() {
        let rows: [(raw: String?, transcript: UltraSource, chapters: UltraSource)] = [
            (nil, .ultra, .ultra),
            ("someFuture", .ultra, .ultra),
            ("publisher", .publisher, .publisher),
            ("mine", .mine, .ultra),
        ]
        for kind in Self.kinds {
            for row in rows {
                let (defaults, suite) = Self.isolatedDefaults()
                let settings = SettingsManager(defaults: defaults)
                Self.setGlobalRaw(kind, row.raw, in: settings)
                let keysBefore = Self.storedKeys(defaults, suite)
                let name = "\(kind) raw = \(String(describing: row.raw))"

                let shown = UltraSourceSettings.globalBinding(settings, kind: kind).wrappedValue
                _ = settings.asProfilePayload()      // what a sync cycle reads in the meantime

                XCTAssertEqual(shown, kind == .transcript ? row.transcript : row.chapters, name)
                XCTAssertEqual(Self.globalRaw(kind, in: settings), row.raw, "\(name): a read left the stored word as it was")
                XCTAssertEqual(defaults.string(forKey: Self.globalKey[kind] ?? ""), row.raw, "\(name): and the defaults agree")
                XCTAssertEqual(Self.storedKeys(defaults, suite), keysBefore, "\(name): showing the picker stored no key")
                let other: UltraSourceKind = kind == .transcript ? .chapters : .transcript
                XCTAssertNil(Self.globalRaw(other, in: settings), "\(name): the other kind stays unset")
            }
        }
    }

    func test_globalBinding_writesThePickedRawValue() {
        for kind in Self.kinds {
            for choice in Self.choicesOf[kind] ?? [] {
                let (defaults, suite) = Self.isolatedDefaults()
                let settings = SettingsManager(defaults: defaults)
                let binding = UltraSourceSettings.globalBinding(settings, kind: kind)

                binding.wrappedValue = choice

                XCTAssertEqual(Self.globalRaw(kind, in: settings), choice.rawValue, "\(kind) <- \(choice)")
                XCTAssertEqual(defaults.string(forKey: Self.globalKey[kind] ?? ""), choice.rawValue, "\(kind) <- \(choice): the synced key")
                XCTAssertEqual(binding.wrappedValue, choice, "\(kind) <- \(choice): and the picker shows it")
                XCTAssertEqual(Self.storedKeys(defaults, suite), [Self.globalKey[kind] ?? ""], "\(kind) <- \(choice): no other key is written")
                XCTAssertEqual(settings.asProfilePayload()[Self.globalKey[kind] ?? ""], .string(choice.rawValue),
                               "\(kind) <- \(choice): and it is what the next sync cycle's settings step sends")
            }
        }
    }

    /// A global null is a stored value on `PATCH /settings/profile`, so the picker has no way to unset: whatever the
    /// listener moves to is a word, and the key is never removed from here.
    func test_globalBinding_neverRemovesTheKey() {
        for kind in Self.kinds {
            let (defaults, _) = Self.isolatedDefaults()
            let settings = SettingsManager(defaults: defaults)
            let binding = UltraSourceSettings.globalBinding(settings, kind: kind)
            for choice in Self.choicesOf[kind] ?? [] {
                binding.wrappedValue = choice
                XCTAssertNotNil(defaults.object(forKey: Self.globalKey[kind] ?? ""), "\(kind) <- \(choice)")
            }
        }
    }

    // MARK: - The words

    /// The four strings are the web's (`podcast.*`) in every language, unchanged: they address nobody,
    /// so the translation register rules change nothing. "Ultra" is a product name. The picker's rows reuse the keys of the source
    /// switch (`ultra.source.*`) and the sheet's existing "Global Setting", so none of those is new.
    func test_thePodcastWords_areTheWebsInEveryLanguage_andTheRowsReuseExistingKeys() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Localizable.xcstrings")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        let strings = try XCTUnwrap((object as? [String: Any])?["strings"] as? [String: Any])
        func text(_ key: String, _ locale: String) -> String? {
            let entry = ((strings[key] as? [String: Any])?["localizations"] as? [String: Any])?[locale] as? [String: Any]
            return (entry?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        let expected: [(key: String, values: [String: String])] = [
            ("ultra.podcast.heading", ["en": "Ultra", "de": "Ultra", "es": "Ultra", "fr": "Ultra", "it": "Ultra", "nl": "Ultra"]),
            ("ultra.podcast.transcript", ["en": "Transcript", "de": "Transkript", "es": "Transcripción", "fr": "Transcription",
                                          "it": "Trascrizione", "nl": "Transcript"]),
            ("ultra.podcast.chapters", ["en": "Chapters", "de": "Kapitel", "es": "Capítulos", "fr": "Chapitres",
                                        "it": "Capitoli", "nl": "Hoofdstukken"]),
            ("ultra.podcast.hint", ["en": "Which one opens first when both exist.",
                                    "de": "Was zuerst geöffnet wird, wenn beides vorhanden ist.",
                                    "es": "Cuál se abre primero cuando existen los dos.",
                                    "fr": "Celui qui s’ouvre en premier quand les deux existent.",
                                    "it": "Quale si apre per primo quando esistono entrambi.",
                                    "nl": "Welke als eerste opent als beide bestaan."]),
        ]
        for row in expected {
            for (locale, value) in row.values {
                XCTAssertEqual(text(row.key, locale), value, "\(row.key) (\(locale))")
            }
        }
        for key in ["ultra.source.ultra", "ultra.source.publisher", "ultra.source.mine", "Global Setting"] {
            XCTAssertNotNil(strings[key], "\(key) is an existing key the pickers reuse: it must still be in the catalog")
        }
    }
}
