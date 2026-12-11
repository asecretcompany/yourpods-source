import AVFoundation
import Foundation
import Speech

enum MacSpeechInputAdapterKind: Equatable, Sendable { case pcm26, asset27 }

enum MacSpeechInputAdapter {
    typealias InputOperation = @Sendable (URL, AVAudioFormat) async throws -> CMTime?

    /// Route the verified URL and negotiated format using runtime availability and an optional fallback.
    static func dispatch(url: URL, format: AVAudioFormat, assetProviderAvailable: Bool,
                         preferred: MacSpeechInputAdapterKind? = nil,
                         pcm: InputOperation, asset: InputOperation) async throws -> CMTime? {
        try Task.checkCancellation()
        guard url.isFileURL else { throw MacSpeechError.invalidInput }
        let availableKind = kind(majorVersion: assetProviderAvailable ? 27 : 26)
        let operation = availableKind == .asset27 && preferred != .pcm26 ? asset : pcm
        let lastSample = try await operation(url, format)
        try Task.checkCancellation()
        return lastSample
    }

    /// Select the local-file adapter without raising the macOS 26 deployment floor.
    static func kind(majorVersion: Int) -> MacSpeechInputAdapterKind {
        majorVersion >= 27 ? .asset27 : .pcm26
    }

    /// Reject PCM formats that would trigger the native AnalyzerInput precondition.
    static func validateAnalyzerFormat(_ format: AVAudioFormat) throws {
        guard format.commonFormat == .pcmFormatInt16 else { throw MacSpeechError.invalidInput }
    }

    /// Feed the selected format from a verified local URL, optionally forcing the fallback in tests.
    @available(iOS 26, macOS 26, *)
    static func analyze(url: URL, format: AVAudioFormat, analyzer: SpeechAnalyzer,
                        preferred: MacSpeechInputAdapterKind? = nil) async throws -> CMTime? {
        let assetProviderAvailable: Bool
        if #available(iOS 27, macOS 27, *) { assetProviderAvailable = true }
        else { assetProviderAvailable = false }
        return try await dispatch(url: url, format: format, assetProviderAvailable: assetProviderAvailable,
                                  preferred: preferred, pcm: { url, format in
            let source = try MacSpeechAudioFileSource(url: url)
            let reader = MacSpeechPCMReader(source: source, analyzerFormat: format)
            return try await analyzer.analyzeSequence(MacSpeechPCMSequence(reader: reader))
        }, asset: { url, format in
            if #available(iOS 27, macOS 27, *) {
                return try await analyzeAsset(url: url, format: format, analyzer: analyzer)
            }
            throw MacSpeechError.speechUnavailable
        })
    }

    @available(iOS 27, macOS 27, *)
    private static func analyzeAsset(url: URL, format: AVAudioFormat, analyzer: SpeechAnalyzer) async throws -> CMTime? {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        try Task.checkCancellation()
        guard let track = tracks.first else { throw MacSpeechError.invalidInput }
        let provider = AssetInputSequenceProvider(asset: asset, track: track, analyzerFormat: format, priority: .background)
        return try await analyzer.analyzeSequence(provider.analyzerInputs)
    }
}

/// A synchronous PCM source belongs exclusively to its input-reader actor.
protocol MacSpeechPCMSource {
    var processingFormat: AVAudioFormat { get }
    func read(maxFrames: AVAudioFrameCount) throws -> AVAudioPCMBuffer?
}

private final class MacSpeechAudioFileSource: MacSpeechPCMSource {
    private let file: AVAudioFile
    var processingFormat: AVAudioFormat { file.processingFormat }

    init(url: URL) throws { file = try AVAudioFile(forReading: url) }

    func read(maxFrames: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: maxFrames) else {
            throw MacSpeechError.conversionFailed
        }
        try file.read(into: buffer, frameCount: maxFrames)
        return buffer.frameLength > 0 ? buffer : nil
    }
}

@available(iOS 26, macOS 26, *)
struct MacSpeechPCMChunk: Sendable {
    let input: AnalyzerInput
    let frameCount: AVAudioFrameCount
    let start: CMTime
    let sampleRate: Double
}

