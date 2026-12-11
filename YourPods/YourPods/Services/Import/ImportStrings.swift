// YourPods/YourPods/Services/Import/ImportStrings.swift
import Foundation

/// Every word the import shows. One plain-language register (P17): "podcasts", never "feeds"; "OPML" only
/// as the menu name other apps use; one name, Can't Add, for the shows that didn't make it; one short sentence and
/// one action per problem. Views read these and hold no strings of their own.
enum ImportStrings {

    // MARK: - Source screen

    static var sourceTitle: String {
        String(localized: "import.source.title", defaultValue: "Bring Your Podcasts",
               comment: "Title of the screen that moves the listener's shows from another podcast app into YourPods. Shown in onboarding and from Home or Settings.")
    }
    static var sourceSubtitle: String {
        String(localized: "import.source.subtitle", defaultValue: "Moving from another app? Bring your shows with you.",
               comment: "One line under the import screen's title. 'Shows' means podcasts.")
    }
    static var importFile: String {
        String(localized: "import.source.file", defaultValue: "Import a File",
               comment: "Button: pick the file another podcast app exported, from Files.")
    }
    static var comingFrom: String {
        String(localized: "import.source.comingFrom", defaultValue: "Coming from…",
               comment: "Heading above the list of podcast apps the listener may be moving from (Pocket Casts, Overcast, Castro, Another App, Apple Podcasts, Spotify), on the import screen. Choosing an app shows help for it. A section heading that reads as the start of a phrase, so keep the trailing ellipsis. The app names in the list are product names and stay untranslated.")
    }
    /// VoiceOver hint of each app in the "Coming from…" list (a short phrase, no full stop).
    static var appHelpHint: String {
        String(localized: "import.source.app.hint", defaultValue: "Shows help for this app",
               comment: "VoiceOver hint, spoken after the app's name, on each app in the 'Coming from…' list on the import screen: choosing the app shows help for moving from it. A short phrase with no full stop, like the other hints. 'App' means a podcast app.")
    }
    static var anotherApp: String {
        String(localized: "import.source.anotherApp", defaultValue: "Another App",
               comment: "Last choice in the list of podcast apps the listener is moving from: any podcast app not listed.")
    }
    static var fileHelpOvercast: String {
        String(localized: "import.source.help.overcast", defaultValue: "On overcast.fm, open Account, then Export.",
               comment: "How to export from Overcast, shown under the heading 'Overcast'. 'Account' and 'Export' are Overcast's own English menu names on its website; keep them in English. overcast.fm is a web address.")
    }
    static var fileHelpPocketCasts: String {
        String(localized: "import.source.help.pocketCasts", defaultValue: "In Pocket Casts, open Profile, then Settings, then Import / Export.",
               comment: "How to export from Pocket Casts, shown under the heading 'Pocket Casts'. Use the menu names the Pocket Casts app shows in this language if you know them; otherwise keep them in English.")
    }
    static var fileHelpCastro: String {
        String(localized: "import.source.help.castro", defaultValue: "In Castro, open Settings, then User Data, then Export Subscriptions.",
               comment: "How to export from Castro, shown under the heading 'Castro'. Castro's menus are English only; keep 'User Data' and 'Export Subscriptions' in English.")
    }
    static var fileHelpOther: String {
        String(localized: "import.source.help.other", defaultValue: "In your old app, look for “Export OPML” in its settings.",
               comment: "How to export from any other podcast app, shown under the heading 'Another App'. 'Export OPML' is the menu name most apps use; keep it in English, in quotes.")
    }
    static var appleShortcutDetail: String {
        String(localized: "import.source.apple.shortcut", defaultValue: "Apple Podcasts can't export your shows, but a Shortcut can send them here.",
               comment: "Explains the Apple Podcasts route when the Shortcut is available. 'Shortcut' is Apple's Shortcuts app feature.")
    }
    static var appleNoExport: String {
        String(localized: "import.source.apple.noExport",
               defaultValue: "Apple Podcasts can't export your shows. Share each show, choose Copy Link, and paste the links here one at a time, or search for them by name.",
               comment: "Help shown under the heading 'Apple Podcasts' on the import screen when the Shortcut isn't available: Apple Podcasts has no export, so the listener shares each show, copies its link and pastes the links, or searches by name. 'Copy Link' is the name of Apple's share-sheet action; use Apple's own wording for it in this language. 'Apple Podcasts' is a product name and stays untranslated.")
    }
    static var getShortcut: String {
        String(localized: "import.source.apple.getShortcut", defaultValue: "Get the Shortcut",
               comment: "Button: opens the shared Shortcut that sends every Apple Podcasts show to YourPods.")
    }
    static var pasteLinks: String {
        String(localized: "import.source.pasteLinks", defaultValue: "Paste Links",
               comment: "Heading above the text box where the listener pastes podcast links, on the import screen. A short section heading, not a button.")
    }
    static var pastePlaceholder: String {
        String(localized: "import.source.paste.placeholder", defaultValue: "Paste podcast links, one per line",
               comment: "Placeholder in the text box for pasted podcast links.")
    }
    static var findPodcasts: String {
        String(localized: "import.source.paste.find", defaultValue: "Find Podcasts",
               comment: "Button under the pasted links: look them up and show what was found.")
    }
    static var spotifyDetail: String {
        String(localized: "import.source.spotify.detail", defaultValue: "Spotify can't export your shows. Search for them by name instead.",
               comment: "Shown under the heading 'Spotify': Spotify has no export, so the listener searches instead. Spotify is a product name.")
    }
    static var searchByName: String {
        String(localized: "import.source.searchByName", defaultValue: "Search by Name",
               comment: "Button: open the podcast search to find shows by their name.")
    }
    /// The one home of this label: the Get Started card, Add Podcasts and Library all read it.
    static var importFromAnotherApp: String {
        String(localized: "import.entry.fromAnotherApp", defaultValue: "Import from Another App",
               comment: "Button or row label that opens the screen for moving podcasts over from a different podcast app. Shown on the 'Get started' card, in Add Podcasts and in the Library. A label: an action, no full stop.")
    }
    /// VoiceOver hint of the "Import from Another App" button in Add Podcasts and in the empty Library (a short phrase, no full stop).
    static var opensImportScreen: String {
        String(localized: "import.entry.fromAnotherApp.hint", defaultValue: "Opens the import screen",
               comment: "VoiceOver hint of the 'Import from Another App' button in Add Podcasts and in the empty Library: it opens the screen for moving podcasts over from a different podcast app. 'Import screen' means that screen. No full stop, like the other short hints.")
    }
    static var notNow: String {
        String(localized: "import.source.notNow", defaultValue: "Not Now",
               comment: "Onboarding button: skip importing and go on to the app.")
    }

