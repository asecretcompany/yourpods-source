import XCTest

/// Pins the audited force-unwrap sites.
///
/// None of these could trap on the values the app gives them today. Each is the shape that traps the day
/// an assumption changes (a nil group id, a missing caches directory, a build whose BGTask class differs),
/// and in a background-playback app a trap is discovered as silence. This guard is construct-scoped on
/// purpose: one `(file, exact banned construct)` row per audited occurrence, never a whole-file "no `!`"
/// rule. A file may keep any force unwrap the audit did not list; it may not bring one of these back.
///
/// Every file must exist: a row whose file has moved fails loudly instead of passing on a misrooted scan.
final class ForceUnwrapSiteGuardTests: XCTestCase {

    private struct Site {
        /// The row of the audited table this occurrence belongs to.
        let row: Int
        let site: String
        /// Repo-relative path.
        let path: String
        /// The exact banned text.
        let construct: String
    }

    private static let app = "YourPods/YourPods/"

    private static let sites: [Site] = [
        Site(row: 1, site: "GPodderClient.init", path: app + "Networking/GPodderClient.swift",
             construct: "credentials.data(using: .utf8)!"),
        Site(row: 2, site: "RSSService.fetchFeed", path: app + "Networking/RSSService.swift",
             construct: "FeedAuthDelegate(authHeader: authHeader!)"),
        Site(row: 3, site: "RSSXMLParser.isNamespaced", path: app + "Networking/RSSService.swift",
             construct: "!(namespaceURI == nil || namespaceURI!.isEmpty)"),
        Site(row: 3, site: "RSSXMLParser start <item>", path: app + "Networking/RSSService.swift",
             construct: "case \"item\" where (namespaceURI == nil || namespaceURI!.isEmpty)"),
        Site(row: 3, site: "RSSXMLParser end </item>", path: app + "Networking/RSSService.swift",
             construct: "case \"item\" where (namespaceURI == nil || namespaceURI!.isEmpty)"),
        Site(row: 3, site: "RSSXMLParser.isCoreRSS", path: app + "Networking/RSSService.swift",
             construct: "(namespaceURI == nil || namespaceURI!.isEmpty) && (qualifiedName == nil || qualifiedName == name)"),
        Site(row: 4, site: "ShareClient.createURL", path: app + "Networking/ShareClient.swift",
             construct: "URL(string: \"https://sync.yourpods.app/api/yourpods/share/create\")!"),
        Site(row: 5, site: "NextcloudNotesService.putFile", path: app + "Services/NextcloudNotesService.swift",
             construct: ".addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!"),
        Site(row: 6, site: "EntitlementStore revocation compare", path: app + "Services/Entitlements/EntitlementStore.swift",
             construct: "saved!.revocationDate"),
        Site(row: 7, site: "StoreKitMacUnlockRevocationReader latest refund", path: app + "Services/Entitlements/StoreKitMacUnlockRevocationReader.swift",
             construct: "latest!.revocationDate"),
        Site(row: 8, site: "BackgroundRefreshService.registerTasks", path: app + "Services/BackgroundRefreshService.swift",
             construct: "task as! BGAppRefreshTask"),
        Site(row: 9, site: "CarPlayService deferred-init retry", path: app + "Services/CarPlayService.swift",
             construct: "self.interfaceController!"),
        Site(row: 10, site: "CarPlayService.buildPodcastsTab", path: app + "Services/CarPlayService.swift",
             construct: "by: { $0.groupId! }"),
        Site(row: 10, site: "OPMLService group index", path: app + "Services/OPMLService.swift",
             construct: "by: { $0.groupId! }"),
        Site(row: 11, site: "YourPodsApp.modelStoreURL fallback", path: app + "YourPodsApp.swift",
             construct: ").first!"),
        Site(row: 12, site: "EpisodeEntity.init(snapshot:)", path: app + "Services/Intents/Entities/EpisodeEntity.swift",
             construct: "URLComponents(string: \"yourpods://episode\")!"),
        Site(row: 13, site: "RecentlyUpdatedFilter.filter", path: app + "Utilities/RecentlyUpdatedFilter.swift",
             construct: "episode.pubDate!"),
        Site(row: 14, site: "EpisodeRow.badgeLine", path: app + "Views/EpisodeRow.swift",
             construct: "epNum!"),
        Site(row: 14, site: "EpisodeDetailSheet badges", path: app + "Views/EpisodeDetailSheet.swift",
             construct: "epNum!"),
        Site(row: 15, site: "CachedAsyncImage disk cache directory", path: app + "Views/Components/CachedAsyncImage.swift",
             construct: ".urls(for: .cachesDirectory, in: .userDomainMask).first!"),
        Site(row: 16, site: "SettingsView Get API Keys link", path: app + "Views/SettingsView.swift",
             construct: "URL(string: \"https://api.podcastindex.org\")!"),
        Site(row: 16, site: "P3SettingsView Learn More link", path: app + "Views/P3SettingsView.swift",
             construct: "URL(string: \"https://yourpods.app/p3\")!"),
        Site(row: 17, site: "PlaybackBaselineStore.fileURL(forProfile:)", path: app + "Services/Sync/PlaybackBaselineStore.swift",
             construct: ".urls(for: .applicationSupportDirectory, in: .userDomainMask).first!"),
        Site(row: 17, site: "EpisodeActionSyncService.actionMapFileURL", path: app + "Services/Sync/EpisodeActionSyncService.swift",
             construct: ".urls(for: .applicationSupportDirectory, in: .userDomainMask).first!"),
        Site(row: 17, site: "EpisodeActionSyncService.completionOutboxFileURL", path: app + "Services/Sync/EpisodeActionSyncService.swift",
             construct: ".urls(for: .applicationSupportDirectory, in: .userDomainMask).first!"),
        Site(row: 17, site: "EpisodeActionSyncService.init outbox", path: app + "Services/Sync/EpisodeActionSyncService.swift",
             construct: ".urls(for: .applicationSupportDirectory, in: .userDomainMask).first!"),
        Site(row: 18, site: "GlobalHotKey.keyEquivalent", path: "YourPodsMenuBarKit/App/GlobalHotKey.swift",
             construct: "NSF1FunctionKey + index)!"),
        Site(row: 19, site: "KeychainHelper.FeedMutationState.end", path: app + "Services/KeychainHelper.swift",
             construct: "let state = feeds[feed]!"),
        Site(row: 19, site: "DownloadManager.transport", path: app + "Services/DownloadManager.swift",
             construct: "transport: DownloadTransport!"),
        Site(row: 19, site: "ListeningStatsService.computeStats yesterday", path: app + "Services/ListeningStatsService.swift",
             construct: "value: -1, to: today)!"),
    ]

    private func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/ThisFile.swift
        root.deleteLastPathComponent()               // …/YourPodsTests
        root.deleteLastPathComponent()               // repo root
        return root
    }

    func test_noForceUnwrapAtTheAuditedSites() throws {
        let root = repoRoot()
        var sources: [String: String] = [:]
        var offenders: [String] = []

        for site in Self.sites {
            if sources[site.path] == nil {
                let url = root.appendingPathComponent(site.path)
                guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                    XCTFail("row \(site.row) (\(site.site)): \(site.path) is missing or unreadable under \(root.path) — the guard is misrooted or the file moved; re-point the row")
                    continue
                }
                sources[site.path] = text
            }
            guard let text = sources[site.path] else { continue }

            let occurrences = text.components(separatedBy: site.construct).count - 1
            if occurrences > 0 {
                offenders.append("  row \(site.row), \(site.site): \(site.path) still contains `\(site.construct)` (\(occurrences)×)")
            }
        }

        XCTAssertTrue(offenders.isEmpty,
                      "\(offenders.count) audited force-unwrap site(s) present:\n" + offenders.joined(separator: "\n"))
    }
}
