// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Jarvis",
    platforms: [.macOS(.v26)],
    targets: [
        // Protocol, geometry and language logic. No UI, no hardware, so it can be tested on its own.
        .target(name: "JarvisCore"),
        .executableTarget(
            name: "Jarvis",
            dependencies: ["JarvisCore"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(name: "JarvisCoreTests", dependencies: ["JarvisCore"]),
    ]
)
