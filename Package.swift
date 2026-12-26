// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "DashcamViewer",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CameraKit"),
        .executableTarget(name: "DashcamViewer", dependencies: ["CameraKit"]),
        .executableTarget(name: "camcheck", dependencies: ["CameraKit"]),
    ]
)
