#if os(macOS) || os(iOS)
import CoreMedia
import CoreVideo
import Foundation

/// Receives one HEVC RTP stream in the selected packetization.
/// The transport must authenticate, decrypt, and order packets before delivery.
public final class HEVCRTPDecoder {
    public enum Packetization {
        case rfc7798
        /// Remote Desktop uses one extra 16-bit field per payload, including
        /// each continuation fragment. It does not repeat it between AP units.
        case appleScreenSharing
        case fourStrips4K
    }

    private let packetization: Packetization
    private(set) var decoder: HEVCSDRDecoder?
    private var format: CMVideoFormatDescription?
    private let inBand: Bool
    // One active VPS/SPS/PPS triple, committed only after a complete marker.
    private var parameters = [UInt8: Data]()
    private var pending = [UInt8: Data]()
    private var needsRandomAccess = true {
        didSet {
            // A loss invalidates reference pictures even if VPS/SPS/PPS
            // are unchanged. Retain the parameters for an IDR-only restart.
            if needsRandomAccess && inBand { decoder = nil }
        }
    }
    private var hasPicture = false
    private var randomAccess = false
    private let payloadType: UInt8
    private let ssrc: UInt32

    private var strips = StripSequence()
    // Development diagnostics are opt-in. Keep only the first failure in
    // each outage. A gap at this boundary is after transport validation
    // and reordering, and cannot alone prove loss on the network.
    private var trace: RecoveryTrace? =
        ProcessInfo.processInfo.environment["SCRCTL_HP_RECOVERY_TRACE"] == "1" ? RecoveryTrace() : nil

    private var stripImages = [Int: CVPixelBuffer]()
    private var dirty = false

    /// After the first desktop, stale pixels cannot be used for control
    /// while a new prediction chain or a complete strip set is pending.
    public var awaitingDesktop: Bool {
        needsRandomAccess || (packetization == .fourStrips4K && stripImages.count != 4)
    }

    private var feedback = PictureLossFeedback()

    /// Poll on the serial decoder thread after each packet. No request for
    /// ordinary fragment assembly, an unchanged screen or skipped strips.
    public func pictureLossRequest() -> Data? {
        feedback.next(awaiting: awaitingDesktop, now: DispatchTime.now().uptimeNanoseconds)
    }

    /// Only an unfinished access unit needs an idle deadline. A complete
    /// static desktop, even a sparse one, must never trigger an idle PLI.
    public var waitingForMarker: Bool { timestamp != nil && !completed && !damaged }

    /// Called on the decoder queue after a full packet-idle interval.
    /// Keep the damaged timestamp so a late tail cannot finish this unit.
    public func expireIncompletePicture() {
        guard waitingForMarker else { return }
        let wasReady = !awaitingDesktop
        defer { traceTransition(wasReady: wasReady) }
        trace?.record(.markerTimeout)
        damaged = true
        pending.removeAll(keepingCapacity: true)
        fragment.removeAll(keepingCapacity: true)
        accessUnit.removeAll(keepingCapacity: true)
        discardDesktop(keepingFragments: true)
    }

    /// The last sparse update may have no following timestamp. Flush on a
    /// brief idle period, never in the middle of a fragmented picture.
    public var hasPendingDesktop: Bool { dirty && stripImages.count == 4 && completed }

    public func flushDesktop() -> CVPixelBuffer? {
        guard hasPendingDesktop else { return nil }
        dirty = false
        return compose()
    }

    private func discardDesktop(keepingFragments: Bool = false) {
        stripImages.removeAll(keepingCapacity: true)
        dirty = false
        needsRandomAccess = true
        if !keepingFragments { timestamp = nil }
    }
    private var pool: CVPixelBufferPool?

    private var timestamp: UInt32?
    private var nextSequence: UInt16?
    private var damaged = false
    private var completed = false
    private var accessUnit = Data()
    private var fragment = Data()
    private static let maxAccessUnitSize = 16 * 1024 * 1024

    public init(format: CMVideoFormatDescription, payloadType: UInt8, ssrc: UInt32) throws {
        packetization = .rfc7798
        inBand = false
        self.format = format
        self.payloadType = payloadType
        self.ssrc = ssrc
        decoder = try HEVCSDRDecoder(format: format)
    }

