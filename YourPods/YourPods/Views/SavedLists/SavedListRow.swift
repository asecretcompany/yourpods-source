import SwiftUI

// MARK: - What a row of a playlist can do

/// Why a playlist row cannot be played or added to Up Next. Each case has the one sentence the row's alert shows.
enum SavedListUnavailableReason: Equatable {
    /// The server locked the row, or it is a topic or moment this device cannot queue (no Ultra).
    case needsUltra
    /// The row's kind is one this build does not know, or it names a clip it does not hold.
    case cannotPlay
    /// The server refused the row, so it stays on this device only (planner's call 6).
    case notAvailable

    /// The sentence the alert shows when the listener taps the row.
    var message: String {
        switch self {
        case .needsUltra:
            String(localized: "savedLists.unavailable.needsUltra", defaultValue: "Topics and moments need Ultra.",
                   comment: "Alert message when the listener selects a greyed-out topic or moment in a playlist: the row plays only with Ultra, the paid AI add-on. 'Topics' and 'moments' are the same words as the Topic and Moment badges. 'Ultra' is a product name and stays 'Ultra'. No link, no price.")
        case .cannotPlay:
            String(localized: "savedLists.unavailable.cannotPlay", defaultValue: "This item can't be played.",
                   comment: "Alert message when the listener selects a greyed-out playlist row that this version of the app does not know how to play. 'Item' is one row of a playlist.")
        case .notAvailable:
            String(localized: "savedLists.unavailable.notAvailable", defaultValue: "This item isn't available any more.",
                   comment: "Alert message when the listener selects a greyed-out playlist row that the server refused, for example an episode that no longer exists. 'Item' is one row of a playlist.")
        }
    }
}

/// Whether a playlist row plays and can go to Up Next, or is drawn greyed with a lock.
enum SavedListItemState: Equatable {
    case playable
    case unavailable(SavedListUnavailableReason)

    /// The row's state on this device. When several reasons apply, the one the listener can do nothing about wins, so
    /// "needs Ultra" never shows where Ultra would not help: refused, then an unknown kind (or a clip kind with no clip),
    /// then locked, then a topic or moment while `canQueueClips` is false, then a topic or moment whose run cannot be built
    /// (an empty or backwards range, or parts that break the topic rules), which Up Next calls "cannot play" too. The run
    /// check comes last on purpose: a row the server locked can arrive with its range unread (0 to 0) until Ultra returns
    /// it, and that row says Ultra, not "can't be played".
    static func of(_ item: SavedListItem, canQueueClips: Bool) -> SavedListItemState {
        if item.refused { return .unavailable(.notAvailable) }
        let isClipKind: Bool
        switch item.kind {
        case "episode":
            isClipKind = false
        case "moment", "topic":
            guard item.clip != nil else { return .unavailable(.cannotPlay) }
            isClipKind = true
        default:
            return .unavailable(.cannotPlay)
        }
        if item.locked || (isClipKind && !canQueueClips) { return .unavailable(.needsUltra) }
        if isClipKind, savedListRunLength(item) == nil { return .unavailable(.cannotPlay) }
        return .playable
    }
}

// MARK: - What a row shows

/// The title a row shows: a clip row's own title (the topic's or moment's), an episode row's episode title. A clip with no title
/// of its own reads as its episode.
func savedListRowTitle(_ item: SavedListItem) -> String {
    guard let clip = item.clip, !clip.title.isEmpty else { return item.title }
    return clip.title
}

/// How long a topic or moment runs, in whole seconds, or nil for an episode and for a clip whose ranges cannot play. A topic's
/// length is its parts added up, never `endSec - startSec`: its parts have gaps between them.
func savedListRunLength(_ item: SavedListItem) -> Int? {
    guard let clip = item.clip,
          let queueClip = QueueClip(id: clip.id, title: clip.title, startSec: clip.startSec, endSec: clip.endSec,
                                    parts: clip.parts, episodeGuid: item.episodeGuid) else { return nil }
    return UltraRun(queueClip: queueClip)?.totalSec
}

/// A run's length as the row writes it, spelled for the locale ("10 min, 10 sec").
func savedListRunLengthText(_ seconds: Int) -> String {
    Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
}

// MARK: - The caption under a playlist

/// The one line under a playlist's name when it needs one.
enum SavedListCaption: Equatable {
    /// The list is over the server's 100-list cap on its first upload (planner's call 7).
    case notSynced
    /// The list is on this device only, for now.
    case savedOn(SyncChoiceDevice)

