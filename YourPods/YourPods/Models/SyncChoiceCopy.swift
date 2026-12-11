import Foundation
import os
#if os(iOS)
import UIKit
#endif

/// The three own-server rows of screen 3b. Two profile types carry them: Nextcloud and "Other gPodder
/// server" are `.gpodder`, gpodder.net is `.gpodderNet`. No new `ProfileType`.
enum OwnServerKind: String, CaseIterable, Sendable {
    case nextcloud, gpodderNet, gpodder
}

/// The device the copy names. On the Mac, "iPhone" reads "Mac"; an iPad says iPad.
enum SyncChoiceDevice {
    case iPhone, iPad, mac

    /// The device this process runs on.
    @MainActor static var current: SyncChoiceDevice {
        #if os(macOS)
        .mac
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone
        #endif
    }
}

/// The copy of the sync-choice screens (screens 2, 3a and 3b) and of the Pro rows they share with the Pro
/// sheet. One source: the app shows these, and their English export is what
/// the web's account-types page and sign-up copy from. `SyncChoiceCopyExportTests` keeps the two
/// equal and every entry translated.
///
/// Stable keys with English defaults. YourPods Sync syncs "subscriptions and listen positions", and the Sync tier is
/// never called a free account.
enum SyncChoiceCopy {
    private static let logger = Logger(subsystem: "com.yourpods", category: "sync-setup")

    // MARK: - Screen 2: where should your podcasts live?

    static let chooseTitle = LocalizedStringResource("syncChoice.choose.title",
        defaultValue: "Where should your podcasts live?",
        comment: "Title of the setup screen where the listener picks where their podcast library is kept: on this device, with YourPods' sync service, or on their own server.")
    static let chooseSubtitleIPhone = LocalizedStringResource("syncChoice.choose.subtitle.iPhone",
        defaultValue: "You can switch at any time in Settings. Nothing on this iPhone is lost.",
        comment: "Under the title 'Where should your podcasts live?' on an iPhone. Reassures that the choice can be changed later in the app's Settings without losing anything stored on the phone. 'Settings' is the app's Settings screen.")
    static let chooseSubtitleIPad = LocalizedStringResource("syncChoice.choose.subtitle.iPad",
        defaultValue: "You can switch at any time in Settings. Nothing on this iPad is lost.",
        comment: "Under the title 'Where should your podcasts live?' on an iPad. Reassures that the choice can be changed later in the app's Settings without losing anything stored on the iPad. 'Settings' is the app's Settings screen.")
    static let chooseSubtitleMac = LocalizedStringResource("syncChoice.choose.subtitle.mac",
        defaultValue: "You can switch at any time in Settings. Nothing on this Mac is lost.",
        comment: "Under the title 'Where should your podcasts live?' on a Mac. Reassures that the choice can be changed later in the app's Settings without losing anything stored on the Mac. 'Settings' is the app's Settings window.")
    /// The subtitle for the device this process runs on.
    @MainActor static var chooseSubtitle: LocalizedStringResource {
        switch SyncChoiceDevice.current {
        case .iPhone: chooseSubtitleIPhone
        case .iPad: chooseSubtitleIPad
        case .mac: chooseSubtitleMac
        }
    }

    static let localTitleIPhone = LocalizedStringResource("syncChoice.local.title.iPhone",
        defaultValue: "Keep it on this iPhone",
        comment: "Choice button on an iPhone: keep the podcast library only on this phone, with no account and no syncing.")
    static let localTitleIPad = LocalizedStringResource("syncChoice.local.title.iPad",
        defaultValue: "Keep it on this iPad",
        comment: "Choice button on an iPad: keep the podcast library only on this iPad, with no account and no syncing.")
    static let localTitleMac = LocalizedStringResource("syncChoice.local.title.mac",
        defaultValue: "Keep it on this Mac",
        comment: "Choice button on a Mac: keep the podcast library only on this Mac, with no account and no syncing.")
    /// The 'keep it on this device' title for the device this process runs on.
    @MainActor static var localTitle: LocalizedStringResource {
        switch SyncChoiceDevice.current {
        case .iPhone: localTitleIPhone
        case .iPad: localTitleIPad
        case .mac: localTitleMac
        }
    }
    static let localLine = LocalizedStringResource("syncChoice.local.line",
        defaultValue: "Vault Mode: everything stays on this device. No account.",
        comment: "Explanation under 'Keep it on this iPhone/iPad/Mac'. 'Vault Mode' is the name of the local, no-account profile: use the same translation as the 'Vault Mode' string.")
    static let localTag = LocalizedStringResource("syncChoice.local.tag",
        defaultValue: "Free",
        comment: "Small tag on the 'keep it on this device' choice: this option costs nothing. A price tier word, not 'unrestricted'.")

