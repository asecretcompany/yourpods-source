// YourPods/YourPods/Services/Import/SearchFieldInput.swift
import Foundation
import os

/// What the Add Podcasts search field holds: words to search for, or links to add.
///
/// One reader for the search field and Add by Link: `ImportLinkReader`, the same one a paste into the import uses. What it
/// guarantees never goes to the search provider:
/// - anything the reader reads as a link;
/// - text containing `://`, or one token starting with a podcast scheme (`http:`, `https:`, `feed:`, `pcast:`, `itpc:`,
///   `podcast:`), so a link typed with its scheme is never searched at any point, its `user:password@` included;
/// - a scheme-less address once its `user:password@` is typed (up to the last `@`), or a dotted host followed by `/`, alone or
///   among other words.
///
/// Not guaranteed, accepted by design, all for an address typed by hand without a scheme: `user:secr` before its
/// `@` arrives (it reads like `10:30` or `re:invent`, which must stay searches; pinned in `SearchFieldInputTests`), a password
/// that contains a `/`, and an address after a single or a triple slash. These can be sent to the provider as typed.
enum SearchFieldInput: Equatable {
    case empty, search(String), links([ImportCandidate]), linkInProgress

    /// A token starting with one of these is a link being typed, even before the reader can read it.
    private static let linkSchemes = ["http:", "https:", "feed:", "pcast:", "itpc:", "podcast:"]
    /// What the reader trims from around a token.
    private static let tokenTrim = CharacterSet(charactersIn: "<>()[]\"',.")

    /// The reader first; text it can't read but that is URL-shaped (contains "://", or is one whitespace-free
    /// token starting with http:, https:, feed:, pcast:, itpc:, podcast:) is .linkInProgress and never searched.
    ///
    /// Then a scheme-less address: one token with a `user:password@` or a dotted host and a `/` is read as
    /// `https://` + that token; in text of several words, such a token, or one that starts with a scheme above, means a link is
    /// in the text, and the text is never searched. A single link with a port and no path is a host still being typed, or a
    /// password read as a port, so it is `.linkInProgress` too.
    static func classify(_ text: String) -> SearchFieldInput {
        read(text).input
    }

    /// `classify`, with the text the reader read: the trimmed text, or `https://` and a lone scheme-less address.
    static func read(_ text: String) -> (input: SearchFieldInput, linkText: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (.empty, trimmed) }
        let candidates = ImportLinkReader.read(trimmed, origin: .link)
        if !candidates.isEmpty { return (readLinks(candidates), trimmed) }
        if isURLShaped(trimmed) { return (.linkInProgress, trimmed) }
        // A protocol-relative `//user:password@host/feed` is checked as the address after its two slashes.
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace })
            .map { $0.trimmingCharacters(in: tokenTrim) }
            .map { $0.hasPrefix("//") ? String($0.dropFirst(2)) : $0 }
        if tokens.count == 1, let token = tokens.first, isAddressLike(token) {
            let linkText = "https://" + token
            let found = ImportLinkReader.read(linkText, origin: .link)
            return (found.isEmpty ? .linkInProgress : readLinks(found), linkText)
        }
        if tokens.count > 1, tokens.contains(where: { isAddressLike($0) || startsWithSchemeAndMore($0) }) {
            return (.linkInProgress, trimmed)
        }
        return (.search(trimmed), trimmed)
    }

    /// The provider query, only for .search.
    var providerQuery: String? {
        if case .search(let query) = self { return query }
        return nil
    }

    /// The address a single link's row shows: the reader's, so any `user:password@` is already gone. Nil for several links,
    /// and for an Apple link, which has an id rather than an address.
    var linkAddress: String? {
        guard case .links(let candidates) = self, candidates.count == 1, let only = candidates.first else { return nil }
        return only.feedURL ?? only.title
    }

    /// `.links`, except a single feed with a port and no path: `https://user:12345` reads as host `user`, port 12345.
    private static func readLinks(_ candidates: [ImportCandidate]) -> SearchFieldInput {
        if candidates.count == 1, let feedURL = candidates.first?.feedURL, let components = URLComponents(string: feedURL),
           components.port != nil, components.path.isEmpty {
            return .linkInProgress
        }
        return .links(candidates)
    }

    private static func isURLShaped(_ text: String) -> Bool {
        if text.contains("://") { return true }
        guard !text.contains(where: { $0.isWhitespace }) else { return false }
        let lower = text.lowercased()
        return linkSchemes.contains { lower.hasPrefix($0) }
    }

    /// `user:password@…`, optionally after a podcast scheme, or a dotted host followed by `/`. The username may hold an `@`
    /// (`me@mail.com:secret@host`; the reader splits at the last `@`). Not `name@thing.com`, `me@example.com/feed`, `10:30`,
    /// `re:invent` or `a.b`.
    private static func isAddressLike(_ token: String) -> Bool {
        token.range(of: #"^(?:(?:feed|pcast|itpc|podcast):(?://)?)?[^\s/:]+:[^\s/@]+@"#,
                    options: [.regularExpression, .caseInsensitive]) != nil
            || token.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/"#, options: .regularExpression) != nil
    }

    /// A token such as `feed:user:secret`: a scheme above with something after it. `podcast:` alone is a word.
    private static func startsWithSchemeAndMore(_ token: String) -> Bool {
        let lower = token.lowercased()
        return linkSchemes.contains { lower.hasPrefix($0) && lower.count > $0.count }
    }
}

