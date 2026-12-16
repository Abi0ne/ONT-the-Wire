import AVFoundation
import os

/// Plays the audio received by the test calls on the Mac's output, so the
/// acceptance test can be heard: each call feeds its own 8 kHz channel and the
/// two are mixed. Only output is used: no microphone permission.
final class AudioMonitor: @unchecked Sendable {
    private struct Buffers {
        var channels: [[Int16]] = []
        /// Wait for this much audio before playing a channel, to ride out
        /// network jitter.
        var primed: [Bool] = []
    }

    private static let sampleRate = 8000.0
    private static let prebuffer = 1200 // 150 ms
    private static let maxBacklog = 8000 // 1 s: drop older audio beyond this

    private let engine = AVAudioEngine()
    private let state = OSAllocatedUnfairLock(initialState: Buffers())
    private var source: AVAudioSourceNode?

    /// Starts playback; false if the Mac has no usable audio output.
    func start(channels: Int) -> Bool {
        state.withLock {
            $0.channels = Array(repeating: [], count: channels)
            $0.primed = Array(repeating: false, count: channels)
        }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1) else { return false }
        let node = AVAudioSourceNode(format: format) { [state] _, _, frameCount, bufferList in
            let output = UnsafeMutableAudioBufferListPointer(bufferList)
            guard let pointer = output.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let frames = Int(frameCount)
            for i in 0..<frames { pointer[i] = 0 }
            state.withLock { buffers in
                for index in buffers.channels.indices {
                    if !buffers.primed[index] {
                        guard buffers.channels[index].count >= Self.prebuffer else { continue }
                        buffers.primed[index] = true
                    }
                    let available = min(frames, buffers.channels[index].count)
                    for i in 0..<available { pointer[i] += Float(buffers.channels[index][i]) / 32768 }
                    buffers.channels[index].removeFirst(available)
                    // Ran dry: prebuffer again before resuming.
                    if available < frames { buffers.primed[index] = false }
                }
            }
            for i in 0..<frames { pointer[i] = max(-1, min(1, pointer[i])) }
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        source = node
        do {
            try engine.start()
            return true
        } catch {
            stop()
            return false
        }
    }

    /// Adds received audio to one channel; called on the RTP queues. Live
    /// audio is capped to the last second; `unbounded` keeps a whole phrase.
    func push(_ samples: [Int16], channel: Int, unbounded: Bool = false) {
        state.withLock { buffers in
            guard buffers.channels.indices.contains(channel) else { return }
            buffers.channels[channel] += samples
            let excess = buffers.channels[channel].count - Self.maxBacklog
            if excess > 0, !unbounded { buffers.channels[channel].removeFirst(excess) }
        }
    }

    func stop() {
        engine.stop()
        if let source { engine.detach(source) }
        source = nil
        state.withLock { $0 = Buffers() }
    }
}