    static let syncTitle = LocalizedStringResource("syncChoice.sync.title",
        defaultValue: "Sync to other devices",
        comment: "Choice button on the first setup screen: sync the podcast library to the listener's other devices. The next screen asks which sync service.")
    static let syncLine = LocalizedStringResource("syncChoice.sync.line",
        defaultValue: "YourPods, Nextcloud, gpodder.net or any gPodder server.",
        comment: "Explanation under 'Sync to other devices': the sync services the listener can choose next. YourPods, Nextcloud, gpodder.net and gPodder are product names and are never translated.")

    // MARK: Screen 2b

    static let chooseSyncTitle = LocalizedStringResource("syncChoice.chooseSync.title",
        defaultValue: "How do you want to sync?",
        comment: "Title of the setup screen, after 'Sync to other devices', where the listener picks YourPods' sync service or their own server.")
    static let chooseSyncSubtitle = LocalizedStringResource("syncChoice.chooseSync.subtitle",
        defaultValue: "You can switch at any time in Settings.",
        comment: "Under 'How do you want to sync?'. Reassures that the choice can be changed later in the app's Settings.")

    static let yourPodsTitle = LocalizedStringResource("syncChoice.yourpods.title",
        defaultValue: "Sync with YourPods",
        comment: "Choice button: sync the library through YourPods' own sync service. 'YourPods' is the product name and is never translated.")
    static let yourPodsLine = LocalizedStringResource("syncChoice.yourpods.line",
        defaultValue: "Our private sync service, on all your devices.",
        comment: "Explanation under 'Sync with YourPods'.")
    static let ownServerTitle = LocalizedStringResource("syncChoice.ownServer.title",
        defaultValue: "Sync with my own server",
        comment: "Choice button: sync with a server the listener runs or chooses (Nextcloud, gpodder.net or another gPodder server).")
    static let ownServerLine = LocalizedStringResource("syncChoice.ownServer.line",
        defaultValue: "Nextcloud, gpodder.net or any gPodder server.",
        comment: "Explanation under 'Sync with my own server'. Nextcloud, gpodder.net and gPodder are product names and are never translated.")
    static let syncUnlockTag = LocalizedStringResource("syncChoice.tag.syncUnlock",
        defaultValue: "One-time Sync Unlock",
        comment: "Small tag on the two sync choices: syncing needs the Sync Unlock, a one-time in-app purchase (not a subscription). Translate the purchase's name with the glossary form the app already uses for it everywhere else (de Sync-Freischaltung, es desbloqueo de sincronización, fr déblocage de la synchronisation, it sblocco della sincronizzazione, nl syncontgrendeling). Keep the tag short; it sits on a button.")
    static let alreadyAdded = LocalizedStringResource("syncChoice.alreadyAdded",
        defaultValue: "Already added",
        comment: "Tag on the 'Sync with YourPods' choice in Add Account when a YourPods account is already on this device.")

    /// Footer under the setup choices, with the store's price.
    static func unlockWithPrice(price: String) -> LocalizedStringResource {
        LocalizedStringResource("syncChoice.unlock.withPrice",
            defaultValue: "Syncing between devices is a one-time purchase of \(price). No subscription.",
            comment: "Footer under the setup choices. Argument 1 is the App Store's already-localized price, e.g. '$X.XX'.")
    }
    static let unlockWithoutPrice = LocalizedStringResource("syncChoice.unlock.withoutPrice",
        defaultValue: "Syncing between devices is a one-time purchase.",
        comment: "Footer under the setup choices when the App Store price could not be loaded.")
    static let unlockIncluded = LocalizedStringResource("syncChoice.unlock.included",
        defaultValue: "Sync is included with your purchase.",
        comment: "Footer under the setup choices when this listener already has sync (they bought the app before, bought the Sync Unlock, or have Pro).")

