import Foundation

/// Builds share content for episodes, podcasts, and playback positions.
/// Each method returns an array suitable for UIActivityViewController.
struct ShareService {

    /// A feed-supplied address as a shareable URL: only `http`/`https` with a host. Anything else (`javascript:`, an app
    /// scheme, a relative path) is publisher data that must not become a tappable link, so it counts as no link.
    static func webURL(_ string: String?) -> URL? {
        guard let string, let url = URL(string: string), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else { return nil }
        return url
    }
    
    /// Share an episode link: `episode.link` only. The enclosure address is never shared.
    static func shareEpisode(title: String, podcastTitle: String, link: String?) -> [Any] {
        let text = "🎧 \(title) — \(podcastTitle)"
        var items: [Any] = [text]
        
        if let url = webURL(link) {
            items.append(url)
        }
        
        return items
    }
    
    /// Share a podcast link. Prefers `website`, falls back to `feedUrl`; the caller passes nil for a private feed.
    static func sharePodcast(title: String, website: String?, feedUrl: String?) -> [Any] {
        let text = String(
            localized: "share.podcast.text",
            defaultValue: "🎙️ Check out \(title)",
            comment: "The text that goes with a shared podcast's link, in a message or a post. Argument 1 is the podcast's title — user content from the feed, never translated. Keep the 🎙️ emoji at the start.")
        var items: [Any] = [text]
        
        if let url = webURL(website) ?? webURL(feedUrl) {
            items.append(url)
        }
        
        return items
    }
    
    /// Caption shown above a rich YourPods share link.
    static func richShareText(episodeTitle: String?, podcastTitle: String, startSec: Int?) -> String {
        guard let episodeTitle, !episodeTitle.isEmpty else { return "🎙️ \(podcastTitle)" }
        if let startSec, startSec > 0 {
            return String(
                localized: "share.rich.textAtTime",
                defaultValue: "🎧 \(episodeTitle) at \(PlayerManager.formatTimestamp(TimeInterval(startSec))) — \(podcastTitle)",
                comment: "The caption above a YourPods share link that starts an episode at a moment, in a message or a post. Argument 1 is the episode's title, argument 2 the start position already formatted as m:ss or h:mm:ss, and argument 3 the podcast's title; both titles are user content, never translated. Keep the 🎧 emoji and the em dash. Positional specifiers: keep all three.")
        }
        return "🎧 \(episodeTitle) — \(podcastTitle)"
    }

    /// The text that goes with a shared note.
    ///
    /// The web's `buildNoteShareText`: the note, the line it quotes when there is one, then the episode and podcast. Only
    /// the pattern is localized; every argument is user content.
    static func noteShareText(noteText: String, transcriptText: String?, episodeTitle: String, podcastTitle: String) -> String {
        if let quote = transcriptText, !quote.isEmpty {
            return String(
                localized: "share.note.textWithQuote",
                defaultValue: "📝 \"\(noteText)\"\n💬 \"\(quote)\"\n🎧 \(episodeTitle) — \(podcastTitle)",
                comment: "The text that goes with a shared note's link when the note quotes the transcript. Argument 1 is the note's text, argument 2 the quoted transcript line, argument 3 the episode's title and argument 4 the podcast's title; all four are user content, never translated. Only the pattern is localized, and it holds no words, so every language keeps the 📝, 💬 and 🎧 emoji, the straight quotes, the em dash and the line breaks. Positional specifiers: keep all four.")
        }
        return String(
            localized: "share.note.text",
            defaultValue: "📝 \"\(noteText)\"\n🎧 \(episodeTitle) — \(podcastTitle)",
            comment: "The text that goes with a shared note's link, in a message or a post. Argument 1 is the note's text, argument 2 the episode's title and argument 3 the podcast's title; all three are user content, never translated. Only the pattern is localized, and it holds no words, so every language keeps the 📝 and 🎧 emoji, the straight quotes, the em dash and the line break. Positional specifiers: keep all three.")
    }

    /// Share current playback position with a formatted timestamp, and `episode.link` when there is one. The enclosure
    /// address is never shared.
    static func sharePosition(
        episodeTitle: String,
        podcastTitle: String,
        position: TimeInterval,
        link: String?
    ) -> [Any] {
        let timestamp = PlayerManager.formatTimestamp(position)
        let text = String(
            localized: "share.position.text",
            defaultValue: "🎧 I'm at \(timestamp) in \(episodeTitle) — \(podcastTitle)",
            comment: "The text that goes with a shared episode position when no YourPods share link could be made, in a message or a post. Argument 1 is the playback position already formatted as m:ss or h:mm:ss, argument 2 the episode's title and argument 3 the podcast's title; both titles are user content, never translated. Keep the 🎧 emoji and the em dash. Positional specifiers: keep all three.")
        var items: [Any] = [text]
        
        if let url = webURL(link) {
            items.append(url)
        }
        
        return items
    }
}
