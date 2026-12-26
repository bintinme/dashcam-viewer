import AVFoundation
import CameraKit
import UniformTypeIdentifiers

/// Lets AVPlayer play a file that can only be read in byte ranges over the camera's own protocol.
final class RangeLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let camera: Camera
    private let file: CameraFile
    private let queue = DispatchQueue(label: "camera.playback")
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(camera: Camera, file: CameraFile) { self.camera = camera; self.file = file }

    func asset() -> AVURLAsset {
        let a = AVURLAsset(url: URL(string: "camera-file://camera/video.\(file.fileExtension)")!)
        a.resourceLoader.setDelegate(self, queue: queue)
        return a
    }

    func resourceLoader(_ l: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let info = request.contentInformationRequest {
            info.contentType = (file.fileExtension == "mov" ? AVFileType.mov : .mp4).rawValue
            info.contentLength = file.bytes
            info.isByteRangeAccessSupported = true
        }
        guard let wanted = request.dataRequest else { request.finishLoading(); return true }
        tasks[ObjectIdentifier(request)] = Task { [camera, file] in
            var at = wanted.requestedOffset
            let end = wanted.requestsAllDataToEndOfResource ? file.bytes : min(file.bytes, at + Int64(wanted.requestedLength))
            do {
                while at < end {
                    try Task.checkCancellation()
                    let d = try await camera.read(file, offset: at, count: Int(min(1 << 19, end - at)))
                    if d.isEmpty { throw CameraError.incomplete }
                    try Task.checkCancellation()
                    wanted.respond(with: d)
                    at += Int64(d.count)
                }
                request.finishLoading()
            } catch { if !request.isCancelled { request.finishLoading(with: error) } }
        }
        return true
    }

    func resourceLoader(_ l: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        tasks.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    func cancel() { queue.async { self.tasks.values.forEach { $0.cancel() }; self.tasks = [:] } }
}
