import Foundation
import XCTest

@testable import YourPodsMenuBarKit

/// The glyph reflects **state, not action**. Disambiguation is the job of the
/// accessibility description — which is the VoiceOver label — and a tooltip kept in
/// sync with it. That label is required, so it is tested.
@MainActor final class BarStatusTests: XCTestCase {

    func test_everyStateHasSomethingToDrawAndAVoiceOverLabel() {
        for status in BarStatus.allCases {
            XCTAssertTrue(status.usesBrandMark || !(status.symbolName ?? "").isEmpty, "\(status) must have a drawable glyph or brand mark")
            XCTAssertTrue(!status.accessibilityDescription.isEmpty,
                    "\(status) must have a VoiceOver label")
        }
    }

    func test_theSymbolsMatchTheSpecTable() {
        XCTAssertTrue(BarStatus.idle.symbolName == "waveform")
        XCTAssertTrue(BarStatus.buffering.symbolName == "waveform")
        XCTAssertTrue(BarStatus.playing.symbolName == "play.fill")
        XCTAssertTrue(BarStatus.paused.symbolName == "pause.fill")
        XCTAssertTrue(BarStatus.error.symbolName == "exclamationmark.triangle.fill")
    }



    func test_onlyPlayingCountsAsPlaying() {
        XCTAssertTrue(BarStatus.playing.isPlaying)
        for status in BarStatus.allCases where status != .playing {
            XCTAssertTrue(!status.isPlaying)
        }
    }

    func test_everyLabelIsDistinct() {
        // Two states that read identically to VoiceOver are two states a blind user
        // cannot tell apart.
        let labels = BarStatus.allCases.map(\.accessibilityDescription)
        XCTAssertTrue(Set(labels).count == labels.count)
    }

