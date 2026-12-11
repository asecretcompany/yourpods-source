import Foundation
import os

/// OPML import/export for podcast subscriptions.
struct OPMLService {
    fileprivate static let logger = Logger(subsystem: "com.yourpods", category: "OPML")
    
    /// Export subscriptions to an OPML XML string (legacy flat format).
    static func export(podcasts: [Podcast]) -> String {
        return export(podcasts: podcasts, groups: [], profileName: nil)
    }
    
    /// Export subscriptions with group nesting and yourpods: namespace attributes.
    static func export(podcasts: [Podcast], groups: [PodcastGroup], profileName: String? = nil) -> String {
        let title = escapeXML(profileName.map { "YourPods Subscriptions — \($0)" } ?? "YourPods Subscriptions")
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0" xmlns:yourpods="https://yourpods.app/opml">
          <head>
            <title>\(title)</title>
            <dateCreated>\(ISO8601DateFormatter().string(from: Date()))</dateCreated>
          </head>
          <body>
        
        """
        
        // A show filed under a folder this profile does not hold is exported without a folder, not left out: this export is a
        // backup people rely on.
        let (byGroup, ungrouped) = PodcastGroup.grouping(of: podcasts, groups: groups)
        
        // Emit grouped podcasts inside nested outlines
        for group in groups.sorted(by: { $0.sortOrder < $1.sortOrder }) {
            let groupPodcasts = byGroup[group.id] ?? []
            guard !groupPodcasts.isEmpty else { continue }
            
            let escapedName = escapeXML(group.name)
            xml += "    <outline text=\"\(escapedName)\" title=\"\(escapedName)\">\n"
            for podcast in groupPodcasts {
                xml += "      \(podcastOutlineElement(podcast))\n"
            }
            xml += "    </outline>\n"
        }
        
        // Emit ungrouped podcasts at top level
        for podcast in ungrouped {
            xml += "    \(podcastOutlineElement(podcast))\n"
        }
        
        xml += """
          </body>
        </opml>
        """
        
        return xml
    }
    
    /// Build an <outline> element for a single podcast, including yourpods: attributes.
    private static func podcastOutlineElement(_ podcast: Podcast) -> String {
        let escapedTitle = escapeXML(podcast.title)
        let url = escapeXML(podcast.url)
        var attrs = "type=\"rss\" text=\"\(escapedTitle)\" title=\"\(escapedTitle)\" xmlUrl=\"\(url)\""
        
        // Append yourpods: namespace attributes from Listening Profile
        if let settings = podcast.settings {
            if let speed = settings.playbackSpeed {
                attrs += " yourpods:playbackSpeed=\"\(speed)\""
            }
            if let skipIntro = settings.skipIntroSeconds {
                attrs += " yourpods:skipIntro=\"\(skipIntro)\""
            }
            if let skipOutro = settings.skipOutroSeconds {
                attrs += " yourpods:skipOutro=\"\(skipOutro)\""
            }
            if let aqm = settings.autoQueueMode {
                attrs += " yourpods:autoQueueMode=\"\(aqm.rawValue)\""
            }
            if let autoDown = settings.autoDownloadNewEpisodes {
                attrs += " yourpods:autoDownload=\"\(autoDown)\""
            }
            if let cleanup = settings.downloadCleanupPolicy {
                attrs += " yourpods:downloadCleanup=\"\(cleanup.rawValue)\""
            }
        }
        
        return "<outline \(attrs)/>"
    }
    
    /// Parse OPML with group hierarchy and yourpods: namespace attributes.
    /// Returns groups, grouped URLs, ungrouped URLs, and per-podcast settings.
    static func parseWithGroups(from data: Data) -> OPMLImportResult {
        OPMLReader.read(data)
    }
    
    static func escapeXML(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// Result of parsing an enriched OPML file with group and settings data.
struct OPMLImportResult {
    /// Parsed podcast groups from nested outlines.
    let groups: [PodcastGroup]
    /// Map of group name → feed URLs within that group.
    let groupedUrls: [String: [String]]
    /// Feed URLs that are not inside any group.
    let ungroupedUrls: [String]
    /// Map of feed URL → parsed PodcastSettings from yourpods: attributes.
    let podcastSettings: [String: PodcastSettings]
    /// Feed URL → the outline's `text` or `title`, so a row has a name before its feed downloads.
    var titles: [String: String] = [:]
    /// Feed URL → the `user:pass@` part split out of its address (P2).
    var credentials: [String: FeedCredentials] = [:]
    /// Nil when the file parsed cleanly; otherwise how many shows the forgiving passes recovered.
    var recoveredCount: Int? = nil
}

extension OPMLImportResult {
    /// Flatten the parse result into the order feeds should be subscribed, paired
    /// with the group each feed belongs to.
    ///
    /// Order is document order: each group's feeds in the order they appeared in
    /// the file, groups in the order they appeared, then the ungrouped feeds last.
    ///
    /// This exists because `groupedUrls` is a `Dictionary`, and iterating a
    /// dictionary yields a different order on every launch. Subscription happens
    /// sequentially in this order, so iterating `groupedUrls` directly would make
    /// the resulting library order nondeterministic.
    func orderedImportPlan() -> (urls: [String], groupForUrl: [String: String]) {
        var urls: [String] = []
        var groupForUrl: [String: String] = [:]
        var claimedGroupNames: Set<String> = []

        for group in groups {
            // `groups` is already name-deduplicated by the parser; this keeps the
            // plan correct even if a caller hands us a list that is not.
            guard claimedGroupNames.insert(group.name).inserted else { continue }
            for feedUrl in groupedUrls[group.name] ?? [] {
                urls.append(feedUrl)
                groupForUrl[feedUrl] = group.name
            }
        }

        // A grouped bucket with no matching entry in `groups` would otherwise never
        // be subscribed at all. Sorted so this stays deterministic too.
        let orphanedGroupNames = groupedUrls.keys.filter { !claimedGroupNames.contains($0) }.sorted()
        for name in orphanedGroupNames {
            let feedUrls = groupedUrls[name] ?? []
            OPMLService.logger.warning(
                "OPML import: \(feedUrls.count) feed(s) reference group '\(name)' which has no group entry — importing them ungrouped"
            )
            urls.append(contentsOf: feedUrls)
        }

        urls.append(contentsOf: ungroupedUrls)
        return (urls, groupForUrl)
    }
}
