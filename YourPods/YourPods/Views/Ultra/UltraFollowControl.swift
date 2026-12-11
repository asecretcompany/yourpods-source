import SwiftUI
import os

/// The decisions behind the follow switch, as pure functions (plan 4 task 4; the web's `UltraFollowControl.tsx`): why the switch cannot be
/// turned on, which notes sit under it, whether it ignores a tap, and whether a tap sends. Each returns an already-localized `String`.
enum UltraFollowGate {

    /// Why the podcast cannot be set to automatic, as text under the switch; nil when nothing stops it. A feed Ultra cannot process says why,
    /// in the unlock card's sentence for the reason, or "Ultra can't process this podcast." for a reason this build does not know (a
    /// "try again" would be no use under a switch that cannot be flipped). Otherwise a podcast outside the library says so. The text is
    /// display only: whether the switch is blocked is the switch's own (`UltraFollowSwitch`).
    static func why(feed: UltraFeedInfo?, inLibrary: Bool) -> String? {
        if let feed, !feed.supported {
            return UltraReasonCopy.knownSentence(for: feed.reason).map { String(localized: $0) } ?? UltraPageCopy.cannotProcess
        }
        return inLibrary ? nil : UltraPageCopy.notInLibrary
    }

    /// The lines under the switch: what the last tap led to first, then why the switch is unavailable, and never one in place of the other
    /// (a failed unfollow of a podcast that has left the library must not look as if nothing happened). `why` is shown only while the
    /// switch is off: an On switch is never blocked, and under one the sentence would be false (new episodes are being processed). The
    /// same sentence is not said twice.
    static func notes(refusal: String?, why: String?, isOn: Bool) -> [String] {
        var lines: [String] = []
        if let refusal { lines.append(refusal) }
        if !isOn, let why, !lines.contains(why) { lines.append(why) }
        return lines
    }

    /// Whether the switch ignores a tap. It is never `.disabled` (parity C12): a disabled control drops keyboard focus, and the switch is the
    /// thing to find again. While an answer is outstanding, offline or rate limited it ignores input in both states; a blocked podcast
    /// ignores it only while off, because a follow that exists can always be switched off.
    static func isInert(busy: Bool, blocked: Bool, isOn: Bool, connected: Bool, rateLimited: Bool) -> Bool {
        busy || (blocked && !isOn) || !connected || rateLimited
    }

    /// Whether a tap sends the request. Switching on needs the podcast in the library at the tap itself (it can have been removed on
    /// another device while the sheet or page stayed open); switching off does not, because a follow the server still holds must always be reachable.
    static func shouldSend(turningOn: Bool, inert: Bool, inLibraryNow: Bool) -> Bool {
        !inert && (!turningOn || inLibraryNow)
    }
}

/// One labelled switch that follows or unfollows a podcast at once (the web's `UltraFollowSwitch`). It is not optimistic: it
/// shows what the store last said, and ignores input while the server is being asked, so a double tap sends one request. It is never
/// `.disabled`: while busy, blocked, offline or rate limited it stays focusable, ignores the tap, and says why in its spoken value. Under it, the
/// paused line, the refusal of the last tap and `why`, as plain text.
///
/// `blocked` is the switch's own: the podcast is not in the library, or Ultra cannot process it. `why` is only the text for that.
/// A new refusal is announced once. The store is read through the optional key; the call site is the gate.
struct UltraFollowSwitch: View {
    let feedUrl: String
    let label: String
    let why: String?
    /// Whether the podcast is in the library, when the caller already knows (a list that read `libraryIndex()` once). Used only for what the
    /// switch draws; a tap re-reads the live library. Nil asks the store.
    var inLibrary: Bool? = nil

    @Environment(\.ultraStore) private var ultraStore
    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    var body: some View {
        if let store = ultraStore {
            content(store)
        }
    }