    // MARK: - Screen 3a: YourPods

    static let yourPodsCardTitle = LocalizedStringResource("syncChoice.yourpods.cardTitle",
        defaultValue: "YourPods Sync",
        comment: "Title of the screen that explains YourPods' sync service and its two tiers. Product name; keep 'YourPods' untranslated and translate 'Sync' only if the app's other screens do.")
    static let yourPodsCardLine = LocalizedStringResource("syncChoice.yourpods.cardLine",
        defaultValue: "One account, every device. Just an email and password. No analytics, no tracking.",
        comment: "Line under 'YourPods Sync'.")
    static let yourPodsSignIn = LocalizedStringResource("syncChoice.yourpods.signIn",
        defaultValue: "Already have an account? Sign in",
        comment: "Link at the bottom of the YourPods Sync screen for someone who already has a YourPods account.")
    static let yourPodsNeedsUnlockOrPro = LocalizedStringResource("syncChoice.yourpods.needsUnlockOrPro",
        defaultValue: "This account needs the Sync Unlock or Pro to sync. Choose one to continue.",
        comment: "Note on the YourPods Sync screen after signing in to an account that has neither the Sync Unlock nor Pro yet. Translate the purchase's name with the glossary form the app already uses for it everywhere else (de Sync-Freischaltung, es desbloqueo de sincronización, fr déblocage de la synchronisation, it sblocco della sincronizzazione, nl syncontgrendeling).")

    static let syncTierName = LocalizedStringResource("syncChoice.tier.sync.name",
        defaultValue: "Sync",
        comment: "Name of the first YourPods tier, which comes with the one-time Sync Unlock. A product tier name.")
    /// The Sync tier's price line: a single payment.
    static func syncTierPriceOnce(price: String) -> LocalizedStringResource {
        LocalizedStringResource("syncChoice.tier.sync.priceOnce",
            defaultValue: "\(price) once",
            comment: "Price of the Sync tier: a single payment. Argument 1 is the App Store's already-localized price, e.g. '$X.XX'.")
    }
    static let syncTierPriceUnknown = LocalizedStringResource("syncChoice.tier.sync.priceUnknown",
        defaultValue: "One-time purchase",
        comment: "Price line of the Sync tier when the App Store price could not be loaded.")
    static let syncTierIncluded = LocalizedStringResource("syncChoice.tier.sync.included",
        defaultValue: "Included with your purchase",
        comment: "Price line of the Sync tier when this listener already has sync.")
    static let syncTierBody = LocalizedStringResource("syncChoice.tier.sync.body",
        defaultValue: "A YourPods account syncs your subscriptions and listen positions. It's included with the one-time Sync Unlock: no yearly fee, no subscription.",
        comment: "Description of the Sync tier. Must not suggest the account is free of charge: it comes with the one-time Sync Unlock purchase. Translate the purchase's name with the glossary form the app already uses for it everywhere else (de Sync-Freischaltung, es desbloqueo de sincronización, fr déblocage de la synchronisation, it sblocco della sincronizzazione, nl syncontgrendeling).")
    static let syncTierButton = LocalizedStringResource("syncChoice.tier.sync.button",
        defaultValue: "Start with Sync",
        comment: "Button on the Sync tier: buy the Sync Unlock if needed, then create the YourPods account.")

