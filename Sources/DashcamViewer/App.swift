import AVKit
import CameraKit
import SwiftUI

@main
struct DashcamViewerApp: App {
    @StateObject private var model = CameraModel()
    var body: some Scene {
        Window("Dashcam Viewer", id: "main") {
            RootView(model: model).frame(minWidth: 940, minHeight: 520)
        }
        .defaultSize(width: 1100, height: 700)
        .commands {
            CommandMenu("Camera") { CameraMenu(model: model) }
            InfoCommands()
        }
        Window("Dashcam Viewer Help", id: "help") { HelpView().frame(minWidth: 420, minHeight: 360) }
            .defaultSize(width: 540, height: 680)
    }
}

struct RootView: View {
    @ObservedObject var model: CameraModel

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if model.connected {
                    switch model.tab {
                    case .live: LiveView(model: model)
                    case .card: CardView(model: model)
                    case .settings: SettingsView(model: model)
                    }
                } else { ConnectView(model: model) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let text = model.message {
                Divider()
                HStack {
                    Text(text)
                    Spacer()
                    Button("Dismiss") { model.message = nil }.buttonStyle(.link)
                }
                .padding(10)
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $model.tab) {
                    Text("Live").tag(CameraModel.Tab.live)
                    Text("Memory Card").tag(CameraModel.Tab.card)
                    Text("Settings").tag(CameraModel.Tab.settings)
                }
                .pickerStyle(.segmented)
                .disabled(!model.connected)
            }
            ToolbarItem(placement: .automatic) {
                if model.connected, let b = model.battery { BatteryView(battery: b) }
            }
            ToolbarItem(placement: .automatic) {
                if model.connected { Text(model.cameraName).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 8) }
            }
        }
        .onChange(of: model.tab) { _, _ in Task { model.tabChanged() } }
    }
}

struct BatteryView: View {
    let battery: CameraBattery
    private var symbol: String {
        guard let f = battery.fraction else { return "battery.100percent.bolt" }
        return f > 0.87 ? "battery.100percent" : f > 0.62 ? "battery.75percent" : f > 0.37 ? "battery.50percent" : f > 0.12 ? "battery.25percent" : "battery.0percent"
    }
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            Text(battery.label).monospacedDigit()
        }
        .font(.caption)
        .foregroundStyle(battery.isLow ? Color.red : .secondary)
        .padding(.horizontal, 8)
        .help("Camera battery")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Camera battery: \(battery.label)")
    }
}

struct ConnectView: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        ContentUnavailableView {
            Label("Camera not connected", systemImage: "wifi.exclamationmark")
        } description: {
            Text("Turn on the camera and its Wi-Fi, then join the camera's network on this Mac. The app finds it by itself.")
        } actions: {
            Button("Open Wi-Fi Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension")!)
            }
            .buttonStyle(.borderedProminent)
            TextField("Camera address (automatic)", text: $model.address).textFieldStyle(.roundedBorder).frame(width: 230)
            if case .offline(let why) = model.link { Text(why).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center) }
        }
    }
}

struct VideoSurface: NSViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    final class Host: NSView {
        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.sublayers?.forEach { $0.frame = bounds }
            CATransaction.commit()
        }
    }
    func makeNSView(context: Context) -> Host {
        let v = Host()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.black.cgColor
        v.layer?.addSublayer(layer)
        return v
    }
    func updateNSView(_ v: Host, context: Context) {}
}

/// SwiftUI's VideoPlayer aborts on creation when built with only the Command Line Tools.
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .inline
        v.player = player
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) { if v.player !== player { v.player = player } }
}

struct LiveView: View {
    @ObservedObject var model: CameraModel
    private var seconds: Int { model.recordingSeconds ?? 0 }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                VideoSurface(layer: model.display)
                switch model.live {
                case .starting: ProgressView("Starting live view…").colorScheme(.dark)
                case .failed(let why):
                    VStack(spacing: 12) {
                        Text(why).foregroundStyle(.white).multilineTextAlignment(.center)
                        Button("Try Again") { model.startLive() }
                    }.padding()
                default: EmptyView()
                }
            }
            HStack(spacing: 12) {
                if model.canRecord {
                    Button { model.toggleRecording() } label: {
                        Label(seconds > 0 ? "Stop Recording" : "Start Recording", systemImage: seconds > 0 ? "stop.circle" : "record.circle")
                    }
                    .disabled(model.busy || model.recordingSeconds == nil)
                }
                if model.canTakePhoto {
                    Button { model.takePhoto() } label: { Label("Take Photo", systemImage: "camera") }.disabled(model.busy)
                }
                if !model.canRecord && !model.canTakePhoto {
                    Text("Use the camera's own buttons to record.").foregroundStyle(.secondary)
                }
                Spacer()
                if seconds > 0 {
                    Label(Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond)), systemImage: "circle.fill")
                        .foregroundStyle(.red).monospacedDigit()
                }
                if case .playing(let codec) = model.live { Text(codec).font(.caption).foregroundStyle(.secondary) }
            }
            .padding(12)
        }
    }
}