    /// Bootstrap a single-layer SDR stream from in-band VPS, SPS and PPS.
    /// Start decoding only on a random-access picture with a complete format.
    public init(payloadType: UInt8, ssrc: UInt32, packetization: Packetization = .rfc7798) {
        self.packetization = packetization
        inBand = true
        self.payloadType = payloadType
        self.ssrc = ssrc
    }

    /// Unknown until a valid format creates a VideoToolbox session.
    public var hardwareAccelerated: Bool? { decoder?.hardwareAccelerated }

    /// Valid only for the current call, after a base strip decoded successfully.
    public private(set) var decodedAnchorOrder: UInt16?

    /// Returns one decoded frame at most. Incomplete access units are discarded.
    public func decode(authenticatedRTP datagram: Data) throws -> CVPixelBuffer? {
        decodedAnchorOrder = nil
        guard trace != nil else { return try decodePacket(datagram) }
        let wasReady = !awaitingDesktop
        defer { traceTransition(wasReady: wasReady) }
        return try decodePacket(datagram)
    }

    private func traceTransition(wasReady: Bool) {
        if let event = trace?.transition(wasReady: wasReady, ready: !awaitingDesktop,
                                         now: DispatchTime.now().uptimeNanoseconds) {
            FileHandle.standardError.write(Data(("HP recovery " + event + "\n").utf8))
        }
    }

    private func decodePacket(_ datagram: Data) throws -> CVPixelBuffer? {
        let bytes = [UInt8](datagram)
        guard bytes.count >= 12, bytes[0] >> 6 == 2, bytes[1] & 0x7f == payloadType,
              bytes.count <= 65_535 else { return nil }
        if packetization == .fourStrips4K {
            let lane = Self.read32(bytes, at: 8) &- ssrc
            guard lane < 4 else { return nil }
            let last = bytes[1] & 128 != 0
            let step = strips.accept(lane: Int(lane), timestamp: Self.read32(bytes, at: 4),
                                     sequence: Self.read16(bytes, at: 2), last: last,
                                     markerOrder: last ? Self.stripOrder(bytes) : nil)
            // Marker order is known only at the end of a strip. When
            // the missing picture precedes this intact one, the current
            // fragments may already contain the recovery IDR.
            if step.reset {
                if let cause = strips.failure { trace?.record(cause) }
                discardDesktop(keepingFragments: step.intactContinuation)
            }
            guard step.accept else { return nil }
            let previous = step.newDesktop ? flushDesktop() : nil
            // The four SSRCs share a prediction chain. Keep unchanged strips
            // only while both lane sequences and coded picture order agree.
            do {
                let image = try decodePicture(bytes, timestamp: step.picture, gap: false)
                guard last else { return previous }
                guard let image, CVPixelBufferGetWidth(image) == 3840,
                      CVPixelBufferGetHeight(image) == 544 else {
                    trace?.record(image == nil ? .noPicture : .dimensions)
                    discardDesktop()
                    return previous
                }
                if lane == 0 { decodedAnchorOrder = Self.stripOrder(bytes) }
                stripImages[Int(lane)] = image
                dirty = true
                return lane == 3 ? (flushDesktop() ?? previous) : previous
            } catch {
                trace?.record(.decodeError)
                discardDesktop()
                throw error
            }
        }
        guard Self.read32(bytes, at: 8) == ssrc else { return nil }

        let sequence = Self.read16(bytes, at: 2)
        let packetTimestamp = Self.read32(bytes, at: 4)
        let gap: Bool
        if let nextSequence {
            let delta = sequence &- nextSequence
            guard delta < 0x8000 else { return nil }
            gap = delta != 0
            if gap { trace?.record(.rtp(lane: 0, delta: Int(delta))) }
        } else {
            gap = false
        }
        nextSequence = sequence &+ 1

        return try decodePicture(bytes, timestamp: packetTimestamp, gap: gap)
    }

