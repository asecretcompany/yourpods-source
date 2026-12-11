import Foundation

/// The caps and string rules of the sync contract, enforced on the device for every listener, Vault included,
/// so a later upload never meets them. Pure: functions of their arguments.
enum SavedListRules {
    /// Live lists per account.
    static let maxLists = 100
    /// Items per list.
    static let maxItems = 500
    /// A name's length in Unicode code points, not characters.
    static let maxNameCodePoints = 120
    /// An `episodeUrl`'s length in UTF-8 bytes.
    static let maxEpisodeUrlBytes = 2048
    /// A request body, a margin under the server's 1 MB cap.
    static let maxBodyBytes = 900_000

    /// The name as the server will read it: trimmed of whitespace and newlines. Nil when it is then empty,
    /// longer than `maxNameCodePoints` Unicode code points (a family emoji is five), or holds U+0000.
    static func normalizedName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              name.unicodeScalars.count <= maxNameCodePoints,
              !holdsNul(name) else { return nil }
        return name
    }

    /// A name from an episode's title: trimmed, cut to `maxNameCodePoints` code points, trimmed again, or
    /// `fallback` when nothing is left.
    static func nameFrom(episodeTitle: String, fallback: String) -> String {
        let trimmed = episodeTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let cut = String(trimmed.unicodeScalars.prefix(maxNameCodePoints))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cut.isEmpty ? fallback : cut
    }

    /// Whether the server would take this draft: none of its six strings holds U+0000, and `episodeUrl` is
    /// there and at most `maxEpisodeUrlBytes` UTF-8 bytes.
    static func isStorable(_ draft: SavedListItemDraft) -> Bool {
        let strings = [draft.podcastUrl, draft.episodeUrl, draft.episodeGuid ?? "", draft.title,
                       draft.podcastTitle, draft.artUrl]
        return !strings.contains(where: holdsNul)
            && !draft.episodeUrl.isEmpty
            && draft.episodeUrl.utf8.count <= maxEpisodeUrlBytes
    }

    /// The key two rows share when they are the same row (the duplicate rule): the exact `episodeUrl`
    /// and the clip id in lowercase, the spelling the server stores. An episode row has no clip id and so
    /// never shares a key with a clip of the same episode.
    ///
    /// The two parts are joined by U+0000, which `isStorable` keeps out of every `episodeUrl`.
    static func rowKey(episodeUrl: String, clipId: String?) -> String {
        guard let clipId else { return episodeUrl }
        return episodeUrl + "\u{0}" + clipId.lowercased()
    }

    /// A new list or item id: a lowercase UUID, the spelling the server answers with.
    static func newId() -> String {
        UUID().uuidString.lowercased()
    }

    private static func holdsNul(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value == 0 }
    }
}
