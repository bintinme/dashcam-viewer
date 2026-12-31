import Foundation
import Network

/// Cameras that speak PTP/IP on port 15740, such as iCatch-based dashcams (FX60C).
/// Only the operations in `Op` are ever sent. Property writes are limited to `PTPSettingInfo` and the clock;
/// `deleteObject` and `formatStore` are sent only on request.
/// Remote capture is left out: on the FX60C the standard command made the camera drop off Wi-Fi.
public final class PTPCamera: Camera, @unchecked Sendable {
    enum Op: UInt16 {
        case getDeviceInfo = 0x1001, openSession = 0x1002, closeSession = 0x1003, getStorageIDs = 0x1004, getStorageInfo = 0x1005
        case getObjectHandles = 0x1007, getObjectInfo = 0x1008, deleteObject = 0x100B, formatStore = 0x100F
        case getPropertyDescription = 0x1014, setProperty = 0x1016, getPartialObject = 0x101B
    }

    public let family: String
    public private(set) var firmware: String?
    public let canRecord = false
    public let canTakePhoto = false
    /// The FX60C lists no reset operation; its defaults come from `settings()` instead.
    public let canFactoryReset = false
    public func factoryReset() async throws { throw CameraError.unreadable }
    private let host: String
    private let link: PTPLink
    private let isICatch: Bool
    private let properties: Set<UInt16>
    private let operations: Set<UInt16>
    public var canDelete: Bool { operations.contains(Op.deleteObject.rawValue) }
    public var canFormat: Bool { operations.contains(Op.formatStore.rawValue) }

    public static func connect(host: String, port: UInt16 = 15740) async throws -> PTPCamera {
        let link = PTPLink(host: host, port: port)
        do {
            try await withTaskCancellationHandler { try await link.open() } onCancel: { link.close() }
            var info = PTPReader(try await link.run(.getDeviceInfo))
            info.skip(8); _ = info.string(); info.skip(2)
            let operations = info.words(), _ = info.words(), properties = info.words()
            _ = info.words(); _ = info.words()
            let maker = info.string(), model = info.string()
            // iCatch firmware leaves its name blank but always offers its private operation 0x9601.
            let icatch = operations.contains(0x9601)
            let family = icatch ? "iCatch" : [maker, model].filter { !$0.isEmpty }.joined(separator: " ")
            let c = PTPCamera(host: host.split(separator: ":").first.map(String.init) ?? host, link: link,
                              family: family.isEmpty ? "PTP camera" : family, isICatch: icatch, properties: Set(properties), operations: Set(operations))
            _ = try await link.run(.openSession, [1])
            if let v = try? await c.property(0x501F) { c.firmware = v.string }
            return c
        } catch { link.close(); throw error }
    }

    private init(host: String, link: PTPLink, family: String, isICatch: Bool, properties: Set<UInt16>, operations: Set<UInt16>) {
        self.host = host; self.link = link; self.family = family; self.isICatch = isICatch; self.properties = properties; self.operations = operations
    }

    deinit { link.close() }

    /// Current value of a string or small integer property.
    private func property(_ code: UInt16) async throws -> (string: String?, number: Int?) {
        guard properties.contains(code) else { return (nil, nil) }
        var r = PTPReader(try await link.run(.getPropertyDescription, [UInt32(code)]))
        r.skip(2)
        let type = r.number(2)
        r.skip(1)
        if type == 0xFFFF { _ = r.string(); let v = r.string(); return (v.isEmpty ? nil : v, nil) }
        guard let size = [1: 1, 2: 1, 3: 2, 4: 2, 5: 4, 6: 4][type] else { return (nil, nil) }
        r.skip(size)
        return (nil, Int(r.number(size)))
    }

    public func status() async throws -> CameraStatus {
        guard properties.contains(0x5001) else { _ = try await link.run(.getStorageIDs); return CameraStatus() }
        return CameraStatus(battery: try await property(0x5001).number.flatMap(CameraBattery.init(percent:)))
    }

    public func prepareLiveView() async -> [URL] {
        guard isICatch else { return [] }
        return [URL(string: "rtsp://\(host)/H264?W=1280&H=720&BR=2000000&FPS=30")].compactMap { $0 }
    }

