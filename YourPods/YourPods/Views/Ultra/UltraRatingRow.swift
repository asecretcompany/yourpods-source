import SwiftUI

/// Which reason link the row shows.
enum UltraReasonAction: Equatable {
    case add, edit
}

/// What the reason field under the thumbs holds.
enum UltraReasonField: Equatable {
    /// Not open.
    case closed
    /// A thumbs-down not yet sent: the field asks for its reason, and nothing goes out until Send.
    case down
    /// The reason of the vote already stored.
    case editing
}

/// One step a thumb's tap leads to.
enum UltraThumbStep: Equatable {
    /// The reason field closes; whatever it held is not sent.
    case close
    /// The stored vote is cleared (the dated DELETE).
    case clear
    /// A thumbs-up is cast (the POST).
    case castUp
    /// The reason field opens for a thumbs-down, focused. Nothing is sent.
    case openDown
    /// The just-cast thumbs-up's optional reason opens, empty and not focused.
    case openUpReason
}

/// A thumbs-down asks for its reason: a thumbs-down is sent only with its reason, a
/// thumbs-up stays one tap. Pure, so every rule is a row of a table test.
enum UltraThumbFlow {
    /// What choosing `rating` does, given the vote stored and the field open. As the web's `UltraRating.tsx`:
    /// - 👎 with its unsent field open closes the field and sends nothing.
    /// - The stored thumb tapped again clears the vote.
    /// - 👎 over a stored 👍 clears it at once, then opens the 👎's field; 👎 with no vote only opens the field.
    /// - 👍 otherwise is cast at once (over an unsent 👎 or a stored 👎 too), and its optional field opens.
    /// An open field closes first, so an old reason is never carried over to the other thumb.
    static func steps(choosing rating: UltraRating, stored: UltraRating?, field: UltraReasonField) -> [UltraThumbStep] {
        if rating == .down, field == .down { return [.close] }
        let closeFirst: [UltraThumbStep] = field == .closed ? [] : [.close]
        if stored == rating { return closeFirst + [.clear] }
        switch rating {
        case .down:
            return closeFirst + (stored == .up ? [.clear, .openDown] : [.openDown])
        case .up:
            return closeFirst + [.castUp, .openUpReason]
        }
    }

    /// Whether Send is enabled for `text` in a field for `rating`, over the reason `stored` (nil for none, and for an unsent 👎). A 👎
    /// needs more than white space, and a change; a 👍 needs a change, emptying its reason included.
    static func canSend(_ text: String, rating: UltraRating, stored: String?) -> Bool {
        let cleaned = UltraVote.cleanedComment(text)
        switch rating {
        case .down: return cleaned != nil && cleaned != stored
        case .up: return cleaned != stored
        }
    }

    /// The thumb drawn as chosen: the 👎 while its unsent field is open, otherwise the stored vote's.
    static func shown(stored: UltraRating?, field: UltraReasonField) -> UltraRating? {
        field == .down ? .down : stored
    }
}

/// The thumbs under one Ultra section, beside its AI caveat: "Helpful?",
/// a thumbs up and a thumbs down, and the reason field under them, as the web's `UltraRating.tsx` draws it.
///
/// A thumbs-up is sent on the tap and its optional reason opens, empty and not focused. A thumbs-down sends nothing on the tap: the
/// thumb shows chosen and the reason field opens focused, and only Send, once the field holds more than white space, sends the vote
/// with its reason. What each tap does is `UltraThumbFlow.steps`. Once there is a vote and the field is closed, a link adds or edits
/// its reason.
///
/// Reads the book from the optional `\.ultraVotes` key and draws nothing without one. The thumbs line wraps to two lines when one
/// does not fit (large Dynamic Type, a narrow Mac window), and every text on it is held to one line so a squeezed row never wraps
/// between characters.
struct UltraRatingRow: View {
    let target: UltraVoteTarget
    /// The language of the Ultra text on screen when it is a translation; nil for the original.
    let shownLanguage: String?

