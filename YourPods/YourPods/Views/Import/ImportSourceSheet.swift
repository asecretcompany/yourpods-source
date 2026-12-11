// YourPods/YourPods/Views/Import/ImportSourceSheet.swift
import SwiftUI
import os

extension View {
    /// Presents the import source screen ("Bring your podcasts") as a sheet over this view, the way Home's Quick Actions does.
    ///
    /// Add closes the sheet and then goes to Library, where the progress banner is; a search the sheet asks for closes it and
    /// then opens Search. Both close a hidden-destination sheet the host sits in when the destination is a visible tab, with one
    /// exception: a host that already IS the destination (the Library, or Add Podcasts, shown in the hidden-destination sheet) stays
    /// put, where closing it would take the progress banner, or the search, away; a search still hands its words to that host
    /// (``ImportSheetMoves``). Both navigate only once the sheet is fully dismissed (from its `onDismiss:`), because
    /// `NavigationState.go(to:)` presents a hidden tab as a root sheet, and a sheet can't present while another is still
    /// dismissing. The host needs `NavigationState` in its environment. Draws nothing when no importer is injected.
    func importSourceSheet(isPresented: Binding<Bool>) -> some View {
        modifier(ImportSourceSheetModifier(isPresented: isPresented))
    }
}

/// The two moves the import sheet asks for once it has gone: Library after an Add, Add Podcasts for a search. Both go through
/// `goClosingModal(to:)`, not `switchToLibrary()` / `searchForPodcast(named:)`: the host can be a Home shown in the
/// hidden-destination sheet, where a plain tab switch happens behind that sheet; on a host in a tab it is the same move.
///
/// `goClosingModal` also closes the hidden-destination sheet when the destination is what that sheet already shows, so a host
/// that IS the destination (the Library, or Add Podcasts, drawn in that sheet) is left alone instead: closing it would take the
/// progress banner, or the search, away. Like `GetStartedReopen.perform(settings:navigation:)`, a static over a
/// `NavigationState`, so the rules are tested against a real one.
enum ImportSheetMoves {
    private static let logger = Logger(subsystem: "com.yourpods", category: "getStarted")

    /// Library, where the progress banner is. Stays when the Library is already what the hidden-destination sheet shows.
    static func showLibrary(navigation: NavigationState) {
        guard navigation.modalDestination != .library else {
            logger.debug("⟦GETSTARTED⟧ import: Add from the Library shown in its own sheet; staying on it")
            return
        }
        navigation.goClosingModal(to: .library)
    }

    /// Add Podcasts with `name` in its field (`nil`: an empty field), set first as `searchForPodcast(named:)` does. Stays, query
    /// applied, when Add Podcasts is already what the hidden-destination sheet shows: it takes the query from there.
    static func showSearch(named name: String?, navigation: NavigationState) {
        navigation.searchQueryToApply = name ?? ""
        guard navigation.modalDestination != .addPodcasts else {
            logger.debug("⟦GETSTARTED⟧ import: search from Add Podcasts shown in its own sheet; staying on it")
            return
        }
        navigation.goClosingModal(to: .addPodcasts)
    }
}

/// The presenter behind ``View/importSourceSheet(isPresented:)``. It is `QuickActionsSection`'s import sheet, lifted out so every
/// entry point presents the same screen the same way.
private struct ImportSourceSheetModifier: ViewModifier {
    @Binding var isPresented: Bool

    @Environment(NavigationState.self) private var navigationState
    @Environment(\.podcastImporter) private var podcastImporter

    /// A search the import sheet asked for while it was still on screen. `nil` is no request; `.some(nil)` is a request with no
    /// name, which opens an empty Search. The sheet's `onDismiss` acts on it: `searchForPodcast` presents Search as a root
    /// sheet when its tab is hidden, and that can't happen while this sheet is still dismissing.
    @State private var pendingSearch: String??
    /// Set when the import sheet's Add closes it, and read by the sheet's `onDismiss` (like `pendingSearch`): the progress
    /// banner lives in Library, so Add goes there, as onboarding's does.
    @State private var showLibraryAfterReview = false

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $isPresented, onDismiss: {
                // Navigates only now, with the sheet gone; the moves are `ImportSheetMoves`.
                if showLibraryAfterReview {
                    showLibraryAfterReview = false
                    ImportSheetMoves.showLibrary(navigation: navigationState)
                    return
                }
                guard let name = pendingSearch else { return }
                pendingSearch = nil
                ImportSheetMoves.showSearch(named: name, navigation: navigationState)
            }) {
                if let podcastImporter {
                    ImportSourceView(importer: podcastImporter, presentation: .sheet,
                                     onSearch: { query in
                                         pendingSearch = .some(query)
                                         isPresented = false
                                     },
                                     onAdded: {
                                         showLibraryAfterReview = true
                                         isPresented = false
                                     })
                        #if os(macOS)
                        .frame(minWidth: 520, minHeight: 600)
                        #endif
                }
            }
    }
}
