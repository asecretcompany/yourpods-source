import AVFoundation
import XCTest
@testable import YourPods

@available(iOS 26, macOS 26, *)
@MainActor
final class MacSpeechPreparationPolicyTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/synthetic/episode.m4a")

    func test_preparationConsidersNaturalFormatAndSeparatesInstallFromPrepareProgress() async throws {
        let session = try SyntheticSpeechSession(installed: false)
        let progress = SpeechProgressValues()
        let format = try await MacSpeechPreparation.prepare(session: session, url: url, progress: { progress.append($0) })
        XCTAssertEqual(format.sampleRate, 24000)
        let natural = await session.consideredRates, prepared = await session.preparedRates
        XCTAssertEqual(natural, [44100])
        XCTAssertEqual(prepared, [24000])
        XCTAssertEqual(progress.snapshot.map(\.phase), [.installingLanguageAsset, .preparingAnalyzer])
        let events = await session.events
        XCTAssertEqual(events, ["available", "inventory", "install", "natural", "format", "prepare"])
    }

    func test_nilFormatRechecksInventoryInstallsAndRenegotiatesExactlyOnce() async throws {
        let session = try SyntheticSpeechSession(nilFormats: 1)
        let format = try await MacSpeechPreparation.prepare(session: session, url: url, progress: { _ in })
        XCTAssertEqual(format.sampleRate, 24000)
        let events = await session.events
        XCTAssertEqual(events, ["available", "inventory", "natural", "format", "inventory", "install", "format", "prepare"])
        let natural = await session.consideredRates, prepared = await session.preparedRates
        XCTAssertEqual(natural, [44100, 44100])
        XCTAssertEqual(prepared, [24000])
    }

    func test_persistentNilFormatIsRecoverableAndNeverPreparesOrLoops() async throws {
        let session = try SyntheticSpeechSession(nilFormats: 2)
        do {
            _ = try await MacSpeechPreparation.prepare(session: session, url: url, progress: { _ in })
            XCTFail("Persistent nil format must report recoverable asset availability")
        } catch MacSpeechError.assetsUnavailable {} catch { XCTFail("Unexpected error: \(error)") }
        let events = await session.events
        XCTAssertEqual(events.filter { $0 == "format" }.count, 2)
        XCTAssertEqual(events.filter { $0 == "install" }.count, 1)
        XCTAssertFalse(events.contains("prepare"))
    }
}