    public func files(progress: @escaping @Sendable (Double) -> Void) async throws -> [CameraFile] {
        var list = PTPReader(try await link.run(.getObjectHandles, [0xFFFF_FFFF, 0, 0]))
        var folders: [UInt32: (name: String, parent: UInt32)] = [:]
        var found: [(handle: UInt32, parent: UInt32, name: String, size: Int64)] = []
        let total = list.number(4)
        for done in 0..<total where list.remaining >= 4 {
            progress(Double(done) / Double(total))
            let handle = list.number(4)
            let (format, size, parent, name) = try await info(handle)
            if format == 0x3001 { folders[handle] = (name, parent) } else { found.append((handle, parent, name, Int64(size))) }
        }
        return newestFirst(found.compactMap { f in
            var path = "/" + f.name, up = f.parent, depth = 0
            while let folder = folders[up], depth < 16 { path = "/" + folder.name + path; up = folder.parent; depth += 1 }
            return CameraFile(path: path, bytes: f.size, handle: f.handle)
        })
    }

    private func info(_ handle: UInt32) async throws -> (format: UInt32, size: UInt32, parent: UInt32, name: String) {
        var o = PTPReader(try await link.run(.getObjectInfo, [handle]))
        o.skip(4)
        let format = o.number(2)
        o.skip(2)
        let size = o.number(4)
        o.skip(26)
        let parent = o.number(4)
        o.skip(10)
        return (format, size, parent, o.string())
    }

    public func delete(_ file: CameraFile) async throws {
        // Handle 0xFFFFFFFF would mean every file.
        guard canDelete, let handle = file.handle, handle != 0, handle != .max else { throw CameraError.unreadable }
        // Files are deleted by number, so make sure the number still belongs to this file.
        do {
            let now = try await info(handle)
            guard now.format != 0x3001, now.name == file.name, Int64(now.size) == file.bytes else { throw CameraError.changed }
            _ = try await link.run(.deleteObject, [handle, 0], timeout: 30)
        } catch CameraError.rejected(_, 0x2009) { throw CameraError.changed }
        catch CameraError.rejected(_, 0x200D) { throw CameraError.locked }
    }

    public func formatCard() async throws {
        guard canFormat else { throw CameraError.unreadable }
        var ids = PTPReader(try await link.run(.getStorageIDs))
        guard ids.number(4) == 1 else { throw CameraError.noSingleCard }
        let id = ids.number(4)
        var store = PTPReader(try await link.run(.getStorageInfo, [id]))
        guard store.number(2) == 4 else { throw CameraError.noSingleCard }          // 4: removable, writable
        _ = try await link.run(.formatStore, [id, 0], timeout: 120)
    }

    public func playbackSource(for file: CameraFile) -> PlaybackSource { .ranges }

    public func read(_ file: CameraFile, offset: Int64, count: Int) async throws -> Data {
        guard let h = file.handle, let start = UInt32(exactly: offset), count > 0 else { throw CameraError.unreadable }
        return try await link.run(.getPartialObject, [h, start, UInt32(count)])
    }

    /// Small reads keep the single PTP connection free for status checks between them.
    private static let chunk = 1 << 20

    public func data(for file: CameraFile) async throws -> Data {
        var out = Data()
        while Int64(out.count) < file.bytes {
            let d = try await read(file, offset: Int64(out.count), count: Int(min(Int64(Self.chunk), file.bytes - Int64(out.count))))
            guard !d.isEmpty else { throw CameraError.incomplete }
            out.append(d)
        }
        return out
    }

