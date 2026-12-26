import CoreMedia
import Foundation
import Network

/// Minimal RTSP player: one video track, carried inside the RTSP TCP connection.
public final class RTSPClient: @unchecked Sendable {
    public enum Event {
        case playing(VideoCodec)
        case frame(CMSampleBuffer)
        case failed(String)
    }

    private let url: URL
    private let onEvent: (Event) -> Void
    private let queue = DispatchQueue(label: "r2.rtsp")
    private var connection: NWConnection?
    private var buffer: [UInt8] = []
    private var cseq = 0
    private var waiting: [Int: (Response) -> Void] = [:]
    private var sessionID: String?
    private var depacketizer: Depacketizer?
    private var timer: DispatchSourceTimer?
    private var lastActivity = Date()
    private var lastKeepalive = Date()
    private var done = false

    struct Response { var code: Int; var headers: [String: String]; var body: String }
    struct Track: Equatable { var codec: VideoCodec; var control: String; var parameterSets: [[UInt8]] }

    /// Events arrive on a private queue. After `.failed` or `stop()` nothing more is sent.
    public init(url: URL, onEvent: @escaping (Event) -> Void) {
        self.url = url
        self.onEvent = onEvent
    }

    public func start() {
        queue.async { [self] in
            guard let host = url.host, let port = NWEndpoint.Port(rawValue: UInt16(clamping: url.port ?? 554)) else { return fail("Bad stream address.") }
            let c = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
            connection = c
            c.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready: self.describe(); self.receive()
                case .failed(let e): self.fail("Lost the stream: \(e.localizedDescription)")
                default: break
                }
            }
            c.start(queue: queue)
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 1, repeating: 1)
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            t.resume()
        }
    }

    public func stop() {
        queue.async { [self] in
            guard !done else { return }
            if sessionID != nil, let c = connection {
                done = true
                timer?.cancel()
                c.send(content: Data(message("TEARDOWN", url.absoluteString).utf8), completion: .contentProcessed { _ in c.cancel() })
            } else { close() }
        }
    }

    private func close() { done = true; timer?.cancel(); timer = nil; connection?.cancel(); connection = nil; waiting = [:] }
    private func fail(_ why: String) { guard !done else { return }; close(); onEvent(.failed(why)) }

    private func tick() {
        if Date().timeIntervalSince(lastActivity) > 6 { return fail("The camera stopped sending video.") }
        if sessionID != nil, Date().timeIntervalSince(lastKeepalive) > 15 {
            lastKeepalive = Date()
            request("OPTIONS", url.absoluteString) { _ in }
        }
    }

    private func message(_ method: String, _ target: String, _ headers: [String] = []) -> String {
        cseq += 1
        var lines = ["\(method) \(target) RTSP/1.0", "CSeq: \(cseq)", "User-Agent: DashcamViewer"] + headers
        if let sessionID { lines.append("Session: \(sessionID)") }
        return lines.joined(separator: "\r\n") + "\r\n\r\n"
    }

    private func request(_ method: String, _ target: String, _ headers: [String] = [], then: @escaping (Response) -> Void) {
        let text = message(method, target, headers)
        waiting[cseq] = then
        connection?.send(content: Data(text.utf8), completion: .contentProcessed { [weak self] e in
            if let e { self?.fail("Lost the stream: \(e.localizedDescription)") }
        })
    }

    private func describe() {
        request("DESCRIBE", url.absoluteString, ["Accept: application/sdp"]) { [self] r in
            guard r.code == 200 else { return fail("No live stream at \(url.absoluteString) (RTSP \(r.code)).") }
            guard let track = Self.parseSDP(r.body) else { return fail("The live stream isn't H.264 or H.265 video.") }
            depacketizer = Depacketizer(codec: track.codec, parameterSets: track.parameterSets)
            let base = r.headers["content-base"] ?? r.headers["content-location"] ?? url.absoluteString
            request("SETUP", Self.resolve(track.control, base: base), ["Transport: RTP/AVP/TCP;unicast;interleaved=0-1"]) { [self] r in
                guard r.code == 200, let s = r.headers["session"] else { return fail("The camera refused streaming over TCP (RTSP \(r.code)).") }
                sessionID = s.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) }
                request("PLAY", base, ["Range: npt=0.000-"]) { [self] r in
                    guard r.code == 200 else { return fail("The camera refused to start the stream (RTSP \(r.code)).") }
                    onEvent(.playing(track.codec))
                }
            }
        }
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, complete, error in
            guard let self, !self.done else { return }
            if let data, !data.isEmpty {
                self.buffer.append(contentsOf: data)
                self.parse()
            }
            if complete || error != nil {
                self.fail(self.depacketizer == nil
                    ? "The camera refused to start live view. Close its phone app if it's open, or turn the camera off and on."
                    : "The camera closed the stream.")
            } else { self.receive() }
        }
    }

    private func parse() {
        var i = 0
        while i < buffer.count, !done {
            if buffer[i] == 0x24 {                                      // '$', channel, length, payload
                guard buffer.count - i >= 4 else { break }
                let n = Int(buffer[i + 2]) << 8 | Int(buffer[i + 3])
                guard buffer.count - i >= 4 + n else { break }
                if buffer[i + 1] == 0, let d = depacketizer {
                    lastActivity = Date()
                    for s in d.push(buffer[(i + 4)..<(i + 4 + n)]) { onEvent(.frame(s)) }
                }
                i += 4 + n
            } else if buffer[i] == 0x52 {                               // 'R' of RTSP/1.0
                guard let (r, used) = Self.parseResponse(buffer[i...]) else { break }
                lastActivity = Date()
                i += used
                if let n = r.headers["cseq"].flatMap({ Int($0) }), let h = waiting.removeValue(forKey: n) { h(r) }
            } else { i += 1 }
        }
        buffer.removeFirst(min(i, buffer.count))
        if buffer.count > 4_000_000 { fail("The stream data was unreadable.") }
    }

    static func parseResponse(_ b: ArraySlice<UInt8>) -> (Response, Int)? {
        guard let end = Data(b).range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: b.prefix(end.lowerBound), as: UTF8.self).components(separatedBy: "\r\n")
        let status = lines[0].split(separator: " ")
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            guard let c = l.firstIndex(of: ":") else { continue }
            headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        let length = max(0, headers["content-length"].flatMap { Int($0) } ?? 0)
        guard b.count >= end.upperBound + length else { return nil }
        let body = String(decoding: b.dropFirst(end.upperBound).prefix(length), as: UTF8.self)
        return (Response(code: status.count > 1 ? Int(status[1]) ?? 0 : 0, headers: headers, body: body), end.upperBound + length)
    }

    static func resolve(_ control: String, base: String) -> String {
        if control.isEmpty || control == "*" { return base }
        if control.lowercased().hasPrefix("rtsp://") { return control }
        return base.hasSuffix("/") ? base + control : base + "/" + control
    }

    static func parseSDP(_ sdp: String) -> Track? {
        var inVideo = false
        var codec: VideoCodec?, control = "", sets: [[UInt8]] = []
        for line in sdp.split(whereSeparator: \.isNewline).map(String.init) {
            if line.hasPrefix("m=") { if inVideo { break }; inVideo = line.hasPrefix("m=video"); continue }
            guard inVideo else { continue }
            if line.hasPrefix("a=control:") { control = String(line.dropFirst(10)).trimmingCharacters(in: .whitespaces) }
            if line.hasPrefix("a=rtpmap:") {
                let u = line.uppercased()
                codec = u.contains(" H264/") ? .h264 : (u.contains(" H265/") || u.contains(" HEVC/")) ? .h265 : nil
            }
            if line.hasPrefix("a=fmtp:"), let space = line.firstIndex(of: " ") {
                for part in line[space...].split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                    guard let eq = part.firstIndex(of: "="), part.lowercased().hasPrefix("sprop-") else { continue }
                    for v in part[part.index(after: eq)...].split(separator: ",") {
                        if let d = Data(base64Encoded: String(v)) { sets.append([UInt8](d)) }
                    }
                }
            }
        }
        return codec.map { Track(codec: $0, control: control, parameterSets: sets) }
    }
}