    static let proTierName = LocalizedStringResource("syncChoice.tier.pro.name",
        defaultValue: "Pro",
        comment: "Name of the paid YourPods tier. 'Pro' is the product name and is on the do-not-translate list.")
    /// Pro's price line: a yearly subscription.
    static func proPricePerYear(price: String) -> LocalizedStringResource {
        LocalizedStringResource("syncChoice.tier.pro.pricePerYear",
            defaultValue: "\(price)/year",
            comment: "Price of Pro, a yearly subscription. Argument 1 is the App Store's already-localized price, e.g. '$X.XX'. Some languages write 'per year' instead of a slash.")
    }
    /// Pro's price line when the store offers a free trial first.
    static func proTrialThenPrice(trial: String, price: String) -> LocalizedStringResource {
        LocalizedStringResource("syncChoice.tier.pro.trialThenPrice",
            defaultValue: "\(trial) free, then \(price)/year",
            comment: "Pro's free trial and the price after it. Argument 1 is the trial length already written out by the system, e.g. '7 days'; argument 2 the App Store's already-localized price.")
    }
    static let proTierPriceUnknown = LocalizedStringResource("syncChoice.tier.pro.priceUnknown",
        defaultValue: "Yearly subscription",
        comment: "Price line of Pro when the App Store price could not be loaded.")
    static let proEarlyAdopter = LocalizedStringResource("syncChoice.tier.pro.earlyAdopter",
        defaultValue: "Early-adopter price, kept for as long as your subscription runs.",
        comment: "Shown under Pro's price until the end of 2026: this lower price stays for as long as the subscription continues.")
    static let proHeadline = LocalizedStringResource("syncChoice.tier.pro.headline",
        defaultValue: "Enhanced syncing and playing on the web, no ads ever.",
        comment: "Pro's headline. 'no ads ever' means the app itself never shows ads; it does not claim to remove ads inside podcast episodes.")
    static let proBody = LocalizedStringResource("syncChoice.tier.pro.body",
        defaultValue: "A yearly subscription with more features, and the Sync Unlock included.",
        comment: "Pro's description: a yearly subscription that also includes the Sync Unlock. Translate the purchase's name with the glossary form the app already uses for it everywhere else (de Sync-Freischaltung, es desbloqueo de sincronización, fr déblocage de la synchronisation, it sblocco della sincronizzazione, nl syncontgrendeling).")
    static let proTryFree = LocalizedStringResource("syncChoice.tier.pro.tryFree",
        defaultValue: "Try It Free",
        comment: "Button that starts Pro's free trial. Shown only when the App Store offers this listener a free trial.")
    static let proSubscribe = LocalizedStringResource("syncChoice.tier.pro.subscribe",
        defaultValue: "Subscribe",
        comment: "Button that starts the paid Pro subscription. This is BUYING A SUBSCRIPTION, not subscribing to a podcast.")

    /// One Pro feature row. The card shows the `onCard` rows; the Pro sheet shows all of them.
    struct ProFeature: Identifiable, Sendable {
        let id: String
        let symbol: String
        let title: LocalizedStringResource
        let line: LocalizedStringResource
        let onCard: Bool
    }