    /// The line, in the listener's language.
    var text: String {
        switch self {
        case .notSynced:
            String(localized: "savedLists.caption.notSynced", defaultValue: "Not synced: you have 100 synced playlists",
                   comment: "Small grey line under a playlist's name when it is not being synced because the YourPods account already holds the most playlists it can (100). 'Synced' is the app's one verb for keeping data the same across devices. The listener keeps the playlist on this device.")
        case .savedOn(.iPhone):
            String(localized: "savedLists.caption.iPhone", defaultValue: "Saved on this iPhone",
                   comment: "Small grey line under a playlist's name when the playlist exists only on this iPhone and has not been synced with the listener's account. The playlist is feminine in some languages.")
        case .savedOn(.iPad):
            String(localized: "savedLists.caption.iPad", defaultValue: "Saved on this iPad",
                   comment: "Small grey line under a playlist's name when the playlist exists only on this iPad and has not been synced with the listener's account. The playlist is feminine in some languages.")
        case .savedOn(.mac):
            String(localized: "savedLists.caption.mac", defaultValue: "Saved on this Mac",
                   comment: "Small grey line under a playlist's name when the playlist exists only on this Mac and has not been synced with the listener's account. The playlist is feminine in some languages.")
        }
    }
}

/// The caption under `list`: the cap notice when it is blocked, the device it lives on when the current `account` has not synced
/// it (or there is no account), and nil for a list that has a base for `account`, which is in step with the server.
func savedListCaption(_ list: SavedList, account: String?, platform: SyncChoiceDevice) -> SavedListCaption? {
    if list.uploadBlocked { return .notSynced }
    if let account, list.bases[account] != nil { return nil }
    return .savedOn(platform)
}

// MARK: - VoiceOver

/// The one label of a playlist row: the title, the podcast, and what kind of row it is ("Topic", "Moment", or "Locked" for a row
/// that is unavailable). A topic or moment reads as an Up Next clip row does, with its length.
func savedListRowAccessibilityLabel(_ item: SavedListItem, state: SavedListItemState) -> String {
    let title = savedListRowTitle(item)
    if case .unavailable = state {
        return String(localized: "savedLists.a11y.row.locked", defaultValue: "\(title), \(item.podcastTitle), Locked",
                      comment: "VoiceOver label for a greyed-out playlist row, read as one element: the row is locked, or cannot be played here. Argument 1 is the title of the episode, topic or moment, argument 2 the podcast's title; both are user content from the feed, never translated. 'Locked' is the spoken word for the lock icon, like the 'Locked' string. Positional specifiers: keep both, in any order.")
    }
    if item.clip != nil, let seconds = savedListRunLength(item) {
        return EpisodeAccessibility.clipRowLabel(isTopic: item.kind == "topic", clipTitle: title,
                                                 length: savedListRunLengthText(seconds), episodeTitle: item.title,
                                                 podcastTitle: item.podcastTitle)
    }
    return EpisodeAccessibility.cardLabel(title: title, podcastTitle: item.podcastTitle.isEmpty ? nil : item.podcastTitle,
                                          isNew: false)
}

/// What VoiceOver says a row does when activated: only an unavailable row has an activation, which tells why.
func savedListRowAccessibilityHint(_ state: SavedListItemState) -> String {
    guard case .unavailable = state else { return "" }
    return String(localized: "savedLists.a11y.row.unavailableHint", defaultValue: "Shows the reason",
                  comment: "VoiceOver hint on a greyed-out playlist row: activating it shows a message that says why the row cannot be played. A short phrase, not a sentence.")
}

// MARK: - The row

/// One item of a playlist: artwork, the title, the podcast, and for a topic or moment its tag and length. A row that is
/// `unavailable` is greyed with a lock. The row is one VoiceOver element.
///
/// What a row does is handed in: `onActivate`, `onPlay` and `onAddToUpNext` are nil where nothing is wired, and a nil one draws
/// no button trait and offers no action, so VoiceOver never lists a command that does nothing. Remove and Move are always there.
struct SavedListItemRow: View {
    let item: SavedListItem
    let state: SavedListItemState
    let canMoveUp: Bool
    let canMoveDown: Bool
    /// What a click, Space or Return on the row does; nil draws a plain row.
    var onActivate: (() -> Void)?
    var onPlay: (() -> Void)?
    var onAddToUpNext: (() -> Void)?
    let onRemove: () -> Void
    let onMove: (RowMove.Direction) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isUnavailable: Bool { state != .playable }

    /// The tag of a topic or moment: the same words as Up Next's pill. Nil for an episode.
    private var clipKind: QueueClip.Kind? {
        guard item.clip != nil else { return nil }
        return item.kind == "topic" ? .topic : .moment
    }

