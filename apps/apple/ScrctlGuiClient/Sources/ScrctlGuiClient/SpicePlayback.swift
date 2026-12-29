import AVFAudio
import Foundation
import os

/// Playback only. The session actor owns the graph. The render completion
/// callback only returns space to the particular queue it came from.
final class SpicePlayback {
    enum Mode { case spice, sunshine }

    struct Budget {
        let mode: Mode
        private(set) var ready = false

        init(mode: Mode = .spice) { self.mode = mode }

        var frames = 0
        var packets = 0

        mutating func reserve(_ count: Int, rate: Int) -> Bool {
            // Leave headroom beyond the 16 five-millisecond blocks needed for Sunshine startup.
            let limit = mode == .sunshine ? 32 : 16
            guard count > 0, packets < limit, count <= rate / 4 - frames else { return false }
            frames += count
            packets += 1
            // Once running, keep playing down to empty. The packet cap also guarantees
            // progress for unusually small blocks that never reach the frame threshold.
            if mode == .spice || frames >= rate * 80 / 1000 || packets == limit {
                ready = true
            }
            return true
        }

        mutating func release(_ count: Int) {
            frames -= count
            packets -= 1
            if packets == 0 { ready = false }
        }
    }

    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private let mode: Mode
    private var budget: OSAllocatedUnfairLock<Budget>

    init(mode: Mode = .spice) {
        self.mode = mode
        budget = OSAllocatedUnfairLock(initialState: Budget(mode: mode))
    }

    static func decode(_ data: Data, rate: Int, channels: Int) -> AVAudioPCMBuffer? {
        guard (8_000...192_000).contains(rate), (1...2).contains(channels),
              !data.isEmpty, data.count.isMultiple(of: 2 * channels) else { return nil }
        let frames = data.count / (2 * channels)
        guard frames <= rate / 4,
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: AVAudioChannelCount(channels)),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let output = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for frame in 0..<frames {
                for channel in 0..<channels {
                    let offset = (frame * channels + channel) * 2
                    let value = bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)
                    output[channel][frame] = Float(Int16(littleEndian: value)) / 32768
                }
            }
        }
        return buffer
    }

    func play(_ data: Data, rate: Int, channels: Int) throws {
        guard let buffer = Self.decode(data, rate: rate, channels: channels) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if format != buffer.format || engine?.isRunning != true {
            stop()
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: buffer.format)
            try engine.start()
            self.engine = engine
            self.node = player
            self.format = buffer.format
        }
        let frames = Int(buffer.frameLength)
        let queue = budget
        // Never block the receiver or enqueue unbounded audio after a stall.
        guard let node else { return }
        let ready = queue.withLock { state -> Bool? in
            guard state.reserve(frames, rate: rate) else { return nil }
            return state.ready
        }
        guard let ready else { return }
        if !ready && node.isPlaying { node.pause() }
        // Count renderable PCM, excluding downstream device latency (e.g. Bluetooth).
        node.scheduleBuffer(buffer, completionCallbackType: mode == .sunshine ? .dataRendered : .dataPlayedBack) { @Sendable _ in
            queue.withLock { $0.release(frames) }
        }
        if ready && !node.isPlaying { node.play() }
    }

    func stop() {
        node?.stop()
        engine?.stop()
        node = nil
        engine = nil
        format = nil
        budget = OSAllocatedUnfairLock(initialState: Budget(mode: mode))
    }
}
