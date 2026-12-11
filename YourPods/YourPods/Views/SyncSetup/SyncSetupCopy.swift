import Foundation

/// Copy of the sync-setup forms, the toolbar and the merge question. Not part of the web export (`SyncChoiceCopy` is).
enum SyncSetupCopy {
    static let back = LocalizedStringResource("syncSetup.back", defaultValue: "Back",
        comment: "Toolbar button on the sync setup screens: return to the previous screen.")
    static let mergeTitle = LocalizedStringResource("syncSetup.merge.title", defaultValue: "Upload your library?",
        comment: "Title of the question asked before a device's podcast library is moved to a sync account.")
    static func mergeMessage(destination: String) -> LocalizedStringResource {
        LocalizedStringResource("syncSetup.merge.message",
            defaultValue: "Your podcasts and listening history will be uploaded to \(destination).",
            comment: "The question before a library is moved to a sync account. Argument 1 is the server's address, such as 'cloud.example.com', or the product name 'YourPods'.")
    }
    static let mergeMerge = LocalizedStringResource("syncSetup.merge.merge", defaultValue: "Merge My Library",
        comment: "Button: upload this device's library to the sync account and keep using it there. The default.")
    static let mergeSeparate = LocalizedStringResource("syncSetup.merge.separate", defaultValue: "Keep It Separate",
        comment: "Button: add the sync account as a second, empty profile and leave this device's library where it is.")
    static let createTitle = LocalizedStringResource("syncSetup.account.createTitle",
        defaultValue: "Create Your YourPods Account",
        comment: "Title of the form that creates a YourPods account (email and password). 'YourPods' is the product name.")
    static let signInTitle = LocalizedStringResource("syncSetup.account.signInTitle", defaultValue: "Sign In to YourPods",
        comment: "Title of the form that signs in to an existing YourPods account.")
    static let proNext = LocalizedStringResource("syncSetup.account.proNext",
        defaultValue: "After your account is created, you'll start Pro.",
        comment: "Under the create-account form when the listener chose Pro: the subscription purchase comes next.")
    static let ultraNext = LocalizedStringResource("syncSetup.account.ultraNext",
        defaultValue: "After your account is created, you'll start Ultra.",
        comment: "Under the create-account form when the listener chose Ultra: the subscription purchase comes next. 'Ultra' is a product name and is not translated.")

    /// Shown in Manage Profiles after Connect to Sync finished with the library merged.
    static var connected: String {
        String(localized: "syncSetup.connected", defaultValue: "Connected. Your library is syncing.",
               comment: "Confirmation in Manage Profiles after a device's library was moved to a sync account and the first sync started.")
    }

    /// Shown in Manage Profiles after Connect to Sync finished with Keep It Separate.
    static var connectedSeparate: String {
        String(localized: "syncSetup.connected.separate", defaultValue: "Connected. Your Vault library stays in Vault Mode.",
               comment: "Confirmation in Manage Profiles after the listener connected a sync account and chose to keep this device's library separate: the library stays in the Vault profile and the new account starts empty. 'Vault Mode' is the name of the on-device profile type; use the same translation as the rest of the app.")
    }

    /// What Manage Profiles says after Connect to Sync, by where the library went.
    static func connected(placement: LibraryPlacement) -> String {
        switch placement {
        case .merge: connected
        case .separate: connectedSeparate
        }
    }
}
