import Foundation

/// One setting the camera reported, with only the values it says it accepts.
public struct CameraSetting: Identifiable, Hashable, Sendable {
    public struct Choice: Identifiable, Hashable, Sendable {
        public let value: String
        public let label: String
        public var id: String { value }
    }
    public enum Section: String, CaseIterable, Sendable { case video = "Video", photo = "Photo", image = "Image", camera = "Camera" }

    public let id: String
    public let title: String
    public let section: Section
    public let choices: [Choice]
    public let current: String
    /// The default the camera reports, when it reports one it also accepts.
    public let standard: String?

    init?(id: String, title: String, section: Section, choices: [Choice], current: String, currentLabel: String? = nil, standard: String? = nil) {
        var unique: [Choice] = []
        for c in choices where !unique.contains(where: { $0.value == c.value }) { unique.append(c) }
        if !unique.contains(where: { $0.value == current }) { unique.insert(Choice(value: current, label: currentLabel ?? "Current (\(current))"), at: 0) }
        guard unique.count > 1 else { return nil }
        self.id = id; self.title = title; self.section = section; self.choices = unique; self.current = current
        self.standard = standard.flatMap { d in choices.contains { $0.value == d } ? d : nil }
    }

    public func label(for value: String) -> String { choices.first { $0.value == value }?.label ?? value }
}

public struct CameraStorage: Sendable {
    public var free: Int64
    /// nil when the camera doesn't report it.
    public var capacity: Int64?
}

/// Settings known for iCatch cameras. Meanings come from the PTP standard or from names the
/// camera itself reports, except clip length, which is inferred from its 60/180/300 values.
/// Properties with unknown meaning, and the Wi-Fi ones, are never offered or written.
struct PTPSettingInfo {
    enum Style { case number(signed: Bool), text, list }
    let code: UInt16, title: String, section: CameraSetting.Section, style: Style
    let label: @Sendable (String) -> String

    private static func size(_ s: String) -> String {
        let p = s.split(separator: " ")
        let px = (p.first.map(String.init) ?? s).replacingOccurrences(of: "x", with: " × ")
        return p.count == 2 ? "\(px), \(p[1]) fps" : px
    }
    private static func names(_ n: [String: String]) -> @Sendable (String) -> String { { n[$0] ?? "Option \($0)" } }

    static let all: [PTPSettingInfo] = [
        .init(code: 0xD605, title: "Resolution", section: .video, style: .text, label: size),
        .init(code: 0xD725, title: "Clip length", section: .video, style: .number(signed: false)) { v in
            Int(v).map { $0 >= 60 && $0 % 60 == 0 ? "\($0 / 60) min" : "\($0) s" } ?? v
        },
        .init(code: 0xD815, title: "File format", section: .video, style: .list) { $0 },
        .init(code: 0xD816, title: "Microphone", section: .video, style: .list) { $0 },
        .init(code: 0x5003, title: "Photo size", section: .photo, style: .text, label: size),
        .init(code: 0x5012, title: "Self-timer", section: .photo, style: .number(signed: false)) { v in
            v == "0" ? "Off" : Int(v).map { "\($0 / 1000) s" } ?? v
        },
        .init(code: 0x5010, title: "Exposure", section: .image, style: .number(signed: true)) { v in
            Double(v).map { $0 == 0 ? "0 EV" : String(format: "%+.1f EV", $0 / 1000) } ?? v
        },
        .init(code: 0x500F, title: "ISO", section: .image, style: .number(signed: false)) { $0 == "65471" ? "Auto" : $0 },
        .init(code: 0x5005, title: "White balance", section: .image, style: .number(signed: false),
              label: names(["1": "Manual", "2": "Auto", "4": "Daylight", "5": "Fluorescent", "6": "Tungsten"])),
        .init(code: 0x500B, title: "Metering", section: .image, style: .number(signed: false),
              label: names(["1": "Average", "2": "Center-weighted", "3": "Multi-zone", "4": "Spot"])),
        .init(code: 0x5015, title: "Sharpness", section: .image, style: .number(signed: false),
              label: names(["1": "Soft", "2": "Standard", "3": "Sharp"])),
    ]
}

/// Settings in Novatek's published command set. Format, firmware and Wi-Fi commands are left out.
struct NovatekSettingInfo {
    let command: Int, title: String, section: CameraSetting.Section, isSwitch: Bool
    static let all: [NovatekSettingInfo] = [
        .init(command: 2002, title: "Resolution", section: .video, isSwitch: false),
        .init(command: 2003, title: "Clip length", section: .video, isSwitch: false),
        .init(command: 2007, title: "Record sound", section: .video, isSwitch: true),
        .init(command: 2008, title: "Date stamp", section: .video, isSwitch: true),
        .init(command: 2012, title: "Record automatically", section: .video, isSwitch: true),
        .init(command: 1002, title: "Photo size", section: .photo, isSwitch: false),
        .init(command: 2004, title: "HDR", section: .image, isSwitch: true),
        .init(command: 2005, title: "Exposure", section: .image, isSwitch: false),
        .init(command: 2006, title: "Motion detection", section: .camera, isSwitch: true),
        .init(command: 2011, title: "Impact sensor", section: .camera, isSwitch: false),
        .init(command: 3007, title: "Auto power off", section: .camera, isSwitch: false),
        .init(command: 3008, title: "Language", section: .camera, isSwitch: false),
        .init(command: 3009, title: "Anti-flicker / TV", section: .camera, isSwitch: false),
    ]
}