    /// Pro's features. Subscription and position sync are left out: every unlocked listener has them.
    /// Basic stats belong to the Sync tier; the stats row describes the enhanced ones. Each line was checked
    /// against the server's feature list and its routes: podcast groups are left
    /// out because group membership does not sync from iOS yet, favorites sync is Pro, notes are free to
    /// write and Pro to sync, the bridge is Nextcloud gPodder Sync only, and the media proxy is the web's, 25 a month.
    static let proFeatures: [ProFeature] = [
        ProFeature(id: "queue", symbol: "list.bullet.rectangle",
            title: LocalizedStringResource("syncChoice.pro.feature.queue.title", defaultValue: "Queue and settings sync",
                comment: "Pro feature: the Up Next queue, favorites and app settings sync between devices."),
            line: LocalizedStringResource("syncChoice.pro.feature.queue.line", defaultValue: "Up Next, favorites and settings on every device.",
                comment: "Line under the Pro feature 'Queue and settings sync'. 'Up Next' is the app's name for the queue; use the same term the app uses."),
            onCard: true),
        ProFeature(id: "web", symbol: "globe",
            title: LocalizedStringResource("syncChoice.pro.feature.web.title", defaultValue: "Web player — listen on any device",
                comment: "Pro feature: play podcasts in a web browser, so the listener can listen on any device that has one. The Pro card shows this title on its own."),
            line: LocalizedStringResource("syncChoice.pro.feature.web.line", defaultValue: "Listen in any browser.",
                comment: "Line under the Pro feature 'Web player'."),
            onCard: true),
        ProFeature(id: "stats", symbol: "chart.bar",
            title: LocalizedStringResource("syncChoice.pro.feature.stats.title", defaultValue: "Enhanced listening stats",
                comment: "Pro feature: detailed listening statistics. Basic stats come with every YourPods account; these are the extra ones."),
            line: LocalizedStringResource("syncChoice.pro.feature.stats.line", defaultValue: "Top podcasts, daily trends and more.",
                comment: "Line under the Pro feature 'Listening stats'."),
            onCard: true),
        ProFeature(id: "notes", symbol: "note.text",
            title: LocalizedStringResource("syncChoice.pro.feature.notes.title", defaultValue: "Notes sync",
                comment: "Pro feature: notes on episodes sync between devices and the web. Writing notes is free for everyone; only syncing them is Pro."),
            line: LocalizedStringResource("syncChoice.pro.feature.notes.line", defaultValue: "Your notes on every device and on the web.",
                comment: "Line under the Pro feature 'Notes sync'."),
            onCard: false),
        ProFeature(id: "bridge", symbol: "arrow.left.arrow.right",
            title: LocalizedStringResource("syncChoice.pro.feature.bridge.title", defaultValue: "gPodder bridge",
                comment: "Pro feature: keeps a Nextcloud gPodder Sync server in step with the YourPods account. 'gPodder' is a product name."),
            line: LocalizedStringResource("syncChoice.pro.feature.bridge.line", defaultValue: "Connect your Nextcloud gPodder Sync server to your YourPods account.",
                comment: "Line under the Pro feature 'gPodder bridge'. 'Nextcloud gPodder Sync' is a product name and is never translated."),
            onCard: false),
        ProFeature(id: "proxy", symbol: "shield.lefthalf.filled",
            title: LocalizedStringResource("syncChoice.pro.feature.proxy.title", defaultValue: "Media proxy",
                comment: "Pro feature on the web player: optionally stream episodes through YourPods' server."),
            line: LocalizedStringResource("syncChoice.pro.feature.proxy.line", defaultValue: "On the web, listen without sharing your IP address with podcast hosts. 25 episodes a month.",
                comment: "Line under the Pro feature 'Media proxy': a privacy feature of the web player, off unless the listener turns it on, limited to 25 episodes a month. Never describe it as blocking or removing ads."),
            onCard: false),
        ProFeature(id: "syncForGood", symbol: "checkmark.seal",
            title: LocalizedStringResource("syncChoice.pro.feature.syncForGood.title", defaultValue: "Keep sync after you've paid",
                comment: "Pro feature: once the first Pro payment has gone through, syncing stays unlocked for good, even if the subscription ends. A free trial, or a first charge that is refunded, does not count. The Pro sheet shows it with the line below; keep 'after you have paid' in every language."),
            line: LocalizedStringResource("syncChoice.pro.feature.syncForGood.line", defaultValue: "Once your first Pro payment goes through, sync stays unlocked even if you cancel.",
                comment: "Line under 'Keep sync after you've paid'. 'first Pro payment goes through' matters: a free trial that ends without a charge, or a refunded first charge, does not unlock sync. 'cancel' means cancelling the subscription."),
            // Off the Pro card; the Pro sheet still lists it.
            onCard: false),
        ProFeature(id: "support", symbol: "heart",
            title: LocalizedStringResource("syncChoice.pro.feature.support.title", defaultValue: "Support YourPods",
                comment: "Pro row: subscribing funds the app's development."),
            line: LocalizedStringResource("syncChoice.pro.feature.support.line", defaultValue: "Built independently and funded by listeners. No ads, no tracking.",
                comment: "Line under 'Support YourPods'. 'No ads' means the app shows none; it does not claim to remove ads inside episodes."),
            onCard: false),
    ]

    // MARK: - Screen 3b: your own server

    static let ownServerScreenTitle = LocalizedStringResource("syncChoice.ownServer.screenTitle",
        defaultValue: "Sync with your own server",
        comment: "Title of the screen listing the server types the listener can sync with.")
    static let ownServerScreenLine = LocalizedStringResource("syncChoice.ownServer.screenLine",
        defaultValue: "Your library stays on a server you choose.",
        comment: "Line under 'Sync with your own server'.")

    /// The row title of one own-server type.
    static func serverTitle(_ kind: OwnServerKind) -> LocalizedStringResource {
        switch kind {
        case .nextcloud:
            LocalizedStringResource("syncChoice.server.nextcloud.title", defaultValue: "Nextcloud",
                comment: "Server type row. Product name; never translated.")
        case .gpodderNet:
            LocalizedStringResource("syncChoice.server.gpodderNet.title", defaultValue: "gpodder.net",
                comment: "Server type row: the public gpodder.net service. A web address; never translated.")
        case .gpodder:
            LocalizedStringResource("syncChoice.server.gpodder.title", defaultValue: "Other gPodder server",
                comment: "Server type row: any other server that speaks the gPodder sync protocol. 'gPodder' is a product name.")
        }
    }

