import Foundation
import os

/// What a share gesture produced. A refusal is its own case, so no caller can open an empty share sheet.
enum ShareOutcome {
    /// Items for the system share sheet.
    case items([Any])
    /// A private or paid feed with no public web page to share instead: nothing leaves the device, and the listener is told
    /// why (`ShareRefusalCopy`).
    case refusedPrivateFeed
    /// An Enhanced share that went out plain: the share sheet with these items, which hold the link the server gave
    /// (or Share Episode's share when no enhanced create was made), then the notice's line once the share is completed.
    case itemsWithNotice([Any], EnhancedShareNotice)
}

// MARK: - Enhanced share

/// Whether a share menu offers the Enhanced share item, and its subtitle's numbers. The one place the offer rule lives.
struct EnhancedShareOffer: Equatable, Sendable {
    let left: Int
    let limit: Int
    let resetsAt: Date?

    /// The item shows only when every one of these conditions holds: the account has the Ultra flag (`isUltra`); this account unlocked
    /// the episode and its results are ready (`ownEpisodeState`, read from Ultra's own cache, never the showcase cache); the podcast
    /// is not a showcase podcast, where every share is already enhanced; `GET /ultra/credits` carries `enhancedShares` (absent is
    /// the server's switch being closed); and a tap would send a create at all, so the feed and audio address are not private, paid
    /// or CDN-signed (`ShareLinkBuilder.addressesAllowEnhancedCreate`, the tap's own address checks) and no feed login is stored
    /// (`feedLogin`, read off the main actor by the share menu: only `.absent` offers; nil, not yet read, does not). Nil otherwise.
    /// At none left it is still offered: a re-share of an episode already counted is free, and only the server knows. The tap keeps
    /// its own checks (`sendsEnhancedCreate`).
    static func resolve(isUltra: Bool, ownEpisodeState: UltraState?, isShowcase: Bool,
                        enhancedShares: UltraEnhancedShares?, podcastUrl: String, episodeUrl: String?, episodeGuid: String?,
                        feedLogin: FeedCredentialPresence?) -> EnhancedShareOffer? {
        guard isUltra, ownEpisodeState == .ready, !isShowcase,
              let enhancedShares, enhancedShares.limit > 0,
              feedLogin == .absent,
              ShareLinkBuilder.addressesAllowEnhancedCreate(podcastUrl: podcastUrl, episodeUrl: episodeUrl, episodeGuid: episodeGuid)
        else { return nil }
        return EnhancedShareOffer(left: enhancedShares.left, limit: enhancedShares.limit, resetsAt: enhancedShares.resetsAt)
    }
}

/// What the sharer is told after an Enhanced share that went out plain, once the share itself was completed. The one place the
/// outcome rule lives. Two lines, as on the web: the limit has its own words, and every other plain answer shares one.
enum EnhancedShareNotice: Equatable, Sendable {
    /// `enhanced: false` with `limit_reached`: the period's enhanced episodes are used up.
    case limitReached
    /// `enhanced: false` for any other reason or none (`not_unlocked`, which a publisher opt-out also answers, `not_ready`,
    /// `not_ultra`, a word this build does not know), or a create that failed and fell back to the plain share.
    case notEnhanced

    /// Nil when there is nothing to say: the share was not asked to be enhanced (an ordinary item's answer says nothing about the
    /// page: a showcase share's `enhanced: false` while the switch is closed still has the Ultra section), the answer granted it, or
    /// the answer has no `enhanced` at all (an older server; absent is not `false`).
    static func resolve(askedForEnhanced: Bool, answer: ShareCreateAnswer?) -> EnhancedShareNotice? {
        guard askedForEnhanced else { return nil }
        guard let answer else { return .notEnhanced }
        guard answer.enhanced == false else { return nil }
        return answer.enhancedReason == "limit_reached" ? .limitReached : .notEnhanced
    }

    /// The line, shown after the share sheet completes. The web's English (`ultra.share.*`).
    var text: String {
        switch self {
        case .limitReached:
            String(localized: "share.enhanced.plain.limitReached",
                   defaultValue: "Sent as a plain link: you've used this month's enhanced shares.",
                   comment: "Shown in an alert after the listener used the 'Enhanced share' item and finished sharing, when the link went out plain because this month's enhanced shares are used up. A plain link's web page shows the episode without what Ultra made for it. VoiceOver reads it. Keep the shape 'Sent as a plain link: …'.")
        case .notEnhanced:
            String(localized: "share.enhanced.plain.other",
                   defaultValue: "Sent as a plain link: this episode can't be shared enhanced right now.",
                   comment: "Shown in an alert after the listener used the 'Enhanced share' item and finished sharing, when the link went out plain for any reason other than the monthly limit (the episode is not ready, not unlocked, the publisher opted out, or the enhanced link could not be made). A plain link's web page shows the episode without what Ultra made for it. VoiceOver reads it. Keep the shape 'Sent as a plain link: …'.")
        }
    }
}

/// The Enhanced share item's words. A helper so every branch goes through `String(localized:)`.
enum EnhancedShareCopy {
    /// The item's title in a share menu.
    static var menuTitle: String {
        String(localized: "share.enhanced.menu", defaultValue: "Enhanced share",
               comment: "Item in an episode's Share menu, directly after 'Share Episode' (Ultra accounts only). Shares a link whose web page also shows what Ultra made for the episode (its summary, chapters, topics and moments). 'Enhanced' contrasts it with the plain share. The web writes it in sentence case.")
    }

