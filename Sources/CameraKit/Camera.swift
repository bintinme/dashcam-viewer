import Foundation

public enum CameraError: LocalizedError {
    case badAddress
    case notFound
    case http(Int)
    case rejected(command: Int, status: Int)
    case unreadable
    case disconnected
    case incomplete
    case locked
    case recording
    case changed
    case noSingleCard

    public var errorDescription: String? {
        switch self {
        case .badAddress: return "The camera address isn't valid."
        case .notFound: return "No supported camera answered on this Wi-Fi network."
        case .http(let code): return "The camera answered with HTTP error \(code)."
        case .rejected(let command, let status):
            return "The camera refused command \(String(command, radix: 16)) (status \(String(status, radix: 16)))."
        case .unreadable: return "The camera sent a reply this app doesn't understand."
        case .disconnected: return "The connection to the camera was lost."
        case .incomplete: return "The camera stopped before the whole file arrived."
        case .locked: return "The file is protected on the camera."
        case .recording: return "The camera is recording. Stop recording in the Live tab first."
        case .changed: return "The card's contents have changed. Choose Refresh and try again."
        case .noSingleCard: return "The camera didn't report exactly one removable memory card, so nothing was formatted."
        }
    }
}

public struct CameraFile: Identifiable, Hashable, Sendable {
    public enum Kind: String, Sendable { case video = "Video", photo = "Photo", other = "Other" }
    public let path: String
    public let name: String
    public let kind: Kind
    public let bytes: Int64
    /// How far `bytes` may be from the real size; some cameras round it.
    public let sizeTolerance: Int64
    public let date: Date?
    let handle: UInt32?

    public var id: String { path }
    /// The folder on the card, such as "/VIDEO".
    public var folder: String { (path as NSString).deletingLastPathComponent }
    public var sortDate: Date { date ?? .distantPast }
    public var fileExtension: String { (name as NSString).pathExtension.lowercased() }
    /// AVPlayer can't open raw .TS files.
    public var playsInApp: Bool { kind == .video && ["mp4", "mov"].contains(fileExtension) }

    init?(path: String, bytes: Int64, sizeTolerance: Int64 = 0, handle: UInt32? = nil) {
        let name = (path as NSString).lastPathComponent
        switch (name as NSString).pathExtension.lowercased() {
        case "mp4", "mov", "ts": kind = .video
        case "jpg", "jpeg": kind = .photo
        default: kind = .other
        }
        // Names come from the camera and are used for local files.
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !path.contains("..") else { return nil }
        self.path = path
        self.name = name
        self.bytes = bytes
        self.sizeTolerance = sizeTolerance
        self.handle = handle
        date = Self.date(fromName: name)
    }

    /// Names look like 20260101120500_000054.MP4 or 20260102_120000.TS, in camera-local time.
    static func date(fromName name: String) -> Date? {
        guard let m = matches("^(\\d{8})_?(\\d{6})", in: name).first else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMddHHmmss"
        return f.date(from: m[1] + m[2])
    }
}

public enum PlaybackSource {
    case url(URL)
    /// Read byte ranges through `Camera.read`.
    case ranges
}

public struct CameraStatus: Sendable {
    /// nil when the camera doesn't report it.
    public var recordingSeconds: Int?
    public var battery: CameraBattery?
}

public struct CameraBattery: Equatable, Sendable {
    /// "85%", or a word such as "Low" for cameras that only report a rough level.
    public let label: String
    /// 0 to 1; nil while charging, when some cameras stop reporting a level.
    public let fraction: Double?
    public var isCharging: Bool { fraction == nil }
    public var isLow: Bool { fraction.map { $0 <= 0.2 } ?? false }

    init?(percent: Int) {
        guard (0...100).contains(percent) else { return nil }
        label = "\(percent)%"; fraction = Double(percent) / 100
    }

    /// Novatek's rough scale.
    init?(novatekLevel: Int) {
        switch novatekLevel {
        case 0: label = "Full"; fraction = 1
        case 1: label = "Medium"; fraction = 0.5
        case 2: label = "Low"; fraction = 0.2
        case 3, 4: label = "Empty"; fraction = 0
        case 5: label = "Charging"; fraction = nil
        default: return nil
        }
    }
}

/// One connected camera, whatever protocol it speaks. Implementations must never flash firmware or
/// edit Wi-Fi details. Only `delete`, `formatCard` and `factoryReset` destroy anything.
public protocol Camera: AnyObject, Sendable {
    var family: String { get }
    var firmware: String? { get }
    var canRecord: Bool { get }
    var canTakePhoto: Bool { get }
    func status() async throws -> CameraStatus
    /// Switches live view on if needed; addresses are in order of preference.
    func prepareLiveView() async -> [URL]
    func files(progress: @escaping @Sendable (Double) -> Void) async throws -> [CameraFile]
    func playbackSource(for file: CameraFile) throws -> PlaybackSource
    func read(_ file: CameraFile, offset: Int64, count: Int) async throws -> Data
    func data(for file: CameraFile) async throws -> Data
    /// Writes to `destination` only once the whole file has arrived.
    func download(_ file: CameraFile, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws
    func setRecording(_ on: Bool) async throws
    func takePhoto() async throws
    /// Free space on the memory card; nil when not reported.
    func storage() async throws -> CameraStorage?
    func settings() async throws -> [CameraSetting]
    /// `value` must be one of the setting's own choices.
    func apply(_ setting: CameraSetting, value: String) async throws
    func setClock(_ date: Date) async throws
    /// True only when the camera itself lists a factory reset command.
    var canFactoryReset: Bool { get }
    /// Puts every camera setting back to its factory value. Ask the person first: it can't be undone.
    func factoryReset() async throws
    /// True only when the camera itself lists the matching command.
    var canDelete: Bool { get }
    var canFormat: Bool { get }
    /// Deletes one file from the memory card. Ask the person first: it can't be undone.
    func delete(_ file: CameraFile) async throws
    /// Erases the memory card, never the camera's internal storage. Ask the person first: it can't be undone.
    func formatCard() async throws
    func close()
}

func matches(_ pattern: String, in s: String) -> [[String]] {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
    return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).map { m in
        (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } ?? "" }
    }
}

func newestFirst(_ files: [CameraFile]) -> [CameraFile] {
    files.sorted { ($0.date ?? .distantPast, $0.name) > ($1.date ?? .distantPast, $1.name) }
}

public extension Camera {
    func files() async throws -> [CameraFile] { try await files { _ in } }
}
