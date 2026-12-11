import Foundation

/// Applies the normative reconciliation rules to a stored layout array.
///
/// Runs on every read — from disk and from the server — and is deliberately
/// pure: no I/O, no platform knowledge, no notion of how many tabs fit. Capacity
/// is a render-time concern, and expressing it here by mutating `visible` would
/// propagate a hide the user never asked for to every device they own.
enum LayoutReconciler {

    /// - Parameters:
    ///   - stored: the decoded array, exactly as it arrived.
    ///   - catalog: the canonical ordered entries with their default visibility.
    ///   - pinned: types that may be reordered but never hidden.
    static func reconcile(stored: [LayoutItem],
                          catalog: [LayoutItem],
                          pinned: Set<String> = []) -> [LayoutItem] {
        // Rule 3 — duplicates collapse to the FIRST occurrence. Identity is the
        // (type, param) pair, so `filter/unplayed` and `filter/downloaded` are
        // not duplicates of each other.
        var seen = Set<String>()
        var result: [LayoutItem] = []
        for item in stored where seen.insert(item.id).inserted {
            // Rule 1 — everything is kept verbatim. Nothing is normalized,
            // validated, or reconstructed from a typed enum: an entry this
            // build does not understand belongs to a client that does.
            result.append(item)
        }

        // Rule 2 — missing catalog ENTRIES append in canonical order at their
        // registered default. The unit is (type, param, defaultVisible), not a
        // bare type. `group` is exempt (per the settings contract): group
        // sections are dynamic, so a literal reading would auto-add a Home
        // section for every group the user owns. The exemption is enforced HERE
        // rather than left as a property of today's catalog value, because
        // `catalog` is a parameter —
        // an editor that augments the catalog to offer group sections is
        // exactly the caller that would otherwise trip it. Safe for both
        // catalogs: `group` is never a nav type.
        for entry in catalog where entry.type != "group" && !seen.contains(entry.id) {
            result.append(entry)
            seen.insert(entry.id)
        }

        // Rule 4 — pinned types are coerced visible on read and on write. A
        // rogue or older client must not be able to strand the user without a
        // Settings tab, which is the only way back to the editor that hid it.
        for index in result.indices where pinned.contains(result[index].type) {
            result[index].visible = true
        }

        // Rule 5 needs no code: nothing above prunes. An unresolved `group` UUID
        // is kept, and hidden at render time only. Group deletion is a hard
        // delete with no tombstone, so "deleted elsewhere" and "not yet synced
        // to me" are indistinguishable — pruning would let device B permanently
        // delete a section device A just created.
        return result
    }

    /// Reconcile the nav-item layout with the pin bound in. Downstream callers
    /// use this rather than `reconcile(stored:catalog:pinned:)` so rule 4 cannot
    /// be forgotten — omitting `pinned:` yields a well-formed array that strands
    /// the user with no Settings tab, which is the only route back to the editor
    /// that hid it.
    static func reconcileNavItems(_ stored: [LayoutItem]) -> [LayoutItem] {
        reconcile(stored: stored,
                  catalog: LayoutCatalog.navItems,
                  pinned: [TabDestination.pinned.rawValue])
    }

    /// Home has no pinned section. Spelled out rather than defaulted so the
    /// asymmetry with `reconcileNavItems` reads as deliberate.
    static func reconcileHomeSections(_ stored: [LayoutItem]) -> [LayoutItem] {
        reconcile(stored: stored, catalog: LayoutCatalog.homeSections, pinned: [])
    }
}