    private func decodePicture(_ bytes: [UInt8], timestamp packetTimestamp: UInt32, gap: Bool) throws -> CVPixelBuffer? {
        if inBand && (gap || (timestamp != nil && timestamp != packetTimestamp && !completed)) {
            needsRandomAccess = true
        }
        // A gap before the first packet of a *new* picture does not
        // damage a complete IDR. Mid-picture gaps still discard the unit.
        let newPicture = timestamp != packetTimestamp
        if newPicture {
            pending.removeAll(keepingCapacity: true)
            hasPicture = false
            randomAccess = false
            timestamp = packetTimestamp
            damaged = false
            completed = false
            accessUnit.removeAll(keepingCapacity: true)
            fragment.removeAll(keepingCapacity: true)
        }
        guard !damaged, !completed else { return nil }
        guard !gap || (inBand && newPicture), let payload = Self.payload(bytes), appendPayload(payload) else {
            trace?.record(.payload)
            damaged = true
            needsRandomAccess = true
            return nil
        }

        guard bytes[1] & 0x80 != 0 else { return nil }
        completed = true
        guard fragment.isEmpty else {
            trace?.record(.unfinishedNAL)
            needsRandomAccess = true
            return nil
        }
        if inBand {
            for (kind, data) in pending where parameters[kind] != data {
                trace?.record(.formatChange)
                parameters[kind] = data
                needsRandomAccess = true
                format = nil
            }
            guard hasPicture, !needsRandomAccess || randomAccess else { return nil }
            if decoder == nil {
                guard let vps = parameters[32], let sps = parameters[33],
                      let pps = parameters[34] else { return nil }
                let description = try CMVideoFormatDescription(hevcParameterSets: [vps, sps, pps])
                decoder = try HEVCSDRDecoder(format: description)
                if trace != nil {
                    let size = CMVideoFormatDescriptionGetDimensions(description)
                    let event = "HP recovery decoder=\(size.width)x\(size.height) at_ms=\(DispatchTime.now().uptimeNanoseconds / 1_000_000)\n"
                    FileHandle.standardError.write(Data(event.utf8))
                }
                format = description
            }
        }
        guard !accessUnit.isEmpty, let decoder, let format else { return nil }
        do {
            let image = try decoder.decode(makeSample(timestamp: packetTimestamp, format: format))
            if trace != nil {
                let event = "HP recovery frame=\(packetTimestamp) seq=\(Self.read16(bytes, at: 2)) bytes=\(accessUnit.count) sync=\(randomAccess) ok=\(image != nil) at_ms=\(DispatchTime.now().uptimeNanoseconds / 1_000_000)\n"
                FileHandle.standardError.write(Data(event.utf8))
            }
            if image != nil { needsRandomAccess = false }
            else { trace?.record(.decoderDrop); needsRandomAccess = true }
            return image
        } catch {
            trace?.record(.decodeError)
            needsRandomAccess = true
            throw error
        }
    }