    /// The line under one own-server row.
    static func serverLine(_ kind: OwnServerKind) -> LocalizedStringResource {
        switch kind {
        case .nextcloud:
            LocalizedStringResource("syncChoice.server.nextcloud.line",
                defaultValue: "Sign in with Nextcloud. Needs the gPodder Sync app on your server.",
                comment: "Line under the Nextcloud row. 'gPodder Sync' is the name of a Nextcloud app; never translated.")
        case .gpodderNet:
            LocalizedStringResource("syncChoice.server.gpodderNet.line",
                defaultValue: "Free community service. Its own privacy policy applies.",
                comment: "Line under the gpodder.net row: a free service run by its community, not by YourPods.")
        case .gpodder:
            LocalizedStringResource("syncChoice.server.gpodder.line",
                defaultValue: "Any gPodder-compatible server: address, username, password.",
                comment: "Line under the 'Other gPodder server' row: what the listener will be asked for.")
        }
    }

    /// The SF Symbol of one own-server row. A symbol name, never localized.
    static func serverSymbol(_ kind: OwnServerKind) -> String {
        switch kind {
        case .nextcloud: "cloud"
        case .gpodderNet: "globe"
        case .gpodder: "server.rack"
        }
    }

    // MARK: - Label selection (pure, so the rules are unit-tested)

    /// The footer under the three choices.
    /// The footer under the setup choices. It names no price: the app sells in every storefront, so the line says only
    /// that the purchase is one-time.
    static func unlockFooter(unlocked: Bool) -> LocalizedStringResource {
        unlocked ? unlockIncluded : unlockWithoutPrice
    }

    static func unlockLine(price: String?, unlocked: Bool) -> LocalizedStringResource {
        if unlocked { return unlockIncluded }
        guard let price else {
            logger.debug("⟦setup⟧ no Sync Unlock price from StoreKit: footer without a price")
            return unlockWithoutPrice
        }
        return unlockWithPrice(price: price)
    }

    /// The Sync tier's price line.
    static func syncTierPrice(price: String?, unlocked: Bool) -> LocalizedStringResource {
        if unlocked { return syncTierIncluded }
        guard let price else {
            logger.debug("⟦setup⟧ no Sync Unlock price from StoreKit: Sync tier line without a price")
            return syncTierPriceUnknown
        }
        return syncTierPriceOnce(price: price)
    }

    /// Pro's price line, with the trial first when the store offers one.
    static func proTierPrice(price: String?, trial: ProductIntroOffer?) -> LocalizedStringResource {
        proTierPrice(price: price, trialLength: trial?.localizedDuration)
    }

    /// Pro's price line for a trial whose length is already written out. A trial that cannot be written out (the
    /// formatter gave "") is no trial line.
    static func proTierPrice(price: String?, trialLength: String?) -> LocalizedStringResource {
        guard let price else {
            logger.debug("⟦setup⟧ no Pro price from StoreKit: price line without a price")
            return proTierPriceUnknown
        }
        if let trialLength = usableTrialLength(trialLength) {
            return proTrialThenPrice(trial: trialLength, price: price)
        }
        return proPricePerYear(price: price)
    }

    /// "Try It Free" only with a price and an eligible free trial; otherwise "Subscribe".
    static func proButton(price: String?, trial: ProductIntroOffer?) -> LocalizedStringResource {
        proButton(price: price, trialLength: trial?.localizedDuration)
    }

    /// The Pro button for a trial whose length is already written out.
    static func proButton(price: String?, trialLength: String?) -> LocalizedStringResource {
        price != nil && usableTrialLength(trialLength) != nil ? proTryFree : proSubscribe
    }

    /// The trial length to show, or nil when there is none or `ProductIntroOffer.localizedDuration` came back empty.
    private static func usableTrialLength(_ length: String?) -> String? {
        guard let length else { return nil }
        guard !length.isEmpty else {
            logger.debug("⟦setup⟧ the trial length could not be written out: no trial line")
            return nil
        }
        return length
    }
}
