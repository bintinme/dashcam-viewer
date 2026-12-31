// Command-line checks. `status` and `list` only read; `live` also switches on the camera's live view.
import AVFoundation
import Foundation
import CameraKit
import VideoToolbox

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
func connect() async throws -> Camera {
    let c = try await CameraFinder.find(address: ProcessInfo.processInfo.environment["CAMERA_ADDRESS"])
    print("camera: \(c.family), firmware \(c.firmware ?? "unknown")")
    return c
}

func live(_ url: URL, seconds: Double) async -> Bool {
    final class Box: @unchecked Sendable { var frames = 0, decoded = 0, bad = 0; var size = ""; var error: String?; var codec = ""; var vt: VTDecompressionSession? }
    let b = Box()
    let c = RTSPClient(url: url) { e in
        switch e {
        case .playing(let k): b.codec = k.rawValue
        case .failed(let w): b.error = w
        case .frame(let s):
            b.frames += 1
            guard let f = CMSampleBufferGetFormatDescription(s) else { return }
            let d = CMVideoFormatDescriptionGetDimensions(f); b.size = "\(d.width)x\(d.height)"
            if b.vt == nil { VTDecompressionSessionCreate(allocator: nil, formatDescription: f, decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &b.vt) }
            guard let vt = b.vt else { b.bad += 1; return }
            let r = VTDecompressionSessionDecodeFrame(vt, sampleBuffer: s, flags: [], infoFlagsOut: nil) { st, _, img, _, _ in
                if st == noErr, img != nil { b.decoded += 1 } else { b.bad += 1 }
            }
            if r != noErr { b.bad += 1 }
        }
    }
    c.start()
    let end = Date().addingTimeInterval(seconds)
    while Date() < end, b.error == nil { try? await Task.sleep(for: .milliseconds(100)) }
    c.stop()
    print("\(url.absoluteString): \(b.codec) \(b.size) received=\(b.frames) decoded=\(b.decoded) bad=\(b.bad) \(b.error ?? "")")
    return b.decoded > 0 && b.bad == 0
}

/// Writes a moving test pattern as an Annex-B file for scripts/mock_camera.py.
func encodeSample(_ path: String, hevc: Bool) throws {
    var out = Data(), session: VTCompressionSession?
    let w = 640, h = 360, code: [UInt8] = [0, 0, 0, 1]
    VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
        encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
    guard let session else { throw CameraError.unreadable }
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 15 as CFNumber)
    for i in 0..<60 {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &pb)
        CVPixelBufferLockBaseAddress(pb!, [])
        let base = CVPixelBufferGetBaseAddress(pb!)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRow(pb!)
        for y in 0..<h { for x in 0..<w {
            let p = base + y * row + x * 4, bar = abs(x - i * w / 60) < 20
            p[0] = bar ? 255 : UInt8(x * 255 / w); p[1] = bar ? 255 : UInt8(y * 255 / h); p[2] = bar ? 255 : 60; p[3] = 255
        } }
        CVPixelBufferUnlockBaseAddress(pb!, [])
        VTCompressionSessionEncodeFrame(session, imageBuffer: pb!, presentationTimeStamp: CMTime(value: Int64(i), timescale: 30), duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, s in
            guard let s, let f = CMSampleBufferGetFormatDescription(s), let block = CMSampleBufferGetDataBuffer(s) else { return }
            let a = (CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: false) as? [[CFString: Any]])?.first
            if a?[kCMSampleAttachmentKey_NotSync] as? Bool != true {
                for n in 0..<(hevc ? 3 : 2) {
                    var p: UnsafePointer<UInt8>?, len = 0
                    if hevc { CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(f, parameterSetIndex: n, parameterSetPointerOut: &p, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) }
                    else { CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, parameterSetIndex: n, parameterSetPointerOut: &p, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) }
                    if let p { out.append(contentsOf: code); out.append(p, count: len) }
                }
            }
            var d = Data(count: CMBlockBufferGetDataLength(block)); let total = d.count
            d.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: $0.baseAddress!) }
            var i = 0
            while i + 4 < d.count { let n = d[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }; out.append(contentsOf: code); out.append(d[(i + 4)..<(i + 4 + n)]); i += 4 + n }
        }
    }
    VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    try out.write(to: URL(fileURLWithPath: path))
}

