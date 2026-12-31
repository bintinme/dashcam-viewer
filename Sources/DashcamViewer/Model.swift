import AppKit
import AVFoundation
import CameraKit
import SwiftUI

@MainActor
final class CameraModel: ObservableObject {
    enum Link: Equatable { case searching, connected, offline(String) }
    enum Live: Equatable { case stopped, starting, playing(String), failed(String) }
    enum Tab: Hashable { case live, card, settings }

    @Published var tab: Tab = .live
    @Published var link: Link = .searching
    @Published var cameraName = ""
    @Published var battery: CameraBattery?
    @Published var address = UserDefaults.standard.string(forKey: "cameraAddress") ?? "" {
        didSet { UserDefaults.standard.set(address, forKey: "cameraAddress") }
    }
    @Published var recordingSeconds: Int?
    @Published var live: Live = .stopped
    @Published var files: [CameraFile] = []
    @Published var loadingFiles = false
    @Published var selection: Set<String> = []
    @Published var showing: CameraFile?
    @Published var photo: NSImage?
    @Published var photoFailed = false
    @Published var player: AVPlayer?
    @Published var downloads: [String: Double] = [:]
    @Published var saved: Set<String> = []
    @Published var message: String?
    @Published var busy = false
    @Published var family = ""
    @Published var listProgress = 0.0
    @Published var storage: CameraStorage?
    /// The files named in the delete confirmation, fixed when it opens.
    @Published var pendingDelete: [CameraFile] = []
    @Published var confirmingDelete = false
    @Published var confirmingFormat = false
    /// Set while the camera is deleting or formatting.
    @Published var erasing: String?
    @Published var folderFilter = ""
    @Published var kindFilter: CameraFile.Kind?
    @Published var search = ""
    @Published var sortOrder = [KeyPathComparator(\CameraFile.sortDate, order: .reverse)]
    @Published var settings: [CameraSetting] = []
    @Published var edits: [String: String] = [:]
    @Published var settingsBusy = false
    @Published var confirmingReset = false
    @Published var namingPreset = false
    @Published var presetName = ""
    @Published var presets = CameraModel.storedPresets() {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(presets), forKey: "presets") }
    }

    let display = AVSampleBufferDisplayLayer()
    private(set) var camera: Camera?
    private var loader: RangeLoader?
    private var stream: RTSPClient?
    private var generation = 0
    private var misses = 0
    private var downloadTask: Task<Void, Never>?
    private var stopDeleting = false

    /// Each camera family gets its own folder, since different cameras can reuse file names.
    var folder: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Dashcam Viewer").appendingPathComponent((camera?.family ?? "Camera").replacingOccurrences(of: "/", with: "-"))
    }

    init() {
        display.videoGravity = .resizeAspect
        // An iCatch camera can refuse live view until restarted if a stream is dropped without closing it.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.stream != nil else { return }
                self.stopLive()
                Thread.sleep(forTimeInterval: 0.4)
            }
        }
        Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.poll()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    var connected: Bool { link == .connected }
    var downloading: Bool { downloadTask != nil }
    var canRecord: Bool { camera?.canRecord ?? false }
    var canTakePhoto: Bool { camera?.canTakePhoto ?? false }

    // MARK: Connection

    private func poll() async {
        if erasing != nil { return }
        do {
            if let camera, connected {
                let s = try await camera.status()
                recordingSeconds = s.recordingSeconds
                battery = s.battery
            } else {
                let fixed = ProcessInfo.processInfo.environment["CAMERA_ADDRESS"] ?? address.trimmingCharacters(in: .whitespaces)
                let found = try await CameraFinder.find(address: fixed.isEmpty ? nil : fixed)
                camera = found
                cameraName = found.family + (found.firmware.map { " · Firmware \($0)" } ?? "")
                family = found.family
                files = []
                saved = []
                storage = nil
                folderFilter = ""
                settings = []
                edits = [:]
                selection = []
                link = .connected
                tabChanged()
            }
            misses = 0
        } catch {
            // The camera answers slowly while it streams or copies files, so allow a few misses.
            misses += 1
            if !connected || (misses >= 4 && !downloading) {
                if connected { stopLive(); show(nil) }
                camera?.close()
                camera = nil
                recordingSeconds = nil
                battery = nil
                // macOS reports a blocked local network as "not connected to the internet".
                let blocked = (error as? URLError)?.code == .notConnectedToInternet
                link = .offline(blocked
                    ? "If you've joined the camera's Wi-Fi, allow Dashcam Viewer in System Settings > Privacy & Security > Local Network."
                    : error.localizedDescription)
            }
        }
    }

    // MARK: Live view

    func startLive() {
        guard let camera, connected, stream == nil, live != .starting else { return }
        live = .starting
        generation += 1
        let mine = generation
        Task {
            let urls = await camera.prepareLiveView()
            guard mine == generation else { return }
            open(urls, generation: mine)
        }
    }

    private func open(_ urls: [URL], generation mine: Int, firstError: String? = nil) {
        guard let url = urls.first else {
            live = .failed(firstError ?? "The camera has no live stream.")
            return
        }
        let renderer = display.sampleBufferRenderer
        renderer.flush()
        let s = RTSPClient(url: url) { [weak self] event in
            switch event {
            case .frame(let sample):
                if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
                renderer.enqueue(sample)
            case .playing(let codec):
                Task { @MainActor in
                    guard let self, mine == self.generation else { return }
                    self.live = .playing(codec.rawValue)
                }
            case .failed(let why):
                Task { @MainActor in
                    guard let self, mine == self.generation else { return }
                    self.stream = nil
                    if case .playing = self.live { self.live = .failed(why) }
                    else { self.open(Array(urls.dropFirst()), generation: mine, firstError: firstError ?? why) }
                }
            }
        }
        stream = s
        s.start()
    }

    func stopLive() {
        generation += 1
        stream?.stop()
        stream = nil
        live = .stopped
        display.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    func tabChanged() {
        if tab == .live {
            player?.pause()
            startLive()
        } else {
            stopLive()
            if tab == .card { if files.isEmpty { Task { await refreshFiles() } } }
            else {
                player?.pause()
                Task { await loadSettings() }
            }
        }
    }

    // MARK: Controls

    func run(_ success: String?, _ work: @escaping (Camera) async throws -> Void) {
        guard !busy, let camera else { return }
        busy = true
        Task {
            do { try await work(camera); message = success } catch { message = error.localizedDescription }
            busy = false
        }
    }

    func toggleRecording() {
        let start = (recordingSeconds ?? 0) == 0
        run(start ? "Recording started." : "Recording stopped.") { [self] camera in
            try await camera.setRecording(start)
            try? await Task.sleep(for: .seconds(1))
            recordingSeconds = try? await camera.status().recordingSeconds
        }
    }

    func takePhoto() {
        run("Photo saved on the camera.") { try await $0.takePhoto() }
    }

    // MARK: Files

    var folders: [String] { Set(files.map(\.folder)).sorted() }
    var visibleFiles: [CameraFile] {
        files.filter {
            (folderFilter.isEmpty || $0.folder == folderFilter) && (kindFilter == nil || $0.kind == kindFilter)
                && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search))
        }.sorted(using: sortOrder)
    }
    /// Hidden rows never count as selected.
    var chosen: Set<String> { selection.intersection(visibleFiles.map(\.id)) }

    @discardableResult
    func refreshFiles() async -> Bool {
        guard !loadingFiles, let camera else { return false }
        loadingFiles = true
        listProgress = 0
        defer { loadingFiles = false }
        do {
            storage = try? await camera.storage()
            files = try await camera.files { p in Task { @MainActor [weak self] in self?.listProgress = p } }
            if !folders.contains(folderFilter) { folderFilter = "" }
            saved = Set(files.filter(isSaved).map(\.path))
            return true
        } catch { message = error.localizedDescription; return false }
    }

    /// A same-named file of another size is a different recording.
    private func isSaved(_ f: CameraFile) -> Bool {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: localURL(f).path))?[.size] as? Int64 else { return false }
        return abs(size - f.bytes) <= f.sizeTolerance
    }

    func localURL(_ f: CameraFile) -> URL { folder.appendingPathComponent(f.name) }

    func show(_ id: String?) {
        player?.pause()
        player = nil
        loader?.cancel()
        loader = nil
        photo = nil
        photoFailed = false
        showing = files.first { $0.id == id }
        guard let f = showing, let camera else { return }
        let local = saved.contains(f.path) ? localURL(f) : nil
        if f.playsInApp {
            if let local { player = AVPlayer(url: local); return }
            switch try? camera.playbackSource(for: f) {
            case .url(let url): player = AVPlayer(url: url)
            case .ranges:
                let l = RangeLoader(camera: camera, file: f)
                loader = l
                player = AVPlayer(playerItem: AVPlayerItem(asset: l.asset()))
            case nil: break
            }
        } else if f.kind == .photo {
            Task {
                let data = local != nil ? try? Data(contentsOf: local!) : try? await camera.data(for: f)
                guard showing == f else { return }
                photo = data.flatMap(NSImage.init(data:))
                photoFailed = photo == nil
            }
        }
    }

    func download(_ ids: Set<String>) {
        guard downloadTask == nil, erasing == nil, let camera else { return }
        let list = files.filter { ids.contains($0.id) && !saved.contains($0.id) }
        guard !list.isEmpty else { return }
        let total = list.reduce(Int64(0)) { $0 + $1.bytes }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let free = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? .max
            guard free > total + 1_000_000_000 else { message = "Not enough free space on this Mac for \(list.count) file(s)."; return }
        } catch { message = error.localizedDescription; return }
        player?.pause()
        for f in list { downloads[f.id] = 0 }
        downloadTask = Task {
            var done = 0
            do {
                for f in list {
                    try Task.checkCancellation()
                    try await camera.download(f, to: localURL(f)) { p in
                        Task { @MainActor in if self.downloads[f.id] != nil { self.downloads[f.id] = p } }
                    }
                    downloads[f.id] = nil
                    saved.insert(f.id)
                    done += 1
                }
                message = "Saved \(done) file(s) to Movies/Dashcam Viewer."
            } catch {
                message = Task.isCancelled ? "Download cancelled. \(done) of \(list.count) saved." : "Download stopped: \(error.localizedDescription)"
            }
            downloads = [:]
            downloadTask = nil
        }
    }

    // MARK: Deleting and formatting

    var canDelete: Bool { camera?.canDelete ?? false }
    var canFormat: Bool { camera?.canFormat ?? false }
    var canEraseNow: Bool { connected && erasing == nil && !downloading && !loadingFiles && !busy }

    func askToDelete(_ ids: Set<String>) {
        guard canDelete, canEraseNow else { return }
        if isRecording { message = CameraError.recording.localizedDescription; return }
        pendingDelete = visibleFiles.filter { ids.contains($0.id) }
        confirmingDelete = !pendingDelete.isEmpty
    }

    func askToFormat() {
        guard canFormat, canEraseNow else { return }
        if isRecording { message = CameraError.recording.localizedDescription; return }
        confirmingFormat = true
    }

    /// "3 of them aren't saved on this Mac.", or nothing when all are.
    func unsavedNote(_ list: [CameraFile]) -> String {
        let n = list.filter { !saved.contains($0.id) }.count
        if n == 0 { return "" }
        if n == list.count { return list.count == 1 ? " It isn't saved on this Mac." : " None of them are saved on this Mac." }
        return n == 1 ? " One of them isn't saved on this Mac." : " \(n) of them aren't saved on this Mac."
    }

    func deletePending() {
        let list = pendingDelete
        pendingDelete = []
        guard let camera, canEraseNow, !list.isEmpty else { return }
        show(nil)
        selection = []
        stopDeleting = false
        erasing = "Deleting…"
        Task {
            var why: String?
            each: for (i, f) in list.enumerated() {
                if stopDeleting { break }
                if list.count > 1 { erasing = "Deleting \(i + 1) of \(list.count)…" }
                do { try await camera.delete(f) } catch {
                    why = error.localizedDescription
                    // A refusal concerns one file; anything else would affect the rest too.
                    switch error { case CameraError.locked, CameraError.rejected: continue each; default: break each }
                }
            }
            // Report what the card holds now, not what the camera promised.
            erasing = "Checking the card…"
            let checked = await refreshFiles()
            erasing = nil
            guard checked else { message = "Couldn't check which files were deleted. Choose Refresh to see what's on the card."; return }
            let left = Set(files.map(\.id)).intersection(list.map(\.id)).count, gone = list.count - left
            if left == 0 { message = "Deleted \(gone) file\(gone == 1 ? "" : "s") from the card." }
            else { message = "Deleted \(gone) of \(list.count) files. " + (why ?? (stopDeleting ? "You stopped the rest." : "The camera kept the rest.")) }
        }
    }

    func stopDelete() { stopDeleting = true }

    func formatCard() {
        guard let camera, canFormat, canEraseNow else { return }
        show(nil)
        selection = []
        erasing = "Formatting the card…"
        Task {
            var failure: String?
            do {
                try await camera.formatCard()
                try? await Task.sleep(for: .seconds(2))          // the camera sets up its folders again
            } catch { failure = error.localizedDescription }
            let checked = await refreshFiles()
            erasing = nil
            if let failure { message = "The format wasn't confirmed: \(failure)" }
            else if !checked { message = "The camera formatted the card, but its contents couldn't be read yet. Choose Refresh." }
            else { message = files.isEmpty ? "The memory card was formatted." : "The camera reported the card as formatted, but it still lists \(files.count) file(s)." }
        }
    }

    func openFolder() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    func cancelDownloads() { downloadTask?.cancel() }
    func reveal(_ f: CameraFile) { NSWorkspace.shared.activateFileViewerSelecting([localURL(f)]) }
    func openExternally(_ f: CameraFile) { NSWorkspace.shared.open(localURL(f)) }
}
