import Foundation

/// The canonical ordered entries for each layout array, with each entry's
/// registered default visibility.
///
/// This is iOS's mirror of the ordered list in the settings contract. It serves two
/// distinct jobs that must not be conflated:
///
/// - **Seed** — used when there is no stored array. Reproduces today's app
///   exactly. Shared byte-for-byte with web, which draws a different subset:
///   render-skip does the reconciling, so one array satisfies both platforms.
/// - **Append** — used when an entry is absent from a stored array. Missing
///   entries are appended, in this order, at their registered default.
///
/// Order is shared with web deliberately. It removes order from the sync diff
/// entirely, which is what shrinks whole-array last-writer-wins from "the arrays
/// diverge" to two booleans on one key.
enum LayoutCatalog {

    /// Home sections. iOS draws `recentlyUpdated`, `nowPlaying`, `quickActions`, and
    /// `ultraAllowance` for an account with Ultra; `upNext` and `allEpisodes` are web
    /// sections iOS stores, orders and re-emits but never renders.
    ///
    /// The three `filter` entries are hidden on both platforms, so their
    /// relative order is arbitrary — and pinned by test precisely because
    /// nothing visible would reveal a mismatch.
    ///
    /// No `group` entries: they are dynamic, created only by deliberate user
    /// action, and appending them would add a Home section for every group the
    /// user owns.
    static let homeSections: [LayoutItem] = [
        LayoutItem("upNext", visible: true),           // web only
        LayoutItem("recentlyUpdated", visible: true),
        LayoutItem("allEpisodes", visible: true),      // web only
        LayoutItem("nowPlaying", visible: true),
        LayoutItem("quickActions", visible: true),
        LayoutItem("filter", visible: false, param: "inProgress"),
        LayoutItem("filter", visible: false, param: "unplayed"),
        LayoutItem("filter", visible: false, param: "downloaded"),
        // Appended at the tail rather than slotted beside its siblings: every
        // existing index stays byte-stable, so the only diff either platform
        // sees for this change is one added element. Given the catalog exists to
        // remove order from the sync diff, a tail append is the one shape that
        // cannot produce a spurious reorder on a user's first Home edit.
        LayoutItem("filter", visible: false, param: "favorites"),
        // Tail append at index 9, seeded VISIBLE as web
        // seeds it, for the reason the `ultra` nav entry below is: `visible` records user
        // intent only, so a hidden seed would put `ultraAllowance: false` in the array a
        // first Home edit pushes and hide the section on web for an Ultra account. It is
        // drawn only for an account with Ultra (`HomeSectionResolver`), so it costs
        // everyone else nothing, and a new TYPE rather than a new field on a modelled
        // entry, because `LayoutItem.init(wire:)` prunes unknown fields.
        LayoutItem("ultraAllowance", visible: true)
    ]

    /// Tab bar / sidebar destinations. iOS draws positions 1, 2, 3, 5 and 9 —
    /// exactly today's five tabs. Web draws 1-9. Position 13 (`ultra`) is drawn on
    /// both only for an account with Ultra. Position 14 (`lists`) is drawn on both for
    /// every account.
    ///
    /// `playlists` and `stats` are web destinations seeded at **web's** value,
    /// not hidden: seeding them false would encode a *capability* limit into
    /// `visible`, which records user intent only — and the first propagated edit
    /// would then delete them from the user's web sidebar. They are invisible on
    /// iOS either way, so this costs iOS nothing.
    ///
    /// `notes` and `downloads` are the one deliberate divergence: hidden here,
    /// visible on web, because iOS ships five tabs by product decision. That is
    /// the entire blast radius of whole-array last-writer-wins.
    ///
    /// `upNext` appears in both catalogs with different meanings — a nav
    /// destination here, web's Home queue preview there. Different arrays, so
    /// no collision.
    static let navItems: [LayoutItem] = [
        LayoutItem(TabDestination.home.rawValue, visible: true),
        LayoutItem(TabDestination.library.rawValue, visible: true),
        LayoutItem(TabDestination.upNext.rawValue, visible: true),
        LayoutItem("playlists", visible: true),        // web only
        LayoutItem(TabDestination.addPodcasts.rawValue, visible: true),
        LayoutItem(TabDestination.notes.rawValue, visible: false),
        LayoutItem("stats", visible: true),            // web only
        LayoutItem(TabDestination.downloads.rawValue, visible: false),
        LayoutItem(TabDestination.settings.rawValue, visible: true),
        LayoutItem(TabDestination.history.rawValue, visible: false),
        LayoutItem(TabDestination.player.rawValue, visible: false),
        // Tail append, same reasoning as the homeSections entry above. Hidden by
        // default: iOS ships five tabs by product decision and the bar is
        // already full, so a visible sixth would land in the overflow bucket and
        // appear nowhere.
        LayoutItem(TabDestination.favorites.rawValue, visible: false),
        // Tail append at index 12, seeded VISIBLE as
        // web seeds it. `visible` records user intent only: a hidden seed would put
        // `ultra: false` in the array a first layout edit pushes, and hide the entry on
        // web for an Ultra account. It is drawn only for an account with Ultra
        // (`NavLayout.isRenderable`), so it costs everyone else nothing; for an Ultra
        // account on iPhone it is the sixth renderable entry and lands in the overflow.
        LayoutItem(TabDestination.ultra.rawValue, visible: true),
        // Tail append at index 13, seeded VISIBLE as web seeds
        // it, for the same reason as `ultra`. Unlike `ultra` it is drawn for every account, and it is
        // not the retired add-on's `playlists` entry at index 3, which stays web only. It is the
        // sixth renderable entry, so on iPhone it lands in the overflow and is reached through Home's
        // touch-and-hold All Screens list; on Mac it is in the sidebar.
        LayoutItem(TabDestination.lists.rawValue, visible: true)
    ]
}
