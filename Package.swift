// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MemoryLens",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "MemoryLens", targets: ["MemoryLens"]),
        .executable(name: "memory-lens", targets: ["memory-lens"]),
    ],
    targets: [
        // Sampling, grouping, queries and process control shared by the app and the CLI.
        .target(name: "MemoryLensCore"),
        .executableTarget(name: "MemoryLens", dependencies: ["MemoryLensCore"]),
        .executableTarget(name: "memory-lens", dependencies: ["MemoryLensCore"]),
        .testTarget(name: "MemoryLensTests", dependencies: ["MemoryLensCore"]),
    ]
)
