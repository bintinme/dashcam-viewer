import Foundation

/// Parsed form of the XML that Novatek firmware returns for `/?custom=1&cmd=N`.
public struct CommandReply: Sendable {
    public let status: Int
    public let string: String?
    public let value: Int?
}

/// Cameras with a Novatek chipset (Aoocci R2, many Viofo-style dashcams): HTTP commands plus
/// a web folder listing. Only the commands below are ever sent; `factoryReset`, `format` and
/// `deleteFile` only on request. "Delete all" (4004) and firmware update (3013) are left out on purpose.
public final class NovatekCamera: Camera, @unchecked Sendable {
    public enum Command: Int, Sendable {
        case takePhoto = 1001
        case record = 2001
        case startLiveView = 2015
        case recordingTime = 2016
        case photoWhileRecording = 2017
        case liveViewURL = 2019
        case supportedCommands = 3002
        case setDate = 3005
        case setTime = 3006
        case currentSettings = 3014
        case freeSpace = 3017
        case videoSizes = 3030
        case settingChoices = 3031
        case format = 3010
        case factoryReset = 3011
        case firmwareVersion = 3012
        case batteryLevel = 3019
        case deleteFile = 4003
    }

    public let host: String
    private let session: URLSession
    public let family = "Novatek"
    public private(set) var firmware: String?
    private var supported: Set<Int>?
    private func allows(_ c: Command) -> Bool { supported?.contains(c.rawValue) ?? true }
    /// Stricter than `allows`: the camera must have named the command itself.
    private func lists(_ c: Command) -> Bool { supported?.contains(c.rawValue) ?? false }
    public var canFactoryReset: Bool { lists(.factoryReset) }
    public var canDelete: Bool { lists(.deleteFile) }
    public var canFormat: Bool { lists(.format) }
    public var canRecord: Bool { allows(.record) && allows(.recordingTime) }
    public var canTakePhoto: Bool { allows(.takePhoto) }

    /// Fails unless a Novatek camera answers at `host`.
    public static func connect(host: String) async throws -> NovatekCamera {
        let c = NovatekCamera(host: host)
        guard let v = try await c.send(.firmwareVersion).string else { throw CameraError.unreadable }
        c.firmware = v
        c.supported = await c.supportedCommands()
        return c
    }

    private init(host: String) {
        self.host = host
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 6
        c.waitsForConnectivity = false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.connectionProxyDictionary = [:]
        session = URLSession(configuration: c)
    }

