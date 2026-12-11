import Foundation

/// When the "Get started" card may promise a listener that opening the Ultra example shares nothing from their library
/// (spec: Getting-Started Checklist, section E). The promise is true only for a listener whose app has no reason to talk to a
/// host of ours, so the rule fails closed: any doubt about the host, the account or the device means no note.
///
/// Pure and unlogged, like `GetStartedSteps`: the card calls it from `body`. The card hands `shows` and `showsUltraLater`
/// `UltraAccountResolver.host(of: settings.activeProfile?.baseUrl)`, `settings.ultraOnlyProfileID != nil` and
/// `settings.hasSignedInFirebaseUser` and `settings.newsFromYourPodsOptIn` (`shows` only), and `shows` the answer of
/// `followsFeedOnOurHost(_:in:)`, which the card reads off the main actor (`GetStartedListeningCheck.swift`).
enum GetStartedIsolationNote {
    /// Whether the Mac-scoped sweep recorded in the spec ("Isolation check — Mac", section E) came back clean, so the Mac wording
    /// of the note may show. `GetStartedIsolationNoteTests` pins this to the record's result line in both directions: change the
    /// constant and the spec together, and only after re-reading the Mac-only paths.
    static let macSweepClean = true

    /// The domain our sync, share and API servers live on. (`asc.is` hosts the support page, which is only ever opened in the
    /// browser.)
    private static let ourDomain = "yourpods.app"

    /// `yourpods.app` or any subdomain, case-insensitive, matched on a label boundary (`notyourpods.app` and
    /// `yourpods.app.evil.com` are not ours). Callers pass `UltraAccountResolver.host(of:)`'s answer. The parse also reads the common
    /// spellings of a stored server address (a leading scheme, user info, a port, a path, trailing dots, stray spaces), but it is a
    /// best-effort reading, not a URL parser, so an address in another shape is not guaranteed to be recognised. A miss would show the
    /// promise to a listener whose app does talk to us.
    static func isOurHost(_ host: String?) -> Bool {
        guard let name = hostName(of: host) else { return false }
        return name == ourDomain || name.hasSuffix("." + ourDomain)
    }

    /// Whether the isolation note shows under the Ultra example row. Every one of these must hold, else the row has no note:
    /// - the audience is `.vault`, or `.ownServer` with a known host that is not ours (the audience and the sync mode come from
    ///   the same profile, so when they disagree nothing is known and there is no note);
    /// - no Ultra-only account is stored on this device;
    /// - no Firebase user is signed in (sharing would sign its request with a lingering session);
    /// - News from YourPods is off (`newsFromYourPodsOptIn`): on, the app downloads What's New and News from yourpods.app on its
    ///   own (`AnnouncementFetchPolicy.mayFetch`), so the promise would be untrue;
    /// - no followed podcast's feed address is on a host of ours, as far as the card's read knows (`followsFeedOnOurHost` false; nil,
    ///   not read yet, hides the note): feed refresh would contact us at launch and in the background with no action by the
    ///   listener. Only the feed address is checked: an enclosure, artwork or chapter host of ours, or a redirect from a feed
    ///   elsewhere to one of ours, is not seen here;
    /// - the device is not a Mac, or the Mac-only code has been swept clean (`macSweepClean`).
    ///
    /// A host of ours hides the note for every audience: a stray one on a Vault profile still means the app may talk to us.
    ///
    /// The rule is pure and says only yes or no. The caller logs why the note is hidden (the `⟦GETSTARTED⟧` marker, once per change
    /// of answer rather than once per render), since this function runs inside `body`.
    static func shows(audience: GetStartedAudience, syncMode: GetStartedSyncMode, activeServerHost: String?,
                      followsFeedOnOurHost: Bool?,
                      ultraOnlyModeStored: Bool, firebaseSignedIn: Bool, newsFromYourPodsOptIn: Bool, device: SyncChoiceDevice,
                      macSweepClean: Bool = macSweepClean) -> Bool {
        guard !ultraOnlyModeStored, !firebaseSignedIn, !newsFromYourPodsOptIn, followsFeedOnOurHost == false else { return false }
        guard device != .mac || macSweepClean else { return false }
        guard !isOurHost(activeServerHost) else { return false }
        switch (audience, syncMode) {
        case (.vault, .vault):
            return true
        case (.ownServer, .ownServer):
            return hostName(of: activeServerHost) != nil
        default:
            return false
        }
    }

