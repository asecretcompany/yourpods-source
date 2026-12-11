import SwiftUI
import os
import SwiftData

/// The "Get started" checklist card at the top of Home (spec: Getting-Started Checklist, section C). It draws nothing unless the
/// device-local record is active, so `HomeView` places it unconditionally and reads none of its state: the card is its own tracked
/// scope, and the facts it reads (the record, whether any show is followed, the Ultra lists for an Ultra listener) re-evaluate this
/// card alone. It reads no listening state from the player at all.
///
/// The steps come from `GetStartedSteps.plan`. A row's circle is a button that ticks the step by hand and takes the tick back; a step
/// the facts already finish is one element read as "title, done", and its circle is a plain image. Only the next step, and a
/// not-done optional one, show their body and buttons.
///
/// The import sheet is attached to the whole body, outside every condition, because its navigation runs from the sheet's
/// `onDismiss` through state held by the presenting modifier. The "Listen everywhere" sheet sits beside it for the same reason:
/// See How ticks the very step whose row holds the button, so that row redraws as the sheet opens.
///
/// Home can be drawn in the hidden-destination sheet, so every move goes through `goClosingModal(to:)`, as
/// `UltraHomeAllowanceSection` does: a visible tab is selected and that sheet closes, instead of the tab changing behind it. The Ultra
/// example's episode and podcast page go the same way (`applyClosingModal`, `navigateToLibraryClosingModal`).
///
/// The Ultra example: in the app only when the showcase podcast is followed (Ultra results draw only on library episodes);
/// otherwise a public web page opened with the system `openURL` and nothing else, so the app itself asks no server of ours. For Vault
/// and own-server listeners the row adds the isolation note and the "add Ultra later" line when each is true
/// (`GetStartedIsolationNote`); why either is hidden is logged when the reason changes, never from `body`.
struct GetStartedCard: View {
    @Environment(SettingsManager.self) private var settings
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(NavigationState.self) private var navigationState
    @Environment(SubscriptionManager.self) private var subscriptionManager: SubscriptionManager?
    /// Optional: read only for the "add Ultra later" line (whether the plan screen can offer Ultra, and Ultra's StoreKit price).
    @Environment(EntitlementStore.self) private var entitlements: EntitlementStore?
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.openURL) private var openURL

    @State private var showImport = false
    /// Whether a followed podcast's feed is on a host of ours, for the isolation note: read off the main actor whenever the followed
    /// podcasts change (`loadFollowsFeedOnOurHost`); nil until that read has answered, which hides the note.
    @State private var followsFeedOnOurHost: Bool?
    @Environment(\.modelContext) private var modelContext
    @State private var showEverywhere = false
    /// The in-app example's tap in flight: one at a time, dropped when the card leaves the screen.
    @State private var exampleOpening = GetStartedExampleOpening()
    /// The circle's column, growing with the text size so a large glyph never overlaps the title.
    @ScaledMetric(relativeTo: .title2) private var tickWidth: CGFloat = 32
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private static let logger = Logger(subsystem: "com.yourpods", category: "getStarted")

    var body: some View {
        cardIfActive
            .importSourceSheet(isPresented: $showImport)
            .sheet(isPresented: $showEverywhere) {
                // Plain values: on the Mac the sheet is a window that inherits no environment object.
                EverywhereSheet(device: SyncChoiceDevice.current, syncMode: everywhereSyncMode,
                                macIsOnTheAppStore: GetStartedLinks.macIsOnTheAppStore)
            }
    }

    /// The sync mode the sheet's closing line speaks to, read when the sheet opens.
    private var everywhereSyncMode: GetStartedSyncMode {
        Self.syncMode(of: settings.activeProfile)
    }

    /// Where the listener's place lives for `profile`: the card's play step and the sheet's closing line both read it.
    private static func syncMode(of profile: ServerProfile?) -> GetStartedSyncMode {
        GetStartedSyncMode.resolve(profileType: profile?.profileType, isLocal: profile?.isLocal ?? false)
    }

    @ViewBuilder private var cardIfActive: some View {
        let record = settings.getStarted
        if record.status == .active {
            card(currentChecklist(record))
        }
    }

    // MARK: - Card

    private func card(_ checklist: Checklist) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if checklist.plan.isComplete {
                allSetLine
                // The optional Ultra row stays under "You're set" (its link is always visible), with its note where the note applies.
                ForEach(GetStartedSteps.rows(in: checklist.plan), id: \.id) { step in
                    row(step, checklist: checklist)
                }
            } else {
                header(checklist.plan)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(GetStartedSteps.rows(in: checklist.plan), id: \.id) { step in
                        row(step, checklist: checklist)
                    }
                }
                footer
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .yourPodsGlass(role: .card, cornerRadius: 12)
        .padding(.horizontal)
        // The listener moved on: an example read still in flight must not close a sheet or open an episode later.
        .onDisappear { exampleOpening.cancel() }
    }

    /// Title and "1 of 3" on one line, stacked when they don't fit (large text, long translations), then the bar. VoiceOver reads the
    /// count once, as the bar's value.
    private func header(_ plan: GetStartedPlan) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    heading
                    Spacer(minLength: 12)
                    count(plan)
                }
                VStack(alignment: .leading, spacing: 2) {
                    heading
                    count(plan)
                }
            }
            // No label: the header above already says the title, so the bar speaks only its value.
            ProgressView(value: Double(plan.doneCount), total: Double(plan.totalCount))
                .accessibilityValue(GetStartedCopy.progressValue(done: plan.doneCount, total: plan.totalCount))
        }
    }

    private var heading: some View {
        Text(GetStartedCopy.cardTitle)
            .font(.title3.bold())
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    private func count(_ plan: GetStartedPlan) -> some View {
        Text(GetStartedCopy.progress(done: plan.doneCount, total: plan.totalCount))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .accessibilityHidden(true)
    }

    /// Every counted step is done: one line and Hide, with the optional row (if the audience has one) under it.
    private var allSetLine: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                allSetLabel
                Spacer(minLength: 12)
                hideButton
            }
            VStack(alignment: .leading, spacing: 8) {
                allSetLabel
                hideButton
            }
        }
    }

    private var allSetLabel: some View {
        Label {
            Text(GetStartedCopy.allSet)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.tint)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    /// Hide, and where the card comes back from.
    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                hideButton
                Spacer(minLength: 12)
                reopenHint
            }
            VStack(alignment: .leading, spacing: 4) {
                hideButton
                reopenHint
            }
        }
        .padding(.top, 4)
    }

    private var hideButton: some View {
        Button(GetStartedCopy.hide) { hide() }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.borderless)
    }

    private var reopenHint: some View {
        Text(GetStartedCopy.reopenHint)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Rows

    /// The circle's tap target is at least 44 by 44 points; rows are at least that tall, with the title centred on the circle.
    private static let minimumTarget: CGFloat = 44

    private var rowHeight: CGFloat { max(Self.minimumTarget, tickWidth) }
    /// The circle's column: the glyph at its leading edge, the rest of the 44 points (or more) tappable space before the title.
    private var tickColumn: CGFloat { max(Self.minimumTarget, tickWidth + 6) }

    @ViewBuilder
    private func row(_ step: GetStartedStep, checklist: Checklist) -> some View {
        let title = GetStartedCopy.title(step.id, isOptional: step.isOptional)
        if step.isDoneByFact {
            HStack(alignment: .top, spacing: 0) {
                tickImage(step)
                rowTitle(title, isDone: true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(GetStartedCopy.rowDone(title))
        } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 0) {
                    // Two arms rather than a ternary, so each label is a catalog string the localization guard can see.
                    if step.isDone {
                        Button { toggleHandTick(step.id) } label: { tickImage(step) }
                            .buttonStyle(.plain)
                            .accessibilityLabel(GetStartedCopy.markNotDone(title))
                            .macTooltip(GetStartedCopy.markNotDone(title))
                    } else {
                        Button { toggleHandTick(step.id) } label: { tickImage(step) }
                            .buttonStyle(.plain)
                            .accessibilityLabel(GetStartedCopy.markDone(title))
                            .macTooltip(GetStartedCopy.markDone(title))
                    }
                    // The circle's label already says the title.
                    rowTitle(title, isDone: step.isDone)
                        .accessibilityHidden(true)
                }
                if GetStartedSteps.showsDetail(step, next: checklist.plan.next) {
                    // Under the title; at accessibility sizes the full width of the card, where the circle's column would
                    // leave a few words a line.
                    detail(step, checklist: checklist)
                        .padding(.leading, dynamicTypeSize.isAccessibilitySize ? 0 : tickColumn)
                        .padding(.bottom, 12)
                }
            }
        }
    }

    /// A filled tick when done; an empty circle, or a diamond for an optional step, when not.
    private func tickImage(_ step: GetStartedStep) -> some View {
        Image(systemName: step.isDone ? "checkmark.circle.fill" : (step.isOptional ? "diamond" : "circle"))
            .font(.title2)
            .foregroundStyle(step.isDone ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .frame(width: tickColumn, height: rowHeight, alignment: .leading)
            .contentShape(Rectangle())
    }

    private func rowTitle(_ title: String, isDone: Bool) -> some View {
        Text(title)
            .font(.body.weight(isDone ? .regular : .medium))
            .foregroundStyle(isDone ? .secondary : .primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
    }

    /// The body sits close under the title (which is centred in its 44-point row), then the buttons: side by side when they fit,
    /// stacked when they don't.
    private func detail(_ step: GetStartedStep, checklist: Checklist) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if step.id == .ultraExample {
                exampleWords(step, checklist: checklist)
            } else if let text = bodyText(step, syncMode: checklist.syncMode) {
                bodyLine(text)
            }
            let actions = GetStartedSteps.actions(for: step)
            if step.isOptional {
                // A bonus step: a quiet link, so only the next step has a filled button.
                ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                    Button { perform(action) } label: {
                        HStack(spacing: 4) {
                            Text(GetStartedCopy.actionTitle(action))
                            Image(systemName: "chevron.forward")
                                .font(.caption.weight(.semibold))
                                .accessibilityHidden(true)
                        }
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(GetStartedCopy.actionAccessibilityLabel(action))
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actionButtons(actions) }
                    VStack(alignment: .leading, spacing: 8) { actionButtons(actions) }
                }
            }
        }
    }

    /// The first action is the step's main one.
    @ViewBuilder
    private func actionButtons(_ actions: [GetStartedAction]) -> some View {
        ForEach(Array(actions.enumerated()), id: \.offset) { index, action in
            if index == 0 {
                Button { perform(action) } label: {
                    HStack(spacing: 6) {
                        if isBusy(action) {
                            ProgressView()
                                .accessibilityHidden(true)
                        }
                        Text(GetStartedCopy.actionTitle(action))
                    }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(GetStartedCopy.actionAccessibilityLabel(action))
                // The in-app example reads before it opens: the button waits, and VoiceOver hears that it is loading.
                .disabled(isBusy(action))
                .accessibilityValue(isBusy(action) ? "Loading" : "")
            } else {
                // `.bordered` alone is a near-white fill on the light glass card: an accent tint and a hairline make it read as a
                // button in both themes.
                Button(GetStartedCopy.actionTitle(action)) { perform(action) }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .tint(.accentColor)
                    .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1))
                    .accessibilityLabel(GetStartedCopy.actionAccessibilityLabel(action))
            }
        }
    }

    /// Whether `action` is the in-app example and a tap on it is still reading.
    private func isBusy(_ action: GetStartedAction) -> Bool {
        action == .seeExampleInApp && exampleOpening.isOpening
    }

    private func bodyLine(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The small print under the Ultra example's body.
    private func smallPrint(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The step's body. The Ultra example's is drawn by `exampleWords`.
    private func bodyText(_ step: GetStartedStep, syncMode: GetStartedSyncMode) -> String? {
        let device = SyncChoiceDevice.current
        switch step.id {
        case .addShows: return GetStartedCopy.addShowsBody
        case .play: return GetStartedCopy.playBody(syncMode: syncMode, device: device)
        case .everywhere: return GetStartedCopy.everywhereBody(device: device, macIsOnTheAppStore: GetStartedLinks.macIsOnTheAppStore)
        case .ultraOwn: return GetStartedCopy.ultraOwnBody
        case .ultraExample: return nil
        }
    }

    /// The Ultra example's words, read by VoiceOver as one description of the row: in the app, what the example shows for the
    /// showcase podcast; on the web, what the page shows, then the isolation note or (when it isn't true) the line that says the
    /// button opens the browser, then the "add Ultra later" line when it is true. The browser line is not read: the button's own
    /// name says it. Why the note or the later line is hidden is logged when the reason changes, and Ultra's price is asked here,
    /// only while the later line waits on nothing else.
    private func exampleWords(_ step: GetStartedStep, checklist: Checklist) -> some View {
        let example = checklist.example
        return VStack(alignment: .leading, spacing: 6) {
            if step.exampleRoute == .inApp {
                bodyLine(GetStartedCopy.ultraExampleBody(audience: checklist.audience, showTitle: example.showTitle))
            } else {
                bodyLine(GetStartedCopy.ultraExampleWebBody)
                if example.showsNote {
                    smallPrint(GetStartedCopy.isolationNote(device: SyncChoiceDevice.current))
                } else {
                    smallPrint(GetStartedCopy.ultraExampleOpensInBrowser).accessibilityHidden(true)
                }
                if example.showsLater, let later = GetStartedCopy.ultraLater(syncMode: checklist.syncMode) {
                    smallPrint(later)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .onChange(of: example.noteHiddenBecause, initial: true) { _, why in
            guard let why else { return }
            Self.logger.info("⟦GETSTARTED⟧ isolation note hidden: \(why, privacy: .public)")
        }
        .onChange(of: example.laterHiddenBecause, initial: true) { _, why in
            guard let why else { return }
            Self.logger.info("⟦GETSTARTED⟧ add-Ultra-later line hidden: \(why, privacy: .public)")
        }
        .task(id: example.needsPrice) { await loadUltraCardPrice(needed: example.needsPrice) }
        .task(id: followedPodcastIDs) { await loadFollowsFeedOnOurHost(followedPodcastIDs) }
    }

    /// The followed podcasts' identities (live models only, as the note lookups take them): no feed address is read on the main actor.
    private var followedPodcastIDs: [PersistentIdentifier] {
        podcastManager.noteEpisodeSubscriptionIDs
    }

    /// Reads, off the main actor, whether any followed podcast's feed is on a host of ours. Unknown (nil) while it reads and when the
    /// read fails, so the note stays hidden; only the answer for the latest followed set is kept.
    private func loadFollowsFeedOnOurHost(_ ids: [PersistentIdentifier]) async {
        followsFeedOnOurHost = nil
        do {
            let found = try await GetStartedIsolationNote.followsFeedOnOurHost(ids, in: modelContext.container)
            guard !Task.isCancelled else { return }
            followsFeedOnOurHost = found
            Self.logger.info("⟦GETSTARTED⟧ followed feeds read: one on our host=\(found.map { "\($0)" } ?? "unknown (a followed podcast was not found)", privacy: .public)")
        } catch {
            Self.logger.error("⟦GETSTARTED⟧ followed feeds not read; the isolation note stays hidden: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Asks for Ultra's price for the "later" line through the entitlement store, which asks StoreKit (Apple, never a server of
    /// ours) at most once per launch and holds the answer, so a card that appears again asks nothing.
    private func loadUltraCardPrice(needed: Bool) async {
        guard needed else { return }
        guard entitlements != nil else {
            Self.logger.debug("⟦GETSTARTED⟧ Ultra price not asked: no entitlement store here")
            return
        }
        await entitlements?.loadLaunchUltraCardPrice()
        Self.logger.info("⟦GETSTARTED⟧ Ultra price for the later line loaded=\(entitlements?.launchUltraCardPrice != nil, privacy: .public)")
    }

    // MARK: - The checklist

    private struct Checklist {
        let plan: GetStartedPlan
        let audience: GetStartedAudience
        let syncMode: GetStartedSyncMode
        let example: ExampleRow
    }

    /// What the Ultra example row draws beyond its title and button, worked out once per evaluation from plain values.
    private struct ExampleRow: Equatable {
        /// The showcase podcast's title, for the in-app body.
        var showTitle = ""
        var showsNote = false
        var showsLater = false
        /// The later line would show but for Ultra's price, which is asked then.
        var needsPrice = false
        /// The inputs that hid the note or the later line on the web route, for the log; nil when shown or not on the web route.
        var noteHiddenBecause: String?
        var laterHiddenBecause: String?
    }

    /// The plan for the listener as they are now. Ultra's lists are read only for an Ultra listener, and the showcase only for Pro and
    /// Ultra, so nobody else's card re-evaluates when they change.
    private func currentChecklist(_ record: GetStartedRecord) -> Checklist {
        let profile = settings.activeProfile
        let isLocal = profile?.isLocal ?? false
        let audience = GetStartedAudience.resolve(profileType: profile?.profileType, isLocal: isLocal,
                                                  isPro: subscriptionManager?.isPro ?? false,
                                                  isUltra: ultraStore?.isEnabled == true)
        var facts = GetStartedFacts(followsAnyShow: !podcastManager.subscriptions.isEmpty,
                                    hasEverPlayed: settings.hasEverPlayed,
                                    sawEverywhere: record.sawEverywhere,
                                    sawExample: record.sawExample)
        if audience == .ultra, let ultraStore {
            facts.ultraListsLoaded = ultraStore.requestsLoaded && ultraStore.followsLoaded
            facts.usesUltraOnAShow = !ultraStore.requests.isEmpty || !ultraStore.follows.isEmpty
        }
        if audience == .pro || audience == .ultra {
            // In the app only for a followed showcase podcast (Ultra results draw only on library episodes); else the web example,
            // which still counts. `showcaseExample` is nil without a YourPods client.
            facts.hasShowcaseExample = GetStartedExample.followedShowcase(ultraStore?.showcaseExample, in: podcastManager.subscriptions) != nil
        }
        let plan = GetStartedSteps.plan(audience: audience, facts: facts, handTicks: record.handTicks)
        let syncMode = Self.syncMode(of: profile)
        return Checklist(plan: plan, audience: audience, syncMode: syncMode,
                         example: exampleRow(plan, audience: audience, syncMode: syncMode, profile: profile))
    }

    /// The Ultra example row's extra lines, read only while that row shows its words: a card whose example row is done or absent
    /// subscribes to none of these. The isolation note and the later line are read only for Vault and own-server listeners.
    private func exampleRow(_ plan: GetStartedPlan, audience: GetStartedAudience, syncMode: GetStartedSyncMode,
                            profile: ServerProfile?) -> ExampleRow {
        guard let step = plan.steps.first(where: { $0.id == .ultraExample }),
              GetStartedSteps.showsDetail(step, next: plan.next) else { return ExampleRow() }
        guard step.exampleRoute == .web else {
            return ExampleRow(showTitle: ultraStore?.showcaseExample?.title ?? "")
        }
        guard audience == .vault || audience == .ownServer else {
            let why = "audience=\(audience): a YourPods account or Ultra"
            return ExampleRow(noteHiddenBecause: why, laterHiddenBecause: why)
        }
        let host = UltraAccountResolver.host(of: profile?.baseUrl)
        let ultraOnly = settings.ultraOnlyProfileID != nil
        let firebase = settings.hasSignedInFirebaseUser
        let newsOptIn = settings.newsFromYourPodsOptIn
        let device = SyncChoiceDevice.current
        let showsNote = GetStartedIsolationNote.shows(audience: audience, syncMode: syncMode, activeServerHost: host,
                                                      followsFeedOnOurHost: followsFeedOnOurHost,
                                                      ultraOnlyModeStored: ultraOnly, firebaseSignedIn: firebase,
                                                      newsFromYourPodsOptIn: newsOptIn, device: device)
        let planOffersUltra = entitlements.map { $0.channel != .unknown } ?? false
        let dismissed = settings.ultraOfferDismissed
        let isPro = subscriptionManager?.isPro ?? false
        func later(priceLoaded: Bool) -> Bool {
            GetStartedIsolationNote.showsUltraLater(audience: audience, planOffersUltra: planOffersUltra, ultraOfferDismissed: dismissed,
                                                    isPro: isPro, ultraPriceLoaded: priceLoaded, ultraOnlyModeStored: ultraOnly,
                                                    activeServerHost: host)
        }
        let priceLoaded = entitlements?.launchUltraCardPrice != nil
        let showsLater = later(priceLoaded: priceLoaded)
        // Booleans only: the server address itself never goes to the log.
        let ourHost = GetStartedIsolationNote.isOurHost(host)
        let followedFeed = followsFeedOnOurHost.map { "\($0)" } ?? "unknown"
        let noteWhy = "audience=\(audience) syncMode=\(syncMode) hostKnown=\(host != nil) ourHost=\(ourHost) followedFeedOnOurHost=\(followedFeed) "
            + "ultraOnlyStored=\(ultraOnly) firebaseSignedIn=\(firebase) newsOptIn=\(newsOptIn) device=\(device) "
            + "macSweepClean=\(GetStartedIsolationNote.macSweepClean)"
        let laterWhy = "audience=\(audience) planOffersUltra=\(planOffersUltra) offerDismissed=\(dismissed) isPro=\(isPro) "
            + "priceLoaded=\(priceLoaded) ultraOnlyStored=\(ultraOnly) ourHost=\(ourHost)"
        return ExampleRow(showsNote: showsNote, showsLater: showsLater,
                          needsPrice: !priceLoaded && later(priceLoaded: true),
                          noteHiddenBecause: showsNote ? nil : noteWhy,
                          laterHiddenBecause: showsLater ? nil : laterWhy)
    }

    // MARK: - Actions

    /// Re-reads the step at tap time: the facts may have finished it since the row was drawn, and a finished step keeps no hand tick.
    private func toggleHandTick(_ id: GetStartedStepID) {
        let record = settings.getStarted
        guard let step = currentChecklist(record).plan.steps.first(where: { $0.id == id }) else {
            Self.logger.debug("⟦GETSTARTED⟧ hand tick ignored: \(id.rawValue, privacy: .public) is not in this listener's list")
            return
        }
        guard !step.isDoneByFact else {
            Self.logger.debug("⟦GETSTARTED⟧ hand tick ignored: \(id.rawValue, privacy: .public) is done by fact")
            return
        }
        settings.getStarted = record.togglingHandTick(id, isDoneByFact: step.isDoneByFact)
        Self.logger.info("⟦GETSTARTED⟧ hand tick toggled: \(id.rawValue, privacy: .public)")
    }

    private func hide() {
        settings.getStarted = settings.getStarted.hidden()
        Self.logger.notice("⟦GETSTARTED⟧ hidden from the card")
    }

    private func perform(_ action: GetStartedAction) {
        switch action {
        case .findPodcasts:
            navigationState.goClosingModal(to: .addPodcasts)
        case .importFromAnotherApp:
            // A sheet over Home fires no onDisappear: a late example answer must not act behind it.
            exampleOpening.cancel()
            showImport = true
        case .openLibrary:
            navigationState.goClosingModal(to: .library)
        case .openUltra:
            navigationState.goClosingModal(to: .ultra)
        case .seeHow:
            // Opening the sheet is the step: it is ticked now, not when the sheet closes.
            settings.markGetStartedSawEverywhere()
            exampleOpening.cancel()
            showEverywhere = true
            Self.logger.info("⟦GETSTARTED⟧ everywhere sheet opened")
        case .seeExampleInApp:
            openExampleInApp()
        case .openUltraExampleOnWeb:
            openExampleOnWeb()
        }
    }

    /// The web example: the system `openURL` and nothing else. No prefetch, no in-app browser and no request by the app, so the
    /// isolation note stays true. Tapping it is the step.
    private func openExampleOnWeb() {
        guard let url = GetStartedLinks.ultraExample else {
            Self.logger.error("⟦GETSTARTED⟧ web example not opened: its link does not parse")
            return
        }
        settings.markGetStartedSawExample()
        Self.logger.info("⟦GETSTARTED⟧ web example opened in the browser")
        openURL(url)
    }

    /// The in-app example: the followed showcase podcast's newest ready Ultra episode (by its publish date), or the podcast's library
    /// page when none of the ready ones is in the library (or the library read was interrupted on every attempt). Re-checked at tap
    /// time; without a followed showcase (it may have left the list, or been unfollowed, since the row was drawn) the web example
    /// opens instead. Opening an episode is the step; the page alone is not.
    ///
    /// The reads await, so only plain values cross them (a sync can delete the podcast's model meanwhile) and the podcast is found
    /// again afterwards. `exampleOpening` lets one tap run at a time and drops the answer when the card has left the screen or
    /// presented a sheet of its own. The library is asked once, off the main actor, through `PodcastManager.newestLibraryEpisode`.
    private func openExampleInApp() {
        guard let ultraStore,
              let podcast = GetStartedExample.followedShowcase(ultraStore.showcaseExample, in: podcastManager.subscriptions) else {
            Self.logger.notice("⟦GETSTARTED⟧ in-app example unavailable (no followed showcase podcast): opening the web example")
            openExampleOnWeb()
            return
        }
        let feedUrl = podcast.url
        let podcastID = podcast.persistentModelID
        let steps = GetStartedExampleOpening.Steps(
            loadFeed: { await ultraStore.loadFeed(feedUrl: $0, fresh: false) },
            readyGuids: { feed in Set(ultraStore.feed(forFeedUrl: feed)?.episodes.filter { $0.state == .ready }.map(\.guid) ?? []) },
            // One attempt, off the main actor; nil when it was interrupted, and the opener retries it.
            newest: { await podcastManager.newestLibraryEpisode(inPodcast: podcastID, amongGuids: $0) },
            podcastIsLive: { livePodcast(podcastID) != nil })
        exampleOpening.start(feedUrl: feedUrl, steps: steps) { outcome in
            switch outcome {
            case .busy:
                Self.logger.debug("⟦GETSTARTED⟧ example request ignored: the last one is still reading")
            case .dropped(let why):
                Self.logger.notice("⟦GETSTARTED⟧ example answer dropped: \(why, privacy: .public)")
            case .page(let why):
                guard let podcast = livePodcast(podcastID) else {
                    Self.logger.notice("⟦GETSTARTED⟧ example page not opened: the podcast left the library")
                    return
                }
                Self.logger.notice("⟦GETSTARTED⟧ example opens the podcast's page: \(why, privacy: .public)")
                navigationState.navigateToLibraryClosingModal(podcast: podcast)
            case .episode(let guid):
                settings.markGetStartedSawExample()
                Self.logger.info("⟦GETSTARTED⟧ example episode opened in the app")
                navigationState.applyClosingModal(.knownEpisode(guid: guid))
            }
        }
    }

    /// The followed podcast with this identity, if it is still a live model in the library.
    private func livePodcast(_ id: PersistentIdentifier) -> Podcast? {
        podcastManager.subscriptions.first { $0.modelContext != nil && !$0.isDeleted && $0.persistentModelID == id }
    }
}