    /// The item's subtitle: "2 of 3 left this month"; at none left "None left · resets Dec 1, 2026", or "None left" when the
    /// server gave no readable date.
    static func subtitle(_ offer: EnhancedShareOffer, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let left = offer.left
        let limit = offer.limit
        guard left == 0 else {
            return String(localized: "share.enhanced.left", defaultValue: "\(left) of \(limit) left this month", locale: locale,
                          comment: "Subtitle under the 'Enhanced share' menu item: how many of this month's enhanced shares are left. Argument 1 is how many are left (needs a plural form), argument 2 the month's limit (3 today). For example '2 of 3 left this month'. Short: one line under a menu item. Keep both numbers.")
        }
        guard let resetsAt = offer.resetsAt else {
            return String(localized: "share.enhanced.noneLeft", defaultValue: "None left", locale: locale,
                          comment: "Subtitle under the 'Enhanced share' menu item when none of this month's enhanced shares are left and the reset date is unknown. The item can still be tapped (sharing an episode already shared this way is free). Short: one line under a menu item.")
        }
        let named = UltraDate.named(resetsAt, locale: locale, timeZone: timeZone)
        return String(localized: "share.enhanced.noneLeftResets", defaultValue: "None left · resets \(named)", locale: locale,
                      comment: "Subtitle under the 'Enhanced share' menu item when none of this month's enhanced shares are left. Argument 1 is the date the count resets, written with the month's name, e.g. 'Dec 1, 2026'. The item can still be tapped (sharing an episode already shared this way is free). Short: one line under a menu item.")
    }

    /// The VoiceOver hint: what the item does that Share Episode does not.
    static var hint: String {
        String(localized: "share.enhanced.hint",
               defaultValue: "Shares a link whose page also shows what Ultra made for this episode.",
               comment: "VoiceOver hint of the 'Enhanced share' menu item: what it does that 'Share Episode' does not. 'Ultra' is the product name, never translated. Starts with a verb in the third person, as VoiceOver hints do.")
    }
}

/// The server's paid-feed hosts: a feed there, or on a subdomain, is the subscriber's own secret. Rule 2 of the server's
/// private-feed rule (`ServerPrivateFeedRule`), with its host list; also the share gate's own test on the feed and the
/// enclosure. `FeedURLPrivacy`, which Siri, Spotlight and the system surfaces read, is a separate decision.
enum PaidFeedHost {
    static let hosts = ["patreon.com", "supercast.com", "supercast.tech", "supportingcast.fm", "memberful.com",
                        "access.acast.com", "subscribers.transistor.fm"]

    /// Whether an `http://` or `https://` address (either in any case) sits on a paid-feed host: its host (see
    /// `FeedAddressText.hostName`) is one of `hosts` or ends in `.` and one of them. Space, tab, CR and LF around the
    /// address are ignored, and any other address is not judged.
    static func matches(_ address: String) -> Bool {
        guard let parts = FeedAddressText.httpParts(FeedAddressText.trimmed(address)) else { return false }
        return contains(host: FeedAddressText.hostName(parts.authority))
    }

    fileprivate static func contains(host: [UInt8]) -> Bool {
        hosts.contains { FeedAddressText.isOnDomain(host, $0) }
    }
}

/// The server's private-feed rule in full, ported on the UTF-8 bytes as the server's own code works, so
/// `private-feed-cases.json` pins the two case for case. The server applies it to a share's feed and enclosure and refuses either with 400 `private_feed`; the web's share menu judges
/// an episode's page with it. An address is private when
/// 1. its authority, under any scheme, carries credentials (an `@`);
/// 2. it is http(s) on a paid-feed host (`PaidFeedHost`);
/// 3. it is http(s) on Substack, with `/private/` in its path, in any case; or
/// 4. it is http(s) and a query parameter (split on `&` and `;`) is named like a credential once its name is
///    percent-decoded, in one pass, and lower-cased.
/// It is a heuristic on the text and can miss.
enum ServerPrivateFeedRule {
    private static let credentialParamNames = [
        "auth", "key", "sig", "apikey", "api_key", "pass", "pwd", "passwd",
        "access_key", "accesskey", "auth_key", "authkey", "private_key", "privatekey",
    ].map { Array($0.utf8) }
    private static let credentialParamParts = ["token", "secret", "signature", "password", "credential"].map { Array($0.utf8) }

    static func matches(_ address: String) -> Bool {
        let text = FeedAddressText.trimmed(address)
        if let authority = FeedAddressText.authorityAfterAnyScheme(text), authority.contains(UInt8(ascii: "@")) { return true }
        guard let parts = FeedAddressText.httpParts(text) else { return false }
        let host = FeedAddressText.hostName(parts.authority)
        if PaidFeedHost.contains(host: host) { return true }
        if FeedAddressText.isOnDomain(host, "substack.com"),
           FeedAddressText.contains(parts.path.map(FeedAddressText.lowerASCII), Array("/private/".utf8)) {
            return true
        }
        for field in parts.query.split(whereSeparator: { $0 == UInt8(ascii: "&") || $0 == UInt8(ascii: ";") }) {
            let name = FeedAddressText.percentDecodedOnce(Array(field.prefix { $0 != UInt8(ascii: "=") }))
                .map(FeedAddressText.lowerASCII)
            if credentialParamNames.contains(name) { return true }
            if credentialParamParts.contains(where: { FeedAddressText.contains(name, $0) }) { return true }
        }
        return false
    }
}

/// The server's string handling for feed addresses, on UTF-8 bytes with no URL parser.
private enum FeedAddressText {
    /// The address without the space, tab, CR and LF around it.
    static func trimmed(_ address: String) -> [UInt8] {
        let space: Set<UInt8> = [0x20, 0x09, 0x0D, 0x0A]
        var text = Array(address.utf8)[...]
        while let first = text.first, space.contains(first) { text = text.dropFirst() }
        while let last = text.last, space.contains(last) { text = text.dropLast() }
        return Array(text)
    }

