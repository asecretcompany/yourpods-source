import AVFoundation
@testable import YourPods

/// Drives `AudioEffectsTap.process` the way the render thread does: real
/// `AudioBufferList`s, fed block by block, laid out planar (one buffer per
/// channel — the canonical tap format) or interleaved (one buffer, every channel).
///
/// Shared by the tap tests so each one exercises the real plumbing rather than
/// calling the DSP units directly — the units being green is exactly what hid
/// the build-43 Trim Silence defect, where the detector was right and the tap
/// fed it once per buffer.
enum TapRenderHarness {

    final class BufferList {
        let list: UnsafeMutableAudioBufferListPointer
        private let storage: [UnsafeMutablePointer<Float>]
        private let channels: Int
        private let interleaved: Bool

        init(channels: Int, capacity: Int, interleaved: Bool) {
            self.channels = channels
            self.interleaved = interleaved
            if interleaved {
                list = AudioBufferList.allocate(maximumBuffers: 1)
                let data = UnsafeMutablePointer<Float>.allocate(capacity: capacity * channels)
                data.initialize(repeating: 0, count: capacity * channels)
                storage = [data]
            } else {
                list = AudioBufferList.allocate(maximumBuffers: channels)
                storage = (0..<channels).map { _ in
                    let data = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
                    data.initialize(repeating: 0, count: capacity)
                    return data
                }
            }
        }

        deinit {
            storage.forEach { $0.deallocate() }
            free(list.unsafeMutablePointer)
        }

        func load(_ planar: [[Float]], offset: Int, count: Int) {
            if interleaved {
                for f in 0..<count { for c in 0..<channels { storage[0][f * channels + c] = planar[c][offset + f] } }
                list[0] = AudioBuffer(mNumberChannels: UInt32(channels),
                                      mDataByteSize: UInt32(count * channels * MemoryLayout<Float>.size),
                                      mData: storage[0])
            } else {
                for c in 0..<channels {
                    for f in 0..<count { storage[c][f] = planar[c][offset + f] }
                    list[c] = AudioBuffer(mNumberChannels: 1,
                                          mDataByteSize: UInt32(count * MemoryLayout<Float>.size),
                                          mData: storage[c])
                }
            }
        }

        func store(into planar: inout [[Float]], offset: Int, count: Int) {
            for c in 0..<channels {
                for f in 0..<count {
                    planar[c][offset + f] = interleaved ? storage[0][f * channels + c] : storage[c][f]
                }
            }
        }
    }

    /// Feeds `planar` (equal-length channels) through `process` in `blockSize`
    /// chunks, returning the processed audio and whatever `process` reports after
    /// each block (the tap's `inSilenceGap`).
    static func render(_ planar: [[Float]], interleaved: Bool, blockSize: Int,
                       through process: (UnsafeMutablePointer<AudioBufferList>, Int) -> Int32)
        -> (output: [[Float]], gapFlags: [Int32]) {
        let total = planar[0].count
        let buffers = BufferList(channels: planar.count, capacity: blockSize, interleaved: interleaved)
        var output = planar
        var flags: [Int32] = []
        var offset = 0
        while offset < total {
            let count = min(blockSize, total - offset)
            buffers.load(planar, offset: offset, count: count)
            flags.append(process(buffers.list.unsafeMutablePointer, count))
            buffers.store(into: &output, offset: offset, count: count)
            offset += count
        }
        return (output, flags)
    }

    /// Renders through a freshly prepared tap with the given switches.
    static func renderThroughTap(_ planar: [[Float]], interleaved: Bool = false, blockSize: Int, sampleRate: Float,
                                 trimSilence: Bool = false, volumeBoost: Bool = false,
                                 tap: AudioEffectsTap = AudioEffectsTap(), prepare: Bool = true,
                                 configure: (AudioEffectsParameters) -> Void = { _ in })
        -> (output: [[Float]], gapFlags: [Int32]) {
        if prepare { tap.prepare(channelCount: planar.count, sampleRate: sampleRate) }
        tap.parameters.trimSilenceEnabled = trimSilence ? 1 : 0
        tap.parameters.volumeBoostEnabled = volumeBoost ? 1 : 0
        configure(tap.parameters)
        return render(planar, interleaved: interleaved, blockSize: blockSize) { list, frames in
            tap.process(list, frameCount: frames)
            return tap.parameters.inSilenceGap
        }
    }
}
