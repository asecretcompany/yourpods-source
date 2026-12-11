import AVFoundation
import Synchronization
import XCTest
@testable import YourPods

@available(iOS 26, macOS 26, *)
@MainActor
final class MacSpeechInputAdapterTests: XCTestCase {
    func test_adapterSelectionUsesPCMOn26AndAssetProviderOn27() {
        for (major, expected) in [(26, MacSpeechInputAdapterKind.pcm26), (27, .asset27), (28, .asset27)] {
            XCTAssertEqual(MacSpeechInputAdapter.kind(majorVersion: major), expected)
        }
    }

    func test_dispatchUsesRuntimeAvailabilityPreferenceAndForwardsExactInput() async throws {
        let url = URL(fileURLWithPath: "/synthetic/verified-download.m4a")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: false))
        let rows: [(Bool, MacSpeechInputAdapterKind?, MacSpeechInputAdapterKind)] = [
            (false, nil, .pcm26), (true, nil, .asset27), (true, .pcm26, .pcm26),
            (false, .asset27, .pcm26), (false, .pcm26, .pcm26), (true, .asset27, .asset27)
        ]
        for (available, preferred, expected) in rows {
            let calls = SpeechDispatchCalls()
            let result = try await MacSpeechInputAdapter.dispatch(url: url, format: format,
                assetProviderAvailable: available, preferred: preferred,
                pcm: { url, format in calls.append(.pcm26, url: url, format: format); return CMTime(value: 7, timescale: 2) },
                asset: { url, format in calls.append(.asset27, url: url, format: format); return CMTime(value: 7, timescale: 2) })
            XCTAssertEqual(result?.seconds, 3.5)
            let recorded = calls.snapshot
            XCTAssertEqual(recorded.count, 1, "Exactly the selected operation must run")
            XCTAssertEqual(recorded.first?.kind, expected)
            XCTAssertEqual(recorded.first?.url, url)
            XCTAssertTrue(recorded.first?.format === format, "The selected analyzer format must be forwarded unchanged")
        }
    }

    func test_dispatchBranchesHaveEquivalentSuccessEmptyFailureAndCancellationResults() async throws {
        let url = URL(fileURLWithPath: "/synthetic/verified-download.m4a")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: false))
        for available in [false, true] {
            for outcome in 0..<4 {
                let calls = SpeechDispatchCalls()
                let operation: MacSpeechInputAdapter.InputOperation = { url, format in
                    calls.append(available ? .asset27 : .pcm26, url: url, format: format)
                    switch outcome {
                    case 0: return CMTime(value: 3, timescale: 1)
                    case 1: return nil
                    case 2: throw SyntheticSpeechFailure.transient
                    default: throw CancellationError()
                    }
                }
                do {
                    let result = try await MacSpeechInputAdapter.dispatch(url: url, format: format,
                        assetProviderAvailable: available, pcm: operation, asset: operation)
                    if outcome == 0 { XCTAssertEqual(result?.seconds, 3) }
                    else if outcome == 1 { XCTAssertNil(result) }
                    else { XCTFail("Branch errors and cancellation must propagate") }
                } catch SyntheticSpeechFailure.transient { XCTAssertEqual(outcome, 2) }
                catch is CancellationError { XCTAssertEqual(outcome, 3) }
                catch { XCTFail("Unexpected error: \(error)") }
                XCTAssertEqual(calls.snapshot.count, 1)
            }
        }
    }

    func test_dispatchCancellationBeforeOrDuringEitherBranchNeverReturnsASample() async throws {
        let url = URL(fileURLWithPath: "/synthetic/verified-download.m4a")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: false))
        for available in [false, true] {
            for cancelBeforeDispatch in [false, true] {
                let calls = SpeechDispatchCalls()
                let task = Task.detached {
                    if cancelBeforeDispatch { withUnsafeCurrentTask { $0?.cancel() } }
                    let operation: MacSpeechInputAdapter.InputOperation = { url, format in
                        calls.append(available ? .asset27 : .pcm26, url: url, format: format)
                        withUnsafeCurrentTask { $0?.cancel() }
                        return CMTime(value: 3, timescale: 1)
                    }
                    return try await MacSpeechInputAdapter.dispatch(url: url, format: format,
                        assetProviderAvailable: available, pcm: operation, asset: operation)
                }
                do { _ = try await task.value; XCTFail("A cancelled dispatch must not return a sample") }
                catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
                XCTAssertEqual(calls.snapshot.count, cancelBeforeDispatch ? 0 : 1)
            }
        }
    }

    func test_analyzerFormatValidationRejectsUnsupportedPCMBeforeNativeInputConstruction() throws {
        for commonFormat in [AVAudioCommonFormat.pcmFormatFloat32, .pcmFormatFloat64, .pcmFormatInt32] {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: commonFormat, sampleRate: 24000, channels: 1, interleaved: false))
            XCTAssertThrowsError(try MacSpeechInputAdapter.validateAnalyzerFormat(format), "Native AnalyzerInput requires signed 16-bit samples") {
                XCTAssertEqual($0 as? MacSpeechError, .invalidInput)
            }
        }
        // The observed native precondition restricts sample representation only. Do not invent
        // channel-count or interleaving restrictions without corresponding framework evidence.
        for interleaved in [false, true] {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: interleaved))
            XCTAssertNoThrow(try MacSpeechInputAdapter.validateAnalyzerFormat(format))
        }
    }

    func test_readerRejectsUnsupportedPCMRecoverablyBeforeNativeConstruction() async throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
        let source = SyntheticPCMSource(format: format, frames: 400, reads: SpeechPCMReadValues())
        let reader = MacSpeechPCMReader(source: source, analyzerFormat: format)
        do { _ = try await reader.next(); XCTFail("Unsupported PCM must throw before native construction") }
        catch MacSpeechError.invalidInput {} catch { XCTFail("Unexpected error: \(error)") }
    }

    func test_pullReaderIsLazyBoundedAndUsesConvertedFramesForClockThroughEOF() async throws {
        for (sourceRate, targetRate, channels) in [(24000.0, 24000.0, 1), (44100.0, 24000.0, 2), (16000.0, 48000.0, 1)] {
            let sourceFormat = try XCTUnwrap(AVAudioFormat(commonFormat: sourceRate == targetRate ? .pcmFormatInt16 : .pcmFormatFloat32,
                                                          sampleRate: sourceRate, channels: AVAudioChannelCount(channels), interleaved: false))
            let targetFormat = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: targetRate, channels: 1, interleaved: false))
            let reads = SpeechPCMReadValues()
            let source = SyntheticPCMSource(format: sourceFormat, frames: Int(sourceRate / 10), reads: reads)
            let reader = MacSpeechPCMReader(source: source, analyzerFormat: targetFormat, maximumFrames: 256)
            XCTAssertTrue(reads.snapshot.isEmpty, "Constructing a pull reader must not read ahead")
            var frames: Int64 = 0
            var count = 0
            while let chunk = try await reader.next() {
                XCTAssertGreaterThan(chunk.frameCount, 0)
                XCTAssertLessThanOrEqual(chunk.frameCount, 256)
                XCTAssertEqual(chunk.sampleRate, targetRate)
                XCTAssertEqual(chunk.start.seconds, Double(frames) / targetRate, accuracy: 0.000001)
                XCTAssertEqual(chunk.input.bufferStartTime?.seconds, chunk.start.seconds)
                if #available(iOS 27, macOS 27, *) {
                    XCTAssertEqual(chunk.input.bufferFormat.sampleRate, targetRate)
                    XCTAssertEqual(chunk.input.bufferFormat.channelCount, 1)
                    XCTAssertEqual(chunk.input.bufferDuration.seconds, Double(chunk.frameCount) / targetRate, accuracy: 0.000001)
                }
                frames += Int64(chunk.frameCount)
                count += 1
                if count > 100 { XCTFail("Converter must drain and terminate at EOF"); break }
            }
            XCTAssertGreaterThan(count, 1, "Conversion must produce multiple bounded chunks")
            XCTAssertEqual(Double(frames), targetRate / 10, accuracy: 2, "EOF drain must retain the converted tail")
            XCTAssertFalse(reads.snapshot.isEmpty)
            XCTAssertTrue(reads.snapshot.allSatisfy { $0 <= 256 }, "Source reads must remain bounded")
            let before = reads.snapshot
            let afterEnd = try await reader.next()
            XCTAssertNil(afterEnd)
            XCTAssertEqual(reads.snapshot, before, "Repeated EOF must not reread the source")
        }
    }

    func test_cancelledPullDoesNotReadOrEmitAudio() async throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: false))
        let reads = SpeechPCMReadValues()
        let source = SyntheticPCMSource(format: format, frames: 400, reads: reads)
        let reader = MacSpeechPCMReader(source: source, analyzerFormat: format)
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await reader.next()
        }
        do { _ = try await task.value; XCTFail("Cancelled input must throw") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertTrue(reads.snapshot.isEmpty)
    }

    func test_inputFailurePropagatesRatherThanLookingLikeEOF() async throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: false))
        let source = SyntheticPCMSource(format: format, frames: 400, reads: SpeechPCMReadValues(), fail: true)
        let reader = MacSpeechPCMReader(source: source, analyzerFormat: format)
        do { _ = try await reader.next(); XCTFail("Read failure must throw") }
        catch SyntheticSpeechFailure.transient {} catch { XCTFail("Unexpected error: \(error)") }
    }
}