    /// The authority of `scheme://authority…` under any scheme (an ASCII letter, then letters, digits, `+`, `-` or `.`):
    /// everything after `//` up to the first `/`, `?` or `#`. nil when the address does not start that way.
    static func authorityAfterAnyScheme(_ text: [UInt8]) -> ArraySlice<UInt8>? {
        guard let first = text.first, isASCIILetter(first) else { return nil }
        var index = 1
        while index < text.count, isASCIILetter(text[index]) || isASCIIDigit(text[index])
                || [UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: ".")].contains(text[index]) {
            index += 1
        }
        guard text[index...].starts(with: "://".utf8) else { return nil }
        return text[(index + 3)...].prefix(while: { !isAuthorityEnd($0) })
    }

    /// The authority, path and query (without its `?`, up to any `#`) of an `http://` or `https://` address, the scheme in
    /// any case. nil for anything else.
    static func httpParts(_ text: [UInt8]) -> (authority: ArraySlice<UInt8>, path: ArraySlice<UInt8>, query: ArraySlice<UInt8>)? {
        let head = text.prefix(8).map(lowerASCII)
        let start: Int
        if head.starts(with: "https://".utf8) {
            start = 8
        } else if head.starts(with: "http://".utf8) {
            start = 7
        } else {
            return nil
        }
        let rest = text[start...]
        let authority = rest.prefix(while: { !isAuthorityEnd($0) })
        let afterAuthority = rest[authority.endIndex...]
        let path = afterAuthority.prefix(while: { $0 != UInt8(ascii: "?") && $0 != UInt8(ascii: "#") })
        let afterPath = afterAuthority[path.endIndex...]
        let query = afterPath.first == UInt8(ascii: "?")
            ? afterPath.dropFirst().prefix(while: { $0 != UInt8(ascii: "#") })
            : ArraySlice<UInt8>()
        return (authority, path, query)
    }

    /// The host the server matches on: after the last `@`, ASCII lower-cased, without a `:port` (an empty one too, unless
    /// the host is a bracketed address) and without trailing dots.
    static func hostName(_ authority: ArraySlice<UInt8>) -> [UInt8] {
        let hostport = authority.lastIndex(of: UInt8(ascii: "@")).map { authority[authority.index(after: $0)...] } ?? authority
        var host = hostport.map(lowerASCII)
        if host.last != UInt8(ascii: "]"), let colon = host.lastIndex(of: UInt8(ascii: ":")),
           host[(colon + 1)...].allSatisfy(isASCIIDigit) {
            host.removeSubrange(colon...)
        }
        while host.last == UInt8(ascii: ".") { host.removeLast() }
        return host
    }

    /// Whether `host` is `domain` or a subdomain of it, at a label boundary.
    static func isOnDomain(_ host: [UInt8], _ domain: String) -> Bool {
        let name = Array(domain.utf8)
        return host == name || (host.count > name.count && Array(host.suffix(name.count + 1)) == [UInt8(ascii: ".")] + name)
    }

    /// Each `%` followed by two hex digits becomes the byte they name, in one left-to-right pass; anything else (`+`, a
    /// `%` without two hex digits after it) is kept as written.
    static func percentDecodedOnce(_ name: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var index = 0
        while index < name.count {
            if name[index] == UInt8(ascii: "%"), index + 2 < name.count,
               let high = hexValue(name[index + 1]), let low = hexValue(name[index + 2]) {
                out.append(high << 4 | low)
                index += 3
            } else {
                out.append(name[index])
                index += 1
            }
        }
        return out
    }

    static func contains(_ bytes: [UInt8], _ part: [UInt8]) -> Bool {
        guard !part.isEmpty, bytes.count >= part.count else { return part.isEmpty }
        return (0...(bytes.count - part.count)).contains { bytes[$0..<($0 + part.count)].elementsEqual(part) }
    }

    static func lowerASCII(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool { (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) }
    private static func isASCIIDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    private static func isAuthorityEnd(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "/") || byte == UInt8(ascii: "?") || byte == UInt8(ascii: "#")
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }
}

/// What the listener is told when a share is refused: a private or paid feed with no public web page to share instead
/// The share sheet's call sites show it as an alert (`SharePresenter`); Siri says its own line.
enum ShareRefusalCopy {
    static var title: String {
        String(localized: "share.privateFeed.title",
               defaultValue: "Can't Share",
               comment: "Title of the alert shown in place of the share sheet when the listener shares an episode, a moment, a note or a podcast from a private or paid feed that has no public web page to share instead. Nothing is shared. Short; English uses title case. VoiceOver reads it, then the message.")
    }

    static var message: String {
        String(localized: "share.privateFeed.message",
               defaultValue: "YourPods doesn't share private or paid feeds.",
               comment: "Message of the alert shown in place of the share sheet when the listener shares from a private or paid feed that has no public web page to share instead; it follows the title 'Can't Share', and VoiceOver reads it after the title. A private feed needs a password or a personal address; a paid feed comes with a membership, such as Patreon. 'Feed' is the technical word for the address a podcast is subscribed by. Keep YourPods untranslated.")
    }
}

/// All the data needed to build a share — rich if possible, plain otherwise.
struct ShareRequest: Sendable {
    let kind: ShareKind
    let podcastUrl: String
    let episodeUrl: String?
    let episodeGuid: String?
    let startSec: Int?          // timestamp shares only
    let episodeTitle: String?
    let podcastTitle: String
    let episodeLink: String?
}

