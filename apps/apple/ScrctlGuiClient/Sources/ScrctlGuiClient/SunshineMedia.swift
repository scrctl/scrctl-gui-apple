import CoreVideo
import Foundation
import os

/// One instance per negotiated stream. The UniFFI receiver only enqueues data.
/// Each worker owns its non-Sendable codec or audio graph for its entire life.
final class SunshineMedia: Sendable {
    private let backlog = OSAllocatedUnfairLock(initialState: VideoQueue())
    private let videoSink: AsyncStream<Void>.Continuation
    private let audioSink: AsyncStream<Data>.Continuation
    private let videoWorker: Task<Void, Never>
    private let audioWorker: Task<Void, Never>

    init(hevc: Bool, requestIDR: @escaping @Sendable () -> Void,
         onFrame: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
         onFailure: @escaping @Sendable () -> Void = {}) {
        let (wakeups, video) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        // Hold a burst of up to 100 ms of five-millisecond blocks while the worker starts.
        let (samples, audio) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(20))
        videoSink = video
        audioSink = audio

        audioWorker = Task.detached(priority: .userInitiated) {
            // SpicePlayback already handles interleaved s16le, a bounded player
            // queue and AVAudioEngine restarts on output device changes.
            let player = SpicePlayback(mode: .sunshine)
            defer { player.stop() }
            var retry = ContinuousClock.now
            for await pcm in samples {
                guard !Task.isCancelled else { break }
                guard ContinuousClock.now >= retry else { continue }
                do {
                    try autoreleasepool { try player.play(pcm, rate: 48_000, channels: 2) }
                } catch {
                    player.stop()
                    retry = .now + .seconds(1)
                }
            }
        }
        videoWorker = Task.detached(priority: .userInitiated) { [audioWorker, backlog] in
            defer {
                backlog.withLock { $0.stop() }
                audioWorker.cancel()
            }
            let decoder = SunshineMediaDecoder(hevc: hevc)
            for await _ in wakeups {
                while !Task.isCancelled, let packet = backlog.withLock({ $0.next() }) {
                    let result = autoreleasepool {
                        decoder.decode(packet.data, ptsUs: packet.ptsUs, keyframe: packet.keyframe,
                                       discontinuity: packet.discontinuity)
                    }
                    guard !Task.isCancelled else { return }
                    guard backlog.withLock({ $0.generation == packet.generation }) else { continue }
                    switch result {
                    case .frame(let image):
                        if backlog.withLock({ $0.shouldPresent() }) { onFrame(image, packet.generation) }
                    case .requestIDR: requestIDR()
                    case .waiting: continue
                    case .failed: onFailure(); return
                    }
                }
            }
        }
    }

    func video(data: Data, ptsUs: UInt64, keyframe: Bool, generation: UInt64 = 0) {
        if backlog.withLock({ $0.enqueue(data, ptsUs: ptsUs, keyframe: keyframe, generation: generation) }) {
            videoSink.yield()
        }
    }

    func audio(pcm: Data) {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 4), pcm.count <= 4 * 4_800 else { return }
        audioSink.yield(pcm)
    }

    func stop() {
        videoWorker.cancel()
        audioWorker.cancel()
        backlog.withLock { $0.stop() }
        videoSink.finish()
        audioSink.finish()
    }

    deinit { stop() }

    struct VideoQueue: Sendable {
        struct Packet: Sendable {
            let data: Data
            let ptsUs: UInt64
            let keyframe: Bool
            let generation: UInt64
            let discontinuity: Bool
        }

        private(set) var generation: UInt64?
        private var pending: [Packet] = []
        private var bytes = 0
        private var starting = true
        private var stopped = false

        /// Only wake the worker on the empty-to-nonempty transition.
        mutating func enqueue(_ data: Data, ptsUs: UInt64, keyframe: Bool, generation: UInt64) -> Bool {
            guard !stopped else { return false }
            let wake = pending.isEmpty
            let changed = self.generation != nil && self.generation != generation
            self.generation = generation
            // A cold VideoToolbox service can need >200 ms for its first frame.
            // Retain up to 300 ms at 60 Hz while it starts, then only 3 frames.
            let limit = 16 * 1024 * 1024
            let lost = changed || pending.count >= (starting ? 18 : 3) || data.count > limit - bytes
            if lost {
                pending.removeAll(keepingCapacity: true)
                bytes = 0
                starting = false
            }
            let payload = data.count <= limit ? data : Data()
            bytes += payload.count
            pending.append(Packet(data: payload, ptsUs: ptsUs, keyframe: keyframe,
                                  generation: generation, discontinuity: lost))
            return wake
        }

        mutating func next() -> Packet? {
            guard !pending.isEmpty else { return nil }
            let packet = pending.removeFirst()
            bytes -= packet.data.count
            return packet
        }

        mutating func shouldPresent() -> Bool {
            // Catch up on references without displaying old startup pictures.
            guard !stopped, !starting || pending.count < 3 else { return false }
            starting = false
            return true
        }

        mutating func stop() {
            stopped = true
            pending.removeAll()
            bytes = 0
        }
    }
}
