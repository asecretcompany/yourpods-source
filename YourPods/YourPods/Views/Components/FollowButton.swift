import os
import SwiftUI

// MARK: - Model

/// One row's Follow button: follows a show in one press, from a search result or a Top Shows card.
///
/// A press while the show is being added, or once it is followed, does nothing, so a double press adds the show once.
/// A cancelled add (the profile changed while it ran) leaves the row ready to follow again; a show that asks for a
/// password becomes `.needsPassword`, which the view hands to the import review; any other failure is `.failed`, and the
/// next press tries again. There is no unfollow here.
@MainActor @Observable final class RowFollowModel {
    /// Where one row's follow stands: ready, adding, in the library, refused for want of a password, or failed for another reason.
    enum Phase: Equatable { case idle, following, followed, needsPassword, failed }

    /// The row's phase. The library has the last word on "followed" (`shownPhase(isFollowed:modelPhase:)`).
    private(set) var phase: Phase
    @ObservationIgnored private let add: @MainActor (String) async throws -> Void

    /// `isFollowed` is whether the library holds the show when the model is made; `add` subscribes to a feed address.
    init(isFollowed: Bool, add: @escaping @MainActor (String) async throws -> Void) {
        phase = isFollowed ? .followed : .idle
        self.add = add
    }

    /// Adds the show at `feedUrl`. Ignored while `.following` or `.followed`.
    func follow(feedUrl: String) async {
        guard phase != .following, phase != .followed else {
            Self.logger.debug("⟦GETSTARTED⟧ Follow: pressed while \(self.phase == .following ? "following" : "followed", privacy: .public); ignored")
            return
        }
        phase = .following
        do {
            try await add(feedUrl)
            phase = .followed
            Self.logger.info("⟦GETSTARTED⟧ Follow: followed")
        } catch is CancellationError {
            phase = .idle
            Self.logger.info("⟦GETSTARTED⟧ Follow: cancelled; the row can follow again")
        } catch {
            // The feed address is never logged: it can carry a username and password.
            let problem = ImportProblem.classify(error)
            phase = problem == .needsPassword ? .needsPassword : .failed
            Self.logger.error("⟦GETSTARTED⟧ Follow: failed (\(String(describing: problem), privacy: .public))")
        }
    }

    /// The library changed under the row: the show was followed or unfollowed by another route (Library, the preview, a sync).
    /// A followed show leaves a stale failure behind; an unfollowed one makes the row ready to follow again. An add in progress
    /// decides for itself.
    func libraryChanged(isFollowed: Bool) {
        guard phase != .following else {
            Self.logger.debug("⟦GETSTARTED⟧ Follow: the library changed while adding; the add decides")
            return
        }
        if isFollowed {
            phase = .followed
        } else if phase == .followed {
            phase = .idle
            Self.logger.info("⟦GETSTARTED⟧ Follow: unfollowed elsewhere; the row can follow again")
        }
    }

    /// What the row shows: the library is the truth for "followed"; otherwise the row's own model, or ready to follow.
    static func shownPhase(isFollowed: Bool, modelPhase: Phase?) -> Phase {
        isFollowed ? .followed : (modelPhase ?? .idle)
    }

    /// Following and followed take no press. Needs-password takes one only when there is an importer to hand the show to;
    /// without one the row says what is wrong and stays dimmed, rather than offering a press that does nothing.
    static func isPressable(_ phase: Phase, hasImporter: Bool) -> Bool {
        switch phase {
        case .idle, .failed: return true
        case .needsPassword: return hasImporter
        case .following, .followed: return false
        }
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "getStarted")
}

// MARK: - Words

/// What the Follow button shows and says. Every member is `String(localized:)`, a switch of such, or
/// `ImportStrings.reason(_:)` (itself `String(localized:)`).
enum FollowCopy {
    /// The button's visible word.
    static var follow: String {
        String(localized: "follow.button", defaultValue: "Follow",
               comment: "Button on a podcast search result or Top Shows card that follows the show in one step.")
    }

    /// VoiceOver: "Follow {title}".
    static func followLabel(_ title: String) -> String {
        String(localized: "follow.a11y.follow", defaultValue: "Follow \(title)",
               comment: "VoiceOver label of the Follow button on a podcast search result or Top Shows card. Argument 1 is the podcast's title.")
    }