    /// The tag and the length: side by side, and stacked at accessibility sizes, where the width goes to the text.
    private var tagLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
    }

    private var content: some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: URL(string: item.artUrl)) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
            }
            .frame(width: 50, height: 50)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .opacity(isUnavailable ? 0.5 : 1)

            VStack(alignment: .leading, spacing: 3) {
                Text(savedListRowTitle(item))
                    .font(.subheadline.bold())
                    .foregroundStyle(isUnavailable ? .secondary : .primary)
                    .lineLimit(2)
                Text(item.podcastTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let clipKind {
                    tagLayout {
                        UpNextClipBadge(text: UpNextClipRowText.badge(clipKind))
                        if let seconds = savedListRunLength(item) {
                            Text(savedListRunLengthText(seconds))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .opacity(isUnavailable ? 0.5 : 1)
                }
            }

            Spacer(minLength: 0)

            if isUnavailable {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Locked")
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    var body: some View {
        Group {
            if let onActivate {
                Button(action: onActivate) { content }
                    .buttonStyle(.plain)
            } else {
                content
                    #if os(macOS)
                    // No Button takes focus here, so without this the Mac keys below never reach a playable row (R57). Button-like:
                    // focused under keyboard navigation only, never by a click, and with no action of its own.
                    .focusable(interactions: .activate)
                    #endif
            }
        }
        .contextMenu {
            if state == .playable, let onPlay {
                Button(action: onPlay) { Label("Play", systemImage: "play.fill") }
            }
            if state == .playable, let onAddToUpNext {
                Button(action: onAddToUpNext) { Label("Add to Up Next", systemImage: "text.badge.plus") }
            }
            Button(role: .destructive, action: onRemove) { Label("Remove", systemImage: "minus.circle") }
            #if os(macOS)
            if canMoveUp {
                Button { onMove(.up) } label: { Label("Move Up", systemImage: "arrow.up") }
            }
            if canMoveDown {
                Button { onMove(.down) } label: { Label("Move Down", systemImage: "arrow.down") }
            }
            #endif
        }
        // MARK: VoiceOver
        // One element: the artwork, the tag and the lock are folded into the label. Play and Add to Up Next are offered only for a
        // playable row that has them wired. Remove and Move are always offered, and Move only where it can happen (an action that
        // silently does nothing is worse than none).
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(savedListRowAccessibilityLabel(item, state: state))
        .accessibilityHint(savedListRowAccessibilityHint(state))
        .accessibilityAddTraits(onActivate == nil ? [] : .isButton)
        .accessibilityActions {
            if state == .playable, let onPlay { Button("Play", action: onPlay) }
            if state == .playable, let onAddToUpNext { Button("Add to Up Next", action: onAddToUpNext) }
            Button("Remove", action: onRemove)
            if canMoveUp { Button("Move Up") { onMove(.up) } }
            if canMoveDown { Button("Move Down") { onMove(.down) } }
        }
        #if os(macOS)
        .modifier(SavedListRowKeyboard(canMoveUp: canMoveUp, canMoveDown: canMoveDown, onRemove: onRemove, onMove: onMove))
        #endif
    }
}

#if os(macOS)
/// The Mac keyboard path for a playlist row, as Up Next's rows have it. Delete removes the row. ⌥↑ and ⌥↓ move it. The keys fire
/// when the row has focus: a locked row's Button, or a playable row's own focus target (`.focusable(interactions: .activate)`,
/// R57). Either is reached with Tab once keyboard navigation (Full Keyboard Access) is on (a real-Mac check). The same moves are
/// VoiceOver actions on the row itself.
private struct SavedListRowKeyboard: ViewModifier {
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onRemove: () -> Void
    let onMove: (RowMove.Direction) -> Void

    func body(content: Content) -> some View {
        content
            .onDeleteCommand(perform: onRemove)
            // Arrow keys also carry .numericPad and .function, so never compare modifiers with ==. Mask to the four user modifiers.
            .onKeyPress(.upArrow, phases: [.down, .repeat]) { press in
                guard press.modifiers.intersection([.command, .control, .option, .shift]) == .option, canMoveUp else { return .ignored }
                onMove(.up)
                return .handled
            }
            .onKeyPress(.downArrow, phases: [.down, .repeat]) { press in
                guard press.modifiers.intersection([.command, .control, .option, .shift]) == .option, canMoveDown else { return .ignored }
                onMove(.down)
                return .handled
            }
    }
}
#endif