/// What a clip share needs: the clip's outer bounds, its episode and podcast. Built from the run a row or the player holds.
struct ClipShareRequest: Sendable {
    let clipId: String
    let clipTitle: String
    let startSec: Int
    let endSec: Int
    let fallbackStartSec: Int
    let podcastUrl: String
    let episodeUrl: String?
    let episodeGuid: String?
    let episodeTitle: String?
    let podcastTitle: String
    let episodeLink: String?

    /// The outer bounds of the run (a topic's first part start to its last part end); the fallback timestamp is the first
    /// part's start.
    init(run: UltraRun, source: UltraRunSource, episodeLink: String?) {
        let first = run.parts.first?.startSec ?? 0
        clipId = run.clipId
        clipTitle = run.title
        startSec = first
        endSec = run.parts.last?.endSec ?? first
        fallbackStartSec = first
        podcastUrl = source.podcastUrl
        episodeUrl = source.audioUrl
        episodeGuid = source.episodeGuid
        episodeTitle = source.episodeTitle
        podcastTitle = source.podcastTitle
        self.episodeLink = episodeLink
    }
}

/// What a note share needs: the note's text and quote for the share sheet, and the episode and moment for the link.
/// The note's text goes into the share sheet only; the request to the server names the episode and the second.
struct NoteShareRequest: Sendable {
    let noteText: String
    let transcriptText: String?
    let share: ShareRequest

    /// The note's moment as the whole second the share route takes: floor, and 0 for a value that is not finite, is negative,
    /// or does not fit an `Int`. An older server's route answered 400 to a fraction.
    nonisolated static func wholeSeconds(_ seconds: Double) -> Int {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return 0 }
        return Int(seconds.rounded(.down))
    }

    /// A timestamp share of the note's episode: `kind` is `.episode`, `startSec` the note's whole second, no clip and no
    /// episode link.
    @MainActor
    init(annotation: Annotation) {
        noteText = annotation.noteText
        transcriptText = annotation.transcriptText
        share = ShareRequest(
            kind: .episode, podcastUrl: annotation.podcastUrl, episodeUrl: annotation.episodeUrl,
            episodeGuid: annotation.episodeGuid, startSec: Self.wholeSeconds(annotation.timestampSec),
            episodeTitle: annotation.episodeTitle, podcastTitle: annotation.podcastTitle ?? "", episodeLink: nil)
    }
}

extension ShareLinkBuilder {
    /// Share items for a note: its text, then a `share.yourpods.app` link that opens the episode at the note's moment (Bearer
    /// when signed in, else App Check, as every timestamp share), else the episode's audio address unless the server's rule
    /// calls it private. A private or paid feed shares its public page instead, or is refused (`publicPage`). The note's
    /// text never reaches the server.
    func makeNoteItems(for request: NoteShareRequest) async -> ShareOutcome {
        let text = ShareService.noteShareText(
            noteText: request.noteText, transcriptText: request.transcriptText,
            episodeTitle: request.share.episodeTitle ?? "", podcastTitle: request.share.podcastTitle)
        let share = request.share
        switch await richShareURL(for: share) {
        case .created(let url):
            return .items([text, url])
        case .privateFeed:
            guard let page = Self.publicPage(share.episodeLink, feed: share.podcastUrl, enclosure: share.episodeUrl) else {
                logger.info("Note share: private or paid feed with no public page — refused")
                return .refusedPrivateFeed
            }
            logger.info("Note share: private or paid feed — the text and its public page")
            return .items([text, page])
        case .unavailable:
            // `URL(string:)` is nil for an empty address, so no separate emptiness check. A public feed's enclosure that
            // the server's rule calls private is dropped: the text goes alone, and the share is not refused.
            if let address = share.episodeUrl, !ServerPrivateFeedRule.matches(address), let url = URL(string: address) {
                return .items([text, url])
            }
            logger.info("Note share: no rich link and no shareable episode address — sharing the text alone")
            return .items([text])
        }
    }
}

/// The words of the clip share menu item. A helper so every branch goes through `String(localized:)`.
enum ClipShareCopy {
    /// "Share clip 1:23–2:45": the player's share menu item while a clip owns the player.
    static func menuTitle(range: String) -> String {
        String(localized: "share.clip.menu",
               defaultValue: "Share clip \(range)",
               comment: "Item in the player's share menu while a clip owns the player; it replaces 'Share Position'. Shares a link to the clip. Argument 1 is the clip's time range, already formatted, such as '1:23–2:45'. Imperative verb phrase. 'Clip' means a short excerpt of an episode.")
    }
}

/// Starts a clip share and opens the system share sheet when the items are ready. The one place the rows, the Up Next row and
/// the player's menu share a moment or topic from.
enum ClipSharePresenter {
    #if os(iOS)
    @MainActor
    static func share(run: UltraRun, source: UltraRunSource, episodeLink: String?, from anchor: SharePresentationAnchor) {
        let request = ClipShareRequest(run: run, source: source, episodeLink: episodeLink)
        Task { @MainActor in
            let outcome = await ShareLinkBuilder.shared.makeClipItems(for: request)
            SharePresenter.present(outcome, from: anchor)
        }
    }
    #else
    @MainActor
    static func share(run: UltraRun, source: UltraRunSource, episodeLink: String?) {
        let request = ClipShareRequest(run: run, source: source, episodeLink: episodeLink)
        Task { @MainActor in
            let outcome = await ShareLinkBuilder.shared.makeClipItems(for: request)
            SharePresenter.present(outcome)
        }
    }
    #endif
}

