import CameraKit
import Foundation
import SwiftUI

/// A named set of camera settings kept on this Mac.
struct Preset: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var family: String
    var values: [String: String]
}

extension CameraModel {
    var changes: [CameraSetting] { settings.filter { s in edits[s.id].map { $0 != s.current } ?? false } }
    var usablePresets: [Preset] { presets.filter { $0.family == family } }

    func loadSettings() async {
        guard let camera, !settingsBusy else { return }
        settingsBusy = true
        defer { settingsBusy = false }
        do { settings = try await camera.settings() } catch { message = error.localizedDescription }
    }

    /// Writes the pending changes, then reads everything back so the screen shows what the camera kept.
    func saveSettings() {
        guard let camera, !settingsBusy, !changes.isEmpty else { return }
        settingsBusy = true
        let wanted = changes.map { ($0, edits[$0.id]!) }
        Task {
            defer { settingsBusy = false }
            for (s, value) in wanted { try? await camera.apply(s, value: value) }
            do {
                settings = try await camera.settings()
                let failed = wanted.filter { s, v in settings.first { $0.id == s.id }?.current != v }
                edits = Dictionary(uniqueKeysWithValues: failed.map { ($0.0.id, $0.1) })
                message = failed.isEmpty
                    ? "Saved to the camera."
                    : "The camera didn't accept: \(failed.map(\.0.title).joined(separator: ", ")). If it's recording, stop recording and try again."
            } catch { message = error.localizedDescription }
        }
    }

    func setClock() {
        run("The camera's clock now matches this Mac.") { try await $0.setClock(Date()) }
    }

    func savePreset() {
        let name = presetName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let values = Dictionary(uniqueKeysWithValues: settings.map { ($0.id, edits[$0.id] ?? $0.current) })
        presets.removeAll { $0.name == name && $0.family == family }
        presets.append(Preset(name: name, family: family, values: values))
        presetName = ""
        message = "Preset “\(name)” saved on this Mac."
    }

    /// Fills in the preset's values; nothing reaches the camera until Save.
    func load(_ p: Preset) {
        edits = p.values.filter { id, v in settings.contains { $0.id == id && $0.current != v && $0.choices.contains { $0.value == v } } }
        message = edits.isEmpty ? "The camera already matches “\(p.name)”." : "“\(p.name)” loaded. Choose Save to Camera to apply it."
    }

    var hasDefaults: Bool { settings.contains { $0.standard != nil } }
    var canFactoryReset: Bool { camera?.canFactoryReset ?? false }
    var isRecording: Bool { (recordingSeconds ?? 0) > 0 }

    /// Fills in the camera's own defaults; nothing reaches the camera until Save.
    func loadDefaults() {
        edits = Dictionary(uniqueKeysWithValues: settings.compactMap { s in s.standard.flatMap { $0 == s.current ? nil : (s.id, $0) } })
        message = edits.isEmpty ? "The camera already uses its default settings." : "Default settings loaded. Choose Save to Camera to apply them."
    }

    func factoryReset() {
        guard let camera, canFactoryReset, !settingsBusy, !isRecording else { return }
        settingsBusy = true
        Task {
            defer { settingsBusy = false }
            do {
                try await camera.factoryReset()
                edits = [:]
                message = "Factory settings restored. If the camera disconnects, rejoin its Wi-Fi; its network name and password may be back to the originals."
                try? await Task.sleep(for: .seconds(3))          // it may restart
                settings = (try? await camera.settings()) ?? []
            } catch { message = "The factory reset wasn't confirmed: \(error.localizedDescription)" }
        }
    }

    static func storedPresets() -> [Preset] {
        UserDefaults.standard.data(forKey: "presets").flatMap { try? JSONDecoder().decode([Preset].self, from: $0) } ?? []
    }
}

struct PresetItems: View {
    @ObservedObject var model: CameraModel
    var body: some View {
        ForEach(model.usablePresets) { p in Button(p.name) { model.load(p) } }
        if !model.usablePresets.isEmpty { Divider() }
        Button("Save as Preset…") { model.namingPreset = true }
        if !model.usablePresets.isEmpty {
            Menu("Delete Preset") { ForEach(model.usablePresets) { p in Button(p.name) { model.presets.removeAll { $0.id == p.id } } } }
        }
    }
}