    // MARK: - Review

    static func reviewHeader(count: Int, origin: ImportOrigin) -> String {
        switch origin {
        case .file(let name):
            return String(localized: "import.review.header.file", defaultValue: "\(count) podcasts in \(name)",
                          comment: "Heading of the list of shows found. Argument 1 is how many; argument 2 is the file's name, e.g. overcast.opml.")
        case .link:
            return String(localized: "import.review.header.links", defaultValue: "\(count) podcasts from your links",
                          comment: "Heading of the list of shows found in links the listener pasted. Argument 1 is how many.")
        case .shortcut:
            return String(localized: "import.review.header.shortcut", defaultValue: "\(count) podcasts from Apple Podcasts",
                          comment: "Heading of the list of shows the Apple Podcasts Shortcut sent. Argument 1 is how many.")
        }
    }
    static func checking(checked: Int, total: Int) -> String {
        String(localized: "import.review.checking", defaultValue: "Checking podcasts… \(checked) of \(total)",
               comment: "Progress while each show is looked up. Argument 1 is how many are done, argument 2 how many there are.")
    }
    static func recovered(count: Int) -> String {
        String(localized: "import.review.recovered", defaultValue: "Part of this file was damaged. We recovered \(count) podcasts.",
               comment: "Shown when the file had errors but most of it could be read. Argument 1 is how many shows were rescued.")
    }
    static var selectAll: String {
        String(localized: "import.review.selectAll", defaultValue: "Select All", comment: "Button: tick every show in the list.")
    }
    static var selectNone: String {
        String(localized: "import.review.selectNone", defaultValue: "Select None", comment: "Button: untick every show in the list.")
    }
    static var searchPlaceholder: String {
        String(localized: "import.review.search", defaultValue: "Search these podcasts",
               comment: "Placeholder of the search field that narrows the list of shows found.")
    }
    static var otherPodcasts: String {
        String(localized: "import.review.noFolder", defaultValue: "Other Podcasts",
               comment: "Heading of the shows that weren't in a folder in the old app, shown after the folders.")
    }
    /// "Tech · 12". No words to translate; the number follows the user's locale.
    static func folderHeader(name: String, count: Int) -> String {
        "\(name) · \(count.formatted())"
    }
    static var statusChecking: String {
        String(localized: "import.review.status.checking", defaultValue: "Checking…", comment: "A show is still being looked up.")
    }
    static var statusInLibrary: String {
        String(localized: "import.review.status.inLibrary", defaultValue: "In Library",
               comment: "A show the listener already follows; it can't be ticked.")
    }
    static var cantAddTitle: String {
        String(localized: "import.cantAdd.title", defaultValue: "Can't Add",
               comment: "Name of the list of shows that couldn't be added, each with the reason and what to do. Used as a section heading and a screen title.")
    }
    /// "Can't Add (5)".
    static func cantAddHeader(count: Int) -> String {
        "\(cantAddTitle) (\(count.formatted()))"
    }
    static func addButton(count: Int) -> String {
        String(localized: "import.review.add", defaultValue: "Add \(count) Podcasts",
               comment: "The button that adds the ticked shows. Argument 1 is how many.")
    }
    static var continueToCantAdd: String {
        String(localized: "import.review.continue", defaultValue: "Continue",
               comment: "Review screen's main button when no show can be added but some couldn't be: it goes on to the list of shows that couldn't be added, with what to do about each.")
    }
    static var cancel: String {
        String(localized: "import.review.cancel", defaultValue: "Cancel",
               comment: "Closes the list of shows found without adding any.")
    }
    static func fileProblem(_ problem: ImportFileProblem, origin: ImportOrigin) -> String {
        switch problem {
        case .noPodcasts:
            if case .file = origin {
                return String(localized: "import.review.problem.noPodcasts", defaultValue: "No podcasts in this file.",
                              comment: "The file the listener picked lists no shows.")
            }
            return String(localized: "import.review.problem.noLinks", defaultValue: "No podcast links found. Paste links that start with https://.",
                          comment: "The pasted text held no podcast links. https:// is literal; keep it.")
        case .notOPML:
            return String(localized: "import.review.problem.notAList", defaultValue: "This file isn't a list of podcasts. Export one from your old app and try again.",
                          comment: "The file picked isn't a podcast export (for example a web page or a photo).")
        case .tooLarge:
            return String(localized: "import.review.problem.tooLarge", defaultValue: "This file is too large to import.",
                          comment: "The file picked is over the 10 MB limit.")
        case .unreadable:
            return String(localized: "import.review.problem.unreadable", defaultValue: "This file couldn't be opened.",
                          comment: "The file picked couldn't be read.")
        }
    }
    static var tryAnotherFile: String {
        String(localized: "import.review.tryAnotherFile", defaultValue: "Try Another File", comment: "Button: pick a different file.")
    }

