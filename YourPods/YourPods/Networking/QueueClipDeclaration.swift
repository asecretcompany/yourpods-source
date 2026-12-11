import Foundation

/// What this build tells the server about clip rows in Up Next, and whether it tells it.
///
/// A client that declares `clips` receives clip rows on a pull and REPLACES them on a push; one that also declares `topics`
/// receives and replaces topic rows. `topics` without `clips` is `400 invalid body`, so the two
/// travel together as `declared`. The declaration is spelled here and nowhere else (`UltraClipsDeclarationGuardTests`): a
/// request carries it as a value of this type, a pull as `pullQuery`.
///
/// `isOn` is `true`. Every clip control and every declaration reads it through
/// `PlayerManager.clipDeclarationSwitch`, which a test overrides to exercise the off state.
struct QueueClipDeclaration: Codable, Equatable, Sendable {
    /// Whether this build declares clip rows to the server at all.
    static let isOn = true

    /// The declaration a declared request carries: clips and topics together.
    static let declared = QueueClipDeclaration(clips: true, topics: true)

    /// The query a declared `GET /queue` carries, with no leading `?`.
    static let pullQuery = "clips=1&topics=1"

    let clips: Bool
    let topics: Bool
}