do {
    switch args.first {
    case "status":
        let c = try await connect(), s = try await c.status()
        print("recording seconds:", s.recordingSeconds.map(String.init) ?? "not reported", "| battery:", s.battery?.label ?? "not reported")
        print("can record:", c.canRecord, "| can take photo:", c.canTakePhoto)
    case "list":
        let c = try await connect(), f = try await c.files()
        print("\(f.count) files, \(f.filter { $0.kind == .photo }.count) photos, \(f.filter { $0.date == nil }.count) undated")
        for x in f.prefix(5) { print(x.path, x.bytes, x.date.map { "\($0)" } ?? "-") }
    case "settings":
        let c = try await connect()
        for s in try await c.settings() { print("\(s.id) [\(s.section.rawValue)] \(s.title): \(s.label(for: s.current))  {\(s.choices.map(\.label).joined(separator: " | "))}\(s.standard.map { "  default: \(s.label(for: $0))" } ?? "")") }
        if let s = try await c.storage() { print("card free:", s.free, "of", s.capacity.map(String.init) ?? "unknown") }
    case "reset-simulator":
        // Never for a real camera, so it insists on a simulator's address.
        guard ProcessInfo.processInfo.environment["CAMERA_ADDRESS"]?.hasPrefix("127.0.0.1:") == true else { print("simulators only"); exit(1) }
        let c = try await connect()
        guard c.canFactoryReset else { print("factory reset: not offered"); break }
        let old = try await c.settings()
        if let s = old.first(where: { $0.id == "2003" }) { try await c.apply(s, value: "0") }
        try await c.factoryReset()
        print("factory reset:", try await c.settings().map(\.current) == old.map(\.current) ? "OK" : "FAILED")
    case "erase-simulator":
        guard ProcessInfo.processInfo.environment["CAMERA_ADDRESS"]?.hasPrefix("127.0.0.1:") == true else { print("simulators only"); exit(1) }
        let c = try await connect(), all = try await c.files()
        func attempt(_ what: String, _ work: () async throws -> Void) async -> String { do { try await work(); return "\(what): done" } catch { return "\(what): \(error.localizedDescription)" } }
        func check(_ name: String, _ ok: Bool) { print("erase, \(name):", ok ? "OK" : "FAILED") }
        func paths() async throws -> Set<String> { Set(try await c.files().map(\.path)) }
        let everything = Set(all.map(\.path))
        if c.canRecord {
            let a = await attempt("delete", { try await c.delete(all[0]) }), b = await attempt("format", { try await c.formatCard() })
            let kept = try await paths() == everything
            check("refused while recording", a.contains("recording") && b.contains("recording") && kept)
            try await c.setRecording(false)
        }
        // Everything is deleted using the first listing, as the app does with a selection.
        var refused: Set<String> = []
        for f in all { let r = await attempt(f.name, { try await c.delete(f) }); if !r.hasSuffix("done") { refused.insert(f.path); print("  " + r) } }
        let left = try await paths()
        check("only refused files remain", left == refused && !refused.isEmpty)
        try await c.formatCard()
        check("format empties the card", try await paths().isEmpty)
    case "try-setting" where args.count == 2:
        // Changes one setting, checks it, then puts the original value back.
        let c = try await connect()
        func read() async throws -> CameraSetting { guard let s = try await c.settings().first(where: { $0.id == args[1] }) else { throw CameraError.unreadable }; return s }
        let old = try await read(), new = old.choices.first { $0.value != old.current }!
        try await c.apply(old, value: new.value)
        let changed = try await read()
        try await c.apply(old, value: old.current)
        let back = try await read()
        print("\(old.title): \(old.label(for: old.current)) -> \(changed.label(for: changed.current)) -> \(back.label(for: back.current))",
              changed.current == new.value && back.current == old.current ? "OK" : "FAILED")
    case "get" where args.count == 3:
        let c = try await connect()
        guard let f = try await c.files().first(where: { $0.path == args[1] }) else { print("no such file"); exit(1) }
        try await c.download(f, to: URL(fileURLWithPath: args[2])) { _ in }
        print("saved", f.name)
    case "live":
        let c = try await connect()
        let urls = args.count > 1 ? [URL(string: args[1])!] : await c.prepareLiveView()
        for u in urls where await live(u, seconds: 6) { exit(0) }
        exit(1)
    case "encode-sample" where args.count == 3:
        try encodeSample(args[2], hevc: args[1] == "h265")
    default:
        print("usage: camcheck status | list | settings | try-setting ID | get CAMERA_PATH FILE | live [rtsp-url] | encode-sample h264|h265 FILE"); exit(2)
    }
} catch { print("error:", error.localizedDescription); exit(1) }