    // MARK: - Problems

    static func reason(_ problem: ImportProblem) -> String {
        switch problem {
        case .needsPassword:
            return String(localized: "import.problem.needsPassword", defaultValue: "Needs a password.",
                          comment: "Why a show couldn't be added: it's a private podcast that asks for a username and password.")
        case .unreachable:
            return String(localized: "import.problem.unreachable", defaultValue: "Couldn't connect. Check your connection and try again.",
                          comment: "Why a show couldn't be added: its server didn't answer, or the device is offline.")
        case .notFound:
            return String(localized: "import.problem.notFound", defaultValue: "Couldn't find this podcast.",
                          comment: "Why a show couldn't be added: its address doesn't exist any more, or Apple Podcasts has no address for it.")
        case .notAPodcast:
            return String(localized: "import.problem.notAPodcast", defaultValue: "This link isn't a podcast.",
                          comment: "Why a show couldn't be added: the address is a web page or file, not a podcast.")
        case .unsupportedLink(.spotify):
            return String(localized: "import.problem.spotify", defaultValue: "Spotify links can't be imported.",
                          comment: "Why a pasted Spotify link couldn't be added. Spotify is a product name.")
        case .unsupportedLink(.shortLink):
            return String(localized: "import.problem.shortLink", defaultValue: "Short share links can't be imported. Export a file from that app instead.",
                          comment: "Why a pasted short sharing link (pca.st, castro.fm, overcast.fm/+…) couldn't be added.")
        }
    }
    /// What the password sheet says when the username and password the listener just typed were refused: `reason(.needsPassword)`
    /// ("Needs a password.") would tell them to do what they already did.
    static var wrongPassword: String {
        String(localized: "import.problem.wrongPassword", defaultValue: "That username or password didn't work.",
               comment: "Shown in the password sheet when the username and password the listener typed were refused.")
    }
    static func groupTitle(_ problem: ImportProblem) -> String {
        switch problem {
        case .needsPassword:
            return String(localized: "import.problem.group.needsPassword", defaultValue: "Needs a Password", comment: "Heading of the shows that need a password.")
        case .unreachable:
            return String(localized: "import.problem.group.unreachable", defaultValue: "Couldn't Connect", comment: "Heading of the shows whose servers didn't answer.")
        case .notFound:
            return String(localized: "import.problem.group.notFound", defaultValue: "Not Found", comment: "Heading of the shows that couldn't be found.")
        case .notAPodcast:
            return String(localized: "import.problem.group.notAPodcast", defaultValue: "Not a Podcast", comment: "Heading of the addresses that aren't podcasts.")
        case .unsupportedLink:
            return String(localized: "import.problem.group.unsupported", defaultValue: "Links We Can't Read",
                          comment: "Heading of the pasted Spotify and short sharing links.")
        }
    }
    static func action(_ problem: ImportProblem) -> String {
        switch problem {
        case .needsPassword: return enterPassword
        case .unreachable:
            return String(localized: "import.problem.action.tryAgain", defaultValue: "Try Again", comment: "Button: look these shows up again.")
        case .notFound, .notAPodcast, .unsupportedLink:
            return String(localized: "import.problem.action.search", defaultValue: "Search for It",
                          comment: "Button: open podcast search with this show's name filled in.")
        }
    }
    static var unidentifiedApple: String {
        String(localized: "import.problem.unidentifiedApple", defaultValue: "A podcast from Apple Podcasts we couldn't identify",
               comment: "Stands in for a show's name when Apple Podcasts no longer lists it, so its name is unknown.")
    }
    /// A row's name: the show's own, else (P18) the plain-language stand-in for an unnamed Apple show, else its address.
    static func title(for candidate: ImportCandidate) -> String {
        if let title = candidate.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        if candidate.appleID != nil { return unidentifiedApple }
        return candidate.feedURL ?? unidentifiedApple
    }
    /// What Search for It looks for: the show's name. Nil, so Search opens empty, when there's no name, or the
    /// only "name" is a pasted link (P18). A link starts `http://` or `https://`: a show called "HTTP 203" is a name.
    static func searchQuery(for candidate: ImportCandidate) -> String? {
        guard let title = candidate.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        let lower = title.lowercased()
        guard !(lower.hasPrefix("http://") || lower.hasPrefix("https://")) else { return nil }
        return title
    }

