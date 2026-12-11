// YourPodsTests/AppIntentsCanonicalLines.swift
import XCTest

/// The canonical text form of a built app's App Intents metadata
/// (`Metadata.appintents/extract.actionsdata`): one sorted line per action, entity and
/// App Shortcut. Compiled into both test targets, so the iOS and the Mac goldens are read
/// the same way. Must stay identical to `lines()` in scripts/appintents_golden.py.
enum AppIntentsCanonicalLines {
    static func lines(from data: Data) throws -> [String] {
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var lines: [String] = []
        for (id, value) in root["actions"] as? [String: Any] ?? [:] {
            let a = value as? [String: Any] ?? [:]
            let title = (a["title"] as? [String: Any])?["key"] as? String ?? "-"
            let description = ((a["descriptionMetadata"] as? [String: Any])?["descriptionText"]
                               as? [String: Any])?["key"] as? String ?? "-"
            let openApp = (a["openAppWhenRun"] as? Bool) ?? false
            let modes = (a["supportedModes"] as? Int).map(String.init) ?? "-"
            lines.append("action:\(id)|title=\(title)|description=\(description)|openAppWhenRun=\(openApp)|supportedModes=\(modes)")
        }
        for (name, value) in root["entities"] as? [String: Any] ?? [:] {
            let e = value as? [String: Any] ?? [:]
            let display = (e["displayTypeName"] as? [String: Any])?["key"] as? String ?? "-"
            lines.append("entity:\(name)|\(display)")
        }
        for s in root["autoShortcuts"] as? [[String: Any]] ?? [] {
            let id = s["actionIdentifier"] as? String ?? "-"
            let phrases = (s["phraseTemplates"] as? [[String: Any]] ?? [])
                .compactMap { $0["key"] as? String }.sorted()
            lines.append("shortcut:\(id)|\(phrases.joined(separator: ";"))")
        }
        return lines.sorted()
    }
}
