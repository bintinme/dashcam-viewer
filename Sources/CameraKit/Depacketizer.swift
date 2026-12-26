import CoreMedia
import Foundation

public enum VideoCodec: String, Sendable { case h264 = "H264", h265 = "H265" }

/// Turns RTP packets into decodable sample buffers (RFC 6184 for H.264, RFC 7798 for H.265).
public final class Depacketizer {
    public let codec: VideoCodec
    private var parameterSets: [UInt8: [UInt8]] = [:]
    private var format: CMVideoFormatDescription?
    private var nals: [[UInt8]] = []
    private var fragment: [UInt8]?
    private var timestamp: UInt32?
    private var lastSequence: UInt16?
    private var damaged = false
    private var needsKeyframe = true
    public private(set) var lostPackets = 0

    public init(codec: VideoCodec, parameterSets sets: [[UInt8]] = []) {
        self.codec = codec
        for s in sets { store(s) }
    }

    public var dimensions: CMVideoDimensions? { format.map(CMVideoFormatDescriptionGetDimensions) }

    private func type(_ nal: [UInt8]) -> UInt8 { codec == .h264 ? nal[0] & 0x1f : (nal[0] >> 1) & 0x3f }
    private var parameterTypes: [UInt8] { codec == .h264 ? [7, 8] : [32, 33, 34] }

    private func store(_ nal: [UInt8]) {
        guard nal.count > 2 else { return }
        let t = type(nal)
        if parameterTypes.contains(t), parameterSets[t] != nal { parameterSets[t] = nal; format = nil }
    }

    public func push(_ p: ArraySlice<UInt8>) -> [CMSampleBuffer] {
        let p = Array(p)
        guard p.count > 12, p[0] >> 6 == 2 else { return [] }
        var start = 12 + Int(p[0] & 0x0f) * 4
        var end = p.count
        if p[0] & 0x10 != 0 {
            guard p.count >= start + 4 else { return [] }
            start += 4 + (Int(p[start + 2]) << 8 | Int(p[start + 3])) * 4
        }
        if p[0] & 0x20 != 0 { end -= Int(p[p.count - 1]) }
        guard end > start else { return [] }
        let sequence = UInt16(p[2]) << 8 | UInt16(p[3])
        let ts = UInt32(p[4]) << 24 | UInt32(p[5]) << 16 | UInt32(p[6]) << 8 | UInt32(p[7])

        var out: [CMSampleBuffer] = []
        if let t = timestamp, t != ts, let s = finish() { out.append(s) }   // sender skipped the marker bit
        timestamp = ts
        if let last = lastSequence, sequence != last &+ 1 {
            lostPackets += Int(sequence &- last &- 1)
            damaged = true
            fragment = nil
        }
        lastSequence = sequence
        unpack(Array(p[start..<end]))
        if p[1] & 0x80 != 0, let s = finish() { out.append(s) }
        return out
    }

    private func unpack(_ b: [UInt8]) {
        let header = codec == .h264 ? 1 : 2
        guard b.count > header else { return }
        let t = type(b)
        switch (codec, t) {
        case (.h264, 24), (.h265, 48):              // several small NAL units in one packet
            var i = header
            while i + 2 <= b.count {
                let n = Int(b[i]) << 8 | Int(b[i + 1])
                i += 2
                guard n > 0, i + n <= b.count else { return }
                add(Array(b[i..<i + n]))
                i += n
            }
        case (.h264, 28), (.h265, 49):              // one NAL unit split over packets
            guard b.count > header + 1 else { return }
            let fu = b[header]
            if fu & 0x80 != 0 {
                fragment = codec == .h264 ? [b[0] & 0xe0 | fu & 0x1f] : [b[0] & 0x81 | (fu & 0x3f) << 1, b[1]]
            }
            guard fragment != nil else { damaged = true; return }
            fragment!.append(contentsOf: b[(header + 1)...])
            if fu & 0x40 != 0 { add(fragment!); fragment = nil }
        default:
            add(b)
        }
    }

    private func add(_ nal: [UInt8]) {
        guard nal.count > 2 else { return }
        if parameterTypes.contains(type(nal)) { store(nal) } else { nals.append(nal) }
    }

    private func finish() -> CMSampleBuffer? {
        defer { nals = []; damaged = false; fragment = nil }
        guard !nals.isEmpty else { return nil }
        if damaged { needsKeyframe = true; return nil }
        let isKey = nals.contains { let t = type($0); return codec == .h264 ? t == 5 : (16...23).contains(t) }
        if needsKeyframe && !isKey { return nil }
        if format == nil { format = makeFormat() }
        guard let format else { return nil }
        needsKeyframe = false

        var bytes: [UInt8] = []
        bytes.reserveCapacity(nals.reduce(0) { $0 + $1.count + 4 })
        for n in nals {
            withUnsafeBytes(of: UInt32(n.count).bigEndian) { bytes.append(contentsOf: $0) }
            bytes.append(contentsOf: n)
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
            let block,
            CMBlockBufferReplaceDataBytes(with: bytes, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count) == noErr
        else { return nil }
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMTime(value: Int64(timestamp ?? 0), timescale: 90_000), decodeTimeStamp: .invalid)
        var size = bytes.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
            let sample else { return nil }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary], let a = list.first {
            a[kCMSampleAttachmentKey_DisplayImmediately] = true
            a[kCMSampleAttachmentKey_NotSync] = !isKey
        }
        return sample
    }

    private func makeFormat() -> CMVideoFormatDescription? {
        let sets = parameterTypes.compactMap { parameterSets[$0] }
        guard sets.count == parameterTypes.count else { return nil }
        let storage = sets.map { set -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            p.initialize(from: set, count: set.count)
            return p
        }
        defer { storage.forEach { $0.deallocate() } }
        let pointers = storage.map { UnsafePointer($0) }
        let sizes = sets.map(\.count)
        var out: CMFormatDescription?
        if codec == .h264 {
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, formatDescriptionOut: &out)
        } else {
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &out)
        }
        return out
    }
}