    /// VoiceOver: "Following {title}".
    static func followingLabel(_ title: String) -> String {
        String(localized: "follow.a11y.following", defaultValue: "Following \(title)",
               comment: "VoiceOver label once the listener follows a podcast from a search result or Top Shows card. Argument 1 is the podcast's title.")
    }

    /// What a followed row shows in place of the button.
    static var followed: String {
        String(localized: "follow.followed", defaultValue: "Following",
               comment: "Shown on a podcast search result once the listener follows the show. A status, not a button.")
    }

    /// VoiceOver's state while the show is being added.
    static var inProgress: String {
        String(localized: "follow.a11y.inProgress", defaultValue: "In progress",
               comment: "VoiceOver value of the Follow button while the podcast is being added. Spoken after \"Follow {podcast title}\".")
    }

    /// Shown, and spoken, when following failed; the next press tries again.
    static var failed: String {
        String(localized: "follow.failed", defaultValue: "Couldn’t follow. Try again.",
               comment: "Shown on a podcast search result or Top Shows card when following the show failed. The button retries.")
    }

    /// Shown, and spoken, when the show asks for a username and password.
    static var needsPassword: String { ImportStrings.reason(.needsPassword) }

    /// VoiceOver's hint when the show needs a password: the press opens the import review, where the password is entered.
    static var passwordHint: String {
        String(localized: "follow.a11y.passwordHint", defaultValue: "Opens a review where you can enter this podcast’s password.",
               comment: "VoiceOver hint of the Follow button on a podcast search result or Top Shows card when the podcast asks for a username and password. Activating it opens the import review.")
    }

    /// The button's VoiceOver hint: only when the show needs a password and there is somewhere to enter it.
    static func hint(phase: RowFollowModel.Phase, hasImporter: Bool) -> String {
        phase == .needsPassword && hasImporter ? passwordHint : ""
    }

    /// The words a search row shows under the show's title: what went wrong, or nothing.
    static func message(_ phase: RowFollowModel.Phase) -> String? {
        switch phase {
        case .failed: return failed
        case .needsPassword: return needsPassword
        case .idle, .following, .followed: return nil
        }
    }

    /// The button's VoiceOver label in each phase.
    static func label(phase: RowFollowModel.Phase, title: String) -> String {
        switch phase {
        case .followed: return followingLabel(title)
        case .idle, .following, .needsPassword, .failed: return followLabel(title)
        }
    }

    /// The button's VoiceOver value in each phase: what is happening, or what went wrong. Empty when there is nothing to add.
    static func value(phase: RowFollowModel.Phase) -> String {
        switch phase {
        case .following: return inProgress
        case .failed: return failed
        case .needsPassword: return needsPassword
        case .idle, .followed: return ""
        }
    }
}

// MARK: - View

/// Where a Follow button is drawn.
enum FollowButtonStyle {
    /// Beside a search result's preview button. What went wrong is written under the title, so the capsule stays compact.
    case row
    /// Over a Top Shows card's artwork: an icon, with what went wrong in the capsule itself.
    case overlay
}

/// Follow, beside (never inside) the control that opens a show's preview: a search result row (`.row`, which lays out the
/// `preview` it is given) or a Top Shows card, over its artwork (`.overlay`).
///
/// Whether the show is followed is read here, in this view's own scope, so a change to the library re-renders the buttons
/// and not the list around them. Followed is shown as a disabled control: there is no unfollow, and VoiceOver hears
/// "Following {title}, dimmed" rather than a button that ignores activation.
struct FollowButton<Preview: View>: View {
    let feedUrl: String
    let title: String
    let style: FollowButtonStyle
    let preview: Preview

    /// `preview` is the row's open-preview control; Follow is laid out beside it, never inside it.
    init(feedUrl: String, title: String, style: FollowButtonStyle = .row, @ViewBuilder preview: () -> Preview) {
        self.feedUrl = feedUrl
        self.title = title
        self.style = style
        self.preview = preview()
    }

