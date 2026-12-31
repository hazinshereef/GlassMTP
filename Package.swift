// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "GlassMTP",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(name: "GlassMTP"),
        .testTarget(name: "GlassMTPTests", dependencies: ["GlassMTP"]),
    ]
)