    // MARK: - Banner

    static func adding(added: Int, total: Int) -> String {
        String(localized: "import.banner.adding", defaultValue: "Adding podcasts · \(added) of \(total)",
               comment: "Library banner while shows are being added. Argument 1 is how many are done, argument 2 how many there are.")
    }
    static func added(count: Int) -> String {
        String(localized: "import.banner.added", defaultValue: "Added \(count) podcasts",
               comment: "Library banner when adding finished. Argument 1 is how many shows were added.")
    }
    static func cantBeAdded(count: Int) -> String {
        String(localized: "import.banner.cantBeAdded", defaultValue: "\(count) can't be added",
               comment: "How many shows couldn't be added. Follows 'Added N podcasts'. Argument 1 is how many.")
    }
    static func finished(added count: Int, cantAdd: Int) -> String {
        cantAdd == 0 ? added(count: count) : "\(added(count: count)) · \(cantBeAdded(count: cantAdd))"
    }
    static var stop: String {
        String(localized: "import.banner.stop", defaultValue: "Stop", comment: "Banner button: stop adding the rest of the shows. Those already added stay.")
    }
    static var dismiss: String {
        String(localized: "import.banner.dismiss", defaultValue: "Dismiss", comment: "Banner button: hide the finished import's summary.")
    }

