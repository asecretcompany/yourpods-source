import Foundation

/// What a device must send to bring one account's copy of a list to the device's, worked
/// out against the base that account last answered with. The engine sends the parts in this order.
struct SavedListDiff: Equatable, Sendable {
    /// The device's name, when it differs from the base's.
    var rename: String?
    /// Base item ids the device no longer holds, in base order.
    var removes: [String]
    /// Device items the base lacks that the server may take: not refused, and of a kind this build knows, in list
    /// order.
    var adds: [SavedListItem]
    /// The device's order of the ids the server holds once the removes and adds land, when it differs from the
    /// base's order with the removes left out and the adds at the end.
    var order: [String]?
}

/// The three-way merge and the diff of a saved list against a per-account base (planner's call 3). Pure.
enum SavedListMerge {
    /// The kinds this build plays and sends as adds. A later server's kind is kept in place and never sent.
    private static let sendableKinds: Set<String> = ["episode", "moment", "topic"]

    /// Folds the server's copy into the device's record, against `base`, the copy this device last applied for
    /// `account` (nil: never synced with it, so the union of planner's call 5).
    ///
    /// - An item on both sides takes the server's copy, whose `refused` is false. One the server added is kept. One the
    ///   other side removed from `base` is left out. A refused item the base or the server holds is merged the same
    ///   way: `refused` is one flag, and another account may have set it.
    /// - A device item neither side knows (an addition, or a local-only refused item) is kept for the diff, unless its
    ///   row key matches a server item the merge keeps. It then *is* that item,
    ///   under the server's id, and only the server's copy is kept.
    /// - Order with no base (planner's call 5): the server's order, then the items neither side knows in the device's
    ///   order.
    /// - Order when the device kept the base's order of the base ids it holds, or `preferServerOrder` (after
    ///   a `409`): the server's order. An item neither side knows goes right after the nearest item before it
    ///   in the device's order that the merge kept, or first when there is none; one with no kept item
    ///   after it goes at the end, after the server's additions.
    /// - Order when the device reordered: the device's order, then the server's additions, with each item neither
    ///   side knows right after the nearest kept item before it, or first.
    /// - The name stays the device's when it differs from the base's, else becomes the server's. `namedAt` never
    ///   changes.
    /// - `bases[account]` becomes the server's copy, applied at `now`; `needsReread` is cleared, since this is the
    ///   re-read. Other accounts' bases and the other flags are untouched.
    static func merge(local: SavedList, base: SavedListBase?, server: ServerList, account: String,
                      preferServerOrder: Bool = false, now: Date) -> SavedList {
        let baseIds = Set(base?.itemIds ?? [])
        let serverIds = Set(server.items.map(\.id))
        let heldIds = Set(local.items.map(\.id))

        let keptServer = server.items.filter { heldIds.contains($0.id) || !baseIds.contains($0.id) }
        let serverCopies = Dictionary(keptServer.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let keptIdByKey = Dictionary(keptServer.map { (rowKey($0), $0.id) }, uniquingKeysWith: { first, _ in first })
        // Each device item's id in the merge: its own, the id of the kept server item it duplicates, or nil for
        // an item neither side knows, which goes back in after the walk below.
        let mergedIds: [String?] = local.items.map { item in
            baseIds.contains(item.id) || serverIds.contains(item.id) ? item.id : keptIdByKey[rowKey(item)]
        }

        var items = keptServer
        var reordered = false
        if let base, !preferServerOrder,
           local.items.map(\.id).filter(baseIds.contains) != base.itemIds.filter(heldIds.contains) {
            reordered = true
            let deviceOrder = mergedIds.compactMap { $0.flatMap { serverCopies[$0] } }
            let placed = Set(deviceOrder.map(\.id))
            items = deviceOrder + keptServer.filter { !placed.contains($0.id) }
        }

        // Items neither side knows at or past this index have no kept item after them in the device's order.
        let keptIds = Set(items.map(\.id))
        let trailingFrom = (mergedIds.lastIndex { $0.map(keptIds.contains) == true } ?? -1) + 1
        var trailing: [SavedListItem] = []
        var insertAt = 0
        for (index, (item, mergedId)) in zip(local.items, mergedIds).enumerated() {
            if let mergedId {
                if let at = items.firstIndex(where: { $0.id == mergedId }) {
                    insertAt = at + 1
                }
            } else if base == nil || (!reordered && index >= trailingFrom) {
                trailing.append(item)
            } else {
                items.insert(item, at: insertAt)
                insertAt += 1
            }
        }
        items += trailing

        var merged = local
        merged.items = items
        if local.name == base?.name {
            merged.name = server.name
        }
        merged.bases[account] = SavedListBase(version: server.version, name: server.name,
                                              itemIds: server.items.map(\.id), appliedAt: now)
        merged.needsReread = false
        return merged
    }

    /// What to send to bring the server from `base` to `local`, in the order the engine sends it: the rename, the
    /// removes, the adds, then the order.
    ///
    /// A base item is removed only when no device item holds it, a refused one included. A refused item
    /// and an item of a kind this build doesn't know are never added. An item the base holds lives on the server
    /// whatever its kind or flag, so it is named in `order`, since the server puts unnamed items after the
    /// named ones. An add made and removed while offline is in neither the base nor `local`, so nothing is sent for it.
    static func diff(local: SavedList, base: SavedListBase) -> SavedListDiff {
        let baseIds = Set(base.itemIds)
        let heldIds = Set(local.items.map(\.id))

        let removes = base.itemIds.filter { !heldIds.contains($0) }
        let adds = local.items.filter {
            !$0.refused && !baseIds.contains($0.id) && sendableKinds.contains($0.kind)
        }
        let addIds = Set(adds.map(\.id))
        let desired = local.items.map(\.id).filter { baseIds.contains($0) || addIds.contains($0) }
        let afterWrites = base.itemIds.filter(heldIds.contains) + adds.map(\.id)

        return SavedListDiff(rename: local.name == base.name ? nil : local.name,
                             removes: removes,
                             adds: adds,
                             order: desired == afterWrites ? nil : desired)
    }

    private static func rowKey(_ item: SavedListItem) -> String {
        SavedListRules.rowKey(episodeUrl: item.episodeUrl, clipId: item.clip?.id)
    }
}
