import Foundation

/// The Home section types iOS can actually draw.
///
/// This is the *renderable* set, which is narrower than the canonical catalog
/// and must not be confused with it. The catalog contains web-only types
/// (`upNext`, `allEpisodes`) that iOS stores, orders and re-emits but never
/// renders; the editor lists only what is renderable, so a user never sees a
/// toggle that enables nothing.
///
/// `ultraAllowance` is renderable only for an account with Ultra:
/// `renderable(_:)` knows the type, and `isRenderable(_:in:)` is the per-account gate that
/// `HomeSectionResolver.sections(from:context:)` and the Home editor's rows both apply.
enum HomeSectionType: String, CaseIterable {
    case recentlyUpdated
    case nowPlaying
    case quickActions
    case filter
    case group
    case ultraAllowance

    /// The section type this item renders as, or `nil` to render-skip it.
    ///
    /// One rule covers both cases: an unknown `type` and a known type with an
    /// unrecognized `param` are equally un-renderable and equally preserved.
    /// That is what lets either client add a filter without new code shipping in
    /// older builds first.
    static func renderable(_ item: LayoutItem) -> HomeSectionType? {
        guard let type = HomeSectionType(rawValue: item.type) else { return nil }
        switch type {
        case .filter:
            return libraryFilter(forParam: item.param) == nil ? nil : .filter
        case .group:
            // Any non-empty string is a candidate UUID: the server accepts any
            // string and does not validate shape, so this must not require a
            // well-formed UUID. Whether it *resolves* is decided at render time,
            // and an unresolved one renders nothing — it is never pruned.
            return item.param.isEmpty ? nil : .group
        case .recentlyUpdated, .nowPlaying, .quickActions, .ultraAllowance:
            return type
        }
    }

    /// Whether `type` may be drawn or offered in the editor for this user. Only `.ultraAllowance` is conditional: it is stored, ordered
    /// and re-emitted whatever the answer, like a foreign entry, and drawn only for an account with Ultra (the sync contract;
    /// `visible` records user intent alone, so a non-Ultra account's entry stays `visible: true`).
    static func isRenderable(_ type: HomeSectionType, in context: NavLayout.RenderContext) -> Bool {
        type != .ultraAllowance || context.ultra
    }

    /// Wire `param` → the Library filter it renders.
    ///
    /// The wire spelling is camelCase and stable. `LibraryFilter`'s own raw
    /// values are display-cased English (`"In Progress"`) because they are
    /// persisted and compared elsewhere — they must never leak onto the wire.
    static func libraryFilter(forParam param: String) -> LibraryView.LibraryFilter? {
        switch param {
        case "downloaded": return .downloaded
        case "unplayed":   return .unplayed
        case "inProgress": return .inProgress
        case "favorites":  return .favorites
        default:           return nil
        }
    }

    /// The wire `param` for a Library filter — the inverse of the above, used by
    /// the editor when it writes a filter section.
    static func param(for filter: LibraryView.LibraryFilter) -> String? {
        switch filter {
        case .downloaded: return "downloaded"
        case .unplayed:   return "unplayed"
        case .inProgress: return "inProgress"
        case .favorites:  return "favorites"
        case .all, .groups: return nil
        }
    }
}
