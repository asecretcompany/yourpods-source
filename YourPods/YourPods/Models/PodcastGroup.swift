import Foundation

/// A named group for organizing podcasts in the Library.
/// Stored in UserDefaults (profile-scoped), not SwiftData.
struct PodcastGroup: Identifiable, Codable, Hashable {
    let id: String
    var name: String
    var sortOrder: Int
    var iconName: String?
    var colorHex: String?
    
    init(id: String = UUID().uuidString, name: String, sortOrder: Int = 0, iconName: String? = "folder.fill", colorHex: String? = nil) {
        self.id = id
        self.name = name
        self.sortOrder = sortOrder
        self.iconName = iconName
        self.colorHex = colorHex
    }
}

// MARK: - Display grouping

extension PodcastGroup {

    /// The folder a show is shown and exported under: its stored `groupId` when the active profile holds that group,
    /// otherwise nil.
    ///
    /// `Podcast.groupId` lives on the row every profile shares, while the folders themselves are per profile. A show another
    /// profile filed (the group sync writes the id onto the shared row) carries an id this profile does not hold, and
    /// reading it as a section would drop the show from the Library, from CarPlay and from the OPML export. This is for
    /// display and export only; it never changes the stored id.
    /// The order "lowest id" means when several server groups share a name (matching the
    /// server): the ids' UTF-8 bytes compared with only ASCII `A`–`Z` folded to lowercase; a tie after
    /// folding is broken by the plain bytes. iOS mints uppercase UUIDs and the web lowercase ones, so plain `String <`, which
    /// puts every uppercase letter first, would pick another winner than the server and the web.
    static func serverIdPrecedes(_ lhs: String, _ rhs: String) -> Bool {
        func folded(_ byte: UInt8) -> UInt8 { (0x41...0x5A).contains(byte) ? byte + 0x20 : byte }
        let lhsBytes = Array(lhs.utf8), rhsBytes = Array(rhs.utf8)
        if lhsBytes.lazy.map(folded).elementsEqual(rhsBytes.lazy.map(folded)) {
            return lhsBytes.lexicographicallyPrecedes(rhsBytes)
        }
        return lhsBytes.lazy.map(folded).lexicographicallyPrecedes(rhsBytes.lazy.map(folded))
    }

    static func effectiveGroupId(_ groupId: String?, knownGroupIds: Set<String>) -> String? {
        guard let groupId, knownGroupIds.contains(groupId) else { return nil }
        return groupId
    }

    /// `podcasts` split by the folder they are shown under (`effectiveGroupId`, against `groups`), and the rest, in their
    /// given order. A show under a folder the profile does not hold is in `ungrouped`. Shared by the Library, CarPlay's
    /// Podcasts tab and the OPML export.
    static func grouping(of podcasts: [Podcast], groups: [PodcastGroup]) -> (byGroup: [String: [Podcast]], ungrouped: [Podcast]) {
        let known = Set(groups.map(\.id))
        var byGroup: [String: [Podcast]] = [:]
        var ungrouped: [Podcast] = []
        for podcast in podcasts {
            if let id = effectiveGroupId(podcast.groupId, knownGroupIds: known) {
                byGroup[id, default: []].append(podcast)
            } else {
                ungrouped.append(podcast)
            }
        }
        return (byGroup, ungrouped)
    }
}

// MARK: - Filing