extension ShareLinkBuilder {
    /// Share items for a moment or topic: a `share.yourpods.app` clip link and its caption, else the episode at the first
    /// part's timestamp.
    ///
    /// Bearer only. The route sits behind App Check or Firebase, and a request that carries the App Check header always
    /// answers 400 `clip_not_found`, so this never touches `createShare(_:token:)`. Every failure (a refusal, either 429,
    /// a network error, no session) falls back to the timestamp share, with no retry. The server rejects a body that has no
    /// podcast url or neither an episode url nor a guid, so such a request skips the call. A private or paid feed (iOS's own
    /// gate, or the server's 400 `private_feed`) falls back to its public page instead, or is refused (`publicPage`).
    func makeClipItems(for request: ClipShareRequest) async -> ShareOutcome {
        let link: String?
        switch await clipShareURL(for: request) {
        case .created(let url):
            let clipTitle = request.clipTitle
            let episodeTitle = request.episodeTitle ?? ""
            let range = QueueClipText.range(startSec: request.startSec, endSec: request.endSec)
            let podcastTitle = request.podcastTitle
            let text = String(
                localized: "share.clip.text",
                defaultValue: "🎧 \(clipTitle) — \(episodeTitle) (\(range)) — \(podcastTitle)",
                comment: "The text that goes with a shared clip's link, in a message or a post. Argument 1 is the clip's title, argument 2 the episode's title, argument 3 the clip's time range such as '1:23–2:45' and argument 4 the podcast's title; all four are user content, never translated. Only the pattern is localized, and it holds no words, so every language keeps the 🎧 emoji, the em dashes and the parentheses. Positional specifiers: keep all four.")
            return .items([text, url])
        case .unavailable:
            link = request.episodeLink
        case .privateFeed:
            guard let page = Self.publicPage(request.episodeLink, feed: request.podcastUrl, enclosure: request.episodeUrl) else {
                logger.info("Clip share: private or paid feed with no public page — refused")
                return .refusedPrivateFeed
            }
            link = page.absoluteString
        }
        return .items(ShareService.sharePosition(
            episodeTitle: request.episodeTitle ?? "", podcastTitle: request.podcastTitle,
            position: TimeInterval(request.fallbackStartSec), link: link))
    }

    private func clipShareURL(for request: ClipShareRequest) async -> RichShareOutcome {
        if isPrivateFeed(podcastUrl: request.podcastUrl, episodeUrl: request.episodeUrl) {
            logger.info("Clip share: private or paid feed — no rich link")
            return .privateFeed
        }
        if Self.enclosureIsPrivate(request.episodeUrl) {
            logger.info("Clip share: the enclosure is private to the server's rule — not sent, timestamp fallback")
            return .unavailable
        }
        let hasEpisode = [request.episodeUrl, request.episodeGuid].contains { $0?.isEmpty == false }
        guard hasEpisode, !request.podcastUrl.isEmpty else {
            logger.info("Clip share: body would be refused (no podcast or episode address) — timestamp fallback")
            return .unavailable
        }
        guard let authProvider, await authProvider.isAuthenticated else {
            logger.info("Clip share: no Firebase session — timestamp fallback")
            return .unavailable
        }
        let payload = ShareCreatePayload(
            kind: .episode, podcastUrl: request.podcastUrl, episodeUrl: request.episodeUrl,
            episodeGuid: request.episodeGuid, startSec: request.startSec, clipId: request.clipId)
        do {
            let bearerToken = try await authProvider.getValidToken()
            return .created(try await client.createShareAuthenticated(payload, bearerToken: bearerToken))
        } catch ShareClientError.privateFeed {
            logger.info("Clip share: 400 private_feed — the public page, or a refusal")
            return .privateFeed
        } catch {
            logger.info("Clip share: Bearer call failed — timestamp fallback (\(String(describing: error), privacy: .public))")
            return .unavailable
        }
    }
}

/// What an Enhanced share produced: the outcome to present, and the server's count of episodes left this period when it said one.
struct EnhancedShareResult {
    let outcome: ShareOutcome
    let enhancedLeft: Int?
}

extension ShareLinkBuilder {
    /// Whether an Enhanced share of this episode would send a create at all; where not, the tap shares plainly. False for a private or paid feed, an audio address the server's private-feed rule flags, and a body the route would
    /// refuse (no feed, or neither an audio address nor a guid). Reads the Keychain (`feedCredentialPresence`), so it runs off the main actor.
    @concurrent
    nonisolated func sendsEnhancedCreate(podcastUrl: String, episodeUrl: String?, episodeGuid: String?) async -> Bool {
        Self.addressesAllowEnhancedCreate(podcastUrl: podcastUrl, episodeUrl: episodeUrl, episodeGuid: episodeGuid)
            && feedCredentialPresence(podcastUrl) == .absent
    }

    /// The half of `sendsEnhancedCreate` that reads only the addresses, never the Keychain: false for a body the route would refuse,
    /// a feed or audio address `addressesArePrivate` flags, and an audio address the server's private-feed rule flags.
    static func addressesAllowEnhancedCreate(podcastUrl: String, episodeUrl: String?, episodeGuid: String?) -> Bool {
        let hasEpisode = [episodeUrl, episodeGuid].contains { $0?.isEmpty == false }
        guard hasEpisode, !podcastUrl.isEmpty else { return false }
        return !addressesArePrivate(podcastUrl: podcastUrl, episodeUrl: episodeUrl) && !enclosureIsPrivate(episodeUrl)
    }

    /// Whether a feed login is stored for this feed (`feedCredentialPresence`), read off the main actor: the Keychain half of the
    /// Enhanced share offer (`EnhancedShareOffer.resolve`).
    @concurrent
    nonisolated func feedLogin(for podcastUrl: String) async -> FeedCredentialPresence {
        feedCredentialPresence(podcastUrl)
    }