    private func compose() -> CVPixelBuffer? {
        let width = 3840, height = 2160
        if pool == nil {
            let attrs: [CFString: Any] = [
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
            ]
            guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess else { return nil }
        }
        var output: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess,
              let output, CVPixelBufferLockBaseAddress(output, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        guard let dest = CVPixelBufferGetBaseAddress(output) else { return nil }
        let dstStride = CVPixelBufferGetBytesPerRow(output)
        for i in 0..<4 {
            guard let image = stripImages[i] else { return nil }
            guard CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == 544,
                  CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
                  CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            guard let src = CVPixelBufferGetBaseAddress(image) else { return nil }
            let srcStride = CVPixelBufferGetBytesPerRow(image)
            // The first three strips use all 544 lines. Only the bottom
            // strip has padding. Cropping every strip would shift the seams.
            let origin = i * 544
            let rows = min(544, height - origin)
            let target = dest.advanced(by: origin * dstStride)
            if srcStride == dstStride && dstStride == width * 4 {
                target.copyMemory(from: src, byteCount: rows * dstStride)
            } else {
                for row in 0..<rows {
                    target.advanced(by: row * dstStride).copyMemory(from: src.advanced(by: row * srcStride), byteCount: width * 4)
                }
            }
        }
        return output
    }

    private static func payload(_ bytes: [UInt8]) -> ArraySlice<UInt8>? {
        var start = 12 + Int(bytes[0] & 0x0f) * 4
        var end = bytes.count
        if bytes[0] & 0x20 != 0 {
            let padding = Int(bytes[end - 1])
            guard padding != 0 else { return nil }
            end -= padding
        }
        if bytes[0] & 0x10 != 0 {
            guard end - start >= 4 else { return nil }
            start += 4 + Int(read16(bytes, at: start + 2)) * 4
        }
        guard end - start >= 2 else { return nil }
        return bytes[start..<end]
    }

    // In mode 7 the 16-bit field on marker packets increases by one
    // across all lanes, including when the encoder omits unchanged strips.
    private static func stripOrder(_ bytes: [UInt8]) -> UInt16? {
        guard let body = payload(bytes) else { return nil }
        let offset = (body[body.startIndex] >> 1) & 63 == 49 ? 3 : 2
        guard body.count >= offset + 2 else { return nil }
        return read16(bytes, at: body.startIndex + offset)
    }

    private func appendPayload(_ payload: ArraySlice<UInt8>) -> Bool {
        let index = payload.startIndex
        let first = payload[index]
        let second = payload[index + 1]
        let extra = packetization == .rfc7798 ? 0 : 2
        guard payload.count >= 2 + extra else { return false }
        switch (first >> 1) & 0x3f {
        case 0...47:
            guard fragment.isEmpty else { return false }
            if extra == 0 { return appendNAL(payload) }
            guard payload.count > 2 + extra else { return false }
            return appendNAL([first, second] + payload.dropFirst(2 + extra))
        case 48:
            guard fragment.isEmpty else { return false }
            var cursor = index + 2 + extra
            var count = 0
            while cursor < payload.endIndex {
                guard payload.endIndex - cursor >= 2 else { return false }
                let length = Int(payload[cursor]) << 8 | Int(payload[cursor + 1])
                cursor += 2
                guard length >= 2, length <= payload.endIndex - cursor,
                      appendNAL(payload[cursor..<(cursor + length)]) else { return false }
                count += 1
                cursor += length
            }
            return count >= 2
        case 49:
            guard payload.count >= 4 + extra else { return false }
            let header = payload[index + 2]
            let start = header & 0x80 != 0
            let end = header & 0x40 != 0
            let type = header & 0x3f
            guard type < 48, !(start && end) else { return false }
            let nalHeader = (first & 0x81) | (type << 1)
            if start {
                guard fragment.isEmpty else { return false }
                fragment.append(contentsOf: [nalHeader, second])
            } else {
                guard fragment.count >= 2, fragment[0] == nalHeader, fragment[1] == second else {
                    return false
                }
            }
            let data = payload.dropFirst(3 + extra)
            guard fragment.count + data.count <= Self.maxAccessUnitSize - accessUnit.count else {
                return false
            }
            fragment.append(contentsOf: data)
            if end {
                guard appendNAL(fragment) else { return false }
                fragment.removeAll(keepingCapacity: true)
            }
            return true
        default:
            return false
        }
    }

    private func appendNAL(_ nal: some Collection<UInt8>) -> Bool {
        guard nal.count + 4 <= Self.maxAccessUnitSize - accessUnit.count,
              let first = nal.first, first & 0x80 == 0, (first >> 1) & 0x3f < 48,
              nal[nal.index(after: nal.startIndex)] & 7 != 0 else { return false }
        if inBand {
            let kind = (first >> 1) & 0x3f
            if (32...34).contains(kind) {
                guard nal.count > 2, nal.count <= 65_535, !hasPicture else { return false }
                pending[kind] = Data(nal)
                return true
            }
            if kind < 32 && !hasPicture {
                // first_slice_segment_in_pic_flag. A missing first slice
                // must never make the remaining IDR slices look complete.
                guard nal.count >= 3, nal[nal.index(nal.startIndex, offsetBy: 2)] & 0x80 != 0 else { return false }
                hasPicture = true
                randomAccess = (16...21).contains(kind)
            }
        }
        var length = UInt32(nal.count).bigEndian
        withUnsafeBytes(of: &length) { accessUnit.append(contentsOf: $0) }
        accessUnit.append(contentsOf: nal)
        return true
    }

    private func makeSample(timestamp: UInt32, format: CMVideoFormatDescription) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        let create = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: accessUnit.count,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
            dataLength: accessUnit.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        )
        guard create == noErr, let block else { throw HEVCSDRDecoder.Failure.videoToolbox(create) }
        let copy = accessUnit.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: $0.count)
        }
        guard copy == noErr else { throw HEVCSDRDecoder.Failure.videoToolbox(copy) }

        var sample: CMSampleBuffer?
        var size = accessUnit.count
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: Int64(timestamp), timescale: 90_000),
                                        decodeTimeStamp: .invalid)
        let status = CMSampleBufferCreateReady(allocator: nil, dataBuffer: block,
                                               formatDescription: format, sampleCount: 1,
                                               sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                               sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw HEVCSDRDecoder.Failure.videoToolbox(status) }
        return sample
    }

    private static func read16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    private static func read32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(read16(bytes, at: offset)) << 16 | UInt32(read16(bytes, at: offset + 2))
    }
}

