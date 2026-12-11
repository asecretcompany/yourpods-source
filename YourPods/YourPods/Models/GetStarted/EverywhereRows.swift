import Foundation

/// One line of the "Listen everywhere" sheet: a place YourPods plays besides this device.
struct EverywhereRow: Equatable, Sendable {
    enum Kind: Sendable { case watch, carPlay, otherPlatforms, lockScreen }
    let kind: Kind; let name: String; let line: String; let systemImage: String; let link: URL?   // link only on otherPlatforms
}

/// The rows and words of the "Listen everywhere" sheet, its picture's VoiceOver label and the welcome page line (spec:
/// Getting-Started Checklist). Pure: views read these and hold no strings of their own. Stable keys with English defaults;
/// product names (iPhone, iPad, Mac, Apple Watch, CarPlay) stay untranslated, so a row's `name` for those is verbatim.
///
/// Every Mac mention sits behind `macIsOnTheAppStore` (`GetStartedLinks.macIsOnTheAppStore`) until the Mac build is on the
/// listing. The Mac app's own "iPhone and iPad" wording is unaffected: it never names itself.
enum EverywhereRows {

    // MARK: - Rows

    /// The sheet's rows for this device: Apple Watch, CarPlay, the other platforms, then the Lock Screen (not on a Mac).
    /// Only the other-platforms row carries a link, the App Store listing.
    static func rows(device: SyncChoiceDevice, macIsOnTheAppStore: Bool) -> [EverywhereRow] {
        var rows = [
            EverywhereRow(kind: .watch, name: "Apple Watch", line: watchLine(device: device),
                          systemImage: "applewatch", link: nil),
            EverywhereRow(kind: .carPlay, name: "CarPlay", line: carPlayLine(device: device),
                          systemImage: "car.fill", link: nil),
            EverywhereRow(kind: .otherPlatforms, name: platformsName(device: device, macIsOnTheAppStore: macIsOnTheAppStore),
                          line: platformsLine, systemImage: "ipad.and.iphone", link: GetStartedLinks.appStore),
        ]
        if let lockLine = lockScreenLine(device: device) {
            rows.append(EverywhereRow(kind: .lockScreen, name: lockScreenName, line: lockLine,
                                      systemImage: "lock.iphone", link: nil))
        }
        return rows
    }

    /// The sheet's closing line: where the listener's place lives, by sync mode.
    static func closingLine(syncMode: GetStartedSyncMode) -> String {
        switch syncMode {
        case .vault:
            return String(localized: "everywhere.closing.vault", defaultValue: "In Vault Mode each device keeps its own library. To share your place between devices, connect sync in Settings.",
                          comment: "Closing line of the 'Listen everywhere' sheet for a listener in Vault Mode (no sync): each device keeps its own library, and sync can be connected in Settings. 'Vault Mode' is the name of the local, no-account profile: use the same translation as the 'Vault Mode' string. 'Settings' is the app's Settings screen: use Apple's word for it in this language. Two full sentences.")
        case .ownServer:
            return String(localized: "everywhere.closing.ownServer", defaultValue: "Your other devices follow along through your server.",
                          comment: "Closing line of the 'Listen everywhere' sheet for a listener who syncs with their own server (Nextcloud, gpodder.net or another gPodder server): their other devices stay up to date through that server. A full sentence with a full stop.")
        case .yourPods:
            return String(localized: "everywhere.closing.yourPods", defaultValue: "Your place follows you between devices.",
                          comment: "Closing line of the 'Listen everywhere' sheet for a listener who syncs with a YourPods account: where they stopped follows them between devices. 'Your place' is the listening position. A full sentence with a full stop.")
        }
    }

    /// VoiceOver label of the abstract "Listen everywhere" picture: what it draws, in its order (`EverywhereVisual.Device`), and
    /// nothing it doesn't. The laptop is named, as the Mac, only once the Mac build is listed.
    static func visualLabel(macIsOnTheAppStore: Bool) -> String {
        if macIsOnTheAppStore {
            return String(localized: "everywhere.visual.devices.withMac", defaultValue: "YourPods on iPhone, the Lock Screen, CarPlay, Apple Watch and Mac",
                          comment: "VoiceOver label of the abstract 'Listen everywhere' picture (a playhead travelling through a phone, its Lock Screen, a car dashboard, a watch and a laptop) once the Mac app is on the App Store: the devices drawn, in that order. 'Lock Screen' is the iPhone Lock Screen: use Apple's term. iPhone, CarPlay, Apple Watch and Mac are product names and stay untranslated. No full stop.")
        }
        return String(localized: "everywhere.visual.devices", defaultValue: "YourPods on iPhone, the Lock Screen, CarPlay and Apple Watch",
                      comment: "VoiceOver label of the abstract 'Listen everywhere' picture (a playhead travelling through a phone, its Lock Screen, a car dashboard and a watch) on the welcome page and in the sheet: the devices drawn, in that order. 'Lock Screen' is the iPhone Lock Screen: use Apple's term. iPhone, CarPlay and Apple Watch are product names and stay untranslated. No full stop.")
    }

    /// The line under the "Listen everywhere" picture on the welcome page.
    static var welcomeLine: String {
        String(localized: "onboarding.welcome.everywhere", defaultValue: "Your podcasts, everywhere you listen.",
               comment: "Line on the welcome page, under the 'Listen everywhere' picture: YourPods plays on all of the listener's devices. A short sentence with a full stop.")
    }

    /// VoiceOver hint of the other-platforms row: activating it opens the App Store.
    static var platformsHint: String {
        String(localized: "everywhere.platforms.hint", defaultValue: "Opens the App Store",
               comment: "VoiceOver hint of the other-platforms row in the 'Listen everywhere' sheet: activating the row opens YourPods on the App Store. 'App Store' is Apple's product name and stays untranslated. A short phrase, no full stop.")
    }

