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
