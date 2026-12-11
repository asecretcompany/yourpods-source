import Foundation

/// The controls available under CarPlay's Now Playing screen.
///
/// Three are drawn in the row; everything else lives behind the system "more"
/// button. The order here is catalogue order, which is the order the more-sheet
/// lists the remainder in.
///
/// Two strings per control, deliberately: `title` names the control on the
/// settings screen and has room for a real phrase, while the CarPlay button
/// label lives in `CarPlayCopy` under a hard 54 pt budget. They are not the
/// same string and must not be merged.
enum CarPlayControlType: String, CaseIterable, Identifiable {
    case playbackRate
    case nextChapter
    case previousChapter
    case markPlayed
    case trimSilence
    case volumeBoost
    case favorite
    case sleepTimer

    var id: String { rawValue }

    /// Shipped on by default, for fresh installs and upgrades alike.
    ///
    /// Consequence, chosen rather than discovered: an existing CarPlay user
    /// loses Trim Silence and the −/+ pair from the visible row and gains Mark
    /// Played. Nothing is removed from the app — all of it is one tap away
    /// under "more", and any of it can be put back.
    static let defaultsOn: Set<CarPlayControlType> = [.playbackRate, .nextChapter, .markPlayed]

    /// How many may be drawn in the row at once. The fourth slot belongs to the
    /// system "more" button.
    ///
    /// `CPNowPlayingTemplate` accepts at most 5 buttons and spreads whatever it
    /// is given across the row; supplying 4 is what reproduces Apple Music's
    /// spacing rather than Apple Podcasts'.
    static let maxVisible = 3

    var icon: String {
        switch self {
        case .playbackRate:    return "speedometer"
        case .nextChapter:     return "forward.end.fill"
        case .previousChapter: return "backward.end.fill"
        case .markPlayed:      return "checkmark.circle"
        case .trimSilence:     return "waveform.path"
        case .volumeBoost:     return "speaker.wave.3"
        case .favorite:        return "star"
        case .sleepTimer:      return "moon.zzz"
        }
    }

    /// `LocalizedStringResource`, not `String` — see `QuickActionType.title`.
    /// A `String` here would bind the non-localizing overload at every call site.
    var title: LocalizedStringResource {
        switch self {
        case .playbackRate:
            return LocalizedStringResource("carplay.control.playbackRate", defaultValue: "Playback Speed",
                comment: "Name of the CarPlay control that steps playback speed through the app's speed ladder. Shown on the settings screen where the driver chooses which three controls appear in the car, so it has room for a full phrase — unlike the button label in the car itself.")
        case .nextChapter:
            return LocalizedStringResource("carplay.control.nextChapter", defaultValue: "Next Chapter",
                comment: "Name of the CarPlay control that jumps to the next chapter of the playing episode. Settings screen, full phrase.")
        case .previousChapter:
            return LocalizedStringResource("carplay.control.previousChapter", defaultValue: "Previous Chapter",
                comment: "Name of the CarPlay control that jumps to the previous chapter of the playing episode. Settings screen, full phrase.")
        case .markPlayed:
            return LocalizedStringResource("carplay.control.markPlayed", defaultValue: "Mark as Played",
                comment: "Name of the CarPlay control that marks the playing episode finished. Settings screen, full phrase.")
        case .trimSilence:
            return LocalizedStringResource("carplay.control.trimSilence", defaultValue: "Trim Silence",
                comment: "Name of the CarPlay control that switches on skipping of silent gaps, which shortens an episode. Settings screen, full phrase. Keep it identical to the same feature's name elsewhere in the app.")
        case .volumeBoost:
            return LocalizedStringResource("carplay.control.volumeBoost", defaultValue: "Volume Boost",
                comment: "Name of the CarPlay control that raises quiet speech to a more even level. Settings screen, full phrase. Keep it identical to the same feature's name elsewhere in the app.")
        case .favorite:
            return LocalizedStringResource("carplay.control.favorite", defaultValue: "Favorite",
                comment: "Name of the CarPlay control that stars the playing episode. Settings screen, full phrase. The same action the app calls favoriting elsewhere — keep the wording identical.")
        case .sleepTimer:
            return LocalizedStringResource("carplay.control.sleepTimer", defaultValue: "Sleep Timer",
                comment: "Name of the CarPlay control that opens the timer which stops playback after a chosen time. Settings screen, full phrase.")
        }
    }
}

extension LayoutCatalog {
    /// CarPlay controls in catalogue order. Not shared with web — web has no
    /// CarPlay — but it lives in the same registry so the shape and the
    /// reconciliation rules are identical to the other arrays.
    static let carPlayControls: [LayoutItem] = CarPlayControlType.allCases.map {
        LayoutItem($0.rawValue, visible: CarPlayControlType.defaultsOn.contains($0))
    }
}