    /// The Enhanced share item's share: one Bearer create of the whole episode with `enhanced: true`, never on
    /// the App Check path (a request with that header has no user, so it is never enhanced) and never retried. The sharer always gets
    /// the link the server gave. When it went out plain, the outcome carries the line to show once the share is completed
    /// (`EnhancedShareNotice`). When no create could be made or it failed, the share is what Share Episode would have made, and it
    /// carries the line too. An Ultra action, like a moment share, so it is signed with the session whatever `signsOrdinaryShares`
    /// says; the item only appears on an episode this account unlocked, so the create names nothing the server was not told.
    func makeEnhancedItems(for req: ShareRequest) async -> EnhancedShareResult {
        let ultraLog = Logger(subsystem: "com.yourpods", category: "ultra")
        if isPrivateFeed(podcastUrl: req.podcastUrl, episodeUrl: req.episodeUrl) {
            ultraLog.info("⟦ULTRA⟧ enhanced share: private or paid feed — no create; its public page, or a refusal")
            return EnhancedShareResult(outcome: plainNoticeOutcome(privateFeed: req), enhancedLeft: nil)
        }
        guard await sendsEnhancedCreate(podcastUrl: req.podcastUrl, episodeUrl: req.episodeUrl, episodeGuid: req.episodeGuid) else {
            ultraLog.info("⟦ULTRA⟧ enhanced share: no create would be sent — the plain share")
            return await plainFallback(for: req)
        }
        guard let authProvider, await authProvider.isAuthenticated else {
            ultraLog.info("⟦ULTRA⟧ enhanced share: no Firebase session — the plain share")
            return await plainFallback(for: req)
        }
        var payload = ShareCreatePayload(kind: .episode, podcastUrl: req.podcastUrl, episodeUrl: req.episodeUrl,
                                         episodeGuid: req.episodeGuid, startSec: nil)
        payload.enhanced = true
        let answer: ShareCreateAnswer
        do {
            answer = try await client.createEnhancedShare(payload, bearerToken: try await authProvider.getValidToken())
        } catch ShareClientError.privateFeed {
            ultraLog.info("⟦ULTRA⟧ enhanced share: 400 private_feed — its public page, or a refusal")
            return EnhancedShareResult(outcome: plainNoticeOutcome(privateFeed: req), enhancedLeft: nil)
        } catch {
            ultraLog.info("⟦ULTRA⟧ enhanced share: the create failed — the plain share (\(String(describing: error), privacy: .public))")
            return await plainFallback(for: req)
        }
        let enhancedWord = answer.enhanced.map { String($0) } ?? "absent"
        ultraLog.notice("⟦ULTRA⟧ enhanced share: created enhanced=\(enhancedWord, privacy: .public) reason=\(answer.enhancedReason ?? "-", privacy: .public) left=\(answer.enhancedLeft.map { String($0) } ?? "-", privacy: .public)")
        let text = ShareService.richShareText(episodeTitle: req.episodeTitle, podcastTitle: req.podcastTitle, startSec: nil)
        let items: [Any] = [text, answer.url]
        let outcome: ShareOutcome = EnhancedShareNotice.resolve(askedForEnhanced: true, answer: answer)
            .map { .itemsWithNotice(items, $0) } ?? .items(items)
        return EnhancedShareResult(outcome: outcome, enhancedLeft: answer.enhancedLeft)
    }

    /// What Share Episode would have shared, with the "sent as a plain link" line. A refusal stays a refusal: nothing was sent.
    private func plainFallback(for req: ShareRequest) async -> EnhancedShareResult {
        EnhancedShareResult(outcome: Self.withPlainNotice(await makeItems(for: req)), enhancedLeft: nil)
    }

    /// A private or paid feed's share: its public page alone (no create), or a refusal.
    private func plainNoticeOutcome(privateFeed req: ShareRequest) -> ShareOutcome {
        guard let page = Self.publicPage(req.episodeLink, feed: req.podcastUrl, enclosure: req.episodeUrl) else { return .refusedPrivateFeed }
        return Self.withPlainNotice(.items(plainItems(for: req, link: page.absoluteString, feedUrl: nil)))
    }

    private static func withPlainNotice(_ outcome: ShareOutcome) -> ShareOutcome {
        guard case .items(let items) = outcome,
              let notice = EnhancedShareNotice.resolve(askedForEnhanced: true, answer: nil) else { return outcome }
        return .itemsWithNotice(items, notice)
    }
}

/// Produces UIActivityViewController items: a rich share.yourpods.app/s/{id}
/// link when App Check + create succeed, else the existing plain link. The
/// share gesture never dead-ends. Failures are logged, not surfaced. A private
/// or paid feed is the exception: it shares only its
/// public web page, or is refused, and the caller tells the listener why
/// (`ShareOutcome.refusedPrivateFeed`).
struct ShareLinkBuilder: Sendable {
    let tokenProvider: AppCheckTokenProviding
    let client: ShareCreating
    /// Non-nil when the user has an active Pro session.
    /// Used to send `Authorization: Bearer` instead of `X-Firebase-AppCheck`.
    let authProvider: (any AuthProvider)?
    /// Whether a feed credential is stored for a podcast URL. Reads the Keychain, so it runs off the main actor (the
    /// builder's methods are nonisolated `async`).
    let feedCredentialPresence: @Sendable (String) -> FeedCredentialPresence
    /// Whether an ordinary share (an episode, a podcast, a note) is signed with the account's session. False while a saved
    /// YourPods account is used for Ultra only: such a share takes the device (App Check) path, as it
    /// does for a gPodder or Vault listener with no account. Read at every share. A moment or topic share (`makeClipItems`) is
    /// an Ultra action and does not ask: it needs the session.
    let signsOrdinaryShares: @Sendable () async -> Bool
    private var logger: Logger { Logger(subsystem: "com.yourpods", category: "share") }