    public func download(_ file: CameraFile, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let temporary = destination.appendingPathExtension("download")
        try? FileManager.default.removeItem(at: temporary)
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let out = try FileHandle(forWritingTo: temporary)
        defer { try? out.close() }
        var done: Int64 = 0
        while done < file.bytes {
            try Task.checkCancellation()
            let d = try await read(file, offset: done, count: Int(min(Int64(Self.chunk), file.bytes - done)))
            guard !d.isEmpty else { throw CameraError.incomplete }
            try out.write(contentsOf: d)
            done += Int64(d.count)
            progress(Double(done) / Double(file.bytes))
        }
        try out.close()
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    public func storage() async throws -> CameraStorage? {
        var ids = PTPReader(try await link.run(.getStorageIDs))
        guard ids.number(4) > 0 else { return nil }
        var r = PTPReader(try await link.run(.getStorageInfo, [ids.number(4)]))
        r.skip(6)
        func long() -> Int64 { let low = Int64(r.number(4)); return low | Int64(r.number(4) & 0x7FFF_FFFF) << 32 }
        let capacity = long(), free = long()
        return capacity > 0 ? CameraStorage(free: free, capacity: capacity) : nil
    }

    private struct Description { var type: Int; var writable: Bool; var standard: String; var current: String; var allowed: [String] }

    private func describe(_ code: UInt16, signed: Bool) async throws -> Description? {
        var r = PTPReader(try await link.run(.getPropertyDescription, [UInt32(code)]))
        r.skip(2)
        let type = Int(r.number(2)), writable = r.number(1) == 1
        guard let size = type == 0xFFFF ? 0 : Self.sizes[type] else { return nil }
        func value() -> String {
            if type == 0xFFFF { return r.string() }
            let n = r.number(size)
            return signed && size == 2 ? String(Int16(truncatingIfNeeded: n)) : String(n)
        }
        let standard = value(), current = value()
        let allowed = r.number(1) == 2 ? (0..<min(Int(r.number(2)), 256)).map { _ in value() } : []
        return Description(type: type, writable: writable, standard: standard, current: current, allowed: allowed)
    }
    private static let sizes = [1: 1, 2: 1, 3: 2, 4: 2, 5: 4, 6: 4]

    public func settings() async throws -> [CameraSetting] {
        var out: [CameraSetting] = []
        for s in PTPSettingInfo.all where properties.contains(s.code) {
            var signed = false
            if case .number(let n) = s.style { signed = n }
            guard let d = try? await describe(s.code, signed: signed), d.writable else { continue }
            var standard: String? = d.standard
            var current = d.current, options = d.allowed.map { CameraSetting.Choice(value: $0, label: s.label($0)) }
            if case .list = s.style {                    // "MP4;TS#0": the choices, then the chosen index
                let parts = d.current.split(separator: "#")
                guard parts.count == 2 else { continue }
                current = String(parts[1])
                standard = nil                           // the camera repeats the current choice here
                options = parts[0].split(separator: ";").enumerated().map { .init(value: "\($0)", label: String($1)) }
            }
            if let c = CameraSetting(id: String(s.code, radix: 16), title: s.title, section: s.section,
                                     choices: options, current: current, currentLabel: s.label(current), standard: standard) { out.append(c) }
        }
        return out
    }

    public func apply(_ setting: CameraSetting, value: String) async throws {
        guard let code = UInt16(setting.id, radix: 16), let s = PTPSettingInfo.all.first(where: { $0.code == code }),
              setting.choices.contains(where: { $0.value == value }) else { throw CameraError.unreadable }
        if case .number(let signed) = s.style {
            guard let d = try await describe(code, signed: signed), let size = Self.sizes[d.type], let n = Int64(value) else { throw CameraError.unreadable }
            let bytes = (0..<size).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) }
            _ = try await link.run(.setProperty, [UInt32(code)], sending: Data(bytes))
        } else {
            _ = try await link.run(.setProperty, [UInt32(code)], sending: Self.encode(value))
        }
    }

    private static func encode(_ s: String) -> Data {
        let units = Array(s.utf16.prefix(254)) + [0]
        return Data([UInt8(units.count)] + units.flatMap { [UInt8($0 & 0xff), UInt8($0 >> 8)] })
    }

    public func setClock(_ date: Date) async throws {
        guard properties.contains(0x5011) else { throw CameraError.unreadable }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd'T'HHmmss'.0'"
        _ = try await link.run(.setProperty, [0x5011], sending: Self.encode(f.string(from: date)))
    }

    public func setRecording(_ on: Bool) async throws { throw CameraError.unreadable }
    public func takePhoto() async throws { throw CameraError.unreadable }
    public func close() { link.close() }
}

struct PTPReader {
    private let b: [UInt8]
    private var i = 0
    init(_ d: Data) { b = [UInt8](d) }
    var remaining: Int { b.count - i }
    mutating func skip(_ n: Int) { i = min(b.count, i + n) }
    mutating func number(_ n: Int) -> UInt32 {
        guard remaining >= n else { i = b.count; return 0 }
        defer { i += n }
        return (0..<n).reduce(0) { $0 | UInt32(b[i + $1]) << (8 * $1) }
    }
    mutating func words() -> [UInt16] {
        let n = min(Int(number(4)), remaining / 2)
        return (0..<n).map { _ in UInt16(number(2)) }
    }
    mutating func string() -> String {
        let n = min(Int(number(1)), remaining / 2)
        return String(decoding: (0..<n).map { _ in UInt16(number(2)) }.filter { $0 != 0 }, as: UTF16.self)
    }
}

/// Resumes a continuation the first time only. Used from one serial queue.
private final class Once: @unchecked Sendable {
    private var k: CheckedContinuation<Void, Error>?
    init(_ k: CheckedContinuation<Void, Error>) { self.k = k }
    func finish(_ e: Error?) {
        if let e { k?.resume(throwing: e) } else { k?.resume() }
        k = nil
    }
}