final class SpeechPCMReadValues: Sendable {
    private let values = Mutex<[AVAudioFrameCount]>([])
    func append(_ value: AVAudioFrameCount) { values.withLock { $0.append(value) } }
    var snapshot: [AVAudioFrameCount] { values.withLock { $0 } }
}

/// Ownership transfers to the production reader actor; PCM is generated only when pulled.
final class SyntheticPCMSource: MacSpeechPCMSource {
    let processingFormat: AVAudioFormat
    private var remaining: Int
    private let reads: SpeechPCMReadValues
    private let fail: Bool
    init(format: AVAudioFormat, frames: Int, reads: SpeechPCMReadValues, fail: Bool = false) {
        processingFormat = format; remaining = frames; self.reads = reads; self.fail = fail
    }
    func read(maxFrames: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        reads.append(maxFrames)
        if fail { throw SyntheticSpeechFailure.transient }
        guard remaining > 0 else { return nil }
        let count = min(remaining, Int(maxFrames))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        if processingFormat.commonFormat == .pcmFormatInt16 {
            let samples = try XCTUnwrap(buffer.int16ChannelData)
            for channel in 0..<Int(processingFormat.channelCount) {
                for frame in 0..<count { samples[channel][frame] = Int16(sin(Double(frame) * 0.1) * 6000) }
            }
        } else {
            let samples = try XCTUnwrap(buffer.floatChannelData)
            for channel in 0..<Int(processingFormat.channelCount) {
                for frame in 0..<count { samples[channel][frame] = Float(sin(Double(frame) * 0.1) * 0.2) }
            }
        }
        remaining -= count
        return buffer
    }
}

private final class SpeechDispatchCalls: Sendable {
    struct Call: Sendable {
        let kind: MacSpeechInputAdapterKind
        let url: URL
        let format: AVAudioFormat
    }
    private let calls = Mutex<[Call]>([])
    func append(_ kind: MacSpeechInputAdapterKind, url: URL, format: AVAudioFormat) {
        calls.withLock { $0.append(Call(kind: kind, url: url, format: format)) }
    }
    var snapshot: [Call] { calls.withLock { $0 } }
}