    private func url(path: String) throws -> URL {
        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "http://\(host)\(encoded)"), url.host != nil else { throw CameraError.badAddress }
        return url
    }

    private func text(_ url: URL, timeout: TimeInterval = 6) async throws -> String {
        let (data, response) = try await session.data(for: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout))
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw CameraError.http(http.statusCode) }
        return String(decoding: data, as: UTF8.self)
    }

    private func raw(_ command: Command, parameter: Int? = nil, text string: String? = nil, timeout: TimeInterval = 6) async throws -> String {
        var query = "custom=1&cmd=\(command.rawValue)"
        if let parameter { query += "&par=\(parameter)" }
        if let string { query += "&str=\(string)" }
        return try await self.query(query, timeout: timeout)
    }

    private func query(_ query: String, timeout: TimeInterval = 6) async throws -> String {
        guard let url = URL(string: "http://\(host)/?\(query)") else { throw CameraError.badAddress }
        return try await text(url, timeout: timeout)
    }

    @discardableResult
    private func send(_ command: Command, parameter: Int? = nil, text string: String? = nil, timeout: TimeInterval = 6) async throws -> CommandReply {
        guard let reply = Self.parseReply(try await raw(command, parameter: parameter, text: string, timeout: timeout)) else { throw CameraError.unreadable }
        guard reply.status >= 0 else { throw CameraError.rejected(command: command.rawValue, status: reply.status) }
        return reply
    }

    /// nil when the camera doesn't publish a list.
    private func supportedCommands() async -> Set<Int>? {
        guard let body = try? await raw(.supportedCommands) else { return nil }
        let found = Set(matches("<Cmd>\\s*(\\d+)\\s*</Cmd>", in: body).compactMap { Int($0[1]) })
        return found.count > 1 ? found : nil
    }

    public func status() async throws -> CameraStatus {
        var s = CameraStatus()
        if allows(.recordingTime) { s.recordingSeconds = try await send(.recordingTime).value ?? 0 }
        else { try await send(.firmwareVersion) }
        if lists(.batteryLevel), let level = try? await send(.batteryLevel).value { s.battery = CameraBattery(novatekLevel: level) }
        return s
    }

    public func setRecording(_ on: Bool) async throws { try await send(.record, parameter: on ? 1 : 0) }

    public func takePhoto() async throws {
        let recording = (try await status().recordingSeconds ?? 0) > 0
        try await send(recording && allows(.photoWhileRecording) ? .photoWhileRecording : .takePhoto)
    }

    public func factoryReset() async throws {
        guard canFactoryReset else { throw CameraError.unreadable }
        try await send(.factoryReset)
    }

    private func requireStopped() async throws {
        guard (try await status().recordingSeconds ?? 0) == 0 else { throw CameraError.recording }
    }

    public func delete(_ file: CameraFile) async throws {
        guard canDelete else { throw CameraError.unreadable }
        try await requireStopped()
        // The camera names its card "A:" and uses backslashes: A:\CARDV\PHOTO\0001.JPG
        let path = "A:" + file.path.replacingOccurrences(of: "/", with: "\\")
        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-_.:"))) else { throw CameraError.unreadable }
        do { try await send(.deleteFile, text: encoded, timeout: 20) }
        catch CameraError.rejected(_, -4) { throw CameraError.locked }
    }

    public func formatCard() async throws {
        guard canFormat else { throw CameraError.unreadable }
        try await requireStopped()
        // 1 is the memory card. 0 would erase the camera's internal flash.
        try await send(.format, parameter: 1, timeout: 120)
    }

    public func close() { session.invalidateAndCancel() }

    /// The R2 answers RTSP with 404 until live view has been switched on.
    public func prepareLiveView() async -> [URL] {
        _ = try? await send(.startLiveView, parameter: 1)
        var urls: [URL] = []
        if let body = try? await raw(.liveViewURL) {
            for m in matches("(rtsp://[^<\\s]+)", in: body) {
                if let u = URL(string: m[1]), !urls.contains(u) { urls.append(u) }
            }
        }
        let bare = host.split(separator: ":").first.map(String.init) ?? host
        for path in ["xxx.mov", "live", "xxxx.mp4", ""] {
            if let u = URL(string: "rtsp://\(bare)/\(path)"), !urls.contains(u) { urls.append(u) }
        }
        return urls
    }

    public func files(progress: @escaping @Sendable (Double) -> Void) async throws -> [CameraFile] {
        var result: [CameraFile] = []
        var pending = ["/"]
        var seen: Set<String> = ["/"]
        while let folder = pending.popLast() {
            let listing = Self.parseListing(try await text(try url(path: folder)))
            result += listing.files
            for sub in listing.folders where seen.count < 64 && seen.insert(sub).inserted { pending.append(sub) }
        }
        return newestFirst(result)
    }

    public func data(for file: CameraFile) async throws -> Data {
        let (data, response) = try await session.data(from: try url(path: file.path))
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw CameraError.http(http.statusCode) }
        return data
    }

    public func playbackSource(for file: CameraFile) throws -> PlaybackSource { .url(try url(path: file.path)) }

    public func read(_ file: CameraFile, offset: Int64, count: Int) async throws -> Data {
        var r = URLRequest(url: try url(path: file.path))
        r.setValue("bytes=\(offset)-\(offset + Int64(count) - 1)", forHTTPHeaderField: "Range")
        let (data, response) = try await session.data(for: r)
        guard (response as? HTTPURLResponse)?.statusCode == 206 else { throw CameraError.unreadable }
        return data
    }

    public func download(_ file: CameraFile, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        try await HTTPDownload.fetch(try url(path: file.path), to: destination, progress: progress)
    }

    public func storage() async throws -> CameraStorage? {
        guard allows(.freeSpace) else { return nil }
        return try await send(.freeSpace).value.flatMap { $0 > 0 ? CameraStorage(free: Int64($0)) : nil }
    }

    public func settings() async throws -> [CameraSetting] {
        let current = Self.parseCurrentSettings(try await raw(.currentSettings))
        var choices = Self.parseChoices((try? await raw(.settingChoices, text: "all")) ?? "")
        if choices[2002] == nil, let body = try? await raw(.videoSizes) { choices[2002] = Self.parseVideoSizes(body) }
        return NovatekSettingInfo.all.compactMap { s in
            guard supported?.contains(s.command) ?? true, let now = current[s.command] else { return nil }
            var options = choices[s.command] ?? []
            if options.isEmpty && s.isSwitch { options = [.init(value: "0", label: "Off"), .init(value: "1", label: "On")] }
            guard !options.isEmpty else { return nil }
            return CameraSetting(id: "\(s.command)", title: s.title, section: s.section, choices: options, current: now)
        }
    }

    public func apply(_ setting: CameraSetting, value: String) async throws {
        guard let command = Int(setting.id), NovatekSettingInfo.all.contains(where: { $0.command == command }),
              setting.choices.contains(where: { $0.value == value }), let number = Int(value) else { throw CameraError.unreadable }
        guard let reply = Self.parseReply(try await query("custom=1&cmd=\(command)&par=\(number)")) else { throw CameraError.unreadable }
        guard reply.status >= 0 else { throw CameraError.rejected(command: command, status: reply.status) }
    }

    public func setClock(_ date: Date) async throws {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        try await send(.setDate, text: f.string(from: date))
        f.dateFormat = "HH:mm:ss"
        try await send(.setTime, text: f.string(from: date))
    }

    // MARK: Parsing

    static func parseCurrentSettings(_ xml: String) -> [Int: String] {
        var out: [Int: String] = [:]
        for m in matches("<Cmd>\\s*(\\d+)\\s*</Cmd>\\s*<Status>\\s*(-?\\d+)\\s*</Status>", in: xml) { if let c = Int(m[1]) { out[c] = m[2] } }
        return out
    }

    static func parseChoices(_ xml: String) -> [Int: [CameraSetting.Choice]] {
        var out: [Int: [CameraSetting.Choice]] = [:]
        for item in xml.components(separatedBy: "<Item>").dropFirst() {
            guard let c = matches("<Cmd>\\s*(\\d+)\\s*</Cmd>", in: item).first.flatMap({ Int($0[1]) }) else { continue }
            out[c] = matches("<Index>\\s*(\\d+)\\s*</Index>\\s*<Id>([^<]*)</Id>", in: item).map { .init(value: $0[1], label: tidy($0[2])) }
        }
        return out
    }

    static func parseVideoSizes(_ xml: String) -> [CameraSetting.Choice] {
        matches("<Name>([^<]*)</Name>\\s*<Index>\\s*(\\d+)\\s*</Index>", in: xml).map { .init(value: $0[2], label: tidy($0[1])) }
    }

    private static func tidy(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "_", with: " ")
        return ["ON": "On", "OFF": "Off"][t.uppercased()] ?? t
    }

    public static func parseReply(_ xml: String) -> CommandReply? {
        guard let status = matches("<Status>\\s*(-?\\d+)\\s*</Status>", in: xml).first.flatMap({ Int($0[1]) }) else { return nil }
        return CommandReply(
            status: status,
            string: matches("<String>([^<]*)</String>", in: xml).first?[1],
            value: matches("<Value>\\s*(-?\\d+)\\s*</Value>", in: xml).first.flatMap { Int($0[1]) })
    }

    /// Reads the camera's HTML folder page. Links with a query string are skipped: on this
    /// firmware the "Remove" link deletes a file as soon as it is requested.
    public static func parseListing(_ html: String) -> (folders: [String], files: [CameraFile]) {
        var folders: [String] = [], files: [CameraFile] = []
        for row in html.components(separatedBy: "<tr>").dropFirst() {
            guard let href = matches("href=\"([^\"]+)\"", in: row).map({ $0[1] }).first(where: { !$0.contains("?") }) else { continue }
            var path = href.removingPercentEncoding ?? href
            if !path.hasPrefix("/") { path = "/" + path }
            if path.contains("..") { continue }
            if row.contains("<i>folder</i>") { folders.append(path); continue }
            let plain = row.replacingOccurrences(of: "<[^>]*>", with: " ", options: .regularExpression)
            var bytes: Int64 = 0
            if let m = matches("([\\d.]+)\\s*(KB|MB|GB|B)\\b", in: plain).first(where: { !$0[1].hasSuffix(".") }), let n = Double(m[1]) {
                let scale: [String: Double] = ["B": 1, "KB": 1024, "MB": 1_048_576, "GB": 1_073_741_824]
                bytes = Int64(n * (scale[m[2].uppercased()] ?? 1))
            }
            // Sizes are rounded to about 0.01 MB.
            if let f = CameraFile(path: path, bytes: bytes, sizeTolerance: max(20_000, bytes / 100)) { files.append(f) }
        }
        return (folders, files)
    }
}

/// Downloads to a temporary file and moves it into place only once complete.
final class HTTPDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let progress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var moveError: Error?

    private init(_ destination: URL, _ progress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.progress = progress
    }

    static func fetch(_ url: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let d = HTTPDownload(destination, progress)
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.connectionProxyDictionary = [:]
        let session = URLSession(configuration: c, delegate: d, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in d.continuation = c; task.resume() }
        } onCancel: { task.cancel() }
    }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData: Int64, totalBytesWritten n: Int64, totalBytesExpectedToWrite t: Int64) {
        if t > 0 { progress(Double(n) / Double(t)) }
    }

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            if let http = t.response as? HTTPURLResponse {
                guard http.statusCode == 200 else { throw CameraError.http(http.statusCode) }
                let got = try FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int64 ?? 0
                if http.expectedContentLength > 0, got != http.expectedContentLength { throw URLError(.networkConnectionLost) }
            }
            try FileManager.default.moveItem(at: location, to: destination)
        } catch { moveError = error }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let e = error ?? moveError { continuation?.resume(throwing: e) } else { continuation?.resume() }
        continuation = nil
    }
}