/// Where a link the listener asked to add goes: the podcast preview for one plain feed, the import review for anything else.
enum LinkAddRoute: Equatable {
    case preview(feedURL: String)   // exactly one plain feed: no credentials, no Apple id, no problem
    case review                     // everything else goes to PodcastImporter.openLinks(text, origin: .link)

    /// The route for what the reader found. A feed with a password goes to the review, which keeps the password in the
    /// Keychain; the preview would fetch it without one.
    static func route(for candidates: [ImportCandidate]) -> LinkAddRoute {
        guard candidates.count == 1, let only = candidates.first, let feedURL = only.feedURL,
              only.credentials == nil, only.appleID == nil, only.problem == nil else { return .review }
        return .preview(feedURL: feedURL)
    }
}

/// What adding a link came to, for the field it was typed in.
enum LinkAddResult: Equatable {
    /// A preview, the library page or the review is on screen, or will be once the hidden-destination sheet has gone.
    case shown
    /// Nothing at the text could be read as a podcast: the text stays, and `SearchLinkCopy.failed` shows under it.
    case failed
    /// Handed on, but nothing will appear yet (no importer, or the review opens once the hidden-destination sheet has gone): the
    /// text stays.
    case notShown
    /// The links were read, and the import holds them until this device has a profile (it opens the review then): the text stays,
    /// and `SearchLinkCopy.waitsForProfile` shows under it and is announced, so the press is never silent.
    case waitsForProfile

    /// Whether the field the link came from is emptied.
    var clearsField: Bool { self == .shown }
    /// Whether `SearchLinkCopy.failed` shows under the field and is announced.
    var showsError: Bool { self == .failed }

    /// `clearsField`, only while the field still holds the text that was added: it stays editable meanwhile.
    func clearsField(fieldNow: String, added: String) -> Bool { clearsField && fieldNow == added }
    /// What the field says under the text and announces, only while it still holds the text that was added: why nothing opened.
    func message(fieldNow: String, added: String) -> String? {
        guard fieldNow == added else { return nil }
        switch self {
        case .failed: return SearchLinkCopy.failed
        case .waitsForProfile: return SearchLinkCopy.waitsForProfile
        case .shown, .notShown: return nil
        }
    }

    /// `showsError`, only while the field still holds the text that failed.
    func showsError(fieldNow: String, added: String) -> Bool { showsError && fieldNow == added }
}

/// The one route for a link from the search field or Add by Link. Its three effects are injected so the route is testable.
/// Logs the route and counts, never the text.
@MainActor
struct LinkAdder {
    /// Reads the feed through the deep-link router.
    var resolvePodcast: @MainActor (String) async -> DeepLinkOutcome
    /// Presents a preview or the library page; never given `.failed`.
    var present: @MainActor (DeepLinkOutcome) -> Void
    /// Opens the import review for the text the reader read; returns what came of it.
    var openReview: @MainActor (String) -> LinkAddResult

    private static let logger = Logger(subsystem: "com.yourpods", category: "getStarted")