@available(iOS 26, macOS 26, *)
actor MacSpeechPCMReader {
    private let source: any MacSpeechPCMSource
    private let format: AVAudioFormat
    private let maximumFrames: AVAudioFrameCount
    private let needsConversion: Bool
    private let converter: AVAudioConverter?
    private var inputEnded = false
    private var finished = false
    private var emittedFrames: Int64 = 0

    /// Transfer a source into the actor; every read and converter callback stays actor-owned.
    init(source: sending any MacSpeechPCMSource, analyzerFormat: AVAudioFormat,
         maximumFrames: AVAudioFrameCount = 4096) {
        self.source = source
        self.format = analyzerFormat
        self.maximumFrames = maximumFrames
        needsConversion = source.processingFormat != analyzerFormat
        converter = needsConversion ? AVAudioConverter(from: source.processingFormat, to: analyzerFormat) : nil
    }

    /// Pull at most one bounded output chunk, draining the converter at end of input.
    func next() throws -> MacSpeechPCMChunk? {
        try Task.checkCancellation()
        guard !finished else { return nil }
        guard maximumFrames > 0, format.sampleRate.isFinite, format.sampleRate > 0 else {
            throw MacSpeechError.invalidInput
        }
        if !needsConversion {
            guard let buffer = try source.read(maxFrames: maximumFrames) else { finished = true; return nil }
            return try chunk(buffer)
        }
        guard let converter else { throw MacSpeechError.conversionFailed }
        while !finished {
            try Task.checkCancellation()
            guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maximumFrames) else {
                throw MacSpeechError.conversionFailed
            }
            var conversionError: NSError?
            var readError: (any Error)?
            // The SDK marks this callback NS_SWIFT_NONSENDABLE and NS_NOESCAPE. It executes
            // synchronously inside this actor, so both the source and converter remain isolated.
            let status = converter.convert(to: output, error: &conversionError) { packets, inputStatus in
                if self.inputEnded { inputStatus.pointee = .endOfStream; return nil }
                do {
                    try Task.checkCancellation()
                    if let input = try self.source.read(maxFrames: min(packets, self.maximumFrames)) {
                        inputStatus.pointee = .haveData
                        return input
                    }
                    self.inputEnded = true
                    inputStatus.pointee = .endOfStream
                } catch {
                    readError = error
                    inputStatus.pointee = .endOfStream
                }
                return nil
            }
            if let readError { throw readError }
            if let conversionError { throw conversionError }
            try Task.checkCancellation()
            switch status {
            case .endOfStream: finished = true
            case .error: throw MacSpeechError.conversionFailed
            case .haveData, .inputRanDry: break
            @unknown default: throw MacSpeechError.conversionFailed
            }
            if output.frameLength > 0 { return try chunk(output) }
            if status == .haveData { throw MacSpeechError.conversionFailed }
        }
        return nil
    }

    private func chunk(_ buffer: AVAudioPCMBuffer) throws -> MacSpeechPCMChunk {
        try MacSpeechInputAdapter.validateAnalyzerFormat(buffer.format)
        let start = CMTime(value: emittedFrames, timescale: CMTimeScale(format.sampleRate.rounded()))
        let count = buffer.frameLength
        emittedFrames += Int64(count)
        return MacSpeechPCMChunk(input: AnalyzerInput(buffer: buffer, bufferStartTime: start),
                                 frameCount: count, start: start, sampleRate: format.sampleRate)
    }
}

@available(iOS 26, macOS 26, *)
private struct MacSpeechPCMSequence: AsyncSequence, Sendable {
    typealias Element = AnalyzerInput
    let reader: MacSpeechPCMReader
    func makeAsyncIterator() -> Iterator { Iterator(reader: reader) }
    struct Iterator: AsyncIteratorProtocol {
        let reader: MacSpeechPCMReader
        mutating func next() async throws -> AnalyzerInput? { try await reader.next()?.input }
    }
}