extension PodcastGroup {
    static func genre(in categories: [String]) -> String? {
        for category in categories {
            let trimmed = category.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// Finds a matching folder in display order, or appends one with the ordinary defaults.
    /// Genres ignore case and surrounding whitespace. An explicit OPML folder keeps its exact name.
    static func filingGroupID(named name: String, isGenre: Bool, in groups: inout [PodcastGroup]) -> String {
        let existing = groups.first { group in
            guard isGenre else { return group.name == name }
            return group.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(name) == .orderedSame
        }
        if let existing { return existing.id }

        if groups.last?.sortOrder == Int.max {
            for index in groups.indices { groups[index].sortOrder = index }
        }
        let group = PodcastGroup(name: name, sortOrder: (groups.last?.sortOrder ?? -1) + 1)
        groups.append(group)
        return group.id
    }
}

// MARK: - Persistence (UserDefaults, profile-scoped)

extension PodcastGroup {

    private static func storageKey(forProfileId profileId: String) -> String {
        "podcastGroups_\(profileId)"
    }

    /// Result of a checked load — distinguishes "no key written yet" from
    /// "a key is there but failed to decode" from "loaded fine". The plain
    /// `[PodcastGroup]`-returning `loadGroups(forProfileId:)` collapses the first
    /// two into `[]`, which is correct for the ~14 read-only UI call sites but
    /// wrong for the sync path: a corrupt blob read as "no groups" and pushed is
    /// exactly the account-wide wipe this hardening pass exists to prevent.
    enum LoadResult: Equatable {
        case notFound
        case corrupt
        case loaded([PodcastGroup])
    }

    /// Load groups for the given profile, distinguishing a missing key from a
    /// blob present but undecodable. Callers that must never mistake storage
    /// damage for "the user has no groups" — i.e. the sync path — use this
    /// instead of `loadGroups(forProfileId:)`.
    static func loadGroupsChecked(forProfileId profileId: String) -> LoadResult {
        guard let stored = UserDefaults.standard.object(forKey: storageKey(forProfileId: profileId)) else {
            return .notFound
        }
        guard let data = stored as? Data,
              let groups = try? JSONDecoder().decode([PodcastGroup].self, from: data) else {
            return .corrupt
        }
        return .loaded(groups.sorted { $0.sortOrder < $1.sortOrder })
    }

    /// The folder ids any local profile holds. An id none holds is a folder that was removed (another device deleted it); one another profile holds is that profile's (`Podcast.groupId` is shared). Reads every profile's
    /// folders: call it once per pass, not per show.
    static func idsHeldByAnyProfile() -> Set<String> {
        let prefix = storageKey(forProfileId: "")
        let defaults = UserDefaults.standard
        var ids = Set<String>()
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            guard let data = defaults.data(forKey: key),
                  let groups = try? JSONDecoder().decode([PodcastGroup].self, from: data) else { continue }
            ids.formUnion(groups.map(\.id))
        }
        return ids
    }

    /// Load groups for the given profile. Returns empty array if none saved OR
    /// if the saved blob failed to decode.
    ///
    /// This compatibility wrapper is intentionally lossy about *why* the result
    /// is empty — every read-only UI call site (list rendering, pickers, CarPlay)
    /// only ever needs "what groups exist right now" and treats corruption the
    /// same as absence, which is correct for display. The sync path must NOT use
    /// this: use `loadGroupsChecked(forProfileId:)` instead, so a decode failure
    /// is never read as "the user has zero groups" and pushed as a deletion.
    static func loadGroups(forProfileId profileId: String) -> [PodcastGroup] {
        switch loadGroupsChecked(forProfileId: profileId) {
        case .notFound, .corrupt: return []
        case .loaded(let groups): return groups
        }
    }
    
    /// Save groups for the given profile.
    @discardableResult
    static func saveGroups(_ groups: [PodcastGroup], forProfileId profileId: String) -> Bool {
        guard let data = try? JSONEncoder().encode(groups) else { return false }
        UserDefaults.standard.set(data, forKey: storageKey(forProfileId: profileId))
        return true
    }

    static func removeGroups(forProfileId profileId: String) {
        UserDefaults.standard.removeObject(forKey: storageKey(forProfileId: profileId))
    }
    
    /// Delete a group by ID. Returns the updated groups array with sort orders renumbered.
    /// Note: Caller is responsible for clearing groupId on affected Podcasts.
    static func deleteGroup(id: String, from groups: [PodcastGroup], forProfileId profileId: String) -> [PodcastGroup] {
        var updated = groups.filter { $0.id != id }
        // Renumber sort orders
        for i in updated.indices {
            updated[i].sortOrder = i
        }
        saveGroups(updated, forProfileId: profileId)
        return updated
    }
}
