import Foundation

/// The pure merge behind Pro group membership sync ("Assignments — the second writer").
///
/// The server holds one full-replace table of feed URL → group id. A show nobody changed here since the last settled
/// sync (`base`) takes the server's value; a show this device moved keeps its own, and the next push carries it. On a
/// first merge there is no base, and a collision takes the server's group (the web was the only
/// synced writer until now). When both sides moved a show since the base, this device wins.
///
/// Feed URLs are compared exactly as spelled: the server does not normalise them, so a
/// row the web spelled differently stays a row of its own and survives the push untouched.
enum GroupAssignmentMerge {
    /// One show's group on this device that the merge changes. `groupId` nil means ungrouped.
    struct LocalChange: Equatable {
        let podcastUrl: String
        let groupId: String?
    }

    struct Result: Equatable {
        /// What to write to the subscribed shows, sorted by `podcastUrl`.
        let localChanges: [LocalChange]
        /// The full set to push: a group for every subscribed show that has one, plus every server row for a show this
        /// device does not subscribe to. Never holds a group this device does not hold.
        let desired: [String: String]
    }

    /// - Parameters:
    ///   - local: The group each subscribed show is in on this device (ungrouped shows are absent). May name a group that
    ///     no longer exists here: `Podcast.groupId` is one field shared by every profile.
    ///   - base: What the last settled sync left this profile's subscribed shows in, or nil before the first one. A show
    ///     absent from it was not subscribed then (or was ungrouped), so it is read as not edited here.
    ///   - server: The server's rows (ungrouped rows are absent).
    ///   - subscribed: The feed URLs this profile subscribes to.
    ///   - knownGroupIds: The groups this profile holds. A server group outside it is read as no group; a local group
    ///     outside it is read as no local edit (the base's value, or ungrouped on a first merge), and is left on the show
    ///     unless this profile's base names it (see the comment at the change).
    ///   - automaticGroups: Unconfirmed starter assignments. A known server folder takes priority while the
    ///     starter remains untouched. A starter with no server folder follows the ordinary merge.
    static func merge(local: [String: String], base: [String: String]?, server: [String: String],
                      subscribed: Set<String>, knownGroupIds: Set<String>, automaticGroups: [String: String] = [:]) -> Result {
        var desired: [String: String] = [:]
        var changes: [LocalChange] = []

        for url in subscribed {
            let rawLocal = local[url]
            let baseGroup = base?[url]
            let serverGroup = server[url].flatMap { knownGroupIds.contains($0) ? $0 : nil }
            let localGroup = rawLocal.flatMap { knownGroupIds.contains($0) ? $0 : baseGroup }

            let settled: String?
            if let serverGroup, let rawLocal, automaticGroups[url] == rawLocal {
                settled = serverGroup
            } else if base == nil {
                settled = serverGroup ?? localGroup
            } else if localGroup == baseGroup {
                settled = serverGroup
            } else {
                settled = localGroup
            }

            if let settled { desired[url] = settled }
            guard settled != rawLocal else { continue }
            // A group id this profile does not hold may be another profile's folder (`Podcast.groupId` is shared), so the merge
            // never clears it on its own say: it is cleared only when this profile's own base named it, which means the folder
            // was this profile's and is gone. A known group the server assigns still replaces it.
            if settled == nil, let rawLocal, !knownGroupIds.contains(rawLocal), baseGroup != rawLocal { continue }
            changes.append(LocalChange(podcastUrl: url, groupId: settled))
        }

        for (url, group) in server where !subscribed.contains(url) && knownGroupIds.contains(group) {
            desired[url] = group
        }

        return Result(localChanges: changes.sorted { $0.podcastUrl < $1.podcastUrl }, desired: desired)
    }
}
