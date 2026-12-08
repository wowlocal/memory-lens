// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MemoryLens",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MemoryLens", targets: ["MemoryLens"])],
    targets: [
        .executableTarget(name: "MemoryLens"),
        .testTarget(name: "MemoryLensTests", dependencies: ["MemoryLens"])
    ]
)