    // MARK: - Password sheet

    static var enterPassword: String {
        String(localized: "import.password.title", defaultValue: "Enter Password",
               comment: "Button and sheet title: type the username and password for a private podcast.")
    }
    static var passwordDetail: String {
        String(localized: "import.password.detail", defaultValue: "This podcast needs the username and password its publisher gave you.",
               comment: "Explains the password sheet for a private podcast, such as a paid membership show.")
    }
    static var username: String {
        String(localized: "import.password.username", defaultValue: "Username", comment: "Field: the private podcast's username.")
    }
    static var addPodcast: String {
        String(localized: "import.password.add", defaultValue: "Add Podcast", comment: "Password sheet button: add the private podcast.")
    }
    static var passwordStaysHere: String {
        String(localized: "import.password.privacy", defaultValue: "Your password is stored on this device only.",
               comment: "Reassurance under the password fields: it is kept in this device's Keychain and never synced.")
    }

    #if DEBUG
    /// Every fixed string, for `ImportStringsTests`' register check.
    static var allStaticCopyForTests: [String] {
        [sourceTitle, sourceSubtitle, comingFrom, appHelpHint, anotherApp, importFile, fileHelpOvercast, fileHelpPocketCasts,
         fileHelpCastro, fileHelpOther, appleShortcutDetail, appleNoExport, getShortcut,
         pasteLinks, pastePlaceholder, findPodcasts, spotifyDetail, searchByName, notNow, selectAll, selectNone,
         searchPlaceholder, otherPodcasts, statusChecking, statusInLibrary, cantAddTitle, cancel, continueToCantAdd, tryAnotherFile,
         unidentifiedApple, stop, dismiss, enterPassword, passwordDetail, username, addPodcast, passwordStaysHere, wrongPassword,
         ImportStrings.fileProblem(.noPodcasts, origin: .link), ImportStrings.fileProblem(.notOPML, origin: .link),
         ImportStrings.fileProblem(.tooLarge, origin: .link), ImportStrings.fileProblem(.unreadable, origin: .link)]
            + [ImportProblem.needsPassword, .unreachable, .notFound, .notAPodcast, .unsupportedLink(.spotify),
               .unsupportedLink(.shortLink)].flatMap { [reason($0), groupTitle($0), action($0)] }
    }
    #endif
}