    init(tokenProvider: AppCheckTokenProviding, client: ShareCreating, authProvider: (any AuthProvider)? = nil,
         feedCredentialPresence: @escaping @Sendable (String) -> FeedCredentialPresence = {
             KeychainHelper.shared.feedCredentialPresence(forPodcastUrl: $0)
         },
         signsOrdinaryShares: @escaping @Sendable () async -> Bool = { true }) {
        self.tokenProvider = tokenProvider
        self.client = client
        self.authProvider = authProvider
        self.feedCredentialPresence = feedCredentialPresence
        self.signsOrdinaryShares = signsOrdinaryShares
    }

    func makeItems(for req: ShareRequest) async -> ShareOutcome {
        switch await richShareURL(for: req) {
        case .created(let richURL):
            logger.info("Share: rich link minted (\(req.kind.rawValue, privacy: .public)) → \(richURL.absoluteString, privacy: .public)")
            let text = ShareService.richShareText(
                episodeTitle: req.episodeTitle, podcastTitle: req.podcastTitle, startSec: req.startSec)
            return .items([text, richURL])
        case .unavailable:
            logger.info("Share: PLAIN-link fallback (\(req.kind.rawValue, privacy: .public)) — no rich link produced")
            return .items(plainItems(for: req, link: req.episodeLink, feedUrl: req.podcastUrl))
        case .privateFeed:
            guard let page = Self.publicPage(req.episodeLink, feed: req.podcastUrl, enclosure: req.episodeUrl) else {
                logger.info("Share: private or paid feed with no public page — refused (\(req.kind.rawValue, privacy: .public))")
                return .refusedPrivateFeed
            }
            logger.info("Share: private or paid feed — its public page alone (\(req.kind.rawValue, privacy: .public))")
            return .items(plainItems(for: req, link: page.absoluteString, feedUrl: nil))
        }
    }

    /// The one address a private or paid feed may be shared by: its own web page (`episodeLink`, the
    /// RSS `<link>`), when that is an http(s) address that passes both privacy tests and is not the feed's or the
    /// enclosure's own address. The tests are the server's rule (`ServerPrivateFeedRule`: no credentials, no paid-feed
    /// host, no credential-named parameter; the web's share menu judges a page by it) and the stricter `FeedURLPrivacy`
    /// test the system surfaces use (no query at all, no membership word, no token-shaped path). A page from a private feed
    /// is suspect, and a false "private" only refuses a share. nil when there is none, and the share is refused. A public
    /// feed's page is shared as it is, untested.
    static func publicPage(_ link: String?, feed: String, enclosure: String?) -> URL? {
        guard let link, let url = ShareService.webURL(link), !ServerPrivateFeedRule.matches(link),
              !FeedURLPrivacy.carriesSecret(link) else { return nil }
        let key = sameAddressKey(link)
        guard key != sameAddressKey(feed), key != enclosure.map(sameAddressKey) else { return nil }
        return url
    }

    /// Trimmed, lower-cased and without trailing slashes, so two spellings of one address compare equal. A false match
    /// only refuses a share.
    private static func sameAddressKey(_ address: String) -> String {
        var key = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while key.hasSuffix("/") { key.removeLast() }
        return key
    }

    /// Whether an enclosure is private to the server's rule (a credential parameter, credentials, Substack's private path).
    /// Such an enclosure never leaves on a share path: it is not sent to the share server, which would refuse it with 400
    /// `private_feed`, and a note's fallback leaves it out. The feed stays public, so the share is not refused for it.
    private static func enclosureIsPrivate(_ enclosure: String?) -> Bool {
        enclosure.map(ServerPrivateFeedRule.matches) ?? false
    }

    /// A private feed never gets a rich link, because the share server keeps the addresses it is
    /// sent. Private means what the system surfaces already mean (`FeedURLPrivacy`), a feed credential that is stored or
    /// could not be ruled out, a user name or password in the enclosure address, or a feed or enclosure on one of the
    /// server's paid-feed hosts (`PaidFeedHost`), which the server would refuse with 400 `private_feed`.
    func isPrivateFeed(podcastUrl: String, episodeUrl: String?) -> Bool {
        Self.addressesArePrivate(podcastUrl: podcastUrl, episodeUrl: episodeUrl) || feedCredentialPresence(podcastUrl) != .absent
    }

    /// The half of `isPrivateFeed` that reads only the two addresses, never the Keychain, so it is safe on the main actor.
    static func addressesArePrivate(podcastUrl: String, episodeUrl: String?) -> Bool {
        if FeedURLPrivacy.carriesSecret(podcastUrl) || PaidFeedHost.matches(podcastUrl) { return true }
        if let episodeUrl {
            if PaidFeedHost.matches(episodeUrl) { return true }
            if let parts = URLComponents(string: episodeUrl), parts.user != nil || parts.password != nil { return true }
        }
        return false
    }

    /// What the share server made of a request.
    enum RichShareOutcome: Equatable {
        case created(URL)
        /// A private or paid feed: iOS's own gate kept it from the server, or the server's rule called it private with 400
        /// `private_feed`. Final on every path: the plain share is then its public page, or nothing.
        case privateFeed
        /// Not attempted, or failed for any other reason.
        case unavailable
    }

