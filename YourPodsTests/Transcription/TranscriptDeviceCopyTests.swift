import XCTest
@testable import YourPods

@MainActor
final class TranscriptDeviceCopyTests: XCTestCase {
    private typealias Row = (name: String, copy: (SyncChoiceDevice) -> String, mac: String, iPhone: String, iPad: String)

    private var rows: [Row] { [
        ("howTo", TranscriptDeviceCopy.howTo,
         "To transcribe an episode, download it, then click Transcript on the episode page, in the player or in the now playing bar, and click Generate Transcript.",
         "To transcribe an episode, download it, then tap Transcript on the episode page, in the player or in the now playing bar, and tap Generate Transcript.",
         "To transcribe an episode, download it, then tap Transcript on the episode page, in the player or in the now playing bar, and tap Generate Transcript."),
        ("localOnly", TranscriptDeviceCopy.localOnly, "Generated transcripts stay on this Mac",
         "Generated transcripts stay on this iPhone", "Generated transcripts stay on this iPad"),
        ("languageNote", TranscriptDeviceCopy.languageNote,
         "Transcription uses the episode’s feed language and requires Speech recognition support on this Mac.",
         "Transcription uses the episode’s feed language and requires Speech recognition support on this iPhone.",
         "Transcription uses the episode’s feed language and requires Speech recognition support on this iPad."),
        ("appleModel", TranscriptDeviceCopy.appleModel,
         "Transcription uses Apple’s speech recognition model, which runs on this Mac. Apple supports it only on some Macs and in some languages. The status below shows whether this Mac can use it.",
         "Transcription uses Apple’s speech recognition model, which runs on this iPhone. Apple supports it only on some iPhones and in some languages. The status below shows whether this iPhone can use it.",
         "Transcription uses Apple’s speech recognition model, which runs on this iPad. Apple supports it only on some iPads and in some languages. The status below shows whether this iPad can use it."),
        ("preferGenerated", TranscriptDeviceCopy.preferGenerated, "Prefer transcripts generated on this Mac",
         "Prefer transcripts generated on this iPhone", "Prefer transcripts generated on this iPad"),
        ("preferGeneratedHint", TranscriptDeviceCopy.preferGeneratedHint,
         "When both sources are available, read the transcript saved on this Mac first.",
         "When both sources are available, read the transcript saved on this iPhone first.",
         "When both sources are available, read the transcript saved on this iPad first."),
        ("speechAvailable", TranscriptDeviceCopy.speechAvailable, "Speech recognition is available on this Mac.",
         "Speech recognition is available on this iPhone.", "Speech recognition is available on this iPad."),
        ("searchQueryHint", TranscriptDeviceCopy.searchQueryHint,
         "Enter at least two characters. Searching uses transcripts already saved on this Mac.",
         "Enter at least two characters. Searching uses transcripts already saved on this iPhone.",
         "Enter at least two characters. Searching uses transcripts already saved on this iPad."),
        ("generateToStart", TranscriptDeviceCopy.generateToStart,
         "You can transcribe this episode on your Mac. Click Generate Transcript to start.",
         "You can transcribe this episode on your iPhone. Tap Generate Transcript to start.",
         "You can transcribe this episode on your iPad. Tap Generate Transcript to start."),
        ("downloadToStart", TranscriptDeviceCopy.downloadToStart,
         "You can transcribe this episode on your Mac. Click Download to start.",
         "You can transcribe this episode on your iPhone. Tap Download to start.",
         "You can transcribe this episode on your iPad. Tap Download to start."),
        ("generatedSource", TranscriptDeviceCopy.generatedSource, "Generated on This Mac",
         "Generated on This iPhone", "Generated on This iPad"),
        ("saveGuidance", TranscriptDeviceCopy.saveGuidance,
         "Open an episode’s transcript or download an episode with a podcast transcript to save a copy on this Mac.",
         "Open an episode’s transcript or download an episode with a podcast transcript to save a copy on this iPhone.",
         "Open an episode’s transcript or download an episode with a podcast transcript to save a copy on this iPad."),
    ] }

    func test_everyRow_perDevice() {
        XCTAssertEqual(rows.count, 12)
        for row in rows {
            XCTAssertEqual(row.copy(.mac), row.mac, row.name)
            XCTAssertEqual(row.copy(.iPhone), row.iPhone, row.name)
            XCTAssertEqual(row.copy(.iPad), row.iPad, row.name)
            for touch in [row.copy(.iPhone), row.copy(.iPad)] {
                XCTAssertFalse(touch.contains("Mac"), row.name)
                XCTAssertFalse(touch.localizedCaseInsensitiveContains("click"), row.name)
            }
        }
    }

    func test_requiresNewerOS_perDevice() {
        XCTAssertEqual(TranscriptDeviceCopy.requiresNewerOS(.iPhone), "Transcribing needs iOS 26 or later.")
        XCTAssertEqual(TranscriptDeviceCopy.requiresNewerOS(.iPad), "Transcribing needs iPadOS 26 or later.")
        XCTAssertNil(TranscriptDeviceCopy.requiresNewerOS(.mac))
    }

    func test_noSharedTranscriptView_namesTheMacDirectly() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let keys = ["\"transcription.howTo\"", "\"transcription.localOnly\"", "\"Generated on This Mac\"",
                    "\"transcript.empty.generateToStart\"", "\"transcript.empty.downloadToStart\""]
        for path in ["YourPods/YourPods/Views/Components/TranscriptListSheet.swift",
                     "YourPods/YourPods/Views/Transcription/TranscriptionSettingsView.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            for key in keys {
                XCTAssertFalse(source.contains(key), "\(path) still says \(key)")
            }
        }
    }
}
