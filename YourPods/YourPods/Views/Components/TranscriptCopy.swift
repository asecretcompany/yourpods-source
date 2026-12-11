import Foundation

/// What a transcript line's menu copies.
enum TranscriptCopy {
    /// What Copy Transcript does when tapped.
    enum Action: Equatable {
        /// Puts the whole transcript on the clipboard.
        case copy
        /// Asks for Mac Extras, as Save Transcript does on a Mac without it.
        case unlock
    }

    /// Copy Transcript follows Save Transcript's Markdown availability: it copies where Save would save, asks for the unlock where
    /// Save would, and is not offered anywhere else, which keeps it off an Ultra transcript.
    static func action(for availability: TranscriptExportAvailability?) -> Action? {
        switch availability {
        case .available: .copy
        case .locked: .unlock
        case .inactive, .noSelection, .invalidTiming, .ultraSource, nil: nil
        }
    }

    /// The lines as the reader shows them, one per line: the speaker's name first where the reader shows one, never a timestamp
    /// (Save Transcript is the way to get those). A line with no words is left out.
    static func text(of items: [TranscriptItem], speakers: [UUID: String]) -> String {
        items.compactMap { item in
            let words = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else { return nil }
            return speakers[item.id].map { "\($0): \(words)" } ?? words
        }
        .joined(separator: "\n")
    }
}