    private func richShareURL(for req: ShareRequest) async -> RichShareOutcome {
        if isPrivateFeed(podcastUrl: req.podcastUrl, episodeUrl: req.episodeUrl) {
            logger.info("Share: private or paid feed — no rich link (\(req.kind.rawValue, privacy: .public))")
            return .privateFeed
        }
        if Self.enclosureIsPrivate(req.episodeUrl) {
            logger.info("Share: the enclosure is private to the server's rule — not sent, plain fallback (\(req.kind.rawValue, privacy: .public))")
            return .unavailable
        }
        let payload = ShareCreatePayload(
            kind: req.kind, podcastUrl: req.podcastUrl,
            episodeUrl: req.episodeUrl, episodeGuid: req.episodeGuid, startSec: req.startSec)

        // Pro path: Bearer auth → 25/day tier.
        // Must NOT send X-Firebase-AppCheck — the middleware checks it first
        // and would route to the lower 5/day cap.
        // Not while a saved YourPods account is used for Ultra only: the share is then the listener's, as for any gPodder or
        // Vault listener with no account, and it takes the device path below. Asked at every share.
        let signs = await signsOrdinaryShares()
        if let authProvider, await authProvider.isAuthenticated, signs {
            logger.info("Share: trying Pro Bearer path (Firebase session active)")
            do {
                let bearerToken = try await authProvider.getValidToken()
                let url = try await client.createShareAuthenticated(payload, bearerToken: bearerToken)
                logger.info("Share: Pro Bearer create succeeded")
                return .created(url)
            } catch ShareClientError.privateFeed {
                // No App Check retry: the server would refuse it too, and each try spends one of the day's shares.
                logger.info("Share: 400 private_feed on the Bearer path — the public page, or a refusal")
                return .privateFeed
            } catch {
                logger.info("Share: Pro Bearer path failed — falling back to App Check (\(String(describing: error)))")
            }
        } else if !signs {
            Logger(subsystem: "com.yourpods", category: "ultra")
                .info("⟦ULTRA⟧ share: the YourPods account is for Ultra only — an ordinary share takes the App Check (device) path")
        } else {
            logger.info("Share: no Firebase session — using App Check (device) path")
        }

        // App Check path: device verification → 5/day tier.
        logger.info("Share: requesting App Check token")
        do {
            let token = try await tokenProvider.token(forcingRefresh: false)
            let url = try await client.createShare(payload, token: token)
            logger.info("Share: App Check create succeeded")
            return .created(url)
        } catch ShareClientError.privateFeed {
            logger.info("Share: 400 private_feed — the public page, or a refusal")
            return .privateFeed
        } catch ShareClientError.appCheckInvalid {
            logger.info("Share: 401 app_check_invalid — refreshing token, retrying once")
            do {
                let fresh = try await tokenProvider.token(forcingRefresh: true)
                let url = try await client.createShare(payload, token: fresh)
                logger.info("Share: App Check create succeeded after refresh")
                return .created(url)
            } catch ShareClientError.privateFeed {
                logger.info("Share: 400 private_feed after token refresh — the public page, or a refusal")
                return .privateFeed
            } catch {
                logger.info("Share: rich link failed after token refresh — plain-link fallback (\(String(describing: error)))")
                return .unavailable
            }
        } catch ShareClientError.appNotAllowed {
            logger.warning("Share: 403 app_not_allowed — App Check allow-list/config mismatch; plain-link fallback")
            return .unavailable
        } catch {
            logger.info("Share: rich link unavailable — plain-link fallback (\(String(describing: error)))")
            return .unavailable
        }
    }

    /// The plain share: the kind's words and `link`; a podcast share falls back to `feedUrl` when it has no `link`.
    private func plainItems(for req: ShareRequest, link: String?, feedUrl: String?) -> [Any] {
        switch req.kind {
        case .podcast:
            return ShareService.sharePodcast(title: req.podcastTitle, website: link, feedUrl: feedUrl)
        case .episode:
            if let startSec = req.startSec {
                return ShareService.sharePosition(
                    episodeTitle: req.episodeTitle ?? "", podcastTitle: req.podcastTitle,
                    position: TimeInterval(startSec), link: link)
            }
            return ShareService.shareEpisode(
                title: req.episodeTitle ?? "", podcastTitle: req.podcastTitle, link: link)
        }
    }
}

extension ShareLinkBuilder {
    /// Default production builder.
    ///
    /// The `authProvider` is a `FirebaseAuthProvider`, which reads **live**
    /// Firebase auth state at share time (`isAuthenticated` → `currentUser != nil`).
    /// So the Bearer-vs-App-Check decision is made dynamically per share:
    /// a Pro user signed into Firebase gets the 25/day Bearer tier — even if
    /// they signed in mid-session — and Vault/gPodder/OSS builds (no Firebase
    /// session) fall through to the App Check device path. No re-wiring on
    /// profile switch required; `isAuthenticated` is `false` when Firebase
    /// isn't configured, so this degrades cleanly.
    ///
    /// This default signs every ordinary share a session can sign. `YourPodsApp.init()` replaces it, for every profile, with a
    /// builder that also asks `UltraAccountResolver` whether a saved YourPods account is used for Ultra only (`signsOrdinaryShares`).
    // Concurrency-safety: reassigned only in `YourPodsApp.init()`, at launch before the
    // UI exists; all readers (share sheets, Siri handler) run afterwards, and no test assigns it.
    // `ShareLinkBuilder` is an immutable Sendable struct, so concurrent reads are safe.
    nonisolated(unsafe) static var shared = ShareLinkBuilder(
        tokenProvider: FirebaseAppCheckTokenProvider(),
        client: ShareClient(),
        authProvider: FirebaseAuthProvider())
}
