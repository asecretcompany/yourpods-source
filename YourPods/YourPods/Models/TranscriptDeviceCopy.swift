import Foundation

/// The transcript sentences that name the device the transcript is made and kept on. The Mac keeps its own keys and
/// translations; the iPhone and the iPad each have their own key, because the noun changes the grammar around it in
/// some languages. Call sites pass `SyncChoiceDevice.current`.
enum TranscriptDeviceCopy {
    /// Transcription Settings: how to start a transcript. One sentence for the iPhone and the iPad: it names no device.
    static func howTo(_ device: SyncChoiceDevice) -> String {
        switch device {
        case .mac:
            String(localized: "transcription.howTo", defaultValue: "To transcribe an episode, download it, then click Transcript on the episode page, in the player or in the now playing bar, and click Generate Transcript.")
        case .iPhone, .iPad:
            String(localized: "transcription.howTo.touch",
                   defaultValue: "To transcribe an episode, download it, then tap Transcript on the episode page, in the player or in the now playing bar, and tap Generate Transcript.",
                   comment: "iPhone and iPad Settings → Transcription: how to start a transcript. 'Tap' is a touch on the screen. \"Transcript\" and \"Generate Transcript\" are button names; quote them exactly as the catalog translates those keys.")
        }
    }

    /// Transcription Settings: where generated transcripts are kept.
    static func localOnly(_ device: SyncChoiceDevice) -> String {
        switch device {
        case .mac:
            String(localized: "transcription.localOnly", defaultValue: "Generated transcripts stay on this Mac")
        case .iPhone:
            String(localized: "transcription.localOnly.iPhone", defaultValue: "Generated transcripts stay on this iPhone",
                   comment: "Short note in iPhone transcription settings explaining where generated transcripts are stored.")
        case .iPad:
            String(localized: "transcription.localOnly.iPad", defaultValue: "Generated transcripts stay on this iPad",
                   comment: "Short note in iPad transcription settings explaining where generated transcripts are stored.")
        }
    }

    /// Transcription Settings: the feed language and the device's speech recognition.
    static func languageNote(_ device: SyncChoiceDevice) -> String {
        switch device {
        case .mac:
            String(localized: "transcription.languageNote", defaultValue: "Transcription uses the episode’s feed language and requires Speech recognition support on this Mac.")
        case .iPhone:
            String(localized: "transcription.languageNote.iPhone",
                   defaultValue: "Transcription uses the episode’s feed language and requires Speech recognition support on this iPhone.",
                   comment: "iPhone settings note: transcription uses the episode feed language and requires Speech recognition support on this iPhone. Also read by VoiceOver as a hint when speech recognition is unavailable.")
        case .iPad:
            String(localized: "transcription.languageNote.iPad",
                   defaultValue: "Transcription uses the episode’s feed language and requires Speech recognition support on this iPad.",
                   comment: "iPad settings note: transcription uses the episode feed language and requires Speech recognition support on this iPad. Also read by VoiceOver as a hint when speech recognition is unavailable.")
        }
    }

    /// Transcription Settings: whose model this is and that not every device runs it.
    static func appleModel(_ device: SyncChoiceDevice) -> String {
        switch device {
        case .mac:
            String(localized: "transcription.appleModel",
                   defaultValue: "Transcription uses Apple’s speech recognition model, which runs on this Mac. Apple supports it only on some Macs and in some languages. The status below shows whether this Mac can use it.",
                   comment: "Mac Settings → Transcription. 'The status below' is the line that says whether speech recognition is available on this Mac.")
        case .iPhone:
            String(localized: "transcription.appleModel.iPhone",
                   defaultValue: "Transcription uses Apple’s speech recognition model, which runs on this iPhone. Apple supports it only on some iPhones and in some languages. The status below shows whether this iPhone can use it.",
                   comment: "iPhone Settings → Transcription. 'The status below' is the line that says whether speech recognition is available on this iPhone.")
        case .iPad:
            String(localized: "transcription.appleModel.iPad",
                   defaultValue: "Transcription uses Apple’s speech recognition model, which runs on this iPad. Apple supports it only on some iPads and in some languages. The status below shows whether this iPad can use it.",
                   comment: "iPad Settings → Transcription. 'The status below' is the line that says whether speech recognition is available on this iPad.")
        }
    }