    @ViewBuilder
    private func content(_ store: UltraStore) -> some View {
        let key = UltraFeedKey.key(feedUrl)
        let busy = key.map { store.followBusy.contains($0) } ?? false
        let inLibrary = self.inLibrary ?? store.isInLibrary(feedUrl: feedUrl)
        let blocked = !inLibrary || store.feed(forFeedUrl: feedUrl)?.feed?.supported == false
        let isOn = store.isFollowing(feedUrl: feedUrl)
        let inert = UltraFollowGate.isInert(busy: busy, blocked: blocked, isOn: isOn, connected: store.isConnected, rateLimited: store.isRateLimited)
        let refusal = key.flatMap { store.followRefusal[$0] }.flatMap { UltraPageCopy.followRefusal($0) }
        let notes = UltraFollowGate.notes(refusal: refusal, why: why, isOn: isOn)
        VStack(alignment: .leading, spacing: 4) {
            let ultraOnly = store.servesUltraOnly
            ultraOnlyHint(Toggle(label, isOn: Binding(
                get: { store.isFollowing(feedUrl: feedUrl) },
                set: { turningOn in change(turningOn, in: store) }
            ))
            .accessibilityValue(UltraPageCopy.followValue(busy: busy, inert: inert, isOn: isOn)), ultraOnly: ultraOnly)
            // For the account used for Ultra only: removing the podcast elsewhere does not stop it. It is also the switch's
            // hint; the line stays its own element too, for a listener who has hints turned off.
            if ultraOnly {
                Text(UltraChoiceCopy.followNote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if store.follow(feedUrl: feedUrl)?.pausedSince != nil, let renewsOn = store.credits?.refillAt {
                Text(UltraPageCopy.paused(renewsOn: renewsOn))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(notes, id: \.self) { note in
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: refusal) { _, now in
            if let now { AccessibilityNotification.Announcement(now).post() }
        }
    }

    /// The switch, with the Ultra-only line as its hint when the store serves the account used for Ultra only.
    @ViewBuilder
    private func ultraOnlyHint(_ toggle: some View, ultraOnly: Bool) -> some View {
        if ultraOnly {
            toggle.accessibilityHint(String(localized: UltraChoiceCopy.followNote))
        } else {
            toggle
        }
    }

    /// A change of the switch: decided against the store as it is now (not as the body last drew it), then sent through the store's action.
    private func change(_ turningOn: Bool, in store: UltraStore) {
        let key = UltraFeedKey.key(feedUrl)
        let busy = key.map { store.followBusy.contains($0) } ?? false
        let blocked = !store.isInLibrary(feedUrl: feedUrl) || store.feed(forFeedUrl: feedUrl)?.feed?.supported == false
        let inert = UltraFollowGate.isInert(busy: busy, blocked: blocked, isOn: store.isFollowing(feedUrl: feedUrl),
                                            connected: store.isConnected, rateLimited: store.isRateLimited)
        guard UltraFollowGate.shouldSend(turningOn: turningOn, inert: inert, inLibraryNow: store.isInLibrary(feedUrl: feedUrl)) else {
            Self.logger.debug("⟦ULTRA⟧ follow change ignored: turningOn=\(turningOn, privacy: .public) inert=\(inert, privacy: .public)")
            return
        }
        Task { await store.setFollowing(feedUrl: feedUrl, on: turningOn) }
    }
}

/// The switch as a podcast's settings show it (the web's `UltraFollowControl`): the switch with what blocks it, then the plain
/// cost sentence, then what the setting does. The call site draws it only while Ultra is on and the podcast is in the library.
struct UltraFollowControl: View {
    let feedUrl: String

    @Environment(\.ultraStore) private var ultraStore

    var body: some View {
        if let store = ultraStore {
            let why = UltraFollowGate.why(feed: store.feed(forFeedUrl: feedUrl)?.feed, inLibrary: store.isInLibrary(feedUrl: feedUrl))
            UltraFollowSwitch(feedUrl: feedUrl, label: UltraPageCopy.autoLabel, why: why)
            Text(UltraPageCopy.costUnknown)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(UltraPageCopy.standing)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}