struct CardView: View {
    @ObservedObject var model: CameraModel

    private func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    var body: some View {
        let shown = model.visibleFiles, chosen = model.chosen, wanted = chosen.subtracting(model.saved)
        HSplitView {
            VStack(spacing: 0) {
                HStack {
                    Picker("Folder", selection: $model.folderFilter) {
                        Text("All Folders").tag("")
                        ForEach(model.folders, id: \.self) { Text($0 == "/" ? "Top level" : String($0.dropFirst())).tag($0) }
                    }
                    Picker("Type", selection: $model.kindFilter) {
                        Text("All Types").tag(CameraFile.Kind?.none)
                        Text("Videos").tag(CameraFile.Kind?.some(.video))
                        Text("Photos").tag(CameraFile.Kind?.some(.photo))
                        Text("Other").tag(CameraFile.Kind?.some(.other))
                    }
                    TextField("Search names", text: $model.search).textFieldStyle(.roundedBorder)
                }
                .labelsHidden()
                .padding(10)
                Table(shown, selection: $model.selection, sortOrder: $model.sortOrder) {
                    TableColumn("") { f in
                        Toggle("Select \(f.name)", isOn: Binding(
                            get: { model.selection.contains(f.id) },
                            set: { if $0 { model.selection.insert(f.id) } else { model.selection.remove(f.id) } }))
                            .toggleStyle(.checkbox).labelsHidden()
                    }.width(20)
                    TableColumn("Name", value: \.name) { f in
                        Label(f.name, systemImage: f.kind == .video ? "film" : f.kind == .photo ? "photo" : "doc")
                    }.width(min: 170, ideal: 190)
                    TableColumn("Date", value: \.sortDate) { f in Text(f.date?.formatted(date: .abbreviated, time: .shortened) ?? "–") }.width(min: 120, ideal: 145)
                    TableColumn("Size", value: \.bytes) { f in Text(bytes(f.bytes)).monospacedDigit() }.width(70)
                    TableColumn("On Mac") { f in
                        if let p = model.downloads[f.id] { ProgressView(value: p) }
                        else if model.saved.contains(f.id) { Image(systemName: "checkmark").accessibilityLabel("Saved") }
                    }.width(50)
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    Button("Download") { model.download(ids) }.disabled(model.downloading || ids.isSubset(of: model.saved))
                    if ids.count == 1, let f = model.files.first(where: { ids.contains($0.id) }), model.saved.contains(f.id) {
                        Button("Open") { model.openExternally(f) }
                        Button("Show in Finder") { model.reveal(f) }
                    }
                    if model.canDelete {
                        Divider()
                        Button("Delete from Card…", role: .destructive) { model.askToDelete(ids) }.disabled(!model.canEraseNow)
                    }
                } primaryAction: { ids in
                    if ids.count == 1, let f = model.files.first(where: { ids.contains($0.id) }), model.saved.contains(f.id) { model.openExternally(f) }
                }
                .onDeleteCommand { model.askToDelete(chosen) }
                .disabled(model.erasing != nil)
                .overlay {
                    if shown.isEmpty {
                        if model.loadingFiles {
                            if model.listProgress > 0 { ProgressView("Reading the card…", value: model.listProgress).frame(width: 200) }
                            else { ProgressView("Reading the card…") }
                        }
                        else if model.files.isEmpty { ContentUnavailableView("No files", systemImage: "sdcard", description: Text("The camera's memory card is empty.")) }
                        else { ContentUnavailableView("No matching files", systemImage: "magnifyingglass") }
                    }
                }
                HStack {
                    Button("Refresh") { Task { await model.refreshFiles() } }.disabled(model.loadingFiles || model.erasing != nil)
                    if model.loadingFiles && !model.files.isEmpty { ProgressView(value: model.listProgress).frame(width: 60) }
                    Button("Show Downloads") { model.openFolder() }
                    let all = !shown.isEmpty && chosen.count == shown.count
                    Button(all ? "Select None" : "Select All") { model.selection = all ? [] : Set(shown.map(\.id)) }
                        .disabled(shown.isEmpty || model.erasing != nil)
                        .help("Selects every file listed above. Filter by folder or type first to narrow it down.")
                    Spacer()
                    if let what = model.erasing {
                        ProgressView().controlSize(.small)
                        Text(what).monospacedDigit()
                        if what.hasPrefix("Deleting ") { Button("Stop") { model.stopDelete() } }
                    } else if model.canDelete && !model.downloading {
                        Button("Delete\(chosen.isEmpty ? "" : " (\(chosen.count))")…", role: .destructive) { model.askToDelete(chosen) }
                            .disabled(chosen.isEmpty || !model.canEraseNow)
                    }
                    if model.downloading { Button("Cancel Download") { model.cancelDownloads() } }
                    else { Button("Download\(wanted.isEmpty ? "" : " (\(wanted.count))")") { model.download(wanted) }.disabled(wanted.isEmpty || model.erasing != nil) }
                }
                .padding(.horizontal, 10).padding(.top, 10)
                HStack {
                    Text("\(shown.count) files, \(bytes(shown.reduce(0) { $0 + $1.bytes }))")
                    Spacer()
                    if let s = model.storage {
                        if let c = s.capacity {
                            ProgressView(value: Double(max(0, c - s.free)), total: Double(c)).frame(width: 90)
                            Text("\(bytes(s.free)) free of \(bytes(c))")
                        } else { Text("\(bytes(s.free)) free on card") }
                    }
                    if model.canFormat { Button("Format Card…") { model.askToFormat() }.controlSize(.small).disabled(!model.canEraseNow) }
                }
                .font(.caption).foregroundStyle(.secondary).padding(10)
            }
            .frame(minWidth: 610, idealWidth: 620)
            Color.clear.overlay { preview.frame(maxWidth: .infinity, maxHeight: .infinity) }.frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: model.selection) { _, s in
            let id = s.count == 1 ? s.first : nil
            Task { if id != model.showing?.id { model.show(id) } }
        }
        // Return must never delete anything, so Cancel is the default button.
        .alert(model.pendingDelete.count == 1 ? "Delete “\(model.pendingDelete[0].name)” from the memory card?" : "Delete \(model.pendingDelete.count) files from the memory card?",
               isPresented: $model.confirmingDelete) {
            Button("Delete", role: .destructive) { model.deletePending() }
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: {
            Text("This can't be undone.\(model.unsavedNote(model.pendingDelete))\(model.pendingDelete.contains { model.saved.contains($0.id) } ? " Copies already on this Mac are kept." : "")")
        }
        .alert("Erase everything on the memory card?", isPresented: $model.confirmingFormat) {
            Button("Format Card", role: .destructive) { model.formatCard() }
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: {
            Text("Formatting deletes every file on the camera's card, including protected ones, and can't be undone.\(model.files.isEmpty ? "" : " The card holds \(model.files.count) file\(model.files.count == 1 ? "" : "s").\(model.unsavedNote(model.files))")\n\nMake sure the camera isn't recording, and keep it switched on until this finishes.")
        }
    }

    @ViewBuilder private var preview: some View {
        if let f = model.showing {
            VStack(spacing: 12) {
                if let p = model.player { PlayerView(player: p) }
                else if let i = model.photo { Image(nsImage: i).resizable().scaledToFit() }
                else if f.kind == .photo && !model.photoFailed { ProgressView() }
                else if f.kind == .photo { ContentUnavailableView("Couldn't load this photo", systemImage: "photo") }
                else {
                    ContentUnavailableView(f.kind == .video ? "Download to watch" : "No preview", systemImage: "arrow.down.circle",
                        description: Text(f.kind == .video ? ".\(f.fileExtension.uppercased()) files can't play here. Download it, then open it in a player such as VLC." : "This type of file can't be previewed."))
                }
                if model.saved.contains(f.id) {
                    HStack {
                        Button("Open") { model.openExternally(f) }
                        Button("Show in Finder") { model.reveal(f) }
                    }.padding(.bottom, 10)
                }
            }
        } else if model.chosen.count > 1 {
            let picked = model.files.filter { model.chosen.contains($0.id) }, saved = picked.filter { model.saved.contains($0.id) }.count
            ContentUnavailableView("\(picked.count) files selected", systemImage: "checkmark.circle",
                description: Text("\(bytes(picked.reduce(0) { $0 + $1.bytes })) in total. \(saved == 0 ? "None are" : saved == picked.count ? "All are" : "\(saved) already") saved on this Mac."))
        } else {
            ContentUnavailableView("Select a file", systemImage: "play.rectangle", description: Text("Tick several to download or delete them together."))
        }
    }
}
