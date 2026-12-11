import Foundation
import os

/// A `<podcast:person>` credit on a show or an episode.
///
/// Normalized the way the YourPods server does it, so the web player and the app show the same people. Stored on `Podcast` and
/// `Episode` as `personsJSON`. Local only: persons come from the feed and are never written to a sync payload.
struct FeedPerson: Codable, Equatable, Sendable {
    let name: String
    let role: String
    let group: String?
    let img: String?
    let href: String?

    /// The most credits kept for one show or one episode; the rest of a longer cast are dropped.
    static let maxPerOwner = 50

    /// Name trimmed, a blank name is dropped (nil). Role trimmed and lowercased, blank means `"host"`.
    /// Group trimmed and lowercased, blank means none. `img` and `href` are kept as written.
    init?(name: String, role: String?, group: String?, img: String?, href: String?) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let role = (role ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let group = (group ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.name = name
        self.role = role.isEmpty ? "host" : role
        self.group = group.isEmpty ? nil : group
        self.img = img
        self.href = href
    }

    /// JSON for `personsJSON`: nil for no persons, sorted keys so an unchanged list encodes to the same string
    /// (which is what lets `setIfChanged` skip the write).
    static func encode(_ persons: [FeedPerson]) -> String? {
        guard !persons.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(persons) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The persons in `personsJSON`; `[]` for nil or anything undecodable.
    static func decode(_ json: String?) -> [FeedPerson] {
        guard let json, let data = json.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([FeedPerson].self, from: data)) ?? []
    }
}

/// How the credits are shown: the heading, which persons, the link and the picture. Pure, so the rules are
/// testable apart from the view. Follows the web player's `PodcastDetailPage` and `urlSafety.safeUrl`.
enum FeedPersonsDisplay {
    enum Heading: Equatable { case hostedBy, hostsAndGuests }

    /// Web PodcastDetailPage: the heading looks at ALL persons (any role "guest" → hostsAndGuests);
    /// shown = persons whose group is nil or "cast", in order. nil when shown is empty.
    static func make(_ persons: [FeedPerson]) -> (heading: Heading, shown: [FeedPerson])? {
        let shown = persons.filter { $0.group == nil || $0.group == "cast" }
        guard !shown.isEmpty else { return nil }
        return (persons.contains { $0.role == "guest" } ? .hostsAndGuests : .hostedBy, shown)
    }

    /// Web urlSafety.safeUrl: http, https or mailto (case-insensitive, after trimming), else nil.
    static func safeLink(_ href: String?) -> URL? {
        url(href, schemes: ["http", "https", "mailto"])
    }

    /// The picture to fetch for a person: an http or https URL, else nil. `img` is stored as the feed wrote
    /// it, and the image loader would fetch a `file:` or `data:` URL too, so only the web schemes pass.
    static func imageURL(_ img: String?) -> URL? {
        url(img, schemes: ["http", "https"])
    }

    /// The role beside the name: nil for "host". The first letter of each word is capitalised, as the web's
    /// `text-transform: capitalize` shows it ("Guest"); a hyphenated role stays one word ("Co-host").
    static func roleLabel(_ person: FeedPerson) -> String? {
        guard person.role != "host" else { return nil }
        return person.role.split(separator: " ", omittingEmptySubsequences: false)
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }

    /// What VoiceOver says for one chip. With a role it is the translated "name, role" pattern; without one it
    /// is the name as the feed wrote it, which is feed data and deliberately not translated.
    static func accessibilityLabel(_ person: FeedPerson) -> String {
        guard let role = roleLabel(person) else { return person.name }
        let name = person.name
        return String(localized: "a11y.person.withRole", defaultValue: "\(name), \(role)",
                      comment: "VoiceOver label for a credited person: their name, then their role as the feed writes it (for example guest). Both are feed data.")
    }

    /// `text` trimmed, parsed, and kept only when its scheme (case-insensitive) is in `schemes` and an
    /// http(s) URL has a host. Anything malformed is nil, and a non-empty value that is dropped is logged
    /// (without the address, which is feed data).
    private static func url(_ text: String?, schemes: Set<String>) -> URL? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), schemes.contains(scheme) else {
            logger.debug("Dropped a person's link or picture: not an allowed address")
            return nil
        }
        if scheme.hasPrefix("http"), (url.host() ?? "").isEmpty {
            logger.debug("Dropped a person's link or picture: an http(s) address with no host")
            return nil
        }
        return url
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "rss")
}
