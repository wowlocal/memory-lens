// swift-tools-version: 6.0
import PackageDescription

// The headless side of Memory Lens. It is a package of its own so that a Linux machine, or an
// older Mac, can build it without the macOS 26 SDK the app needs.
let package = Package(
    name: "MemoryLensAgent",
    // The standalone command also serves Intel Macs running Monterey.
    platforms: [.macOS(.v12), .iOS(.v17)],
    products: [
        .library(name: "LensWire", targets: ["LensWire"]),
        .library(name: "LensSampling", targets: ["LensSampling"]),
        .library(name: "LensDisk", targets: ["LensDisk"]),
        .library(name: "LensWork", targets: ["LensWork"]),
        .library(name: "LensAgentCore", targets: ["LensAgentCore"]),
        .executable(name: "memory-lens-agent", targets: ["memory-lens-agent"]),
    ],
    dependencies: [
        // Only linked on Linux. Apple platforms use the system CryptoKit, which has the same API.
        .package(url: "https://github.com/apple/swift-crypto.git", "3.10.0"..<"5.0.0"),
    ],
    targets: [
        // zlib is part of macOS, iOS and the static Linux SDK.
        .systemLibrary(name: "CZlib"),
        .target(name: "CLensControl"),
        // Protocol, compression, encryption and pairing. Shared by the agent and every client.
        .target(name: "LensWire", dependencies: [
            "CZlib",
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
        ]),
        // Reads counters from the macOS and Linux kernels.
        .target(name: "LensSampling", dependencies: ["LensWire"]),
        // Finds out what fills a disk.
        .target(name: "LensDisk", dependencies: ["LensWire", "LensSampling",
            .target(name: "CLensControl", condition: .when(platforms: [.linux])),
        ]),
        // Finds coding agents and what they use, and keeps their leases.
        .target(name: "LensWork", dependencies: ["LensWire", "LensSampling", "LensDisk"]),
        // The poll loop, access list and service installation.
        .target(name: "LensAgentCore", dependencies: ["LensWire", "LensSampling", "LensDisk", "LensWork",
            .target(name: "CLensControl", condition: .when(platforms: [.linux])),
        ]),
        .executableTarget(name: "memory-lens-agent", dependencies: ["LensAgentCore"]),
        .testTarget(name: "LensAgentTests", dependencies: ["LensWire", "LensSampling", "LensDisk", "LensWork", "LensAgentCore"]),
    ]
)
