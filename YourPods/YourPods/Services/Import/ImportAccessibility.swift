// YourPods/YourPods/Services/Import/ImportAccessibility.swift
import Foundation
import SwiftUI

/// The import's VoiceOver text, built by pure functions so it's unit-tested. Every result is localized;
/// `LocalizationAccessibilityGuardTests` approves `ImportAccessibility.` as a producer.
enum ImportAccessibility {

    /// "Title, by Publisher, in Tech", leaving out what isn't known.
    static func rowLabel(title: String, publisher: String?, folder: String?) -> String {
        let publisher = publisher?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        switch (publisher, folder) {
        case let (publisher?, folder?):
            return String(localized: "import.a11y.row.publisherFolder", defaultValue: "\(title), by \(publisher), in \(folder)",
                          comment: "VoiceOver for a show in the import list. Argument 1 is its name, 2 who makes it, 3 the folder it was in.")
        case let (publisher?, nil):
            return String(localized: "import.a11y.row.publisher", defaultValue: "\(title), by \(publisher)",
                          comment: "VoiceOver for a show in the import list. Argument 1 is its name, 2 who makes it.")
        case let (nil, folder?):
            return String(localized: "import.a11y.row.folder", defaultValue: "\(title), in \(folder)",
                          comment: "VoiceOver for a show in the import list. Argument 1 is its name, 2 the folder it was in.")
        case (nil, nil):
            return title
        }
    }

    static func rowValue(_ row: ImportRow) -> String {
        switch row.status {
        case .checking:
            return String(localized: "import.a11y.value.checking", defaultValue: "Checking", comment: "VoiceOver state: the show is still being looked up.")
        case .inLibrary:
            return String(localized: "import.a11y.value.inLibrary", defaultValue: "In library", comment: "VoiceOver state: the listener already follows this show.")
        case .failed:
            return String(localized: "import.a11y.value.cantAdd", defaultValue: "Can't add", comment: "VoiceOver state: this show can't be added; the reason follows.")
        case .ready:
            return row.isSelected
                ? String(localized: "import.a11y.value.selected", defaultValue: "Selected", comment: "VoiceOver state: the show is ticked to be added.")
                : String(localized: "import.a11y.value.notSelected", defaultValue: "Not selected", comment: "VoiceOver state: the show is unticked.")
        }
    }

    /// "Tech, 12 podcasts, 10 selected".
    static func folderHeaderLabel(name: String, count: Int, selected: Int) -> String {
        let podcasts = String(localized: "import.a11y.count.podcasts", defaultValue: "\(count) podcasts",
                              comment: "VoiceOver, part of a folder heading in the import list: how many shows it holds.")
        let ticked = String(localized: "import.a11y.count.selected", defaultValue: "\(selected) selected",
                            comment: "VoiceOver, part of a folder heading in the import list: how many of its shows are ticked. Agrees with 'podcasts'.")
        return "\(name), \(podcasts), \(ticked)"
    }

    static func folderAction(allSelected: Bool) -> String {
        allSelected
            ? String(localized: "import.a11y.folder.deselect", defaultValue: "Deselect All in Folder", comment: "VoiceOver action on a folder heading: untick its shows.")
            : String(localized: "import.a11y.folder.select", defaultValue: "Select All in Folder", comment: "VoiceOver action on a folder heading: tick its shows.")
    }

    static func bannerAdding(added: Int, total: Int) -> String {
        String(localized: "import.a11y.banner.adding", defaultValue: "Adding podcasts, \(added) of \(total)",
               comment: "VoiceOver for the Library banner while shows are being added. Argument 1 is how many are done, 2 how many there are.")
    }

    /// "Daily, Needs a password." The group's action is a custom action on the row.
    static func attentionRowLabel(title: String, problem: ImportProblem) -> String {
        "\(title), \(ImportStrings.reason(problem))"
    }

    static func announcement(_ announcement: ImportAnnouncement) -> String {
        switch announcement {
        case .checkingFinished(let ready, let cantAdd):
            let readyText = String(localized: "import.a11y.announce.ready", defaultValue: "\(ready) podcasts ready to add",
                                   comment: "VoiceOver announcement when every show has been looked up. Argument 1 is how many can be added.")
            return cantAdd == 0 ? readyText : "\(readyText). \(ImportStrings.cantBeAdded(count: cantAdd))"
        case .queueFinished(let added, let cantAdd):
            let addedText = ImportStrings.added(count: added)
            return cantAdd == 0 ? addedText : "\(addedText). \(ImportStrings.cantBeAdded(count: cantAdd))"
        }
    }

    /// The importer's announcer in the app: posts to VoiceOver.
    @MainActor
    static func post(_ announcement: ImportAnnouncement) {
        AccessibilityNotification.Announcement(Self.announcement(announcement)).post()
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
