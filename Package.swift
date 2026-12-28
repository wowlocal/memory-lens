// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MemoryLens",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .executable(name: "MemoryLens", targets: ["MemoryLens"]),
        .executable(name: "memory-lens", targets: ["memory-lens"]),
        .library(name: "MemoryLensMobile", targets: ["MemoryLensMobile"]),
    ],
    dependencies: [
        // Protocol, kernel readers and the headless agent. Builds on its own, on Linux too.
        .package(name: "MemoryLensAgent", path: "Agent"),
    ],
    targets: [
        // Grouping, queries and, on macOS, sampling and process control.
        .target(name: "MemoryLensCore", dependencies: [
            .product(name: "LensWire", package: "MemoryLensAgent"),
            .product(name: "LensSampling", package: "MemoryLensAgent", condition: .when(platforms: [.macOS])),
        ]),
        // Connections to agents and the list of machines, shared by the Mac, iPhone and iPad apps.
        .target(name: "MemoryLensFleet", dependencies: [
            "MemoryLensCore", .product(name: "LensWire", package: "MemoryLensAgent"),
        ]),
        .executableTarget(name: "MemoryLens", dependencies: [
            "MemoryLensCore", "MemoryLensFleet", .product(name: "LensDisk", package: "MemoryLensAgent"),
            .product(name: "LensWork", package: "MemoryLensAgent"),
        ]),
        .executableTarget(name: "memory-lens", dependencies: [
            "MemoryLensCore", .product(name: "LensDisk", package: "MemoryLensAgent"), .product(name: "LensWork", package: "MemoryLensAgent"),
        ]),
        // The iPhone and iPad app. `Mobile/` holds the Xcode project that wraps it.
        .target(name: "MemoryLensMobile", dependencies: ["MemoryLensCore", "MemoryLensFleet"]),
        .testTarget(name: "MemoryLensTests", dependencies: [
            "MemoryLens", "MemoryLensCore", "MemoryLensFleet", .product(name: "LensAgentCore", package: "MemoryLensAgent"),
        ]),
    ]
)
