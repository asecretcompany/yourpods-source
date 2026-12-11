import SwiftUI

struct TranscriptionSettingsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let composition: MacTranscriptUIComposition

    private var generator: (any TranscriptGenerating)? { composition.transcriptGenerator }
    private var activeEpisode: TranscriptEpisodeID? { composition.actionOwner?.activeEpisodeID }
    private var device: SyncChoiceDevice { .current }

    var body: some View {
        Form {
            Section {
                Text(TranscriptDeviceCopy.howTo(device))
                    .foregroundStyle(.secondary)
                Text(TranscriptDeviceCopy.localOnly(device))
                    .foregroundStyle(.secondary)
                Text(String(localized: "transcription.description", defaultValue: "Generate and store transcripts locally from downloaded episodes."))
                    .foregroundStyle(.secondary)
                Text(TranscriptDeviceCopy.languageNote(device))
                    .foregroundStyle(.secondary)
                // Say whose model this is and that not every device runs it. Apple publishes no
                // hardware list for SpeechTranscriber, so the status in the next section is the answer for this device.
                Text(TranscriptDeviceCopy.appleModel(device))
                    .foregroundStyle(.secondary)
                Text(TranscriptDeviceCopy.powerNote(.current))
                    .foregroundStyle(.secondary)
                Toggle(TranscriptDeviceCopy.preferGenerated(device),
                       isOn: Binding(get: { composition.preferGeneratedOnThisMac },
                                     set: composition.setPreferGeneratedOnThisMac))
                    .accessibilityLabel(TranscriptDeviceCopy.preferGenerated(device))
                    .accessibilityHint(TranscriptDeviceCopy.preferGeneratedHint(device))
                    .disabled(generator == nil)
            }

            Section(String(localized: "transcription.title", defaultValue: "Transcription")) {
                if composition.isBootstrapping {
                    ProgressView(String(localized: "transcription.preparing", defaultValue: "Preparing transcription…"))
                } else if let failure = composition.bootstrapFailure {
                    Text(failure).foregroundStyle(.secondary)
                    Button(String(localized: "Try Again")) {
                        Task { await composition.bootstrapIfNeeded() }
                    }
                    .accessibilityLabel(String(localized: "Try Again"))
                    .accessibilityHint(String(localized: "a11y.transcript.retry",
                                               defaultValue: "Try again to prepare transcript generation."))
                } else if let generator {
                    if generator.speechIsAvailable {
                        Text(TranscriptDeviceCopy.speechAvailable(device))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(TranscriptDeviceCopy.speechAvailable(device))
                    } else {
                        Text(String(localized: "Speech Recognition Is Unavailable",
                                    defaultValue: "Speech Recognition Is Unavailable"))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(String(localized: "Speech Recognition Is Unavailable",
                                                       defaultValue: "Speech Recognition Is Unavailable"))
                            .accessibilityHint(TranscriptDeviceCopy.languageNote(device))
                    }
                    if composition.actionOwner?.lastError != nil {
                        Text(String(localized: "Transcription Failed", defaultValue: "Transcription Failed"))
                            .foregroundStyle(.secondary)
                        Button(String(localized: "Try Again")) {
                            composition.actionOwner?.requestRetry(from: .settings)
                        }
                        .accessibilityLabel(String(localized: "Try Again"))
                        .accessibilityHint(String(localized: "a11y.transcript.generate",
                                                   defaultValue: "Generate a transcript from this downloaded episode."))
                    }
                    if let activeEpisode {
                        TranscriptGenerationProgressRow(progress: generator.generationProgress, reduceMotion: reduceMotion)
                        Button(String(localized: "Cancel Transcription", defaultValue: "Cancel Transcription"), role: .destructive) {
                            composition.actionOwner?.cancel(episodeID: activeEpisode)
                        }
                            .accessibilityLabel(String(localized: "Cancel Transcription", defaultValue: "Cancel Transcription"))
                            .accessibilityHint(String(localized: "a11y.transcript.cancel",
                                                       defaultValue: "Cancel transcript generation for this episode."))
                    }
                } else if composition.isBootstrapped, !composition.expectsGenerator,
                          let note = TranscriptDeviceCopy.requiresNewerOS(.current) {
                    Text(note)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .speechModelQuestion(owner: composition.actionOwner, surface: .settings)
    }
}
