import SwiftUI

/// The Next choice of the Topics settings: what Next does while a topic plays. Wire key `ultraTopicNext`, the word
/// `part` (the next part of the topic) or `item` (leave the topic for the next Up Next item). Kept out of the section view so a
/// test can drive the very binding the picker uses.
enum UltraTopicSettings {
    /// The stored word for "the next part of the topic". Also what an unset or unknown word reads as.
    static let nextPart = "part"
    /// The stored word for "leave the topic".
    static let nextItem = "item"

    /// The choice the picker shows selected for a stored word: `item` only for the word `item`, the same rule as
    /// `SettingsManager.ultraTopicNextLeavesTopic`, so the picker and what Next does cannot disagree. Any other word, a missing
    /// one or one of another type shows the default.
    static func nextChoice(raw: String?) -> String { raw == nextItem ? nextItem : nextPart }

    /// The picker's binding. Reading it is a read: an unknown stored word shows as the default and is not rewritten. Only the
    /// listener's choice writes, and it replaces whatever was stored.
    static func nextBinding(_ settings: SettingsManager) -> Binding<String> {
        Binding(get: { nextChoice(raw: settings.ultraTopicNextRaw) }, set: { settings.ultraTopicNextRaw = $0 })
    }
}
