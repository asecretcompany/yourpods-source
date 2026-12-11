import SwiftUI

/// The same optional export controls serve saved search and the free episode reader.
struct TranscriptExportControls: View {
    let controller: TranscriptExportController
    let requestMacUnlock: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if controller.availability(for: .plainText) == .ultraSource {
                // Plain text, read as it is: an Ultra transcript is never exported, so there is no menu and no Mac Extras offer.
                Text(String(localized: "transcript.export.ultraUnavailable",
                    defaultValue: "Ultra transcripts can't be exported.",
                    comment: "Shown in place of the transcript export controls while an Ultra transcript is open. Plain text that VoiceOver reads as it is; there is no Mac Extras offer. 'Ultra' is a product name and is not translated."))
                    .font(.caption).foregroundStyle(.secondary)
            } else if controller.availability(for: .plainText) == .locked {
                Button(String(localized: "macUnlock.title", defaultValue: "Mac Extras"), action: requestMacUnlock)
                    .accessibilityHint(String(localized: "a11y.transcript.export.unlock",
                        defaultValue: "Unlock Mac features to export this transcript.",
                        comment: "VoiceOver hint on existing scene-bound Mac Extras action for transcript export."))
                Text(String(localized: "transcript.export.unlock",
                    defaultValue: "Mac Extras enables transcript export. This transcript remains free to read and search.",
                    comment: "Locked optional export controls leave free episode reading and searching available."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Menu(String(localized: "transcript.export.title", defaultValue: "Export Transcript",
                    comment: "Menu title for Mac Extras transcript export in saved-search and free episode reader surfaces.")) {
                    ForEach(TranscriptExportFormat.allCases, id: \.self) { format in
                        Button(label(for: format)) { Task { await controller.prepare(as: format) } }
                            .disabled(controller.availability(for: format) != .available)
                            .accessibilityHint(controller.availability(for: format) == .invalidTiming ? "transcript.export.timingUnavailable" : "a11y.transcript.export")
                    }
                }
                .accessibilityHint(String(localized: "a11y.transcript.export", defaultValue: "Save a copy of this transcript in the selected format.",
                    comment: "VoiceOver hint on transcript export menu and format actions."))
                if controller.availability(for: .srt) == .invalidTiming {
                    Text(timingReason).font(.caption).foregroundStyle(.secondary)
                }
            }
            if controller.isFormatting {
                HStack {
                    ProgressView(String(localized: "transcript.export.preparing", defaultValue: "Preparing transcript export…",
                        comment: "Progress label while formatting immutable transcript bytes off the main actor."))
                    Button(String(localized: "Cancel")) { controller.cancel() }
                }
            }
            if let status = status {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var timingReason: String {
        String(localized: "transcript.export.timingUnavailable",
            defaultValue: "This transcript has no usable timing. Export it as Markdown or plain text.",
            comment: "Accessible explanation for disabled SRT and WebVTT export; readable text formats remain available.")
    }
    private var status: String? {
        switch controller.outcome {
        case .formattingFailed:
            String(localized: "transcript.export.formattingFailed",
                defaultValue: "The transcript could not be prepared for export. Choose a format to try again.",
                comment: "Retryable formatting failure; contains no transcript content or path.")
        case .exportFailed:
            String(localized: "transcript.export.exportFailed",
                defaultValue: "The transcript could not be exported. Choose a format to try again.",
                comment: "Retryable system exporter failure; contains no error detail or path.")
        case .exported:
            String(localized: "transcript.export.exported", defaultValue: "Transcript exported.",
                comment: "Completion status after a current system exporter success.")
        case .cancelled, .none: nil
        }
    }
    private func label(for format: TranscriptExportFormat) -> String {
        switch format {
        case .srt:
            String(localized: "transcript.export.srt", defaultValue: "SRT Subtitles",
                comment: "Transcript export format using SubRip timed subtitle bytes.")
        case .vtt:
            String(localized: "transcript.export.vtt", defaultValue: "WebVTT Subtitles",
                comment: "Transcript export format using WebVTT timed subtitle bytes.")
        case .markdown:
            String(localized: "transcript.export.markdown", defaultValue: "Markdown",
                comment: "Transcript export format containing episode and podcast headings with readable cue text.")
        case .plainText:
            String(localized: "transcript.export.plainText", defaultValue: "Plain Text",
                comment: "Transcript export format containing readable cue text only.")
        }
    }
}