/// Private viewer-to-helper record. Limit retries across a single outage.
/// Before the first reference picture, allow time for codec setup.
struct PictureLossFeedback {
    private var started = false
    private var deadline: UInt64?
    private var attempts = 0

    mutating func next(awaiting: Bool, now: UInt64) -> Data? {
        guard awaiting else {
            started = true
            deadline = nil
            attempts = 0
            return nil
        }
        if !started && deadline == nil { deadline = now &+ 500_000_000 }
        guard attempts < 3, now >= (deadline ?? now) else { return nil }
        attempts += 1
        deadline = now &+ 500_000_000
        return Data([4, 0, 0, 0, 0, 0, 0, 0])
    }
}

enum PictureFailure: Equatable {
    case rtp(lane: Int, delta: Int)
    case interruptedStrip(previous: Int, next: Int)
    case laneOrder(previous: Int, next: Int)
    case markerOrder(lane: Int, delta: Int)
    case markerTimeout, missingOrder, payload, unfinishedNAL, formatChange
    case noPicture, dimensions, decoderDrop, decodeError
}

struct RecoveryTrace {
    private var first: PictureFailure?
    private var since: UInt64?

    mutating func record(_ cause: PictureFailure) {
        if first == nil { first = cause }
    }

    mutating func transition(wasReady: Bool, ready: Bool, now: UInt64) -> String? {
        defer { first = nil }
        if wasReady && !ready {
            since = now
            let cause = first.map { String(describing: $0) } ?? "reference"
            return "at_ms=\(now / 1_000_000) cause=\(cause)"
        }
        if ready, let start = since {
            since = nil
            return "at_ms=\(now / 1_000_000) complete_us=\((now &- start) / 1_000)"
        }
        return nil
    }
}

/// Ordered decoder input. Sparse desktops have increasing (not necessarily
/// consecutive) lanes. A missing whole picture still breaks marker order.
struct StripSequence {
    private var next = [UInt16?](repeating: nil, count: 4)
    private var timestamp: UInt32?
    private var activeLane: Int?
    private var lastLane = -1
    private var picture: UInt32 = 0
    private var nextOrder: UInt16?
    private(set) var failure: PictureFailure?

    mutating func accept(lane: Int, timestamp ts: UInt32, sequence: UInt16,
                         last: Bool, markerOrder: UInt16?)
        -> (accept: Bool, reset: Bool, picture: UInt32, newDesktop: Bool, intactContinuation: Bool) {
        let delta = next[lane].map { Int(Int16(bitPattern: sequence &- $0)) } ?? 0
        let gap = delta != 0
        next[lane] = sequence &+ 1
        let changed = timestamp != ts
        let interrupted = activeLane.map { changed || $0 != lane } ?? false
        let inPicture = activeLane == lane && !changed
        if changed {
            timestamp = ts
            lastLane = -1
        }
        let invalid = lane <= lastLane || (gap && inPicture) || (last && markerOrder == nil)
        failure = nil
        if gap { failure = .rtp(lane: lane, delta: delta) }
        else if interrupted, let activeLane { failure = .interruptedStrip(previous: activeLane, next: lane) }
        else if lane <= lastLane { failure = .laneOrder(previous: lastLane, next: lane) }
        else if last && markerOrder == nil { failure = .missingOrder }
        activeLane = last ? nil : lane
        let current = picture
        if last {
            if let nextOrder, markerOrder != nextOrder {
                if failure == nil, let markerOrder {
                    failure = .markerOrder(lane: lane, delta: Int(Int16(bitPattern: markerOrder &- nextOrder)))
                }
                // A missing whole picture will also appear as a lane
                // gap when its SSRC resumes. Start a fresh baseline so
                // that the same loss cannot invalidate recovery twice.
                for i in next.indices where i != lane { next[i] = nil }
            }
            nextOrder = markerOrder.map { $0 &+ 1 }
            lastLane = lane
            picture &+= 1
        }
        return (!invalid, failure != nil, current, changed, inPicture && !invalid)
    }
}
#endif
