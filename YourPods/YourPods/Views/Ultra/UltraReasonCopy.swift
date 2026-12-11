import Foundation

/// The words of the unlock card, through the string catalog.
///
/// The English is the web's (`reasons`, `stages`, `card`, `page`); the working note promises
/// the notice that `UltraNoticeBanner` sends. `sentence(for:)` and `stageWord(for:)` switch on the server's machine
/// words; a localized sentence is never compared or stored, and the server's own English `error` text is never shown.
/// Nothing here says "credits": the word is "allowance".
///
/// `sentence(for:)` and `stageWord(for:)` return a `LocalizedStringResource`, which `LocalizedKeyCatalogGuardTests` does not
/// scan, so `UltraCopyGuardTests` is what proves every key below is in the catalog in six languages.
enum UltraReasonCopy {

    // MARK: Reasons

    /// The one sentence for a server `reason`. A reason this build does not know, an absent one and `attempt_timeout`
    /// all read as the generic sentence.
    static func sentence(for reason: String?) -> LocalizedStringResource {
        knownSentence(for: reason) ?? LocalizedStringResource("ultra.reasons.generic", defaultValue: "Something went wrong while processing this episode.",
                                                              comment: "Keyed by a reason word the server sends; that word is never shown or translated. Shown on the unlock card (and spoken by VoiceOver) for any failure whose reason is missing or not one of the others.")
    }

    /// The sentence for a reason this build knows, nil for any other word (an absent one, `attempt_timeout`, a future one, a client
    /// failure). This switch is the one list of known reasons: `sentence(for:)` falls back to the generic sentence on nil, and the follow
    /// switch's refusal line falls back to its own "That didn't work" instead, because no episode is involved there.
    static func knownSentence(for reason: String?) -> LocalizedStringResource? {
        switch reason {
        case "private_feed":
            LocalizedStringResource("ultra.reasons.privateFeed", defaultValue: "Ultra works with public podcasts during the public preview. This one is private or paid.",
                                     comment: "Keyed by a reason word the server sends; that word is never shown or translated. Shown on the unlock card (and spoken by VoiceOver) when the podcast is private or paid, so Ultra cannot process it.")
        case "unsupported_language":
            LocalizedStringResource("ultra.reasons.unsupportedLanguage", defaultValue: "Ultra works with podcasts in English for now. More languages are coming soon.",
                                     comment: "Keyed by a reason word the server sends; that word is never shown or translated. Shown on the unlock card (and spoken by VoiceOver) when the podcast is not in English.")
        case "no_guid":
            LocalizedStringResource("ultra.reasons.noGuid", defaultValue: "This episode can't be processed. Its podcast doesn't publish the details Ultra needs to identify it.",
                                     comment: "Keyed by a reason word the server sends; that word is never shown or translated. Shown on the unlock card (and spoken by VoiceOver) when the podcast does not publish the identifier Ultra needs to tell this episode apart.")
        case "not_in_feed", "guid_not_in_feed":
            LocalizedStringResource("ultra.reasons.notInFeed", defaultValue: "The podcast no longer lists this episode, or it has no audio, so Ultra can't process it.",
                                     comment: "Keyed by a reason word the server sends; that word is never shown or translated. Shown on the unlock card (and spoken by VoiceOver) when the podcast's feed no longer lists the episode, or the episode has no audio.")
        case "blocked":
            LocalizedStringResource("ultra.reasons.blocked", defaultValue: "The publisher has asked us not to process this podcast.",
                                     comment: "Keyed by a reason word the server sends; that word is never shown or translated. Shown on the unlock card (and spoken by VoiceOver) when the podcast's publisher has asked not to have it processed.")
        case "too_large":
            LocalizedStringResource("ultra.reasons.tooLarge", defaultValue: "This episode is too long to process.",
                                     comment: "Keyed by a reason word the server sends; that word is never shown or translated. Shown on the unlock card (and spoken by VoiceOver) when the episode's audio is too long or too large for Ultra to process.")
        case "robots_disallow":
            LocalizedStringResource("ultra.reasons.robotsDisallow", defaultValue: "The publisher's site doesn't allow automated downloads.",
                                     comment: "Keyed by a reason word the server sends; that word is never shown or translated. Shown on the unlock card (and spoken by VoiceOver) when the publisher's website does not allow automated downloads of its audio.")
        case "enclosure_unavailable":
            LocalizedStringResource("ultra.reasons.enclosureUnavailable", defaultValue: "The podcast's server refused our download.",
                                     comment: "Keyed by a reason word the server sends; that word is never shown or translated. Shown on the unlock card (and spoken by VoiceOver) when the podcast's server refused to hand over the audio.")
        case "feed_gone", "feed_unreachable":
            LocalizedStringResource("ultra.reasons.feedUnreachable", defaultValue: "We couldn't reach this podcast. Try again later.",
                                     comment: "Keyed by a reason word the server sends; that word is never shown or translated. Shown on the unlock card (and spoken by VoiceOver) when the podcast's feed could not be reached.")
        case "worker_unavailable":
            LocalizedStringResource("ultra.reasons.serviceUnavailable", defaultValue: "Ultra was unavailable for a while, so this episode wasn't processed. Try again now.",
                                     comment: "Keyed by a reason word the server sends; that word is never shown or translated. Shown on the unlock card (and spoken by VoiceOver) when Ultra itself was unavailable for days, so the episode was released without being processed and can be tried again now.")
        default:
            nil
        }
    }