    func test_bufferingPulsesAndNothingElseDoes() {
        // An NSImage swap on a timer, never a hosted SwiftUI animation.
        XCTAssertTrue(BarStatus.buffering.pulses)
        for status in BarStatus.allCases where status != .buffering {
            XCTAssertTrue(!status.pulses)
        }
    }
    func test_accountStateAndQueueMutationAreAbsent() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let model = root.appendingPathComponent("YourPodsMenuBarKit/Model")
        for name in ["BarStatus", "PanelContent", "Playback", "PanelModel", "PanelKey"] {
            let source = try String(contentsOf: model.appendingPathComponent(name + ".swift"), encoding: .utf8)
            for forbidden in ["signedOut", "isSignedIn", "onSignIn", "onRefresh", "case refresh"] {
                XCTAssertFalse(source.contains(forbidden), "\(name) contains excluded account or refresh surface: \(forbidden)")
            }
        }
        let content = try String(contentsOf: model.appendingPathComponent("PanelContent.swift"), encoding: .utf8)
        XCTAssertTrue(content.contains("private(set) var rows"))
        let source = try String(contentsOf: model.appendingPathComponent("PanelModel.swift"), encoding: .utf8)
        for forbidden in ["onReorder", "onRemove", "onAdd", "onDelete"] {
            XCTAssertFalse(source.contains(forbidden))
        }
    }

    func test_localizationUsesFrameworkBundle() {
        XCTAssertEqual(KitLocalization.bundle.bundleIdentifier, "com.asecretcompany.yourpods.menubarkit")
        XCTAssertNotEqual(KitLocalization.bundle.bundleURL, Bundle.main.bundleURL)
    }
    func test_everyFrameworkStringHasAllSixLocales() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let catalog = root.appendingPathComponent("YourPodsMenuBarKit/Localizable.xcstrings")
        let data = try Data(contentsOf: catalog)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(object["strings"] as? [String: [String: Any]])
        XCTAssertFalse(strings.isEmpty)
        for (key, entry) in strings {
            let locales = try XCTUnwrap(entry["localizations"] as? [String: [String: Any]])
            XCTAssertEqual(Set(locales.keys), Set(["en", "de", "es", "fr", "it", "nl"]), key)
            for (locale, value) in locales {
                let units: [[String: String]]
                if let unit = value["stringUnit"] as? [String: String] {
                    XCTAssertEqual(Set(value.keys), ["stringUnit"], "\(key):\(locale)")
                    units = [unit]
                } else {
                    XCTAssertEqual(Set(value.keys), ["variations"], "\(key):\(locale)")
                    let variations = try XCTUnwrap(value["variations"] as? [String: Any])
                    XCTAssertEqual(Set(variations.keys), ["plural"], "\(key):\(locale)")
                    let plural = try XCTUnwrap(variations["plural"] as? [String: [String: Any]])
                    XCTAssertEqual(Set(plural.keys), ["one", "other"], "\(key):\(locale)")
                    units = try ["one", "other"].map { category in
                        let wrapper = try XCTUnwrap(plural[category])
                        XCTAssertEqual(Set(wrapper.keys), ["stringUnit"])
                        return try XCTUnwrap(wrapper["stringUnit"] as? [String: String])
                    }
                }
                for unit in units {
                    XCTAssertEqual(unit["state"], "translated", "\(key):\(locale)")
                    XCTAssertFalse((unit["value"] ?? "").isEmpty, "\(key):\(locale)")
                }
            }
        }
    }
    func test_attentionUsesAnUndimmedBadgedBrandMarkRatherThanThePlaybackTriangle() {
        XCTAssertTrue(BarStatus.needsAttention.usesBrandMark)
        XCTAssertFalse(BarStatus.needsAttention.appearsDisabled)
        XCTAssertTrue(BarStatus.needsAttention.showsAttentionBadge)
        XCTAssertNil(BarStatus.needsAttention.symbolName)
        XCTAssertFalse(BarStatus.error.usesBrandMark)
        XCTAssertFalse(BarStatus.error.showsAttentionBadge)
        XCTAssertEqual(BarStatus.error.symbolName, "exclamationmark.triangle.fill")
        for status in BarStatus.allCases {
            XCTAssertFalse(status.appearsDisabled, "Account-free state must remain undimmed: \(status)")
        }
    }

    func test_voiceOverUsesTheFullAppNameAndDistinctStateMeanings() {
        let expected: [(BarStatus, String)] = [
            (.idle, "YourPods — nothing playing"), (.buffering, "YourPods — loading"),
            (.playing, "YourPods — playing"), (.paused, "YourPods — paused"),
            (.error, "YourPods — error"), (.needsAttention, "YourPods — sync needs attention")
        ]
        for (status, label) in expected {
            XCTAssertEqual(status.accessibilityDescription, label, status.rawValue)
        }
    }

    func test_behavioralLookupsUseTheControlledEnglishTestLanguage() {
        XCTAssertEqual(KitLocalization.bundle.preferredLocalizations.first, "en")
        XCTAssertEqual(KitLocalization.text("Now Playing"), "Now Playing")
        XCTAssertEqual(SkipInterval.label(30, .forward), "Skip forward 30 seconds")
    }

    func test_explicitLocaleLookupsUsePackagedFrameworkTranslations() throws {
        let keys = ["YourPods — nothing playing", "YourPods — loading", "YourPods — playing",
                    "YourPods — paused", "YourPods — error", "YourPods — sync needs attention"]
        let expected: [(String, [String])] = [
            ("en", ["YourPods — nothing playing", "YourPods — loading", "YourPods — playing", "YourPods — paused", "YourPods — error", "YourPods — sync needs attention"]),
            ("de", ["YourPods — keine Wiedergabe", "YourPods — wird geladen", "YourPods — Wiedergabe", "YourPods — pausiert", "YourPods — Fehler", "YourPods — Synchronisierung benötigt Aufmerksamkeit"]),
            ("es", ["YourPods — sin reproducción", "YourPods — cargando", "YourPods — reproduciendo", "YourPods — en pausa", "YourPods — error", "YourPods — la sincronización requiere atención"]),
            ("fr", ["YourPods — aucune lecture", "YourPods — chargement", "YourPods — lecture en cours", "YourPods — en pause", "YourPods — erreur", "YourPods — synchronisation à vérifier"]),
            ("it", ["YourPods — nessuna riproduzione", "YourPods — caricamento", "YourPods — in riproduzione", "YourPods — in pausa", "YourPods — errore", "YourPods — la sincronizzazione richiede attenzione"]),
            ("nl", ["YourPods — niets speelt af", "YourPods — laden", "YourPods — speelt af", "YourPods — gepauzeerd", "YourPods — fout", "YourPods — synchronisatie vereist aandacht"])
        ]
        for (locale, labels) in expected {
            let path = try XCTUnwrap(KitLocalization.bundle.path(forResource: locale, ofType: "lproj"), locale)
            let bundle = try XCTUnwrap(Bundle(path: path), locale)
            for (key, label) in zip(keys, labels) {
                XCTAssertEqual(bundle.localizedString(forKey: key, value: nil, table: "Localizable"), label, "\(locale):\(key)")
            }
        }
    }
}
