import AppKit
import SwiftUI

enum AppInfo {
    static let developer = "bintin"
    static let released = "December 2026"
    static let website = URL(string: "https://github.com/bintinme/dashcam-viewer")!

    @MainActor static func showAbout() {
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        let credits = NSAttributedString(
            string: "Developed by \(developer)\n\(released)\n\nLive view, recordings and settings for Wi-Fi dashcams and action cameras.",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor, .paragraphStyle: center])
        NSApplication.shared.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApplication.shared.activate()
    }
}

/// Replaces the standard About and Help menu items.
struct InfoCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(replacing: .appInfo) { Button("About Dashcam Viewer") { AppInfo.showAbout() } }
        CommandGroup(replacing: .help) {
            Button("Dashcam Viewer Help") { openWindow(id: "help") }.keyboardShortcut("?")
            Link("Dashcam Viewer on GitHub", destination: AppInfo.website)
        }
    }
}

struct HelpView: View {
    private struct Topic: Identifiable { let title: String, icon: String, lines: [String]; var id: String { title } }
    private let topics: [Topic] = [
        .init(title: "Connect your camera", icon: "wifi", lines: [
            "Turn on the camera's Wi-Fi, then join its network on this Mac. The app finds the camera by itself.",
            "If macOS asks to find devices on your local network, choose Allow. To change this later, open System Settings > Privacy & Security > Local Network.",
            "If the camera isn't found, type its address on the connection screen. Close the camera's phone app too, because many cameras accept only one connection."]),
        .init(title: "Live view", icon: "video", lines: [
            "The camera's battery level is at the top of the window. Some cameras report only a rough level, such as Medium.",
            "Live view starts when the camera connects. It has no sound.",
            "If the camera refuses live view, turn it off and on, then rejoin its Wi-Fi.",
            "Start Recording and Take Photo appear only for cameras that support them."]),
        .init(title: "Memory card", icon: "sdcard", lines: [
            "Filter by folder or type, search by name, or click a column heading to sort.",
            "Select a file to preview it. Downloads are saved in Movies > Dashcam Viewer.",
            "To download or delete several files together, tick their boxes, or use Select All to take every file listed. Clicking a file's name selects only that one. Files already on this Mac aren't downloaded again.",
            ".TS recordings can't play here. Download them and open them in a player such as VLC.",
            "To delete recordings or photos, select them and choose Delete, or press Delete on the keyboard. Deleting can't be undone.",
            "Format Card erases everything on the card, including protected files. Download what you want to keep first.",
            "Stop recording before you delete or format. These buttons appear only for cameras that offer them."]),
        .init(title: "Settings and presets", icon: "slider.horizontal.3", lines: [
            "Change what you need, then choose Save to Camera. Nothing changes on the camera before that.",
            "If a change isn't accepted, stop recording and try again.",
            "Presets keep a group of settings on this Mac. Loading one fills in its values; choose Save to Camera to apply them.",
            "Load Defaults fills in the camera's own default settings. It appears only for cameras that report them.",
            "Factory Reset puts every setting back at once and can't be undone. It appears only for cameras that offer it. Stop recording first."]),
        .init(title: "Supported cameras", icon: "checkmark.seal", lines: [
            "Made for cameras with Novatek or iCatch chips. Tested with the Aoocci R2 and the FX60C.",
            "Other cameras with these chips may work, but some settings may be missing or refused."]),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("Dashcam Viewer Help").font(.title.bold())
                ForEach(topics) { t in
                    VStack(alignment: .leading, spacing: 8) {
                        Label(t.title, systemImage: t.icon).font(.headline)
                        ForEach(t.lines, id: \.self) { Text($0).fixedSize(horizontal: false, vertical: true) }
                    }
                }
                Text("Developed by \(AppInfo.developer), \(AppInfo.released)").font(.caption).foregroundStyle(.secondary)
            }
            .textSelection(.enabled)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