/// The same commands in the menu bar, available while the Settings tab is showing.
struct CameraMenu: View {
    @ObservedObject var model: CameraModel
    private var off: Bool { model.tab != .settings || model.settings.isEmpty || model.settingsBusy }
    var body: some View {
        Button("Save to Camera") { model.saveSettings() }.keyboardShortcut("s").disabled(off || model.changes.isEmpty)
        Button("Revert Changes") { model.edits = [:] }.disabled(off || model.changes.isEmpty)
        Divider()
        Menu("Presets") { PresetItems(model: model) }.disabled(off)
        Divider()
        Button("Load Default Settings") { model.loadDefaults() }.disabled(off || !model.hasDefaults)
        Button("Factory Reset…") { model.confirmingReset = true }.disabled(off || !model.canFactoryReset || model.isRecording)
        Divider()
        Button("Delete Selected Files…") { model.askToDelete(model.chosen) }
            .disabled(model.tab != .card || !model.canDelete || !model.canEraseNow || model.chosen.isEmpty)
        Button("Format Memory Card…") { model.askToFormat() }.disabled(model.tab != .card || !model.canFormat || !model.canEraseNow)
    }
}

struct SettingsView: View {
    @ObservedObject var model: CameraModel

    var body: some View {
        VStack(spacing: 0) {
            if model.settings.isEmpty {
                Group {
                    if model.settingsBusy { ProgressView("Reading settings…") }
                    else { ContentUnavailableView("No settings available", systemImage: "slider.horizontal.3", description: Text("This camera doesn't share settings the app understands.")) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    ForEach(CameraSetting.Section.allCases, id: \.self) { section in
                        let items = model.settings.filter { $0.section == section }
                        if !items.isEmpty { Section(section.rawValue) { ForEach(items) { row($0) } } }
                    }
                    Section("Clock") {
                        LabeledContent("Date and time") { Button("Match This Mac") { model.setClock() }.disabled(model.busy) }
                    }
                    if model.hasDefaults || model.canFactoryReset {
                        Section("Restore") {
                            if model.hasDefaults {
                                LabeledContent {
                                    Button("Load Defaults") { model.loadDefaults() }
                                } label: {
                                    Text("Default settings")
                                    Text("Fills in the camera's defaults so you can check them before saving.")
                                }
                            }
                            if model.canFactoryReset {
                                LabeledContent {
                                    Button("Factory Reset…", role: .destructive) { model.confirmingReset = true }.disabled(model.isRecording)
                                } label: {
                                    Text("Factory settings")
                                    Text(model.isRecording ? "Stop recording first, in the Live tab." : "Resets every setting on the camera.")
                                }
                            }
                        }
                    }
                }
                .formStyle(.grouped)
                .disabled(model.settingsBusy)
            }
            Divider()
            HStack {
                Menu("Presets") {
                    PresetItems(model: model)
                }
                .fixedSize()
                .disabled(model.settings.isEmpty)
                Spacer()
                if model.settingsBusy { ProgressView().controlSize(.small) }
                Button("Revert") { model.edits = [:] }.disabled(model.changes.isEmpty || model.settingsBusy)
                Button("Save to Camera") { model.saveSettings() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.changes.isEmpty || model.settingsBusy)
            }
            .padding(10)
        }
        .alert("Reset the camera to factory settings?", isPresented: $model.confirmingReset) {
            Button("Factory Reset", role: .destructive) { model.factoryReset() }
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)          // Return must never reset
        } message: {
            Text("Every setting on the camera goes back to its original value. This can't be undone. The Wi-Fi name and password may change too, so you might need to join its network again.\n\nTo keep your current settings, cancel and save a preset first.")
        }
        .alert("Save as Preset", isPresented: $model.namingPreset) {
            TextField("Name", text: $model.presetName)
            Button("Save") { model.savePreset() }
            Button("Cancel", role: .cancel) { model.presetName = "" }
        } message: { Text("Keeps these settings on this Mac to use again.") }
    }

    private func row(_ s: CameraSetting) -> some View {
        Picker(selection: Binding(get: { model.edits[s.id] ?? s.current }, set: { model.edits[s.id] = $0 })) {
            ForEach(s.choices) { Text($0.label).tag($0.value) }
        } label: {
            HStack(spacing: 6) {
                Text(s.title)
                if model.changes.contains(where: { $0.id == s.id }) { Text("Edited").font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
}