    @Environment(\.ultraVotes) private var votes
    /// What the reason field holds: closed, an unsent thumbs-down, or the stored vote's reason.
    @State private var field: UltraReasonField = .closed
    @State private var text = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        if let votes {
            let vote = votes.vote(for: target)
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        thumbs(vote: vote, votes: votes)
                        reasonLink(vote)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        thumbs(vote: vote, votes: votes)
                        reasonLink(vote)
                    }
                }
                if field != .closed, let rating = UltraThumbFlow.shown(stored: vote?.rating, field: field) {
                    reasonField(rating: rating, stored: field == .down ? nil : vote?.comment, votes: votes)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // A vote that changed elsewhere (a read, another screen) leaves a field it no longer describes.
            .onChange(of: vote?.rating) { _, rating in
                if field == .editing, rating == nil { close() }
            }
        }
    }

    private func thumbs(vote: UltraVote?, votes: UltraVoteBook) -> some View {
        let shown = UltraThumbFlow.shown(stored: vote?.rating, field: field)
        return HStack(spacing: 0) {
            // VoiceOver hears each button's own label and its section hint; the question is for the eye.
            Text(UltraRatingCopy.prompt)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .accessibilityHidden(true)
            thumb(.up, chosen: shown == .up, stored: vote?.rating, votes: votes)
            thumb(.down, chosen: shown == .down, stored: vote?.rating, votes: votes)
        }
    }

    private func thumb(_ rating: UltraRating, chosen: Bool, stored: UltraRating?, votes: UltraVoteBook) -> some View {
        Button {
            choose(rating, stored: stored, votes: votes)
        } label: {
            Image(systemName: Self.symbol(rating, chosen: chosen))
                .font(.body)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(chosen ? Color.accentColor : Color.secondary)
        .accessibilityLabel(UltraRatingCopy.label(rating))
        .accessibilityHint(UltraRatingCopy.hint(target.kind))
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .macTooltip(UltraRatingCopy.label(rating))
    }

    @ViewBuilder
    private func reasonLink(_ vote: UltraVote?) -> some View {
        if field == .closed, let action = Self.reasonAction(for: vote) {
            Button(action == .add ? UltraRatingCopy.addReason : UltraRatingCopy.editReason) {
                text = vote?.comment ?? ""
                field = .editing
                fieldFocused = true
            }
            .font(.caption)
            .buttonStyle(.borderless)
            .lineLimit(1)
            .frame(minHeight: 44)
        }
    }

    /// The reason field: its label, the text held at the cap while it is typed, the count of code points, the footer that says where
    /// the reason goes, and Send.
    private func reasonField(rating: UltraRating, stored: String?, votes: UltraVoteBook) -> some View {
        let canSend = UltraThumbFlow.canSend(text, rating: rating, stored: stored)
        return VStack(alignment: .leading, spacing: 4) {
            Text(UltraRatingCopy.reasonLabel(rating))
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(UltraRatingCopy.reasonLabel(rating), text: $text, axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.roundedBorder)
                .focused($fieldFocused)
                .accessibilityLabel(UltraRatingCopy.reasonLabel(rating))
                .onChange(of: text) { _, typed in
                    let held = UltraVote.capped(typed)
                    if held != typed { text = held }
                }
            HStack {
                Text(UltraRatingCopy.counter(for: text))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .accessibilityLabel(UltraRatingCopy.counterSpoken(for: text))
                Spacer(minLength: 8)
                Button(UltraRatingCopy.send) { send(rating: rating, votes: votes) }
                    .buttonStyle(.borderless)
                    .disabled(!canSend)
                    .frame(minHeight: 44)
            }
            Text(UltraRatingCopy.reasonFooter)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 4)
    }

    // MARK: Actions

    private func choose(_ rating: UltraRating, stored: UltraRating?, votes: UltraVoteBook) {
        for step in UltraThumbFlow.steps(choosing: rating, stored: stored, field: field) {
            switch step {
            case .close:
                close()
            case .clear:
                votes.clear(target)
            case .castUp:
                votes.cast(.up, comment: nil, on: target, shownLanguage: shownLanguage)
            case .openDown:
                text = ""
                field = .down
                fieldFocused = true
            case .openUpReason:
                text = ""
                field = .editing
                fieldFocused = false
            }
        }
    }

    private func send(rating: UltraRating, votes: UltraVoteBook) {
        switch field {
        case .down:
            votes.cast(.down, comment: text, on: target, shownLanguage: shownLanguage)
        case .editing:
            votes.setReason(text, for: target)
        case .closed:
            return
        }
        close()
    }

    private func close() {
        field = .closed
        text = ""
        fieldFocused = false
    }

    // MARK: Logic

    /// "Add a reason" for a vote without one, "Edit reason" for one with a reason, nothing without a vote.
    static func reasonAction(for vote: UltraVote?) -> UltraReasonAction? {
        guard let vote, vote.rating != nil else { return nil }
        return vote.comment == nil ? .add : .edit
    }

    /// The thumb's symbol, filled when it is the listener's choice.
    static func symbol(_ rating: UltraRating, chosen: Bool) -> String {
        let base = rating == .up ? "hand.thumbsup" : "hand.thumbsdown"
        return chosen ? base + ".fill" : base
    }
}