    /// Placing a device on power is advice, never a requirement to generate a transcript.
    static func powerNote(_ device: SyncChoiceDevice) -> String {
        switch device {
        case .iPhone:
            String(localized: "transcription.powerNote.iPhone",
                   defaultValue: "Transcribing uses more battery. If you plan to transcribe several episodes, plug in your iPhone first.",
                   comment: "Informational note in Transcription settings and below Generate Transcript when on battery or in Low Power Mode. Several episodes means transcribing them individually; there is no batch feature.")
        case .iPad:
            String(localized: "transcription.powerNote.iPad",
                   defaultValue: "Transcribing uses more battery. If you plan to transcribe several episodes, plug in your iPad first.",
                   comment: "Informational note in Transcription settings and below Generate Transcript when on battery or in Low Power Mode. Several episodes means transcribing them individually; there is no batch feature.")
        case .mac:
            String(localized: "transcription.powerNote.mac",
                   defaultValue: "Transcribing uses more battery. If you plan to transcribe several episodes, plug in your Mac first.",
                   comment: "Informational note in Mac Transcription settings. Several episodes means transcribing them individually; there is no batch feature.")
        }
    }

    /// Transcription Settings: the toggle that reads the generated transcript first.
    static func preferGenerated(_ device: SyncChoiceDevice) -> String {
        switch device {
        case .mac:
            String(localized: "transcription.preferGenerated", defaultValue: "Prefer transcripts generated on this Mac")
        case .iPhone:
            String(localized: "transcription.preferGenerated.iPhone", defaultValue: "Prefer transcripts generated on this iPhone",
                   comment: "Setting label for choosing a transcript generated on this iPhone when both local and podcast-provided transcripts are available.")
        case .iPad:
            String(localized: "transcription.preferGenerated.iPad", defaultValue: "Prefer transcripts generated on this iPad",
                   comment: "Setting label for choosing a transcript generated on this iPad when both local and podcast-provided transcripts are available.")
        }
    }

    /// The VoiceOver hint of `preferGenerated`'s toggle.
    static func preferGeneratedHint(_ device: SyncChoiceDevice) -> String {
        switch device {
        case .mac:
            String(localized: "transcription.preferGenerated.hint",
                   defaultValue: "When both sources are available, read the transcript saved on this Mac first.")
        case .iPhone:
            String(localized: "transcription.preferGenerated.hint.iPhone",
                   defaultValue: "When both sources are available, read the transcript saved on this iPhone first.",
                   comment: "Accessibility hint for the preference toggle on iPhone; when enabled, the locally generated transcript is shown first when both sources are available.")
        case .iPad:
            String(localized: "transcription.preferGenerated.hint.iPad",
                   defaultValue: "When both sources are available, read the transcript saved on this iPad first.",
                   comment: "Accessibility hint for the preference toggle on iPad; when enabled, the locally generated transcript is shown first when both sources are available.")
        }
    }

    /// Transcription Settings: speech recognition is available.
    static func speechAvailable(_ device: SyncChoiceDevice) -> String {
        switch device {
        case .mac:
            String(localized: "transcription.speechAvailable",
                   defaultValue: "Speech recognition is available on this Mac.")
        case .iPhone:
            String(localized: "transcription.speechAvailable.iPhone",
                   defaultValue: "Speech recognition is available on this iPhone.",
                   comment: "Status in Transcription Settings when speech recognition is currently available on this iPhone.")
        case .iPad:
            String(localized: "transcription.speechAvailable.iPad",
                   defaultValue: "Speech recognition is available on this iPad.",
                   comment: "Status in Transcription Settings when speech recognition is currently available on this iPad.")
        }
    }

    /// Transcription Settings: why local generation is missing on older iOS or iPadOS.
    static func requiresNewerOS(_ device: SyncChoiceDevice) -> String? {
        switch device {
        case .iPhone:
            String(localized: "transcription.requiresOS.iPhone", defaultValue: "Transcribing needs iOS 26 or later.",
                   comment: "Status in iPhone Settings → Transcription after setup on an older OS. Local transcription requires iOS 26; this is not a hardware availability message.")
        case .iPad:
            String(localized: "transcription.requiresOS.iPad", defaultValue: "Transcribing needs iPadOS 26 or later.",
                   comment: "Status in iPad Settings → Transcription after setup on an older OS. Local transcription requires iPadOS 26; this is not a hardware availability message.")
        case .mac:
            nil
        }
    }

    /// The VoiceOver hint of the saved-transcript search.
    static func searchQueryHint(_ device: SyncChoiceDevice) -> String {
        switch device {
        case .mac:
            String(localized: "a11y.transcript.search.query.hint",
                   defaultValue: "Enter at least two characters. Searching uses transcripts already saved on this Mac.")
        case .iPhone:
            String(localized: "a11y.transcript.search.query.hint.iPhone",
                   defaultValue: "Enter at least two characters. Searching uses transcripts already saved on this iPhone.",
                   comment: "VoiceOver hint of the saved-transcript search on iPhone; no network discovery or download promise.")
        case .iPad:
            String(localized: "a11y.transcript.search.query.hint.iPad",
                   defaultValue: "Enter at least two characters. Searching uses transcripts already saved on this iPad.",
                   comment: "VoiceOver hint of the saved-transcript search on iPad; no network discovery or download promise.")
        }
    }

