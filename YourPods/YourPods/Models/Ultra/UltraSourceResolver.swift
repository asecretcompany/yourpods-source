import Foundation

/// Whose version of a transcript or of chapters opens: ours, the publisher's, or the listener's own devices'.
/// The raw values are the wire values of `ultraTranscriptSource` and `ultraChaptersSource`.
///
/// Case order is the fallback order and the order a picker lists them in.
enum UltraSource: String, Sendable, Hashable, CaseIterable {
    case ultra, publisher, mine
}

/// Which of the two things a source is being chosen for. `mine` exists for the transcript only: a device
/// makes no chapters.
enum UltraSourceKind: Sendable, Hashable {
    case transcript, chapters
}

/// Which versions exist for one episode. `mine` is ignored for chapters.
struct UltraSourceAvailability: Equatable, Sendable {
    var ultra: Bool
    var publisher: Bool
    var mine: Bool = false
}

/// The one rule that picks an episode's transcript or chapters source: a row-for-row port of the web's
/// `resolveUltraSource`. It is a pure function of its arguments, so a caller can hold the result and recompute it
/// only when an input changes. Nothing per playback tick calls it.
enum UltraSourceResolver {
    /// A stored source value, if this build knows it for `kind`. Anything else reads as "not set" and is never
    /// rewritten, which leaves room for a later value. `mine` is a transcript value only: a device makes no
    /// chapters, so a stored chapters `mine` is a value the key does not know.
    static func value(_ raw: String?, kind: UltraSourceKind) -> UltraSource? {
        guard let raw, let source = UltraSource(rawValue: raw) else { return nil }
        return source == .mine && kind == .chapters ? nil : source
    }

    /// The version a listener asked for: the switch flipped on that episode this session, else the podcast's
    /// override, else the global setting (both read as values of `kind`), else ours. It may not exist for the
    /// episode; `resolve` is what falls back.
    static func wanted(kind: UltraSourceKind, episodeChoice: UltraSource?, podcastOverride: String?, global: String?) -> UltraSource {
        episodeChoice ?? value(podcastOverride, kind: kind) ?? value(global, kind: kind) ?? .ultra
    }

    /// Which version opens: the wanted one if the episode has it, otherwise the first it has in the fixed
    /// order ultra, publisher, mine (never "the level below": a podcast's missing `mine` falls to ultra, not
    /// to the global setting). `nil` when the episode has none. For chapters `has.mine` is ignored.
    static func resolve(kind: UltraSourceKind, episodeChoice: UltraSource?, podcastOverride: String?, global: String?,
                        has: UltraSourceAvailability) -> UltraSource? {
        let target = wanted(kind: kind, episodeChoice: episodeChoice, podcastOverride: podcastOverride, global: global)
        let present = available(has, kind: kind)
        return present.contains(target) ? target : present.first
    }

    /// The versions that exist, in the fallback order, which is the order a picker lists them. A picker is
    /// offered when there are two or more. For chapters `mine` is dropped whatever `has.mine` says.
    static func available(_ has: UltraSourceAvailability, kind: UltraSourceKind) -> [UltraSource] {
        UltraSource.allCases.filter { source in
            switch source {
            case .ultra: has.ultra
            case .publisher: has.publisher
            case .mine: kind == .transcript && has.mine
            }
        }
    }

    /// True when the publisher gives this episode chapters: a chapters file, inline chapters, or timestamps in
    /// the description that `ChapterService.parseChaptersFromDescription` reads as chapters. Stricter than the
    /// test that shows the Chapters button (any description at all), because it decides whether the Ultra /
    /// Publisher switch is offered and whether "publisher" is a version that exists. An empty string is not set.
    static func publisherHasChapters(chaptersUrl: String?, chaptersJSON: String?, description: String?) -> Bool {
        if !(chaptersUrl ?? "").isEmpty || !(chaptersJSON ?? "").isEmpty { return true }
        guard let description, !description.isEmpty else { return false }
        return !ChapterService.parseChaptersFromDescription(description).isEmpty
    }
}

/// A source switch, by value: no store, no environment. Drawn only when `available.count >= 2`.
struct UltraSourceSwitchModel {
    let selected: UltraSource
    let available: [UltraSource]
    let onChoose: @MainActor (UltraSource) -> Void
}
