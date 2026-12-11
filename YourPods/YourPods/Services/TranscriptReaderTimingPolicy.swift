import Foundation

/// What a tap on a transcript line does in the ordinary reader.
enum TranscriptCueTapAction: Equatable, Sendable { case seek, start, none }

/// Purchase-independent timing safety for the ordinary per-episode reader.
enum TranscriptReaderTimingPolicy {
    static func canSeek(cue: TranscriptCue, source: TranscriptReaderSource,
                        recordedInput: DownloadSourceIdentity?, currentInput: DownloadSourceIdentity?,
                        presentation: TranscriptPresentationRequest,
                        playback: TranscriptPresentationRequest?) -> Bool {
        guard cueIsSeekable(cue), let playback,
              presentation.hasSamePlaybackSource(as: playback) else { return false }
        if source == .generatedOnThisMac {
            guard let recordedInput, currentInput == recordedInput,
                  recordedInput.podcastURL == presentation.episodeID.feedURL,
                  recordedInput.originalAudioURL == presentation.audioURL else { return false }
        }
        return true
    }

    /// The cue's own numbers can be acted on: a finite, non-negative start and a finite, positive duration.
    private static func cueIsSeekable(_ cue: TranscriptCue) -> Bool {
        cue.start.isFinite && cue.start >= 0 && cue.duration.isFinite && cue.duration > 0
            && cue.end.isFinite && cue.end > cue.start
    }

    /// Whether a tap on a valid cue starts the shown episode rather than seeking: the page can start one, the audio the
    /// player holds is not the shown episode's (or is still loading it, so a second tap re-aims the load), and the
    /// transcript is not this device's own, whose timings are only trusted against the audio it was made from.
    static func startsEpisodeOnTap(source: TranscriptReaderSource, presentation: TranscriptPresentationRequest,
                                   playback: TranscriptPresentationRequest?, playbackIsLoading: Bool,
                                   canStart: Bool) -> Bool {
        guard canStart, source != .generatedOnThisMac else { return false }
        let shownIsLoaded = playback.map { presentation.hasSamePlaybackSource(as: $0) } ?? false
        return !(shownIsLoaded && !playbackIsLoading)
    }

    /// What a tap on `cue` does: start the shown episode there, seek the one that is playing, or nothing.
    static func tapAction(cue: TranscriptCue, source: TranscriptReaderSource,
                          recordedInput: DownloadSourceIdentity?, currentInput: DownloadSourceIdentity?,
                          presentation: TranscriptPresentationRequest, playback: TranscriptPresentationRequest?,
                          playbackIsLoading: Bool, canStart: Bool) -> TranscriptCueTapAction {
        guard cueIsSeekable(cue) else { return .none }
        if startsEpisodeOnTap(source: source, presentation: presentation, playback: playback,
                              playbackIsLoading: playbackIsLoading, canStart: canStart) {
            return .start
        }
        return canSeek(cue: cue, source: source, recordedInput: recordedInput, currentInput: currentInput,
                       presentation: presentation, playback: playback) ? .seek : .none
    }
}
