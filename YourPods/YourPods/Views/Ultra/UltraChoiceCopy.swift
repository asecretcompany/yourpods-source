import Foundation

/// The words of "Ultra beside your own sync": the choice of how to
/// use a YourPods account with Ultra, the explanation, the Settings rows, the profile alerts, the plan screen's lines and the data-transparency
/// screen's disclosure. One `LocalizedStringResource` per string, with the English as `defaultValue` and the catalog's translator comment.
///
/// Rules held by `UltraChoiceCopyTests`: Ultra's plan
/// allowance is an "allowance", never "credits"; nothing here says or implies ad blocking; no string names "YourPods Sync" or says what
/// happens to the listener's sync when Ultra ends; settings, queue, group and playlist sync are never attributed to the
/// free Sync tier. A string with the listener's server host takes it as `host`; a string that names the device takes a `SyncChoiceDevice`,
/// as `SyncChoiceCopy` does, so a layout test can pass any device.
enum UltraChoiceCopy {

    // MARK: - The choice screen

    /// Title of the screen that asks how to use YourPods when the listener has an Ultra account.
    static let choiceTitle = LocalizedStringResource("ultraChoice.title", defaultValue: "How do you want to use YourPods?",
        comment: "Title of the screen that asks a listener who has a YourPods account for Ultra how to use YourPods: keep their own sync, or move their library to YourPods. A question to the listener. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Option on the choice screen: keep syncing with the listener's own server.
    static func keepServer(host: String) -> LocalizedStringResource {
        LocalizedStringResource("ultraChoice.keep.server", defaultValue: "Keep syncing with \(host)",
            comment: "Option on the choice screen (a selectable row, not a button that acts at once): the listener keeps syncing their library with their own sync server and uses YourPods for Ultra only. Argument 1 (%@) is the host name of the listener's own sync server, for example 'cloud.example.com' or 'gpodder.net'. Keep it unchanged. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else.")
    }
    /// Option on the choice screen: keep the library on this device, with no sync.
    static func keepVault(_ device: SyncChoiceDevice) -> LocalizedStringResource {
        switch device {
        case .iPhone:
            LocalizedStringResource("ultraChoice.keep.vault.iPhone", defaultValue: "Keep my library on this iPhone",
                comment: "Option on the choice screen for a listener who has no sync (Vault Mode): keep the library only on this iPhone and use YourPods for Ultra only. A selectable row. The device name (iPhone, iPad, Mac) is not translated. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek.")
        case .iPad:
            LocalizedStringResource("ultraChoice.keep.vault.iPad", defaultValue: "Keep my library on this iPad",
                comment: "Option on the choice screen for a listener who has no sync (Vault Mode): keep the library only on this iPad and use YourPods for Ultra only. A selectable row. The device name (iPhone, iPad, Mac) is not translated. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek.")
        case .mac:
            LocalizedStringResource("ultraChoice.keep.vault.mac", defaultValue: "Keep my library on this Mac",
                comment: "Option on the choice screen for a listener who has no sync (Vault Mode): keep the library only on this Mac and use YourPods for Ultra only. A selectable row. The device name (iPhone, iPad, Mac) is not translated. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek.")
        }
    }
    /// What 'keep' means: YourPods is used for Ultra only.
    static let keepDetail = LocalizedStringResource("ultraChoice.keep.detail", defaultValue: "Use YourPods for Ultra only. Only the episodes and podcasts you choose for Ultra are sent to YourPods.",
        comment: "Explanation under the choice screen's 'keep' option. Two sentences. Only what the listener picks for Ultra (episodes to unlock, podcasts set to automatic) leaves the device for YourPods. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Option on the choice screen: move the library to YourPods.
    static let choiceMove = LocalizedStringResource("ultraChoice.move", defaultValue: "Move my library to YourPods",
        comment: "Option on the choice screen: copy the listener's library to their YourPods account and make YourPods their sync. A selectable row; also the same words as the Settings row 'Move my library to YourPods'. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// The move option's name when the listener is returning to YourPods as their sync.
    static let moveSwitchBack = LocalizedStringResource("ultraChoice.move.switchBack", defaultValue: "Switch back to YourPods sync",
        comment: "Name of the move option when the listener used YourPods as their sync before and is going back to it. Say 'sync with YourPods' in your own words: it is NOT the product name 'YourPods Sync', so do not capitalise 'sync' as a name. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// What 'move' does: the library is copied and YourPods becomes the sync.
    static let moveDetail = LocalizedStringResource("ultraChoice.move.detail", defaultValue: "Your podcasts and listening history are copied to your YourPods account, and YourPods becomes your sync.",
        comment: "Explanation under the choice screen's 'move' option. 'Copied' is exact: the listener's own server keeps everything. 'Your sync' is the thing that keeps their library in step across devices. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Why moving is recommended for a listener with no sync.
    static let moveVaultWhy = LocalizedStringResource("ultraChoice.move.vaultWhy", defaultValue: "Recommended: your library is backed up and follows you to your other devices.",
        comment: "Shown under the 'move' option only for a listener who has no sync (Vault Mode): the reason moving is recommended. 'Backed up' means a copy is kept safe on the server. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek.")
    /// Reassurance under 'move': the listener's own server is not changed.
    static func moveServerUntouched(host: String) -> LocalizedStringResource {
        LocalizedStringResource("ultraChoice.move.serverUntouched", defaultValue: "Nothing on \(host) is changed or deleted.",
            comment: "Reassurance under the 'move' option: moving copies the library and leaves the listener's own server exactly as it is. Argument 1 (%@) is the host name of the listener's own sync server, for example 'cloud.example.com' or 'gpodder.net'. Keep it unchanged.")
    }
    /// Heading above the explanation of the selected option.
    static let whatThisMeans = LocalizedStringResource("ultraChoice.whatThisMeans", defaultValue: "What this means",
        comment: "Short heading above the explanation of the option the listener has selected on the choice screen. A section heading, no full stop.")
    /// The choice screen's Continue button.
    static let continueLabel = LocalizedStringResource("ultraChoice.continue", defaultValue: "Continue",
        comment: "Button at the bottom of the choice screen that carries out the selected option. A button: follow each language's button convention. Same word as the app's other Continue buttons.")
    /// Footer of the choice screen.
    static let choiceFooter = LocalizedStringResource("ultraChoice.footer", defaultValue: "You can change this later in Settings.",
        comment: "Footer under the choice screen: the choice can be changed later. 'Settings' is the app's Settings screen: use the word the app uses (de Einstellungen, es Ajustes, fr Réglages, it Impostazioni, nl Instellingen).")
    /// Warning under 'keep' when keeping the listener's own sync needs the Sync Unlock.
    static func needsUnlock(host: String) -> LocalizedStringResource {
        LocalizedStringResource("ultraChoice.needsUnlock", defaultValue: "Ultra does not include syncing with your own server. To keep syncing with \(host), you need Sync Unlock.",
            comment: "Warning under the 'keep' option for a listener whose own-server sync would otherwise stop: an Ultra plan does not include syncing with their own server, so keeping it needs the one-time Sync Unlock. Argument 1 (%@) is the host name of the listener's own sync server, for example 'cloud.example.com' or 'gpodder.net'. Keep it unchanged. 'Sync Unlock' is the one-time purchase that unlocks syncing: use the glossary form the app already uses for it everywhere else (de Sync-Freischaltung, es desbloqueo de sincronización, fr déblocage de la synchronisation, it sblocco della sincronizzazione, nl syncontgrendeling). 'YourPods', 'Ultra' and 'Pro' are product names and are never translated. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else.")
    }
    /// Button that buys the Sync Unlock from the warning.
    static let unlockSync = LocalizedStringResource("ultraChoice.unlockSync", defaultValue: "Get Sync Unlock",
        comment: "Button under the Sync Unlock warning that starts buying the one-time Sync Unlock. This is BUYING, not fetching data. A button: follow each language's button convention. 'Sync Unlock' is the one-time purchase that unlocks syncing: use the glossary form the app already uses for it everywhere else (de Sync-Freischaltung, es desbloqueo de sincronización, fr déblocage de la synchronisation, it sblocco della sincronizzazione, nl syncontgrendeling).")
    /// Why 'move' is the only option when the listener's own server is YourPods's.
    static func onlyMove(host: String) -> LocalizedStringResource {
        LocalizedStringResource("ultraChoice.onlyMove", defaultValue: "Your sync at \(host) already keeps your library with YourPods, so Ultra works once YourPods is your sync.",
            comment: "Shown when the listener's own sync server is the YourPods server itself, so 'keep' is not offered and only 'move' is. Argument 1 (%@) is the host name of the listener's own sync server, for example 'cloud.example.com' or 'gpodder.net'. Keep it unchanged. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    }
    /// Progress line while the library is copied.
    static let working = LocalizedStringResource("ultraChoice.working", defaultValue: "Copying your library…",
        comment: "Progress line shown while the listener's library is copied to YourPods. A trailing ellipsis means it is still going: keep it, in your language's style. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek.")
    /// Error shown when copying the library failed.
    static let moveFailed = LocalizedStringResource("ultraChoice.moveFailed", defaultValue: "Your library could not be copied, so nothing was changed. Try again, or keep your current sync.",
        comment: "Error under the choice screen when copying the library failed. Reassures that nothing was switched, and offers to retry or to keep the current sync. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek.")
    /// Title of the notice shown after the library was moved.
    static let movedTitle = LocalizedStringResource("ultraChoice.moved.title", defaultValue: "YourPods is now your sync",
        comment: "Title of the notice shown after the library was moved to YourPods. A statement, no full stop. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Body of the notice shown after a move from a server: this app no longer updates that server.
    static func movedBody(host: String) -> LocalizedStringResource {
        LocalizedStringResource("ultraChoice.moved.body", defaultValue: "This app no longer updates \(host). To keep the two in step, connect it in YourPods on the web, under Settings.",
            comment: "Body of the notice shown after the library was moved away from the listener's own server. 'It' is that server: the listener can connect it in the YourPods web player's settings to keep the two in step. 'Settings' is the settings page of the YourPods web player. Argument 1 (%@) is the host name of the listener's own sync server, for example 'cloud.example.com' or 'gpodder.net'. Keep it unchanged. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    }
    /// VoiceOver value of the selected option.
    static let selected = LocalizedStringResource("ultraChoice.selected", defaultValue: "Selected",
        comment: "VoiceOver value spoken for the option row that is currently selected on the choice screen. Read aloud by VoiceOver: a complete thought that does not rely on punctuation. Same word as the app's other 'Selected'.")
    /// VoiceOver value of an option that is not selected.
    static let notSelected = LocalizedStringResource("ultraChoice.notSelected", defaultValue: "Not selected",
        comment: "VoiceOver value spoken for an option row that is not selected on the choice screen. Read aloud by VoiceOver: a complete thought that does not rely on punctuation. Same word as the app's other 'Not selected'.")

    // MARK: - The explanation and the Ultra-only note

    /// Title of the sheet that explains Ultra beside the listener's own sync.
    static let explainTitle = LocalizedStringResource("ultraOnly.explain.title", defaultValue: "Ultra beside your own sync",
        comment: "Title of the sheet that explains how Ultra works next to the listener's own sync: Ultra runs alongside it, without replacing it. A screen title, no full stop. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Explanation line: the library and listening stay with the listener's own server.
    static func explainLibraryServer(host: String) -> LocalizedStringResource {
        LocalizedStringResource("ultraOnly.explain.library.server", defaultValue: "Your library and your listening stay with \(host).",
            comment: "First line of the explanation sheet for a listener with their own sync server. 'Your listening' means their listening history and positions. Argument 1 (%@) is the host name of the listener's own sync server, for example 'cloud.example.com' or 'gpodder.net'. Keep it unchanged. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek.")
    }
    /// Explanation line: the library and listening stay on this device.
    static func explainLibraryVault(_ device: SyncChoiceDevice) -> LocalizedStringResource {
        switch device {
        case .iPhone:
            LocalizedStringResource("ultraOnly.explain.library.vault.iPhone", defaultValue: "Your library and your listening stay on this iPhone.",
                comment: "First line of the explanation sheet for a listener with no sync (Vault Mode): their library and listening history stay on this iPhone. The device name (iPhone, iPad, Mac) is not translated. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek.")
        case .iPad:
            LocalizedStringResource("ultraOnly.explain.library.vault.iPad", defaultValue: "Your library and your listening stay on this iPad.",
                comment: "First line of the explanation sheet for a listener with no sync (Vault Mode): their library and listening history stay on this iPad. The device name (iPhone, iPad, Mac) is not translated. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek.")
        case .mac:
            LocalizedStringResource("ultraOnly.explain.library.vault.mac", defaultValue: "Your library and your listening stay on this Mac.",
                comment: "First line of the explanation sheet for a listener with no sync (Vault Mode): their library and listening history stay on this Mac. The device name (iPhone, iPad, Mac) is not translated. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek.")
        }
    }
    /// Explanation line: what YourPods receives.
    static let explainSent = LocalizedStringResource("ultraOnly.explain.sent", defaultValue: "YourPods receives only the episodes you unlock and the podcasts you set to automatic.",
        comment: "Explanation line: the only things YourPods receives. 'Unlock' is the Ultra verb for processing an episode with Ultra; 'automatic' is a podcast's automatic-processing setting. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Explanation line: Ultra and the listener's sync do not talk to each other.
    static let explainTwoPlaces = LocalizedStringResource("ultraOnly.explain.twoPlaces", defaultValue: "Ultra and your sync do not talk to each other, so you manage two things: your library where you always have, and your automatic podcasts here.",
        comment: "Explanation line: Ultra and the listener's own sync are separate, so the library is managed where it always was and the automatic podcasts are managed in this app. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Explanation line: removing a podcast elsewhere does not stop its automatic processing.
    static let explainRemoved = LocalizedStringResource("ultraOnly.explain.removed", defaultValue: "If you remove a podcast in another app, turn off its automatic processing here. Otherwise it keeps using your allowance until this app next syncs.",
        comment: "Explanation line: removing a podcast in another app does not turn off its automatic processing here, so it keeps using the listener's allowance until this app next syncs. 'Allowance' is what an Ultra plan lets the listener use each month. Never translate it as 'credits': use the word the app already uses for it (de Kontingent, es asignación, fr quota, it disponibilità, nl bundel). 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else.")
    /// Explanation line: clips in Up Next and Ultra settings stay on this device.
    static let explainDeviceOnly = LocalizedStringResource("ultraOnly.explain.deviceOnly", defaultValue: "Clips in Up Next and your Ultra settings stay on this device.",
        comment: "Explanation line: Ultra clips queued in Up Next and the listener's Ultra settings are kept on this device only. A clip is a short extract of an episode (de Clip, es clip, fr extrait, it clip, nl fragment). 'Up Next' is the app's own queue screen: use the app's translation of that screen title (de Als Nächstes, es A continuación, fr À suivre, it Prossimi, nl Wachtrij). 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Explanation line: what the YourPods account does in the web player.
    static let explainWeb = LocalizedStringResource("ultraOnly.explain.web", defaultValue: "Your YourPods account also works in the web player, which shows your Ultra episodes and automatic podcasts. It has no library there unless you add podcasts or connect your Nextcloud in its settings.",
        comment: "Explanation line about the YourPods web player: it shows the Ultra episodes and automatic podcasts, and has no library of its own unless the listener adds podcasts or connects their Nextcloud in the web player's settings. 'Web player' is the app's own term (de Web-Player, es reproductor web, fr lecteur web, it player web, nl webspeler). Nextcloud is a product name and is never translated. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Explanation line: Pro's sync features start when the library is moved.
    static let explainPro = LocalizedStringResource("ultraOnly.explain.pro", defaultValue: "Pro's sync features (Up Next, settings, groups and playlists) are part of your subscription. They start working if you move your library to YourPods.",
        comment: "Explanation line for a listener who also has Pro: Pro's sync features (the queue, the app's settings, podcast groups and playlists) belong to the subscription and start working once the library is on YourPods. 'Subscription' here is the paid plan, not following a podcast. 'Groups' and 'playlists' are the app's own terms (glossary). 'Up Next' is the app's own queue screen: use the app's translation of that screen title (de Als Nächstes, es A continuación, fr À suivre, it Prossimi, nl Wachtrij). 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// One-line note on the Ultra page: Ultra only, the library stays with the listener's server.
    static func noteServer(host: String) -> LocalizedStringResource {
        LocalizedStringResource("ultraOnly.note.server", defaultValue: "Ultra only: your library stays with \(host).",
            comment: "One-line note near the top of the Ultra page for a listener who uses YourPods for Ultra only and has their own sync server. Argument 1 (%@) is the host name of the listener's own sync server, for example 'cloud.example.com' or 'gpodder.net'. Keep it unchanged. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    }
    /// One-line note on the Ultra page: Ultra only, the library stays on this device.
    static func noteVault(_ device: SyncChoiceDevice) -> LocalizedStringResource {
        switch device {
        case .iPhone:
            LocalizedStringResource("ultraOnly.note.vault.iPhone", defaultValue: "Ultra only: your library stays on this iPhone.",
                comment: "One-line note near the top of the Ultra page for a listener who uses YourPods for Ultra only and has no sync: the library stays on this iPhone. The device name (iPhone, iPad, Mac) is not translated. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
        case .iPad:
            LocalizedStringResource("ultraOnly.note.vault.iPad", defaultValue: "Ultra only: your library stays on this iPad.",
                comment: "One-line note near the top of the Ultra page for a listener who uses YourPods for Ultra only and has no sync: the library stays on this iPad. The device name (iPhone, iPad, Mac) is not translated. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
        case .mac:
            LocalizedStringResource("ultraOnly.note.vault.mac", defaultValue: "Ultra only: your library stays on this Mac.",
                comment: "One-line note near the top of the Ultra page for a listener who uses YourPods for Ultra only and has no sync: the library stays on this Mac. The device name (iPhone, iPad, Mac) is not translated. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
        }
    }
    /// Link beside the note that opens the explanation sheet.
    static let noteLearnMore = LocalizedStringResource("ultraOnly.note.learnMore", defaultValue: "Learn more",
        comment: "Short link beside the Ultra-only note that opens the explanation sheet. A link label, no full stop. Same words as the app's other 'Learn more' links.")
    /// VoiceOver label of the 'Learn more' link.
    static let noteLearnMoreAccessibility = LocalizedStringResource("ultraOnly.note.learnMore.accessibility", defaultValue: "Learn more about Ultra beside your own sync",
        comment: "VoiceOver label of the 'Learn more' link beside the Ultra-only note: it is heard without the note around it, so it names what it opens. Read aloud by VoiceOver: a complete thought that does not rely on punctuation. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Note under the automatic-processing switch of a podcast in Ultra-only mode.
    static let followNote = LocalizedStringResource("ultraOnly.follow.note", defaultValue: "Automatic processing continues until you turn it off here.",
        comment: "Note under a podcast's automatic-processing switch for a listener who uses YourPods for Ultra only: it keeps going until the listener turns it off in this app, even if they remove the podcast elsewhere. Same term for 'automatic processing' as the app's other Ultra strings (de automatische Verarbeitung, es procesamiento automático, fr traitement automatique, it elaborazione automatica, nl automatische verwerking).")

    // MARK: - Settings: the account used for Ultra only

    /// Settings section header of the YourPods account used for Ultra only.
    static let accountHeader = LocalizedStringResource("ultraAccount.header", defaultValue: "YourPods Ultra account",
        comment: "Header of the Settings section that shows the YourPods account used for Ultra only. A section header, short. 'YourPods Ultra' is a product name and is never translated; translate only 'account'.")
    /// Caption of the account's row: it is used for Ultra only.
    static let status = LocalizedStringResource("ultraAccount.status", defaultValue: "Used for Ultra only",
        comment: "Caption under the account's name in the profile list and in Settings: this YourPods account is used for Ultra only, not for syncing. Short, no full stop. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Settings row that asks the listener to sign in again to keep using Ultra.
    static let signInAgain = LocalizedStringResource("ultraAccount.signInAgain", defaultValue: "Sign in again to use Ultra",
        comment: "Settings row shown when the Ultra account's session has ended: choosing it asks for the password again. A button: follow each language's button convention. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Title of the sign-in-again sheet.
    static let signInAgainTitle = LocalizedStringResource("ultraAccount.signInAgain.title", defaultValue: "Sign in again",
        comment: "Title of the sheet that asks for the Ultra account's password again. A title, no full stop. Use the same wording as the app's other 'sign in again' strings.")
    /// Error under the sign-in-again password field.
    static let wrongPassword = LocalizedStringResource("ultraAccount.signInAgain.wrongPassword", defaultValue: "That password did not work. Try again.",
        comment: "Error shown under the password field of the sign-in-again sheet after a wrong password. Two short sentences. Same wording as the app's other wrong-password messages.")
    /// Settings row that moves the library to YourPods.
    static let accountMove = LocalizedStringResource("ultraAccount.move", defaultValue: "Move my library to YourPods",
        comment: "Settings row for the Ultra account: copy the library to YourPods and make YourPods the sync. A button: follow each language's button convention. Same words as the choice screen's 'Move my library to YourPods'. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Settings button that returns YourPods to Ultra-only use.
    static let useForUltraOnly = LocalizedStringResource("ultraAccount.useForUltraOnly", defaultValue: "Use YourPods for Ultra only",
        comment: "Settings button for a listener whose sync is YourPods: stop using YourPods as the sync and use the account for Ultra alone. A button: follow each language's button convention. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Footer under the 'Use YourPods for Ultra only' button.
    static let useForUltraOnlyFooter = LocalizedStringResource("ultraAccount.useForUltraOnly.footer", defaultValue: "Keep your library on your own server or on this device, and use this account for Ultra alone.",
        comment: "Footer under the Settings button 'Use YourPods for Ultra only': the library stays on the listener's own server or on this device, and the account is used for Ultra alone. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Title of the alert that returns YourPods to Ultra-only use.
    static let backTitle = LocalizedStringResource("ultraAccount.back.title", defaultValue: "Use YourPods for Ultra only?",
        comment: "Title of the alert shown before YourPods stops being the sync and is used for Ultra only. A question; keep the question mark in your language's style. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Label of the picker that chooses where the library syncs after going back.
    static let backSyncWith = LocalizedStringResource("ultraAccount.back.syncWith", defaultValue: "Sync with",
        comment: "Label of the picker in the 'Use YourPods for Ultra only?' alert: where the library syncs from now on (one of the saved servers, or no sync). Short, no full stop. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else.")
    /// Picker choice: keep the library on this device, with no sync.
    static func backThisDevice(_ device: SyncChoiceDevice) -> LocalizedStringResource {
        switch device {
        case .iPhone:
            LocalizedStringResource("ultraAccount.back.thisDevice.iPhone", defaultValue: "This iPhone (no sync)",
                comment: "Choice in the 'Sync with' picker: keep the library on this iPhone with no sync. The device name (iPhone, iPad, Mac) is not translated. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else.")
        case .iPad:
            LocalizedStringResource("ultraAccount.back.thisDevice.iPad", defaultValue: "This iPad (no sync)",
                comment: "Choice in the 'Sync with' picker: keep the library on this iPad with no sync. The device name (iPhone, iPad, Mac) is not translated. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else.")
        case .mac:
            LocalizedStringResource("ultraAccount.back.thisDevice.mac", defaultValue: "This Mac (no sync)",
                comment: "Choice in the 'Sync with' picker: keep the library on this Mac with no sync. The device name (iPhone, iPad, Mac) is not translated. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else.")
        }
    }
    /// Body of the alert that returns YourPods to Ultra-only use.
    static func backBody(host: String) -> LocalizedStringResource {
        LocalizedStringResource("ultraAccount.back.body", defaultValue: "Podcasts you added while on YourPods are added to \(host) at the next sync. Nothing is removed there, so a podcast you removed while on YourPods comes back. What is already in your YourPods account stays there. You can export or delete it in Manage Profiles.",
            comment: "Body of the 'Use YourPods for Ultra only?' alert. 'While on YourPods' means while YourPods was the listener's sync. Nothing is removed from the server, so podcasts removed meanwhile come back. 'Manage Profiles' is a screen name: use the app's own translation (de Profile verwalten, es Gestionar perfiles, fr Gérer les profils, it Gestisci profili, nl Beheer profielen). Argument 1 (%@) is the host name of the listener's own sync server, for example 'cloud.example.com' or 'gpodder.net'. Keep it unchanged. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    }
    /// Confirm button of the alert that returns YourPods to Ultra-only use.
    static let backConfirm = LocalizedStringResource("ultraAccount.back.confirm", defaultValue: "Use for Ultra Only",
        comment: "Confirm button of the 'Use YourPods for Ultra only?' alert. A button: follow each language's button convention. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")

    // MARK: - The profile list

    /// Title of the alert shown before the Ultra account becomes the sync.
    static let activateTitle = LocalizedStringResource("ultraProfile.activate.title", defaultValue: "Make YourPods your sync?",
        comment: "Title of the alert shown when the listener switches the profile list to the YourPods account that was used for Ultra only: it would become their sync. A question. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Body of that alert, for a listener who syncs with their own server.
    static func activateBody(host: String) -> LocalizedStringResource {
        LocalizedStringResource("ultraProfile.activate.body", defaultValue: "Your library is copied to your YourPods account and YourPods becomes your sync. Nothing on \(host) is changed.",
            comment: "Body of the 'Make YourPods your sync?' alert for a listener who syncs with their own server: the library is copied, YourPods becomes the sync, and the own server is left as it is. Argument 1 (%@) is the host name of the listener's own sync server, for example 'cloud.example.com' or 'gpodder.net'. Keep it unchanged. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    }
    /// Body of that alert, for a listener with no sync.
    static func activateBodyVault(_ device: SyncChoiceDevice) -> LocalizedStringResource {
        switch device {
        case .iPhone:
            LocalizedStringResource("ultraProfile.activate.body.vault.iPhone", defaultValue: "Your library is copied to your YourPods account and YourPods becomes your sync. Nothing on this iPhone is lost.",
                comment: "Body of the 'Make YourPods your sync?' alert for a listener with no sync (Vault Mode): the library is copied and YourPods becomes the sync, and nothing on this iPhone is lost. The device name (iPhone, iPad, Mac) is not translated. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
        case .iPad:
            LocalizedStringResource("ultraProfile.activate.body.vault.iPad", defaultValue: "Your library is copied to your YourPods account and YourPods becomes your sync. Nothing on this iPad is lost.",
                comment: "Body of the 'Make YourPods your sync?' alert for a listener with no sync (Vault Mode): the library is copied and YourPods becomes the sync, and nothing on this iPad is lost. The device name (iPhone, iPad, Mac) is not translated. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
        case .mac:
            LocalizedStringResource("ultraProfile.activate.body.vault.mac", defaultValue: "Your library is copied to your YourPods account and YourPods becomes your sync. Nothing on this Mac is lost.",
                comment: "Body of the 'Make YourPods your sync?' alert for a listener with no sync (Vault Mode): the library is copied and YourPods becomes the sync, and nothing on this Mac is lost. The device name (iPhone, iPad, Mac) is not translated. 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
        }
    }
    /// Confirm button of that alert.
    static let activateConfirm = LocalizedStringResource("ultraProfile.activate.confirm", defaultValue: "Move My Library",
        comment: "Confirm button of the 'Make YourPods your sync?' alert: copy the library and switch. A button: follow each language's button convention. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek.")
    /// Body of the alert that deletes the Ultra-only account's profile.
    static let deleteBody = LocalizedStringResource("ultraProfile.delete.body", defaultValue: "You will be signed out of this YourPods account, and Ultra stops working on this device. Your subscription is not cancelled.",
        comment: "Body of the alert shown before the profile of the Ultra-only YourPods account is removed from the profile list: the listener is signed out and Ultra stops working on this device, but the paid plan is NOT cancelled. 'Subscription' is the paid plan (de Abonnement, es suscripción, fr abonnement, it abbonamento, nl abonnement), and 'cancelled' means ended with the store (de gekündigt, fr résilié, it disdetto, nl opgezegd). 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")

    // MARK: - The plan screen

    /// Button on the plan screen that opens the choice for a listener who already has a YourPods account.
    static let setUp = LocalizedStringResource("ultraPlan.setUp", defaultValue: "Set Up Ultra",
        comment: "Button on the Ultra card for a listener who already has a YourPods account on this device: it opens the choice of how to use that account with Ultra. A button: follow each language's button convention. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Line under 'Set Up Ultra'.
    static let setUpLine = LocalizedStringResource("ultraPlan.setUp.line", defaultValue: "You already have a YourPods account on this device. Choose how to use it with Ultra.",
        comment: "Line under the 'Set Up Ultra' button. Two short sentences. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Note on the plan screen: Pro's sync features need the library on YourPods.
    static let proNeedsLibrary = LocalizedStringResource("ultraPlan.proNeedsLibrary", defaultValue: "Pro's sync features need your library on YourPods. Move your library in Settings to use them.",
        comment: "Note on the plan screen for a listener with Pro who uses YourPods for Ultra only: Pro's sync features work only once the library is on YourPods. 'Settings' is the app's Settings screen (de Einstellungen, es Ajustes, fr Réglages, it Impostazioni, nl Instellingen). 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")

    // MARK: - The data-transparency screen

    /// Section header on the data-transparency screen for YourPods used for Ultra only.
    static let privacyHeader = LocalizedStringResource("privacy.ultraOnly.header", defaultValue: "YourPods for Ultra only",
        comment: "Section header on the data-transparency screen: what YourPods receives when it is used for Ultra only. A header, short. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Label of what is sent, in the data-transparency section.
    static let privacySentLabel = LocalizedStringResource("privacy.ultraOnly.sent.label", defaultValue: "What is sent",
        comment: "Label of a row in the data-transparency section 'YourPods for Ultra only': the data that is sent to YourPods. The detail text is the next row. Short, no full stop.")
    /// Detail of what is sent, in the data-transparency section.
    static let privacySentDetail = LocalizedStringResource("privacy.ultraOnly.sent.detail", defaultValue: "Your email address, the feed address and the episode of each item you send to Ultra, your automatic podcasts, your ratings and which moments you finished.",
        comment: "Detail of 'What is sent' in the data-transparency section 'YourPods for Ultra only': the email address, the feed address and the episode of each item the listener sends to Ultra, their automatic podcasts, their ratings of Ultra's results, and which Ultra moments they finished. A list in one sentence. 'Feed' is the technical word for a podcast's RSS address (de Feed-Adresse, es dirección del feed, fr adresse du flux, it indirizzo del feed, nl feedadres); 'ratings' are the thumbs-up/down ratings (de Bewertungen, es valoraciones, fr évaluations, it valutazioni, nl beoordelingen); 'moments' are Ultra moments (de Momente, es momentos, fr moments, it momenti, nl momenten). 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
    /// Label of what is not sent, in the data-transparency section.
    static let privacyNotSentLabel = LocalizedStringResource("privacy.ultraOnly.notSent.label", defaultValue: "What is not sent",
        comment: "Label of a row in the data-transparency section 'YourPods for Ultra only': the data that is NOT sent to YourPods. The detail text is the next row. Short, no full stop.")
    /// Detail of what is not sent, in the data-transparency section.
    static let privacyNotSentDetail = LocalizedStringResource("privacy.ultraOnly.notSent.detail", defaultValue: "Your library, your listening positions, Up Next and your settings stay with your own sync or on this device.",
        comment: "Detail of 'What is not sent' in the data-transparency section 'YourPods for Ultra only': the library, the listening positions, Up Next and the settings stay with the listener's own sync or on this device. 'Listening positions' are where each episode was left (de Hörpositionen, es posiciones de escucha, fr positions d'écoute, it posizioni di ascolto, nl luisterposities). 'Up Next' is the app's own queue screen: use the app's translation of that screen title (de Als Nächstes, es A continuación, fr À suivre, it Prossimi, nl Wachtrij). 'Sync' on its own is the general idea of keeping a library in step with a server, not the product name 'YourPods Sync'; write it in the lower-case sense your language uses everywhere else. 'Library' is the listener's own set of podcasts: de Mediathek, es biblioteca, fr bibliothèque, it libreria, nl bibliotheek.")
    /// Data-transparency note about purchases made in the app.
    static let privacyPurchasesApple = LocalizedStringResource("privacy.purchases.apple", defaultValue: "Apple handles a purchase made in the app and holds your payment and billing details. YourPods never receives them. It receives the purchase record that shows what you bought and whether it is active.",
        comment: "Note on the data-transparency screen about purchases made in the app (a subscription or the one-time Sync Unlock). Apple handles the payment and keeps the payment and billing details; YourPods never receives them. 'It' in the last sentence is YourPods: it receives only the purchase record, which shows what was bought and whether it is active. Keep that subject clear: YourPods receives the record, not the payment details. 'YourPods', 'Ultra' and 'Pro' are product names and are never translated.")
}