    // MARK: - Row words

    /// The watch row's line. Off the iPhone it says the watch app works with YourPods on the listener's iPhone.
    private static func watchLine(device: SyncChoiceDevice) -> String {
        switch device {
        case .iPhone:
            return String(localized: "everywhere.watch.iPhone", defaultValue: "Plays on its own, or controls your iPhone.",
                          comment: "Line under the Apple Watch row of the 'Listen everywhere' sheet, on an iPhone: what the watch app does. A full sentence with a full stop. Product names (iPhone, iPad, Mac, Apple Watch, CarPlay, YourPods) stay untranslated.")
        case .iPad, .mac:
            return String(localized: "everywhere.watch.other", defaultValue: "With YourPods on your iPhone: plays on its own, or controls the iPhone.",
                          comment: "Line under the Apple Watch row of the 'Listen everywhere' sheet, on an iPad or a Mac: the watch app works with YourPods on the listener's iPhone. A full sentence with a full stop. Product names (iPhone, iPad, Mac, Apple Watch, CarPlay, YourPods) stay untranslated.")
        }
    }

    /// The CarPlay row's line. Off the iPhone it says CarPlay runs through YourPods on the listener's iPhone.
    private static func carPlayLine(device: SyncChoiceDevice) -> String {
        switch device {
        case .iPhone:
            return String(localized: "everywhere.carPlay.iPhone", defaultValue: "Plug in or connect. Nothing to set up.",
                          comment: "Line under the CarPlay row of the 'Listen everywhere' sheet, on an iPhone: CarPlay works by plugging in or connecting wirelessly, with no setup. A full sentence with a full stop. Product names (iPhone, iPad, Mac, Apple Watch, CarPlay, YourPods) stay untranslated.")
        case .iPad, .mac:
            return String(localized: "everywhere.carPlay.other", defaultValue: "With YourPods on your iPhone. Nothing to set up.",
                          comment: "Line under the CarPlay row of the 'Listen everywhere' sheet, on an iPad or a Mac: CarPlay works through YourPods on the listener's iPhone, with no setup. A full sentence with a full stop. Product names (iPhone, iPad, Mac, Apple Watch, CarPlay, YourPods) stay untranslated.")
        }
    }

    /// The other-platforms row's name: the other devices the app runs on. The Mac joins the iPhone's and iPad's lists only
    /// once it is listed; the Mac's own list ("iPhone and iPad") never names itself.
    private static func platformsName(device: SyncChoiceDevice, macIsOnTheAppStore: Bool) -> String {
        switch device {
        case .iPhone:
            if macIsOnTheAppStore {
                return String(localized: "everywhere.platforms.iPadAndMac", defaultValue: "iPad and Mac",
                              comment: "Name of the other-platforms row of the 'Listen everywhere' sheet, on an iPhone once the Mac app is on the App Store: the other devices the app runs on. iPad and Mac are product names and stay untranslated; only the word 'and' is translated. No full stop.")
            }
            return "iPad"
        case .iPad:
            if macIsOnTheAppStore {
                return String(localized: "everywhere.platforms.iPhoneAndMac", defaultValue: "iPhone and Mac",
                              comment: "Name of the other-platforms row of the 'Listen everywhere' sheet, on an iPad once the Mac app is on the App Store: the other devices the app runs on. iPhone and Mac are product names and stay untranslated; only the word 'and' is translated. No full stop.")
            }
            return "iPhone"
        case .mac:
            return String(localized: "everywhere.platforms.iPhoneAndIPad", defaultValue: "iPhone and iPad",
                          comment: "Name of the other-platforms row of the 'Listen everywhere' sheet, on a Mac: the other devices the app runs on. iPhone and iPad are product names and stay untranslated; only the word 'and' is translated. No full stop.")
        }
    }

    /// The other-platforms row's line.
    private static var platformsLine: String {
        String(localized: "everywhere.platforms.line", defaultValue: "The same app, on the App Store.",
               comment: "Line under the other-platforms row of the 'Listen everywhere' sheet: the same app is on the App Store for the other devices. A full sentence with a full stop.")
    }

    /// The Lock Screen row's name.
    private static var lockScreenName: String {
        String(localized: "everywhere.lock.name", defaultValue: "Lock Screen and widgets",
               comment: "Name of the Lock Screen row of the 'Listen everywhere' sheet: playback controls on the Lock Screen and in widgets. 'Lock Screen' is Apple's name for the screen shown while the device is locked: use Apple's term in this language. No full stop.")
    }

    /// The Lock Screen row's line, or nil on a Mac, which has no such row.
    private static func lockScreenLine(device: SyncChoiceDevice) -> String? {
        switch device {
        case .iPhone:
            return String(localized: "everywhere.lock.iPhone", defaultValue: "Controls on your Lock Screen, in the Dynamic Island and on your Home Screen.",
                          comment: "Line under the Lock Screen row of the 'Listen everywhere' sheet, on an iPhone: where the playback controls appear. 'Lock Screen', 'Dynamic Island' and 'Home Screen' follow Apple's terms in this language; 'Dynamic Island' stays untranslated. A full sentence with a full stop.")
        case .iPad:
            return String(localized: "everywhere.lock.iPad", defaultValue: "Controls on your Lock Screen and Home Screen.",
                          comment: "Line under the Lock Screen row of the 'Listen everywhere' sheet, on an iPad: where the playback controls appear. 'Lock Screen' and 'Home Screen' follow Apple's terms in this language. A full sentence with a full stop.")
        case .mac:
            return nil
        }
    }
}