/// The PTP/IP connection pair. Transactions run strictly one after another.
actor PTPLink {
    private let host: String, port: UInt16
    private nonisolated let command: NWConnection
    private nonisolated let events: NWConnection
    private let queue = DispatchQueue(label: "camera.ptp")
    private var transaction: UInt32 = 0
    private var tail: Task<Void, Never>?

    init(host: String, port: UInt16) {
        let parts = host.split(separator: ":")
        self.host = parts.first.map(String.init) ?? host
        self.port = port
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 4
        tcp.noDelay = true
        let p = NWEndpoint.Port(rawValue: port) ?? 15740
        command = NWConnection(host: .init(self.host), port: p, using: NWParameters(tls: nil, tcp: tcp))
        events = NWConnection(host: .init(self.host), port: p, using: NWParameters(tls: nil, tcp: tcp))
    }

    nonisolated func close() { command.cancel(); events.cancel() }

    private func start(_ c: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            let once = Once(k)
            c.stateUpdateHandler = { state in
                switch state {
                case .ready: once.finish(nil)
                case .failed(let e): once.finish(e)
                case .waiting(let e): once.finish(e); c.cancel()
                case .cancelled: once.finish(CameraError.disconnected)
                default: break
                }
            }
            c.start(queue: queue)
        }
    }

    func open() async throws {
        try await start(command)
        let name: [UInt8] = [0x4D, 0, 0x61, 0, 0x63, 0, 0, 0]          // "Mac" in UTF-16
        try await send(command, type: 1, Data([UInt8](repeating: 0x4D, count: 16) + name) + Self.bytes(0x10000))
        let (type, ack) = try await packet(command)
        guard type == 2, ack.count >= 4 else { throw CameraError.unreadable }
        try await start(events)
        try await send(events, type: 3, ack.prefix(4))
        guard try await packet(events).type == 4 else { throw CameraError.unreadable }
        Task { [weak self] in                              // answer "are you there?" probes
            while let self, let p = try? await self.packet(self.events) {
                if p.type == 13 { try? await self.send(self.events, type: 14, Data()) }
            }
        }
    }

    func run(_ op: PTPCamera.Op, _ parameters: [UInt32] = [], sending: Data? = nil, timeout: Double = 15) async throws -> Data {
        let previous = tail
        let work = Task { () throws -> Data in
            await previous?.value
            return try await self.exchange(op, parameters, sending, timeout)
        }
        tail = Task { _ = try? await work.value }
        return try await work.value
    }

    private func exchange(_ op: PTPCamera.Op, _ parameters: [UInt32], _ sending: Data?, _ timeout: Double) async throws -> Data {
        // A stuck camera would otherwise block every later request.
        let watchdog = Task { [command, events] in
            try await Task.sleep(for: .seconds(timeout))
            command.cancel(); events.cancel()
        }
        defer { watchdog.cancel() }
        let id = transaction
        transaction += 1
        var request = Self.bytes(sending == nil ? 1 : 2) + Data([UInt8(op.rawValue & 0xff), UInt8(op.rawValue >> 8)]) + Self.bytes(id)
        for p in parameters { request += Self.bytes(p) }
        try await send(command, type: 6, request)
        if let sending {
            try await send(command, type: 9, Self.bytes(id) + Self.bytes(UInt32(sending.count)) + Self.bytes(0))
            try await send(command, type: 12, Self.bytes(id) + sending)
        }
        var data = Data()
        while true {
            let (type, body) = try await packet(command)
            switch type {
            case 9: continue
            case 10, 12: data.append(body.dropFirst(4))
            case 7:
                var r = PTPReader(body)
                let code = r.number(2)
                guard code == 0x2001 || (op == .openSession && code == 0x201E) else {
                    throw CameraError.rejected(command: Int(op.rawValue), status: Int(code))
                }
                return data
            default: throw CameraError.unreadable
            }
        }
    }

    private static func bytes(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }

    private func send(_ c: NWConnection, type: UInt32, _ body: Data) async throws {
        let packet = Self.bytes(UInt32(8 + body.count)) + Self.bytes(type) + body
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            c.send(content: packet, completion: .contentProcessed { e in if let e { k.resume(throwing: e) } else { k.resume() } })
        }
    }

    private func packet(_ c: NWConnection) async throws -> (type: UInt32, body: Data) {
        var head = PTPReader(try await receive(c, 8))
        let length = Int(head.number(4)), type = head.number(4)
        guard length >= 8, length <= 1 << 26 else { throw CameraError.unreadable }
        return (type, length == 8 ? Data() : try await receive(c, length - 8))
    }

    private func receive(_ c: NWConnection, _ n: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { k in
            c.receive(minimumIncompleteLength: n, maximumLength: n) { d, _, _, e in
                if let d, d.count == n { k.resume(returning: d) } else { k.resume(throwing: e ?? CameraError.disconnected) }
            }
        }
    }
}
