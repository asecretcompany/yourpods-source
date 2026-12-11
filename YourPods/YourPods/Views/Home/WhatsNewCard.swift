import SwiftUI
import os

/// The What's New card on Home: this build's highlights, news from YourPods, both, or nothing. `HomeView`
/// places it bare, right after `GetStartedCard`, and reads none of its state: the card is its own tracked scope.
///
/// What it draws is `WhatsNewCardState.resolve`, from the Home switch, the What's New marker, onboarding, the store's copies (the
/// optional `\.announcementStore`; no store, no card), whether the fetch gate is open, the dismissed news, the time, the platform
/// and Ultra. The time is read where `WhatsNewCardState.refreshesClock(on:)` says (on appearance, when the store's news changes and
/// when the scene becomes active), never in `body`.
///
/// Every string from a file is drawn as literal text (`Text(verbatim:)`), never as Markdown. Links come only from the display
/// types: a highlight's in-app link is routed like `.onOpenURL` (`DeepLinkParser`, `DeepLinkRouter.live`, then
/// `applyClosingModal`, since Home can be drawn in the hidden-destination sheet), never handed to `openURL`; the release page and a
/// news item's page are https pages on the site, opened in the browser.
struct WhatsNewCard: View {
    @Environment(\.announcementStore) private var store
    @Environment(SettingsManager.self) private var settings
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    /// The time the news items are judged at: set by `readClock(_:)`.
    @State private var now = Date()

    private static let logger = Logger(subsystem: "com.yourpods", category: "announcements")

    var body: some View {
        content
            .onAppear { readClock(.appeared) }
            .onChange(of: store?.news) { readClock(.newsChanged) }
            .onChange(of: scenePhase) { _, phase in readClock(phase == .active ? .sceneBecameActive : .sceneLeftActive) }
    }

    private func readClock(_ event: WhatsNewCardState.ClockEvent) {
        guard WhatsNewCardState.refreshesClock(on: event) else { return }
        now = Date()
    }

    @ViewBuilder private var content: some View {
        if let store {
            let state = WhatsNewCardState.resolve(.init(
                showOnHome: settings.showWhatsNewOnHome,
                lastSeenVersion: settings.whatsNewLastSeenVersion,
                hasCompletedOnboarding: settings.hasCompletedOnboarding,
                appVersion: SettingsManager.bundleMarketingVersion,
                whatsNew: store.whatsNew,
                news: store.news,
                newsGateOpen: AnnouncementGateInputs.read(from: settings).mayFetch,
                dismissed: settings.newsDismissedIDs,
                now: now,
                platform: .current,
                accountHasUltra: ultraStore?.isEnabled == true))
            if !state.isEmpty {
                card(state)
                    .motionTransition(.move(edge: .top).combined(with: .opacity))
            }
        }
    }

    // MARK: - Card

    private func card(_ state: WhatsNewCardState) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            header(state)
            if let release = state.highlights {
                ForEach(Array(release.highlights.enumerated()), id: \.offset) { _, highlight in
                    highlightRow(highlight)
                }
                if let footnote = release.footnote {
                    Text(verbatim: footnote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                releaseButtons(release)
            }
            if !state.news.isEmpty {
                if state.highlights != nil {
                    Text(WhatsNewCopy.news)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.top, 4)
                }
                ForEach(state.news, id: \.id) { item in
                    newsRow(item)
                        .motionTransition(.opacity)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .yourPodsGlass(role: .card, cornerRadius: 12)
        .padding(.horizontal)
    }

    /// "What's New" and the version with highlights; "News" with news alone.
    private func header(_ state: WhatsNewCardState) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(WhatsNewCopy.heading(state.title))
                .font(.title3.bold())
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let release = state.highlights {
                Text(WhatsNewCopy.subtitle(version: release.version))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Highlights

    /// One highlight: its icon (hidden from VoiceOver), title and description read as one element, and Open when it has a link.
    private func highlightRow(_ highlight: WhatsNewCardContent.Highlight) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(verbatim: highlight.icon)
                    .font(.title3)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: highlight.title)
                        .font(.subheadline.weight(.semibold))
                    Text(verbatim: highlight.description)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            if let link = highlight.link {
                Button { open(link) } label: {
                    Text(WhatsNewCopy.open)
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(WhatsNewCopy.openLabel(highlight.title))
            }
        }
    }

    /// Full Release Notes (when the page may open) and Got It, side by side, stacked when they don't fit.
    private func releaseButtons(_ release: WhatsNewCardContent) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                notesButton(release)
                Spacer(minLength: 0)
                gotItButton
            }
            VStack(alignment: .leading, spacing: 0) {
                notesButton(release)
                gotItButton
            }
        }
    }

    @ViewBuilder private func notesButton(_ release: WhatsNewCardContent) -> some View {
        if let notes = release.notesLink {
            Button { openURL(notes) } label: {
                Text(WhatsNewCopy.fullReleaseNotes)
                    .font(.subheadline)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
        }
    }

    private var gotItButton: some View {
        Button { gotIt() } label: {
            Text(WhatsNewCopy.gotIt)
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }

    // MARK: - News

    /// One news item: title and text read as one element, Read More when its page may open, and a dismiss button.
    private func newsRow(_ item: NewsCardItem) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.title)
                        .font(.subheadline.weight(.semibold))
                    Text(verbatim: item.text)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                if let link = item.link {
                    Button { openURL(link) } label: {
                        Text(WhatsNewCopy.readMore)
                            .font(.subheadline)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(WhatsNewCopy.readMoreLabel(item.title))
                }
            }
            Spacer(minLength: 0)
            Button { dismiss(item.id) } label: {
                Image(systemName: "xmark")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(WhatsNewCopy.dismissLabel(item.title))
            .macTooltip(WhatsNewCopy.dismiss)
        }
    }

    // MARK: - Actions

    /// Routes a highlight's in-app link as `.onOpenURL` does, with Ultra read from the optional key as the link is followed.
    private func open(_ url: URL) {
        guard let link = DeepLinkParser.parse(url) else {
            Self.logger.notice("⟦ANNOUNCE⟧ a highlight's link did not parse; nothing opened")
            return
        }
        let hasUltra = ultraStore?.isEnabled == true
        Task { @MainActor in
            var router = DeepLinkRouter.live(podcastManager: podcastManager)
            router.isUltraEnabled = { hasUltra }
            navigationState.applyClosingModal(await router.resolve(link))
        }
    }

    /// Hides the highlights until the next version; news stays.
    private func gotIt() {
        withAnimation(MotionPreference.animation(.easeInOut(duration: 0.3), reduceMotion: reduceMotion)) {
            settings.whatsNewLastSeenVersion = WhatsNewVisibility.markerAfterGotIt(currentVersion: SettingsManager.bundleMarketingVersion)
        }
        Self.logger.notice("⟦ANNOUNCE⟧ What's New marked seen")
    }

    /// Hides one news item for good.
    private func dismiss(_ id: String) {
        withAnimation(MotionPreference.animation(.easeInOut(duration: 0.3), reduceMotion: reduceMotion)) {
            _ = settings.newsDismissedIDs.insert(id)
        }
    }
}