    // Read as optionals: a Mac sheet inherits no environment, and a missing object must hide the button, not trap.
    @Environment(PodcastManager.self) private var podcastManager: PodcastManager?
    @Environment(NavigationState.self) private var navigationState: NavigationState?
    @Environment(\.podcastImporter) private var podcastImporter
    @State private var model: RowFollowModel?

    var body: some View {
        if let podcastManager {
            let isFollowed = podcastManager.subscriptions.contains { $0.url == feedUrl }
            let phase = RowFollowModel.shownPhase(isFollowed: isFollowed, modelPhase: model?.phase)
            let hasImporter = podcastImporter != nil
            let control = FollowControl(phase: phase, style: style, title: title,
                                        isPressable: RowFollowModel.isPressable(phase, hasImporter: hasImporter),
                                        hasImporter: hasImporter) {
                press(manager: podcastManager, isFollowed: isFollowed)
            }
            Group {
                if style == .row {
                    FollowRowLayout(phase: phase, control: control, preview: preview)
                } else {
                    control
                }
            }
            .onChange(of: isFollowed) { _, followed in
                model?.libraryChanged(isFollowed: followed)
            }
        } else {
            preview
        }
    }

    // MARK: Actions

    private func press(manager: PodcastManager, isFollowed: Bool) {
        if model?.phase == .needsPassword {
            handOffForPassword()
            return
        }
        let model = self.model ?? RowFollowModel(isFollowed: isFollowed) { url in
            try await manager.addSubscription(url: url)
        }
        self.model = model
        let title = title
        Task { @MainActor in
            let before = model.phase
            await model.follow(feedUrl: feedUrl)
            guard before != .following, before != .followed else { return }    // the model ignored this press and logged it
            switch model.phase {
            case .followed:
                AccessibilityNotification.Announcement(FollowCopy.followingLabel(title)).post()
            case .failed:
                AccessibilityNotification.Announcement(FollowCopy.failed).post()
            case .needsPassword:
                AccessibilityNotification.Announcement(FollowCopy.needsPassword).post()
                handOffForPassword()
            case .idle, .following:
                break
            }
        }
    }

    /// The import review checks the show, and its Can't Add list is where a username and password are entered. The review is
    /// presented by the root, which can't show it while the hidden-destination sheet is up, so that sheet closes first.
    private func handOffForPassword() {
        guard let importer = podcastImporter else {
            Self.logger.error("⟦GETSTARTED⟧ Follow: the show needs a password and this window has no importer; the row says so")
            return
        }
        let candidates = [ImportCandidate(feedURL: feedUrl, origin: .link)]
        Self.logger.info("⟦GETSTARTED⟧ Follow: the show needs a password; handing it to the import review")
        if let navigationState {
            navigationState.performClosingModal { importer.begin(candidates) }
        } else {
            importer.begin(candidates)
        }
    }

    private static var logger: Logger { Logger(subsystem: "com.yourpods", category: "getStarted") }
}

extension FollowButton where Preview == EmptyView {
    /// Follow on its own, as a Top Shows card draws it over its artwork.
    init(feedUrl: String, title: String, style: FollowButtonStyle = .row) {
        self.init(feedUrl: feedUrl, title: title, style: style) { EmptyView() }
    }
}

/// The Follow control itself, with no environment: the press, its VoiceOver label, value and hint, and the Mac tooltip.
struct FollowControl: View {
    let phase: RowFollowModel.Phase
    let style: FollowButtonStyle
    let title: String
    let isPressable: Bool
    let hasImporter: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            // Needs-password with nowhere to enter it is the one disabled phase that looks like it takes a press: its icon and
            // fill are dimmed, and its words are not.
            FollowButtonLabel(phase: phase, style: style, dimmed: phase == .needsPassword && !isPressable)
        }
        .buttonStyle(UndimmedButtonStyle())
        .disabled(!isPressable)
        .accessibilityLabel(FollowCopy.label(phase: phase, title: title))
        .accessibilityValue(FollowCopy.value(phase: phase))
        .accessibilityHint(FollowCopy.hint(phase: phase, hasImporter: hasImporter))
        .macTooltip(FollowCopy.label(phase: phase, title: title))
    }
}

