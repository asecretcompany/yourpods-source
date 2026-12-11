// YourPods/YourPods/Services/Import/ImportSourceApp.swift
import Foundation

/// What a source-app row can offer: the file picker, the Apple Podcasts Shortcut, the paste box, or Search.
enum ImportSourceAction: Hashable { case file, shortcut, paste, search }

/// One row of the "Coming from…" list: an app, and under the chosen app its help, the steps and then each action left for it.
/// Each row is its own list element, so VoiceOver reads the steps as text and the app row as one button.
enum ImportSourceRow: Hashable, Identifiable {
    case app(ImportSourceApp)
    case steps(ImportSourceApp)
    case action(ImportSourceApp, ImportSourceAction)

    var id: Self { self }
}

/// The apps a listener can be leaving, in the order the source screen lists them as help under "Coming from…": the apps
/// that can export a file, Another App, then the two that can't export at all, Apple Podcasts and Spotify. Importing a
/// file and pasting links lead the screen for everyone (``leadingActions(for:)``), so an app gives only its own steps and
/// the actions that are left for it. App names are product names, never translated; only "Another App" is.
enum ImportSourceApp: CaseIterable, Identifiable, Hashable {
    case pocketCasts, overcast, castro, other, applePodcasts, spotify

    var id: Self { self }

    var name: String {
        switch self {
        case .applePodcasts: "Apple Podcasts"
        case .overcast: "Overcast"
        case .pocketCasts: "Pocket Casts"
        case .castro: "Castro"
        case .spotify: "Spotify"
        case .other: ImportStrings.anotherApp
        }
    }

    /// The steps for this app. Apple's are the Shortcut's when its link exists (P13), else a plain "can't export" with the
    /// by-hand route. Spotify's says the same, since it has no export either.
    func steps(shortcutAvailable: Bool) -> String {
        switch self {
        case .applePodcasts: shortcutAvailable ? ImportStrings.appleShortcutDetail : ImportStrings.appleNoExport
        case .overcast: ImportStrings.fileHelpOvercast
        case .pocketCasts: ImportStrings.fileHelpPocketCasts
        case .castro: ImportStrings.fileHelpCastro
        case .spotify: ImportStrings.spotifyDetail
        case .other: ImportStrings.fileHelpOther
        }
    }

    /// What leads the source screen, top to bottom, whichever way it was opened: the file picker, then the paste box. Both
    /// work whatever app the listener is leaving, so no app repeats them.
    static func leadingActions(for presentation: ImportSourceView.Presentation) -> [ImportSourceAction] {
        [.file, .paste]
    }

    /// The rows of the "Coming from…" list for a choice: every app in order, and directly under the chosen one its steps and the
    /// actions left for it, so the help appears where the listener is looking. One choice shows exactly one help.
    static func rows(selected: ImportSourceApp?, shortcutAvailable: Bool) -> [ImportSourceRow] {
        allCases.flatMap { app -> [ImportSourceRow] in
            guard app == selected else { return [.app(app)] }
            return [.app(app), .steps(app)] + app.actions(shortcutAvailable: shortcutAvailable).map { .action(app, $0) }
        }
    }

    /// The row to scroll to when `selected` has just been chosen in place of `previous`: the last row of its help (its steps, or
    /// the last action), so that revealing it puts the help's final line on screen. Nil when nothing is chosen or the choice did
    /// not change.
    static func scrollTargetID(selected: ImportSourceApp?, previous: ImportSourceApp?, shortcutAvailable: Bool) -> ImportSourceRow? {
        guard let selected, selected != previous else { return nil }
        return rows(selected: selected, shortcutAvailable: shortcutAvailable).last { row in
            switch row {
            case .steps(let app), .action(let app, _): app == selected
            case .app: false
            }
        }
    }

    /// The buttons and boxes that work for this app besides the two that lead the screen, top to bottom (P13, P16, P24).
    /// The apps that export a file need nothing more; the two that can't export end in Search.
    func actions(shortcutAvailable: Bool) -> [ImportSourceAction] {
        switch self {
        case .applePodcasts: shortcutAvailable ? [.shortcut, .search] : [.search]
        case .spotify: [.search]
        case .overcast, .pocketCasts, .castro, .other: []
        }
    }
}
