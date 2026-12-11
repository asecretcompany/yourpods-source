import SwiftUI

// MARK: - Episode Menu Action

enum EpisodeMenuAction {
    case play, playNext, addToQueue, removeFromQueue, addToPlaylist, download, markPlayed, hide, details, favorite
}

// MARK: - Episode Row

struct EpisodeRow: View {
    @Environment(\.colorSchemeContrast) private var contrast
    let episode: Episode
    let isPlaying: Bool
    let isDownloaded: Bool
    var isDownloading: Bool = false
    /// True when the most recent download attempt for this episode failed.
    /// DownloadManager never removes a failed entry (only success does), so
    /// this drives a distinct icon and re-enables the retry tap — see
    /// `EpisodeDownloadHelper.isDownloadFailed`.
    var isDownloadFailed: Bool = false
    var isHidden: Bool = false
    var isInQueue: Bool = false
    /// True when the user has starred this episode. Read from
    /// `EpisodeActionSyncService.isFavorite` by the row's own tracked scope, not
    /// by a parent — same rule the download state follows, so a star does not
    /// re-invalidate the whole screen.
    var isFavorite: Bool = false
    /// What Ultra says about this episode, or nil. The parent list works it out once per body from the store; the row never asks.
    var ultraMark: UltraMarkState? = nil
    var onDownloadTap: () -> Void = {}
    var onMenuAction: (EpisodeMenuAction) -> Void = { _ in }
    var onTap: () -> Void = {}
    /// Episode lens: show an always-visible add/remove-from-queue button.
    var showQueueButton: Bool = false
    /// Show the podcast's name under the episode title. Off by default: most
    /// lists are already scoped to one show, where repeating its name on every
    /// row is noise. The Downloads screen's flat modes (by date, by size) mix
    /// shows together, and without this a list of episode titles gives no clue
    /// which podcast each belongs to.
    var showPodcastTitle: Bool = false
    /// Optional trailing metadata badge — the Downloads screen passes the file's
    /// size on disk, which is the number you are reading the list for when you
    /// have grouped it by size.
    var sizeLabel: String? = nil
    /// Leading (swipe-from-left) action. nil = no leading swipe (preserves call sites that don't opt in).
    var swipeLeading: EpisodeSwipeAction? = nil
    /// Trailing (swipe-from-right) action. nil = no trailing swipe.
    var swipeTrailing: EpisodeSwipeAction? = nil

    /// The row with its VoiceOver label, hint and traits. `body` adds the VoiceOver actions and swipe actions to it: one chain this long
    /// could not be type-checked in reasonable time once Add to Playlist joined the actions.
    private var accessibleRow: some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                artwork

