import Foundation

/// Finds the feed a podcast's web page names, the way the web's probe does:
/// the first `<link rel="alternate">` of type RSS or Atom, http(s) only.
enum FeedPageDiscovery {
    private static let feedTypes: Set<String> = ["application/rss+xml", "application/atom+xml"]

    /// `<!doctype html` or `<html` in the first 4 KB, in any case.
    static func looksLikeHTML(_ data: Data) -> Bool {
        let head = OPMLReader.decodedText(data.prefix(4_096)).lowercased()
        return head.contains("<!doctype html") || head.contains("<html")
    }

    static func feedURL(inHTML html: String, base: URL) -> String? {
        let linkTag = /<link\b[^>]*>/.ignoresCase()
        for match in html.matches(of: linkTag) {
            let raw = ForgivingOutlineScanner.attributes(in: String(match.output))
            let attributes = Dictionary(raw.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
            let rel = (attributes["rel"] ?? "").lowercased().split(separator: " ")
            guard rel.contains("alternate"),
                  let type = attributes["type"]?.lowercased().trimmingCharacters(in: .whitespaces),
                  feedTypes.contains(type),
                  let href = attributes["href"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let url = URL(string: href, relativeTo: base)?.absoluteURL,
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { continue }
            return url.absoluteString
        }
        return nil
    }
}