    // MARK: Stages

    /// The word for a processing `stage`. A stage this build does not know reads as "Queued".
    static func stageWord(for stage: String) -> LocalizedStringResource {
        switch stage {
        case "downloading":
            LocalizedStringResource("ultra.stages.downloading", defaultValue: "Downloading",
                                     comment: "Keyed by a stage word the server sends; that word is never shown or translated. A short status label, no full stop. Step of processing shown on the unlock card: the episode's audio is being fetched.")
        case "transcribing":
            LocalizedStringResource("ultra.stages.transcribing", defaultValue: "Transcribing",
                                     comment: "Keyed by a stage word the server sends; that word is never shown or translated. A short status label, no full stop. Step of processing shown on the unlock card: the speech is being turned into text.")
        case "analysing":
            LocalizedStringResource("ultra.stages.analysing", defaultValue: "Analysing",
                                     comment: "Keyed by a stage word the server sends; that word is never shown or translated. A short status label, no full stop. Step of processing shown on the unlock card: the transcript is being analysed for the summary, key points and moments.")
        case "uploading":
            LocalizedStringResource("ultra.stages.uploading", defaultValue: "Finishing",
                                     comment: "Keyed by a stage word the server sends; that word is never shown or translated. A short status label, no full stop. Step of processing shown on the unlock card: the last step, saving the results. The server calls it uploading, the listener reads it as finishing.")
        default:
            LocalizedStringResource("ultra.stages.queued", defaultValue: "Queued",
                                     comment: "Keyed by a stage word the server sends; that word is never shown or translated. A short status label, no full stop. Step of processing shown on the unlock card: waiting its turn. Also the word for any step this version does not know.")
        }
    }

    // MARK: The allowance

    /// The card's body when the allowance is too low. The renewal date names its month ("Nov 1, 2026", "1 Nov 2026"): an
    /// all-numeric date was read as a date gone by. With no date the body is the sentence without one, never
    /// "renews on ." and never a placeholder. `locale` and `timeZone` are for tests; the app uses the user's.
    static func creditsBody(refillAt: Date?, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let refillAt else {
            return String(localized: "ultra.card.creditsBodyNoDate", defaultValue: "This episode needs more than you have left.", locale: locale,
                          comment: "Body of the unlock card when the allowance is too low for this episode and the renewal date is not known: the sentence of 'ultra.card.creditsBody' without its date sentence.")
        }
        let date = UltraDate.named(refillAt, locale: locale, timeZone: timeZone)
        return String(localized: "ultra.card.creditsBody", defaultValue: "This episode needs more than you have left. Your allowance renews on \(date).", locale: locale,
                      comment: "Body of the unlock card when the allowance is too low for this episode. Argument 1 is the date the allowance renews, written with the month's name, e.g. 'Nov 1, 2026'. Never call the allowance credits.")
    }
}