                VStack(alignment: .leading, spacing: 3) {
                    Text(episode.title)
                        .font(.subheadline.bold())
                        .foregroundColor(titleColor)
                        .lineLimit(2)

                    if showPodcastTitle, let podcastTitle = episode.podcastTitle {
                        Text(podcastTitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    metadataBadges

                    listenProgressBar
                }

                Spacer()

                playButton

                favoriteButton

                downloadButton

                if showQueueButton {
                    queueButton
                }

                menuButton
            }
        }
        .buttonStyle(.plain)
        .focusedValue(\.focusedEpisode, episode)
        .padding(.vertical, 4)
        .adaptiveEpisodeDragSource { .episode(episode) }
        // MARK: VoiceOver Accessibility
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(EpisodeAccessibility.episodeLabel(
            title: episode.title,
            podcastTitle: episode.podcastTitle,
            pubDate: episode.pubDate,
            durationSeconds: episode.durationSeconds,
            listenedSeconds: episode.listenedSeconds,
            isPlayed: episode.isPlayed,
            isPlaying: isPlaying,
            isDownloaded: isDownloaded,
            isHidden: isHidden,
            isInQueue: isInQueue,
            isFavorite: isFavorite,
            ultraSpoken: ultraMark.map(UltraMark.spoken),
            sizeOnDisk: sizeLabel
        ))
        .accessibilityHint(EpisodeAccessibility.episodeHint())
        .accessibilityAddTraits(isPlaying ? [.isSelected, .startsMediaSession] : .startsMediaSession)
    }

    var body: some View {
        accessibleRow
        .accessibilityAction(named: "Play") { onMenuAction(.play) }
        .accessibilityAction(named: "Play Next") { onMenuAction(.playNext) }
        .accessibilityAction(named: isInQueue ? "Remove from Queue" : "Add to Queue") {
            onMenuAction(isInQueue ? .removeFromQueue : .addToQueue)
        }
        .accessibilityAction(named: "Add to Playlist") { onMenuAction(.addToPlaylist) }
        .accessibilityAction(named: isDownloaded ? "Remove Download" : (isDownloadFailed ? "Retry Download" : "Download")) { onMenuAction(.download) }
        .accessibilityAction(named: episode.isPlayed ? "Mark as Unplayed" : "Mark as Played") { onMenuAction(.markPlayed) }
        .accessibilityAction(named: isFavorite ? "Remove from Favorites" : "Add to Favorites") { onMenuAction(.favorite) }
        .accessibilityAction(named: isHidden ? "Unhide" : "Hide") { onMenuAction(.hide) }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if let swipeLeading { swipeButton(swipeLeading) }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if let swipeTrailing { swipeButton(swipeTrailing) }
        }
    }

    // MARK: - Sub-views
    // EpisodeRow.body was a single large expression that Swift 6.4 (Xcode 27) could
    // not type-check in reasonable time. Splitting it into these sub-views keeps each
    // expression small enough to compile. No behavior change.

    private var titleColor: Color {
        if episode.isPlayed { return .secondary }
        return isPlaying ? .accentColor : .primary
    }

    @ViewBuilder
    private var artwork: some View {
        let imageUrl = episode.imageUrl ?? episode.podcast?.logoUrl
        ZStack(alignment: .bottomTrailing) {
            CachedAsyncImage(url: URL(string: imageUrl ?? "")) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                    .overlay {
                        Image(systemName: "waveform")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
            }
            .frame(width: 48, height: 48)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            // Played badge
            if episode.isPlayed {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundColor(.green)
                    .background(Circle().fill(.white).padding(-1))
                    .offset(x: 4, y: 4)
            }
        }
    }

    /// The badge line, in four progressively shorter forms, each tried first with Ultra's mark and then without it.
    ///
    /// On a 375pt-wide phone a playing, queued episode asks this line for
    /// roughly 200pt inside a column that has roughly 160 — and an `HStack` of
    /// `Text`s with no line limit does not truncate when it is squeezed. It
    /// *wraps*, and at a few points per item it wraps between characters. That
    /// is the iPhone 13 mini report: measured, a 95pt row grew to 122pt at
    /// 335pt of row width and to 212pt at 300pt, the date stacked one glyph per
    /// line.
    ///
    /// `.lineLimit(1)` alone stops the wrap, but then spends the little width
    /// there is on "27. M…" and "1h 2…". `ViewThatFits` gives up whole items
    /// instead, in order of how little they are missed: the long date shortens
    /// to a numeric one, then goes, then the Queued pill goes — the screens
    /// that carry a queue button already show that state there. The last
    /// candidate is what renders when even it does not fit, which is why the
    /// line limit still has to be here.
    ///
    /// The Ultra mark is the first thing a width gives up: every step of the ladder is offered with the mark, and then the same step
    /// without it, so a narrow row loses the pill before it loses the date or the Queued pill. A row with no mark builds only the
    /// four original candidates.
    ///
    /// The short date keeps its year (`8/28/26`, not `Aug 28`). Half the width
    /// is worth having; a year-less date on a five-year-old episode is worse
    /// than no date at all.
    ///
    /// Giving up a badge costs VoiceOver nothing, because the row is one
    /// `.accessibilityElement(children: .ignore)` whose label
    /// `EpisodeAccessibility.episodeLabel` builds from the model, not from this
    /// view — the announcement is the same at every width. Note that the date
    /// is not part of it: `episodeLabel` takes `pubDate` and never appends it,
    /// so VoiceOver has never spoken a publication date on these rows. That is
    /// a gap this change does not widen, and does not close either.
    @ViewBuilder
    private var metadataBadges: some View {
        if ultraMark != nil {
            ViewThatFits(in: .horizontal) {
                badgeLine(date: .full, showsQueueBadge: true, showsUltraMark: true)
                badgeLine(date: .full, showsQueueBadge: true, showsUltraMark: false)
                badgeLine(date: .short, showsQueueBadge: true, showsUltraMark: true)
                badgeLine(date: .short, showsQueueBadge: true, showsUltraMark: false)
                badgeLine(date: .omitted, showsQueueBadge: true, showsUltraMark: true)
                badgeLine(date: .omitted, showsQueueBadge: true, showsUltraMark: false)
                badgeLine(date: .omitted, showsQueueBadge: false, showsUltraMark: true)
                badgeLine(date: .omitted, showsQueueBadge: false, showsUltraMark: false)
            }
            .lineLimit(1)
        } else {
            ViewThatFits(in: .horizontal) {
                badgeLine(date: .full, showsQueueBadge: true, showsUltraMark: false)
                badgeLine(date: .short, showsQueueBadge: true, showsUltraMark: false)
                badgeLine(date: .omitted, showsQueueBadge: true, showsUltraMark: false)
                badgeLine(date: .omitted, showsQueueBadge: false, showsUltraMark: false)
            }
            .lineLimit(1)
        }
    }

    /// How much of the publication date a badge line is asking for.
    // `omitted` rather than `none`: a case named `none` on a type used in
    // any optional position is the classic Swift ambiguity footgun.
    private enum BadgeDate { case full, short, omitted }

    @ViewBuilder
    private func badgeLine(date: BadgeDate, showsQueueBadge: Bool, showsUltraMark: Bool) -> some View {
        HStack(spacing: 8) {
            // Season/Episode label
            if let seasonNum = episode.seasonNumber {
                // A feed's episode number is a parsed `Double` ("1e300" parses), and `Int(_:)` traps on one out of range.
                let epNum = episode.episodeNumber.flatMap(EpisodeActionSyncService.wholeSeconds(fromWire:))
                let label = episode.episodeDisplay
                    ?? (epNum.map { "S\(seasonNum)E\($0)" } ?? "S\(seasonNum)")
                Text(label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.indigo)
            } else if let epNum = episode.episodeNumber.flatMap(EpisodeActionSyncService.wholeSeconds(fromWire:)) {
                Text(episode.episodeDisplay ?? "Ep \(epNum)")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.indigo)
            }

            // Episode type badge
            if let type = episode.episodeType, type != "full" {
                Text(type.capitalized)
                    .font(.system(size: 9, weight: .bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(type == "trailer" ? Color.orange.opacity(0.15) : Color.purple.opacity(0.15))
                    .foregroundStyle(ContrastPreference.chipText(type == "trailer" ? .orange : .purple, contrast: contrast))
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }

            // Explicit badge
            if episode.explicit == true {
                Text(String(localized: "badge.explicit.short",
                            defaultValue: "E",
                            comment: "One- or two-character badge marking explicit content, shown in a small red pill beside a title. Keep it as short as possible — the pill does not grow. English uses 'E'; use whatever short form your language's store convention uses."))
                    .font(.system(size: 8, weight: .black))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.red.opacity(0.12))
                    .foregroundStyle(ContrastPreference.chipText(.red, contrast: contrast))
                    .clipShape(RoundedRectangle(cornerRadius: 2))
            }

            // In Queue badge
            if isInQueue && showsQueueBadge {
                HStack(spacing: 2) {
                    Image(systemName: "text.line.first.and.arrowforward")
                        .font(.system(size: 8))
                    Text("Queued")
                        .font(.system(size: 9, weight: .bold))
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.accentColor.opacity(0.12))
                .foregroundStyle(ContrastPreference.chipText(Color.accentColor, contrast: contrast))
                .clipShape(RoundedRectangle(cornerRadius: 3))
                // A pill renders whole or not at all — "Queu…" inside a rounded
                // capsule reads as a rendering fault, not as a shorter label.
                // Safe to pin because the last `ViewThatFits` candidate drops
                // this badge entirely, so "not at all" is a case that exists.
                .fixedSize()
            }

            // Ultra mark: a text pill that renders whole or not at all (`UltraMark` is `fixedSize`).
            if showsUltraMark, let ultraMark {
                UltraMark(state: ultraMark)
            }

            if let pubDate = episode.pubDate {
                switch date {
                case .full:
                    Text(pubDate, style: .date)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                case .short:
                    Text(pubDate.formatted(.dateTime.month(.defaultDigits).day().year(.twoDigits)))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                case .omitted:
                    EmptyView()
                }
            }

            durationLabel

            if let sizeLabel {
                Text(sizeLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var durationLabel: some View {
        if let duration = episode.durationSeconds {
            if episode.listenedSeconds > 0 && !episode.isPlayed {
                // Show remaining time
                let remaining = max(0, duration - episode.listenedSeconds)
                Text(DurationFormatting.remaining(TimeInterval(remaining)))
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else {
                Text(PlayerManager.formatDuration(TimeInterval(duration)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var listenProgressBar: some View {
        // Listen progress bar for in-progress episodes
        if episode.listenedSeconds > 0 && !episode.isPlayed {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.2))
                        .frame(height: 3)
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(0, geo.size.width * episode.listenProgress), height: 3)
                }
            }
            .frame(height: 3)
        }
    }

    /// Play / Replay, sitting beside the download button.
    ///
    /// Label, glyph and VoiceOver name all come from `EpisodePlayHelper` so they
    /// cannot disagree about state — and so the row and `EpisodeDetailSheet`
    /// share one rule about what a *played* episode's play button does. Tapping
    /// it on a finished episode restarts from zero rather than resuming at its
    /// own end, which is the difference between a working button and one that
    /// looks dead.
    @ViewBuilder
    private var playButton: some View {
        Button {
            onMenuAction(.play)
        } label: {
            Image(systemName: EpisodePlayHelper.playIcon(isPlayed: episode.isPlayed,
                                                         isCurrentlyPlaying: isPlaying))
                .font(.body)
                .foregroundColor(isPlaying ? .accentColor : .secondary)
                .macTouchTarget()
        }
        .buttonStyle(.plain)
        .disabled(isPlaying)
        // The glyph is the only cue, so name the action rather than leaving
        // VoiceOver to read "button".
        .accessibilityLabel(EpisodePlayHelper.accessibilityActionName(
            isPlayed: episode.isPlayed, isCurrentlyPlaying: isPlaying))
        .macTooltip(EpisodePlayHelper.accessibilityActionName(isPlayed: episode.isPlayed, isCurrentlyPlaying: isPlaying))
    }

    /// The star.
    ///
    /// Filled and tinted when set, hollow and secondary when not — colour is a
    /// reinforcement here, never the only cue, because a colour-only "selected"
    /// state is a class of bug this repo has shipped three times.
    @ViewBuilder
    private var favoriteButton: some View {
        Button {
            onMenuAction(.favorite)
        } label: {
            Image(systemName: isFavorite ? "star.fill" : "star")
                .font(.body)
                .foregroundColor(isFavorite ? .yellow : .secondary)
                .macTouchTarget()
        }
        .buttonStyle(.plain)
        // An all-literal ternary, matching the queue button below: both branches
        // bind `LocalizedStringKey` and land in the catalog. A ternary of
        // `String(localized:)` calls would be correct at runtime but is the
        // shape `LocalizationAccessibilityGuardTests` rejects, and the literal
        // form is what the rest of this file already uses.
        .accessibilityLabel(isFavorite ? "Remove from Favorites" : "Add to Favorites")
        .macTooltip(isFavorite ? "Remove from Favorites" : "Add to Favorites")
    }

    @ViewBuilder
    private var downloadButton: some View {
        Button(action: onDownloadTap) {
            Group {
                if isDownloading {
                    ProgressView()
                        .controlSize(.small)
                } else if isDownloadFailed {
                    // Distinct from the default "not downloaded" glyph, and
                    // NOT disabled — tapping retries (DownloadManager's own
                    // retry guard only fires once `isDownloading` stops
                    // mirroring "has any entry").
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.body)
                        .foregroundColor(.red)
                } else {
                    let downloadIcon = isDownloaded ? "arrow.down.circle.fill" : "arrow.down.circle"
                    let downloadColor: Color = isDownloaded ? .green : .secondary
                    Image(systemName: downloadIcon)
                        .font(.body)
                        .foregroundColor(downloadColor)
                }
            }
            .macTouchTarget()
        }
        .buttonStyle(.plain)
        .disabled(isDownloading)
        .accessibilityLabel(EpisodeDownloadHelper.accessibilityActionName(isDownloaded: isDownloaded, isFailed: isDownloadFailed))
        .macTooltip(EpisodeDownloadHelper.accessibilityActionName(isDownloaded: isDownloaded, isFailed: isDownloadFailed))
    }

    @ViewBuilder
    private var queueButton: some View {
        Button {
            onMenuAction(isInQueue ? .removeFromQueue : .addToQueue)
        } label: {
            Image(systemName: isInQueue ? "checkmark.circle.fill" : "plus.circle")
                .font(.title3)
                .foregroundColor(isInQueue ? .green : .accentColor)
                .macTouchTarget()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isInQueue ? "Remove from Queue" : "Add to Queue")
        .macTooltip(isInQueue ? "Remove from Queue" : "Add to Queue")
    }

    @ViewBuilder
    private func swipeButton(_ action: EpisodeSwipeAction) -> some View {
        // State-aware label/tint for toggles; static otherwise.
        // Computed via an immediately-invoked plain closure (not @ViewBuilder) so this
        // switch is ordinary control flow — inline inside the @ViewBuilder function body,
        // an assignment-only switch case gets misinterpreted as a view-building expression.
        let (title, icon): (String, String) = {
            switch action {
            case .markPlayed:
                // `title` is a String, and a String variable never reads the string
                // catalogue — only a literal in a LocalizedStringKey position does.
                // Written as bare literals these four shipped English to all five
                // languages even though every one of them is keyed and translated,
                // because `Label(title, systemImage:)` takes a StringProtocol.
                // Localise the value, not the type: retyping to LocalizedStringKey
                // is what corrupts the VoiceOver labels on this row.
                return (episode.isPlayed ? String(localized: "Unplayed") : String(localized: "Played"),
                        episode.isPlayed ? "circle" : "checkmark.circle")
            case .hide:
                return (isHidden ? String(localized: "Unhide") : String(localized: "Hide"),
                        isHidden ? "eye" : "eye.slash")
            case .favorite:
                // State-aware like the two above, and localised by value for the
                // same reason spelled out there.
                return (isFavorite
                            ? String(localized: "episode.swipe.unfavorite",
                                     defaultValue: "Unfavorite",
                                     comment: "Swipe action label on an episode row that is already starred; swiping removes the star. Pairs with 'Favorite'. Keep it short — it sits in a narrow swipe tray under a small glyph.")
                            : String(localized: "episode.swipe.favorite",
                                     defaultValue: "Favorite",
                                     comment: "Name of the swipe action that stars an episode, shown in the settings picker where the user assigns swipe actions. A verb the user performs, not a state."),
                        isFavorite ? "star.slash" : "star.fill")
            default:
                return (action.displayName, action.systemImage)
            }
        }()
        Button {
            onMenuAction(action.menuAction)
        } label: {
            Label(title, systemImage: icon)
        }
        .tint(swipeTint(action))
    }

    private func swipeTint(_ action: EpisodeSwipeAction) -> Color {
        switch action {
        case .addToQueue, .playNext, .playNow: return .accentColor
        case .markPlayed:                      return .green
        case .hide:                            return .gray
        case .favorite:                        return .yellow
        }
    }

    @ViewBuilder
    private var menuButton: some View {
        Menu {
            Button { onMenuAction(.play) } label: {
                Label("Play", systemImage: "play.fill")
            }
            Button { onMenuAction(.playNext) } label: {
                Label("Play Next", systemImage: "text.insert")
            }
            if isInQueue {
                Button { onMenuAction(.removeFromQueue) } label: {
                    Label("Remove from Queue", systemImage: "minus.circle")
                }
            } else {
                Button { onMenuAction(.addToQueue) } label: {
                    Label("Add to Queue", systemImage: "text.append")
                }
            }
            Button { onMenuAction(.addToPlaylist) } label: {
                Label("Add to Playlist…", systemImage: "text.badge.plus")
            }
            Divider()
            Button { onMenuAction(.download) } label: {
                // Same words the row's VoiceOver action uses (`:90`) and the
                // same words every other screen uses, via the one helper.
                Label(
                    EpisodeDownloadHelper.downloadLabel(isDownloaded: isDownloaded, isFailed: isDownloadFailed),
                    systemImage: EpisodeDownloadHelper.downloadIcon(isDownloaded: isDownloaded, isFailed: isDownloadFailed)
                )
            }
            Button { onMenuAction(.markPlayed) } label: {
                Label(
                    episode.isPlayed ? "Mark as Unplayed" : "Mark as Played",
                    systemImage: episode.isPlayed ? "circle" : "checkmark.circle"
                )
            }
            #if os(macOS)
            // Hide is a swipe action everywhere else, and a swipe is a trackpad gesture.
            Button { onMenuAction(.hide) } label: {
                Label(isHidden ? "Unhide" : "Hide", systemImage: isHidden ? "eye" : "eye.slash")
            }
            #endif
            Divider()
            Button { onMenuAction(.details) } label: {
                Label("Details", systemImage: "info.circle")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body)
                .foregroundColor(.secondary)
                .frame(width: 30, height: 30)
        }
        .accessibilityLabel("More Actions")
        .macTooltip("More Actions")
    }
}