    /// The transcript screen, above Generate Transcript.
    static func generateToStart(_ device: SyncChoiceDevice) -> String {
        switch device {
        case .mac:
            String(localized: "transcript.empty.generateToStart",
                   defaultValue: "You can transcribe this episode on your Mac. Click Generate Transcript to start.",
                   comment: "Note above the Generate Transcript button on the transcript screen. The episode is downloaded; transcription runs on this Mac. 'Generate Transcript' names that button: use its translation.")
        case .iPhone:
            String(localized: "transcript.empty.generateToStart.iPhone",
                   defaultValue: "You can transcribe this episode on your iPhone. Tap Generate Transcript to start.",
                   comment: "Note above the Generate Transcript button on the transcript screen on iPhone. The episode is downloaded; transcription runs on this iPhone. 'Tap' is a touch on the screen. 'Generate Transcript' names that button: use its translation.")
        case .iPad:
            String(localized: "transcript.empty.generateToStart.iPad",
                   defaultValue: "You can transcribe this episode on your iPad. Tap Generate Transcript to start.",
                   comment: "Note above the Generate Transcript button on the transcript screen on iPad. The episode is downloaded; transcription runs on this iPad. 'Tap' is a touch on the screen. 'Generate Transcript' names that button: use its translation.")
        }
    }

    /// The transcript screen, above Download.
    static func downloadToStart(_ device: SyncChoiceDevice) -> String {
        switch device {
        case .mac:
            String(localized: "transcript.empty.downloadToStart",
                   defaultValue: "You can transcribe this episode on your Mac. Click Download to start.",
                   comment: "Note above the Download button on the transcript screen. Transcription runs on this Mac and needs the episode downloaded first. 'Download' names that button: use its translation.")
        case .iPhone:
            String(localized: "transcript.empty.downloadToStart.iPhone",
                   defaultValue: "You can transcribe this episode on your iPhone. Tap Download to start.",
                   comment: "Note above the Download button on the transcript screen on iPhone. Transcription runs on this iPhone and needs the episode downloaded first. 'Tap' is a touch on the screen. 'Download' names that button: use its translation.")
        case .iPad:
            String(localized: "transcript.empty.downloadToStart.iPad",
                   defaultValue: "You can transcribe this episode on your iPad. Tap Download to start.",
                   comment: "Note above the Download button on the transcript screen on iPad. Transcription runs on this iPad and needs the episode downloaded first. 'Tap' is a touch on the screen. 'Download' names that button: use its translation.")
        }
    }

    /// The name of the transcript generated on this device, in the source pickers and the source's VoiceOver value.
    static func generatedSource(_ device: SyncChoiceDevice) -> String {
        switch device {
        case .mac:
            String(localized: "Generated on This Mac", defaultValue: "Generated on This Mac")
        case .iPhone:
            String(localized: "transcript.source.generated.iPhone", defaultValue: "Generated on This iPhone",
                   comment: "Picker option for the transcript generated and stored on this iPhone, beside From Podcast.")
        case .iPad:
            String(localized: "transcript.source.generated.iPad", defaultValue: "Generated on This iPad",
                   comment: "Picker option for the transcript generated and stored on this iPad, beside From Podcast.")
        }
    }

    /// Transcript Search, before anything is saved.
    static func saveGuidance(_ device: SyncChoiceDevice) -> String {
        switch device {
        case .mac:
            String(localized: "transcript.search.saveGuidance",
                   defaultValue: "Open an episode’s transcript or download an episode with a podcast transcript to save a copy on this Mac.")
        case .iPhone:
            String(localized: "transcript.search.saveGuidance.iPhone",
                   defaultValue: "Open an episode’s transcript or download an episode with a podcast transcript to save a copy on this iPhone.",
                   comment: "Transcript Search on iPhone, before any transcript is saved: what saves a copy. Search never starts backfill, a download or network fetching.")
        case .iPad:
            String(localized: "transcript.search.saveGuidance.iPad",
                   defaultValue: "Open an episode’s transcript or download an episode with a podcast transcript to save a copy on this iPad.",
                   comment: "Transcript Search on iPad, before any transcript is saved: what saves a copy. Search never starts backfill, a download or network fetching.")
        }
    }
}