/// The row's words. "Ultra" is a product name and is never translated.
enum UltraRatingCopy {
    static var prompt: String {
        String(localized: "ultra.rating.prompt", defaultValue: "Helpful?",
               comment: "Short question before a thumbs up and a thumbs down under a section made by Ultra (the summary, the topics or the moments): was this section helpful? Kept short; it shares a line with the two buttons.")
    }

    /// The thumb's VoiceOver label.
    static func label(_ rating: UltraRating) -> String {
        switch rating {
        case .up:
            String(localized: "ultra.rating.up", defaultValue: "Helpful",
                   comment: "VoiceOver label of the thumbs up under a section made by Ultra: the listener found the section helpful.")
        case .down:
            String(localized: "ultra.rating.down", defaultValue: "Not helpful",
                   comment: "VoiceOver label of the thumbs down under a section made by Ultra: the listener did not find the section helpful.")
        }
    }

    static func hint(_ kind: UltraRatingKind) -> String {
        switch kind {
        case .summary:
            String(localized: "ultra.rating.hint.summary", defaultValue: "Rates the summary.",
                   comment: "VoiceOver hint of the thumbs up and thumbs down under Ultra's summary and key points: the button rates that section.")
        case .topics:
            String(localized: "ultra.rating.hint.topics", defaultValue: "Rates the topics.",
                   comment: "VoiceOver hint of the thumbs up and thumbs down under Ultra's topics: the button rates that section.")
        case .moments:
            String(localized: "ultra.rating.hint.moments", defaultValue: "Rates the moments.",
                   comment: "VoiceOver hint of the thumbs up and thumbs down under Ultra's moments: the button rates that section.")
        case .chapters:
            String(localized: "ultra.rating.hint.chapters", defaultValue: "Rates the chapters.",
                   comment: "VoiceOver hint of the thumbs up and thumbs down under Ultra's chapter list and its claims: the button rates the chapters.")
        case .transcript:
            String(localized: "ultra.rating.hint.transcript", defaultValue: "Rates the transcript.",
                   comment: "VoiceOver hint of the thumbs up and thumbs down under Ultra's transcript and its speaker names: the button rates the transcript.")
        }
    }

    static var addReason: String {
        String(localized: "ultra.rating.addReason", defaultValue: "Add a reason",
               comment: "Button after the listener rated a section made by Ultra: opens a field to say in a sentence why.")
    }

    static var editReason: String {
        String(localized: "ultra.rating.editReason", defaultValue: "Edit reason",
               comment: "Button after the listener rated a section made by Ultra and gave a reason: opens the reason to change it.")
    }

    /// The reason field's label: a thumbs-down's reason is asked for; a thumbs-up's is thanked for and optional. The web's words.
    static func reasonLabel(_ rating: UltraRating) -> String {
        switch rating {
        case .down:
            String(localized: "ultra.rating.reason.down", defaultValue: "Tell us what was wrong",
                   comment: "Label of the field that opens after a thumbs down on a section made by Ultra: the thumbs down is sent only with this reason.")
        case .up:
            String(localized: "ultra.rating.reason.up", defaultValue: "Thanks! Tell us why (optional)",
                   comment: "Label of the field that opens after a thumbs up on a section made by Ultra: thanks the listener and asks, optionally, why it helped.")
        }
    }

    static var send: String {
        String(localized: "ultra.rating.send", defaultValue: "Send",
               comment: "Button under the reason field of an Ultra rating: sends the rating with its reason.")
    }

    /// Code points used of the 280, as the web shows it ("12/280"). Digits only, so it is not translated.
    static func counter(for text: String) -> String {
        "\(UltraVote.codePoints(text))/\(UltraVote.commentLimit)"
    }

    /// The counter as VoiceOver reads it.
    static func counterSpoken(for text: String) -> String {
        let used = UltraVote.codePoints(text)
        let limit = UltraVote.commentLimit
        return String(localized: "ultra.rating.counter.spoken", defaultValue: "\(used) of \(limit) characters",
                      comment: "VoiceOver reading of the counter under an Ultra rating's reason field: characters used of the most allowed, e.g. '12 of 280 characters'.")
    }

    static var reasonFooter: String {
        String(localized: "ultra.rating.reason.footer",
               defaultValue: "Sent with your rating and kept for 12 months to improve Ultra. Write in any language.",
               comment: "Under the reason field: the reason goes to YourPods with the thumbs up or down, is kept for 12 months and is used to improve Ultra. The listener may write in any language. 'Ultra' is a product name and is not translated.")
    }
}
