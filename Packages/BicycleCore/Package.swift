// swift-tools-version: 6.0
import PackageDescription

// The portable core of Bicycle: the layers that build for both the Mac app and WebAssembly. A
// separate package so a wasm build never resolves the root package's Mac-only binary dependencies.
// Sources are symlinks to the root `Sources/` folders.
// Build for wasm with: swift build --skip-update --swift-sdk swift-6.4.2-RELEASE_wasm --target Base

// A release build for WASI optimizes for size: `-Osize` is `-O` without the inlining and
// specialization that grow code. Mac and debug builds are unchanged.
let portableSwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .unsafeFlags(["-Osize"], .when(platforms: [.wasi], configuration: .release)),
]

let package = Package(
    name: "BicycleCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "Base", targets: ["Base"]),
        .library(name: "RuntimeCore", targets: ["RuntimeCore"]),
        .library(name: "KnowledgeBase", targets: ["KnowledgeBase"]),
        .library(name: "VoiceTurn", targets: ["VoiceTurn"]),
        .library(name: "Whiteboard", targets: ["Whiteboard"]),
        .library(name: "Decide", targets: ["Decide"]),
        .library(name: "PerceiveCore", targets: ["PerceiveCore"]),
        .library(name: "Compose", targets: ["Compose"]),
        .library(name: "Stage", targets: ["Stage"]),
        // The browser host side of the ports, and the wasm entry.
        .library(name: "WebRuntime", targets: ["WebRuntime"]),
        .executable(name: "BicycleCore", targets: ["BicycleCore"]),
        // The portable wiring (CapabilitySet, CoreAssembler).
        .library(name: "AssemblyCore", targets: ["AssemblyCore"]),
    ],
    dependencies: [
        // CryptoKit's API on every platform. Base uses only `SHA256`. Pinned to the version the
        // root package resolves.
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.3.1"),
        // The JS bridge and the `swift package js` plugin, used only by the `BicycleCore`
        // executable on WASI. Pinned exactly.
        .package(url: "https://github.com/swiftwasm/JavaScriptKit.git", exact: "0.63.0"),
    ],
    targets: [
        // Ports and value types with no behaviour of their own.
        .target(
            name: "Base",
            dependencies: [.product(name: "Crypto", package: "swift-crypto")],
            path: "Sources/Base",
            swiftSettings: portableSwiftSettings
        ),
        // The portable half of Runtime. The Mac-only half stays in the root package's `Runtime`,
        // which re-exports this module.
        .target(
            name: "RuntimeCore",
            dependencies: ["Base", .product(name: "Crypto", package: "swift-crypto")],
            path: "Sources/RuntimeCore",
            swiftSettings: portableSwiftSettings
        ),
        // Boards, facts, working memory and retrieval. Persistence goes through
        // `Base.BlobStore`; the Mac passes `FileBlobStore` (RuntimeCore).
        .target(
            name: "KnowledgeBase",
            dependencies: ["Base", "RuntimeCore", .product(name: "Crypto", package: "swift-crypto")],
            path: "Sources/KnowledgeBase",
            swiftSettings: portableSwiftSettings
        ),
        // The pure voice-turn layer the dispatcher reads.
        .target(
            name: "VoiceTurn",
            dependencies: ["Base", "RuntimeCore", "KnowledgeBase"],
            path: "Sources/VoiceTurn",
            swiftSettings: portableSwiftSettings
        ),
        // Whiteboard layout and drawing plans.
        .target(
            name: "Whiteboard",
            dependencies: ["Base"],
            path: "Sources/Whiteboard",
            swiftSettings: portableSwiftSettings
        ),
        // Routing, gates and the Jev decision rules.
        .target(
            name: "Decide",
            dependencies: ["Base", "RuntimeCore", "KnowledgeBase", "VoiceTurn"],
            path: "Sources/Decide",
            swiftSettings: portableSwiftSettings
        ),
        // The portable half of Perceive. Camera, gaze, hotkeys, DSP and the cloud ASR socket stay
        // in the root package's `Perceive`, which re-exports this module.
        .target(
            name: "PerceiveCore",
            dependencies: ["Base", "RuntimeCore", "KnowledgeBase"],
            path: "Sources/PerceiveCore",
            swiftSettings: portableSwiftSettings
        ),
        // Pure tests that run on the Mac and under wasmtime (scripts/test-wasm.sh). Each file is a
        // symlink into the root package's test targets.
        .testTarget(
            name: "PortableTests",
            dependencies: ["Base", "RuntimeCore", "KnowledgeBase", "VoiceTurn", "Whiteboard", "Decide", "PerceiveCore",
                           "WebRuntime",
                           // CoreParityTests.
                           "AssemblyCore"],
            path: "Tests/PortableTests",
            swiftSettings: portableSwiftSettings,
            // wasm-ld's default stack is 64 KiB; debug-built Codable recursion overruns it and
            // corrupts the heap silently. 8 MiB gives it room.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-z", "-Xlinker", "stack-size=8388608"],
                                          .when(platforms: [.wasi]))]
        ),
        // The reply and the islands. Model calls go through `Base.HTTPClient`.
        .target(
            name: "Compose",
            dependencies: ["Base", "RuntimeCore", "KnowledgeBase", "VoiceTurn", "Whiteboard",
                           .product(name: "Crypto", package: "swift-crypto")],
            path: "Sources/Compose",
            swiftSettings: portableSwiftSettings
        ),
        // What the person sees and hears: canvases, walks, the speech queue. Concrete Mac players
        // stay in the root package or behind `#if canImport`.
        .target(
            name: "Stage",
            dependencies: ["Base", "RuntimeCore", "KnowledgeBase", "VoiceTurn", "Whiteboard"],
            path: "Sources/Stage",
            swiftSettings: portableSwiftSettings
        ),
    
        // The ports over host calls (`HostBridge`): plain Swift, no JavaScriptKit, so it builds and
        // is tested on the Mac too.
        .target(
            name: "WebRuntime",
            dependencies: ["Base", "RuntimeCore"],
            path: "Sources/WebRuntime",
            swiftSettings: portableSwiftSettings
        ),
        // The worker's entry: top-level `main.swift`, not `async @main`. Built with
        // scripts/build-wasm.sh.
        .executableTarget(
            name: "BicycleCore",
            dependencies: [
                "Base", "WebRuntime",
                // The real engine (`CoreAssembler`).
                "AssemblyCore",
                .product(name: "JavaScriptKit", package: "JavaScriptKit", condition: .when(platforms: [.wasi])),
                .product(name: "JavaScriptEventLoop", package: "JavaScriptKit", condition: .when(platforms: [.wasi])),
            ],
            path: "Sources/BicycleCore",
            swiftSettings: portableSwiftSettings,
            linkerSettings: [.unsafeFlags(["-Xlinker", "-z", "-Xlinker", "stack-size=8388608"],
                                          .when(platforms: [.wasi]))]
        ),
        // The wiring that turns the targets above into a running turn engine, and the portable half
        // of the Mac's `CanvasAssembly`, which re-exports it.
        .target(
            name: "AssemblyCore",
            dependencies: ["Base", "RuntimeCore", "KnowledgeBase", "VoiceTurn", "Whiteboard", "Decide",
                           "PerceiveCore", "Compose", "Stage"],
            path: "Sources/AssemblyCore",
            swiftSettings: portableSwiftSettings
        ),
    ]
)
