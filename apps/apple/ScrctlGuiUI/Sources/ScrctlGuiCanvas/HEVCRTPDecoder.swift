#if os(macOS)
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
    }

    private let packetization: Packetization
    private var decoder: HEVCSDRDecoder?
    private var format: CMVideoFormatDescription?
    private let inBand: Bool
    // One active VPS/SPS/PPS triple, committed only after a complete marker.
    private var parameters = [UInt8: Data]()
    private var pending = [UInt8: Data]()
    private var needsRandomAccess = true
    private var hasPicture = false
    private var randomAccess = false
    private let payloadType: UInt8
    private let ssrc: UInt32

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

    /// Returns one decoded frame at most. Incomplete access units are discarded.
    public func decode(authenticatedRTP datagram: Data) throws -> CVPixelBuffer? {
        let bytes = [UInt8](datagram)
        guard bytes.count >= 12, bytes[0] >> 6 == 2, bytes[1] & 0x7f == payloadType,
              Self.read32(bytes, at: 8) == ssrc else { return nil }

        let sequence = Self.read16(bytes, at: 2)
        let packetTimestamp = Self.read32(bytes, at: 4)
        let gap: Bool
        if let nextSequence {
            let delta = sequence &- nextSequence
            guard delta < 0x8000 else { return nil }
            gap = delta != 0
        } else {
            gap = false
        }
        nextSequence = sequence &+ 1

        if inBand && (gap || (timestamp != nil && timestamp != packetTimestamp && !completed)) {
            needsRandomAccess = true
        }
        if timestamp != packetTimestamp {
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
        guard !gap, let payload = Self.payload(bytes), appendPayload(payload) else {
            damaged = true
            needsRandomAccess = true
            return nil
        }

        guard bytes[1] & 0x80 != 0 else { return nil }
        completed = true
        guard fragment.isEmpty else {
            needsRandomAccess = true
            return nil
        }
        if inBand {
            for (kind, data) in pending where parameters[kind] != data {
                parameters[kind] = data
                needsRandomAccess = true
                decoder = nil
                format = nil
            }
            guard hasPicture, !needsRandomAccess || randomAccess else { return nil }
            if decoder == nil {
                guard let vps = parameters[32], let sps = parameters[33],
                      let pps = parameters[34] else { return nil }
                let description = try CMVideoFormatDescription(hevcParameterSets: [vps, sps, pps])
                decoder = try HEVCSDRDecoder(format: description)
                format = description
            }
        }
        guard !accessUnit.isEmpty, let decoder, let format else { return nil }
        do {
            let image = try decoder.decode(makeSample(timestamp: packetTimestamp, format: format))
            if image != nil { needsRandomAccess = false }
            return image
        } catch {
            needsRandomAccess = true
            throw error
        }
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

    private func appendPayload(_ payload: ArraySlice<UInt8>) -> Bool {
        let index = payload.startIndex
        let first = payload[index]
        let second = payload[index + 1]
        let extra = packetization == .appleScreenSharing ? 2 : 0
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
#endif