    /// Whether the "add Ultra later" line is true for this listener right now, so the card needs no further condition. It is true
    /// only when the listener is on Vault Mode or their own server (not a YourPods account, not Ultra) AND Settings → Sync & Account
    /// still has a plan row that leads to an Ultra card AND adding Ultra there can sit beside the listener's own sync.
    /// The rule is deliberately stricter than the plan row: where an input here is not the exact condition `PlanRowPolicy` or
    /// `UltraChoicePolicy` uses, it is a conservative addition that can hide the line while the row would still show, never the reverse.
    /// Each input names where it comes from, and the policy that makes it matter:
    /// - `planOffersUltra`: `EntitlementStore.channel != .unknown`, the read `ProNudgeRow.offersUltra` makes. `PlanRowPolicy.showsRow`
    ///   keeps the row only while it can offer Ultra, and `UltraPlanCardPolicy.content` draws no Ultra card for an unknown channel.
    /// - `ultraOfferDismissed`: `SettingsManager.ultraOfferDismissed`. `PlanRowPolicy.showsRow` drops the row only when the Pro
    ///   offer is hidden too (`proDismissed && ultraDismissed`); this rule hides the line on the Ultra dismissal alone, a conservative
    ///   addition: the listener said they don't want to hear about Ultra.
    /// - `isPro`: `SubscriptionManager.isPro`. `PlanRowPolicy.showsRow` never shows the plan row to Pro, and a stored Ultra-only
    ///   account's session can make it true beside a Vault or gPodder profile (`applyServerSession`).
    /// - `ultraPriceLoaded`: whether Ultra's price is known, `ultraOfferModel?.displayPrice` or `EntitlementStore.ultraCardPrice()`
    ///   is non-nil (the card reads the latter through `EntitlementStore.launchUltraCardPrice`, asked once per launch).
    ///   `UltraPlanCardPolicy.content` is `.hidden` without a price, so the plan row would lead to no Ultra card.
    /// - `ultraOnlyModeStored`: `settings.ultraOnlyProfileID != nil`. The listener already added Ultra beside their sync.
    /// - `activeServerHost`: `UltraAccountResolver.host(of: settings.activeProfile?.baseUrl)`. Read only for `.ownServer`.
    ///   `UltraAccountResolver.isExcluded` sets `keepAllowed` false (only "move" is on offer) only when the gPodder host is the Ultra
    ///   profile's own host; this rule uses `isOurHost`, which hides the line for any host of ours. That hides it in more cases than
    ///   `isExcluded` would, which is the safe direction: "beside your own sync" is never promised where it may be untrue. A nil
    ///   host is not excluded there, so it does not hide the line.
    ///
    /// Pure and unlogged, like `shows`; the caller logs why the line is hidden.
    static func showsUltraLater(audience: GetStartedAudience, planOffersUltra: Bool, ultraOfferDismissed: Bool,
                                isPro: Bool, ultraPriceLoaded: Bool, ultraOnlyModeStored: Bool, activeServerHost: String?) -> Bool {
        guard planOffersUltra, !ultraOfferDismissed, !isPro, ultraPriceLoaded, !ultraOnlyModeStored else { return false }
        switch audience {
        case .vault:
            return true
        case .ownServer:
            return !isOurHost(activeServerHost)
        case .yourPodsSync, .pro, .ultra:
            return false
        }
    }

    /// The host of a stored server address or bare host: lowercased, without a scheme, user info, port, path, query or fragment,
    /// and without trailing dots; nil when nothing is left.
    private static func hostName(of address: String?) -> String? {
        guard var name = address?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        if let scheme = name.range(of: "://") { name = String(name[scheme.upperBound...]) }
        if let end = name.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) { name = String(name[..<end]) }
        if let at = name.lastIndex(of: "@") { name = String(name[name.index(after: at)...]) }
        if name.hasPrefix("["), let close = name.firstIndex(of: "]") {
            name = String(name[...close])
        } else if let colon = name.firstIndex(of: ":") {
            name = String(name[..<colon])
        }
        while name.hasSuffix(".") { name.removeLast() }
        return name.isEmpty ? nil : name
    }
}