    /// One plain feed opens its preview, or the library page when it is followed. A feed that can't be read is not forwarded
    /// (no alert, no closed sheet): the result is `.failed` and the field says so. Anything else opens the import review.
    func add(_ text: String) async -> LinkAddResult {
        let read = SearchFieldInput.read(text)
        guard case .links(let candidates) = read.input else {
            Self.logger.info("⟦GETSTARTED⟧ Add link: nothing readable as a podcast link")
            return .failed
        }
        switch LinkAddRoute.route(for: candidates) {
        case .preview(let feedURL):
            let outcome = await resolvePodcast(feedURL)
            guard outcome != .failed else {
                Self.logger.info("⟦GETSTARTED⟧ Add link: the feed couldn't be read; the field keeps the link")
                return .failed
            }
            Self.logger.info("⟦GETSTARTED⟧ Add link: one feed, opening its page")
            present(outcome)
            return .shown
        case .review:
            Self.logger.info("⟦GETSTARTED⟧ Add link: \(candidates.count, privacy: .public) candidate(s), opening the review")
            return openReview(read.linkText)
        }
    }
}

extension LinkAdder {
    /// The review route as Add Podcasts runs it, for the text the reader read. With no profile the import holds the links until one
    /// exists (`PodcastImporter.begin`) and nothing closes, so the field can say why. Otherwise the review opens, after the
    /// hidden-destination sheet has gone when one is up or going (the root presents one sheet at a time). With no importer in
    /// this window nothing opens.
    static func openReview(_ text: String, importer: PodcastImporter?, navigation: NavigationState) -> LinkAddResult {
        guard let importer else {
            logger.error("⟦GETSTARTED⟧ Add link: no importer in this window; the review can't open")
            return .notShown
        }
        guard importer.library.activeProfileId != nil else {
            importer.openLinks(text, origin: .link)
            logger.notice("⟦GETSTARTED⟧ Add link: no profile yet; the import holds the links and the field says so")
            return .waitsForProfile
        }
        // The screen the field was on goes with the sheet, so nothing is cleared when the review opens later.
        let ranNow = navigation.performClosingModal { importer.openLinks(text, origin: .link) }
        return ranNow && importer.review != nil ? .shown : .notShown
    }
}

/// The search field's link row and Add by Link's words. Every member is `String(localized:)`, or an `if` of such.
enum SearchLinkCopy {
    /// "Add This Link", or "Add 3 Links".
    static func addTitle(count: Int) -> String {
        if count == 1 {
            return String(localized: "search.link.addOne", defaultValue: "Add This Link",
                          comment: "Add Podcasts: the row under the search field when it holds one podcast link; it opens that podcast.")
        }
        return String(localized: "search.link.addMany", defaultValue: "Add \(count) Links",
                      comment: "Add Podcasts: the row under the search field when it holds several podcast links; it opens a review of them. Argument 1 is how many (two or more).")
    }

    /// The row's VoiceOver hint: a preview for one plain feed, the import review for anything else.
    static func hint(opensReview: Bool) -> String {
        if opensReview {
            return String(localized: "search.link.reviewHint", defaultValue: "Lists the podcasts found before anything is added.",
                          comment: "Add Podcasts: VoiceOver hint for the row that adds links typed in the search field, when they open a list of the podcasts found to choose from.")
        }
        return String(localized: "search.link.hint", defaultValue: "Opens a preview before anything is added.",
                      comment: "Add Podcasts: VoiceOver hint for the row that adds the link typed in the search field.")
    }

    /// Shown under the search field's link row or the Add by Link field, and announced, when the links wait for this device to have
    /// a profile.
    static var waitsForProfile: String {
        String(localized: "search.link.waitsForProfile", defaultValue: "This device has no profile yet. Add one in Settings → Sync & Account, and the podcasts found here open for review.",
               comment: "Add Podcasts: shown under links typed in the search field or in Add by Link when this device has no profile (no Vault Mode, no sync account) yet. The podcasts found are kept and listed for review once a profile is added. 'Settings' is the app's Settings screen: use Apple's word for it. 'Sync & Account' is the name of a category in Settings: use the same translation as that category's title. Keep the arrow. Two full sentences.")
    }

    /// Shown under the search field's link row or the Add by Link field, and announced, when no podcast could be read.
    static var failed: String {
        String(localized: "search.link.failed", defaultValue: "Couldn't read a podcast at this link. Check the address and try again.",
               comment: "Add Podcasts: shown under the link typed in the search field or in Add by Link when no podcast could be read there.")
    }
}
