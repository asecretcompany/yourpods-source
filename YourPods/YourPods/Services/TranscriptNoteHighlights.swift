import Foundation
import SwiftUI

/// A note's quoted stretch of the transcript, as the reader needs it to highlight lines.
struct TranscriptNoteHighlight: Equatable, Sendable {
    let annotationId: String
    let colorName: String?
    let noteText: String
    let startSec: Double
    let endSec: Double
}

/// Which transcript lines a note highlights, and how. The web's `TranscriptViewer.buildHighlightMap`, ported.
enum TranscriptNoteHighlights {
    /// A cue matches a note when `cue.start < note.endSec && cue.end > note.startSec`; the first matching note in `notes` order wins.
    static func map(items: [TranscriptItem], notes: [TranscriptNoteHighlight]) -> [UUID: TranscriptNoteHighlight] {
        guard !items.isEmpty, !notes.isEmpty else { return [:] }
        var map: [UUID: TranscriptNoteHighlight] = [:]
        for item in items {
            if let note = notes.first(where: { item.start < $0.endSec && item.end > $0.startSec }) {
                map[item.id] = note
            }
        }
        return map
    }

    /// The note colours the editor offers. A missing or unknown name is purple, the web's default.
    static func tint(for colorName: String?) -> Color {
        switch colorName {
        case "blue": return .blue
        case "green": return .green
        case "yellow": return .yellow
        case "red": return .red
        default: return .purple
        }
    }

    /// The start of a note's text shown under its line: the first 30 characters, no ellipsis (the web's badge).
    static func excerpt(_ text: String) -> String {
        String(text.prefix(30))
    }
}
