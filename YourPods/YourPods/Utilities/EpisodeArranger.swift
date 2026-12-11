import Foundation

/// Groups an already-newest-first episode list into display sections per `EpisodeArrangement`.
enum EpisodeArranger {

    struct Section: Identifiable {
        let id: String
        let title: String?      // nil = untitled (single flat section)
        let episodes: [Episode]
    }

    static func sections(
        episodes: [Episode],
        arrangement: EpisodeArrangement,
        now: Date = Date()
    ) -> [Section] {
        switch arrangement {
        case .newest:
            return [Section(id: "all", title: nil, episodes: episodes)]

        case .byDate:
            let cal = Calendar.current
            let startOfToday = cal.startOfDay(for: now)
            let weekAgo = cal.date(byAdding: .day, value: -7, to: startOfToday) ?? startOfToday
            var today: [Episode] = [], week: [Episode] = [], earlier: [Episode] = []
            for ep in episodes {
                guard let d = ep.pubDate else { earlier.append(ep); continue }
                if d >= startOfToday { today.append(ep) }
                else if d >= weekAgo { week.append(ep) }
                else { earlier.append(ep) }
            }
            var out: [Section] = []
            if !today.isEmpty {
                out.append(Section(id: "today", title: String(
                    localized: "library.arrange.today", defaultValue: "Today",
                    comment: "Section header in the Library episode list arranged By Date: episodes published today."),
                    episodes: today))
            }
            if !week.isEmpty {
                out.append(Section(id: "week", title: String(
                    localized: "library.arrange.thisWeek", defaultValue: "This Week",
                    comment: "Section header in the Library episode list arranged By Date: episodes published in the last seven days, not today."),
                    episodes: week))
            }
            if !earlier.isEmpty {
                out.append(Section(id: "earlier", title: String(
                    localized: "library.arrange.earlier", defaultValue: "Earlier",
                    comment: "Section header in the Library episode list arranged By Date: episodes older than a week, and episodes with no date."),
                    episodes: earlier))
            }
            return out

        case .byShow:
            // Keyed by the show's feed URL, not its title: two shows can share a title.
            let noShowID = "byShow.none"
            var order: [String] = []
            var groups: [String: [Episode]] = [:]
            for ep in episodes {
                let key = ep.podcastUrl ?? noShowID
                if groups[key] == nil { order.append(key) }
                groups[key, default: []].append(ep)
            }
            return order.map { id in
                let members = groups[id] ?? []
                let title = members.first?.podcastTitle ?? String(
                    localized: "library.arrange.unknownShow", defaultValue: "Unknown",
                    comment: "Section header in the Library episode list arranged By Show, for episodes whose podcast has no title. Stands for the podcast's name; use the form that agrees with 'podcast' in your language.")
                return Section(id: id, title: title, episodes: members)
            }
        }
    }
}