/// `.plain` without its disabled dimming: "Following" and "Needs a password." are states to read, and the disabled trait
/// already tells VoiceOver the control takes no press.
private struct UndimmedButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// A search row: the preview control and Follow side by side, siblings. At accessibility text sizes Follow moves under the
/// preview, so the title keeps the width.
struct FollowRowLayout<Control: View, Preview: View>: View {
    let phase: RowFollowModel.Phase
    let control: Control
    let preview: Preview
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let stacked = dynamicTypeSize.isAccessibilitySize
        VStack(alignment: .leading, spacing: 0) {
            if stacked {
                preview
                control.padding(.horizontal)
            } else {
                HStack(spacing: 0) {
                    preview
                    control.padding(.trailing)
                }
            }
            // What went wrong goes on its own line under the title, so the capsule stays an icon and the title keeps its width.
            if let message = FollowCopy.message(phase) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, stacked ? SearchRowMetrics.inset : SearchRowMetrics.textLeading)    // under the title
                    .padding(.trailing)
                    .padding(.bottom, 8)
                    // VoiceOver hears these words as the Follow button's value; they are not a third element.
                    .accessibilityHidden(true)
            }
        }
    }
}

/// What the Follow button draws in each phase, with no environment, so its size can be measured (`FollowButtonLabelTests`).
struct FollowButtonLabel: View {
    let phase: RowFollowModel.Phase
    let style: FollowButtonStyle
    /// Draws the icon and the fill at half strength, never the words.
    var dimmed = false

    var body: some View {
        // A row shows "Follow" or "Following" beside the icon, and an icon alone when something went wrong: those words go
        // under the title (`FollowRowLayout`). Over artwork it is the reverse: an icon, with what went wrong in the capsule,
        // capped so it wraps. A max-only frame fills its cap, so it is applied to those words alone.
        let isLong = phase == .failed || phase == .needsPassword
        let showsText = style == .row ? !isLong : isLong
        let cap: CGFloat? = style == .overlay && isLong ? 124 : nil
        HStack(spacing: 6) {
            icon(for: phase)
                .foregroundStyle(Self.tint(phase))
                .opacity(dimmed ? 0.5 : 1)
            if showsText {
                Text(text(for: phase))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(style == .row ? .subheadline.weight(.semibold) : (showsText ? .caption.weight(.semibold) : .body.weight(.semibold)))
        .foregroundStyle(Self.wordColor(phase))
        .padding(.horizontal, showsText && style == .row ? 12 : 8)
        .padding(.vertical, 6)
        .frame(maxWidth: cap)
        .background {
            if style == .overlay {
                Capsule().fill(.regularMaterial).opacity(dimmed ? 0.5 : 1)
            } else {
                Capsule().fill(Self.tint(phase).opacity(Self.fillOpacity * (dimmed ? 0.5 : 1)))
            }
        }
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func icon(for phase: RowFollowModel.Phase) -> some View {
        switch phase {
        case .following:
            ProgressView().controlSize(.small)
        case .idle:
            Image(systemName: "plus")
        case .followed:
            Image(systemName: "checkmark")
        case .failed:
            Image(systemName: "arrow.clockwise")
        case .needsPassword:
            Image(systemName: "lock")
        }
    }

    private func text(for phase: RowFollowModel.Phase) -> String {
        switch phase {
        case .idle, .following: return FollowCopy.follow
        case .followed: return FollowCopy.followed
        case .failed: return FollowCopy.failed
        case .needsPassword: return FollowCopy.needsPassword
        }
    }

    /// How strongly a row capsule is filled with its phase's colour.
    static let fillOpacity = 0.14

    /// The colour of the words.
    /// The words are `.primary` in every phase, so they read at AA contrast on any capsule, "Following" included; the phase's
    /// colour stays on the icon and the fill.
    static func wordColor(_ phase: RowFollowModel.Phase) -> Color {
        .primary
    }

    /// The phase's colour: the icon, and a row capsule's fill.
    static func tint(_ phase: RowFollowModel.Phase) -> Color {
        switch phase {
        case .idle, .following: return .accentColor
        case .followed: return .secondary
        case .failed: return .red
        case .needsPassword: return .orange
        }
    }
}
