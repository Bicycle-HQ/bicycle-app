// swift-tools-version: 6.0
import PackageDescription
import Foundation

// This package's absolute path, giving the LocalVQE dylib an rpath that survives `swift run` from
// any directory. Development only: the bundled app finds the dylib via
// `@executable_path/../Frameworks`.
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path

// The logic lives in a library target so tests can import it; the executable is a thin shell.
let package = Package(
    name: "CanvasMac",
    platforms: [.macOS(.v15)],
    products: [
        // The app modules the eval tools in internal/evals/tools build against.
        .library(name: "AppModules", targets: ["Work", "CodeGraphKit", "CodeGraphQuery", "CodeParse", "Runtime", "JournalKit", "TelemetryKit"]),
    ],
    dependencies: [
        // The portable core, a local sub-package so wasm builds never see the Mac dependencies.
        .package(path: "Packages/BicycleCore"),
        // Apache-2.0 on-device speech pipeline (ASR, EOU, PocketTTS). Pinned exactly: it ships
        // binary xcframeworks and drives the ANE, so a minor bump can change transcription output.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.17.4"),
        // Microsoft's SwiftPM ONNX Runtime: MIT, zero transitive dependencies. MLX was declined because
        // its Swift port needs tools 6.2. Pinned exactly: it links a prebuilt binary. `Perceive` stays
        // free of it. Vendored in third_party/ because the upstream repo went 404; the binaries come
        // from our R2 copy (Microsoft took them down), pinned to the upstream checksums.
        .package(path: "third_party/onnxruntime-swift-package-manager"),
        // MIT, Sendable-aware, with a migration runner. `Base` never sees SQLite. Held at 7.8.0:
        // every later tag requires Swift tools 6.1.
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.8.0"),
        // The tokenizer for the board index's embedding model
        // (granite-embedding-97m-multilingual-r2), used by `EmbeddingKit` only. Held to 1.1.x: 1.3
        // brings dependencies nothing here uses.
        .package(url: "https://github.com/huggingface/swift-transformers.git", .upToNextMinor(from: "1.1.2")),
        // ChatGPT/Codex device authorization for the ChatGPT voice route; Canvas owns the Keychain
        // storage and transport.
        .package(url: "https://github.com/ivan-magda/swift-chatgpt-auth", exact: "1.1.0"),
        // Over-the-air updates for the released app. scripts/bundle.sh copies the framework in and
        // scripts/release.sh re-signs its helpers. Pinned exactly: this code replaces the app on a
        // user's Mac.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.0"),
        // Product analytics, linked by the app target only and imported by
        // `ProductAnalytics.swift`; everything else sends through Base's `ProductEvents` port.
        // Autocapture and session replay are off.
        .package(url: "https://github.com/PostHog/posthog-ios", exact: "3.92.4"),
        // The terminal emulator inside a board; its shell lives in a `screen` session.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.21.0"),
        // tree-sitter for the repository code graph. The runtime is pinned here so a patch bump is
        // deliberate. Each grammar is a C target; languages without one keep the regex extractor in
        // `CodeSymbols`.
        .package(url: "https://github.com/tree-sitter/swift-tree-sitter", exact: "0.25.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter", exact: "0.25.10"),
        .package(url: "https://github.com/alex-pinkus/tree-sitter-swift", exact: "0.7.4-with-generated-files"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-typescript", exact: "0.23.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-javascript", exact: "0.23.1"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-python", exact: "0.23.6"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-go", exact: "0.25.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-rust", exact: "0.24.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-java", exact: "0.23.5"),
        .package(url: "https://github.com/fwcd/tree-sitter-kotlin", exact: "0.3.8"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-c", exact: "0.24.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-cpp", exact: "0.23.4"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-ruby", exact: "0.23.1"),
    ],
    targets: [
        // `Base` (ports and value types) and the portable layers live in `Packages/BicycleCore`,
        // reached through symlinks, so they build for WebAssembly. `Runtime` keeps the Mac-only
        // half and re-exports RuntimeCore.
        .target(name: "Runtime", dependencies: [.product(name: "Base", package: "BicycleCore"), .product(name: "RuntimeCore", package: "BicycleCore")], path: "Sources/Runtime", swiftSettings: [.swiftLanguageMode(.v6)]),
        // The tree-sitter parser: definitions and references per file, no storage. Not a
        // KnowledgeBase dependency: `CodeSymbols.parsedSymbols` is set at launch.
        .target(
            name: "CodeParse",
            dependencies: [
                .product(name: "SwiftTreeSitter", package: "swift-tree-sitter"),
                .product(name: "TreeSitter", package: "tree-sitter"),
                .product(name: "TreeSitterSwift", package: "tree-sitter-swift"),
                .product(name: "TreeSitterTypeScript", package: "tree-sitter-typescript"),
                .product(name: "TreeSitterJavaScript", package: "tree-sitter-javascript"),
                .product(name: "TreeSitterPython", package: "tree-sitter-python"),
                .product(name: "TreeSitterGo", package: "tree-sitter-go"),
                .product(name: "TreeSitterRust", package: "tree-sitter-rust"),
                .product(name: "TreeSitterJava", package: "tree-sitter-java"),
                .product(name: "TreeSitterKotlin", package: "tree-sitter-kotlin"),
                .product(name: "TreeSitterC", package: "tree-sitter-c"),
                .product(name: "TreeSitterCPP", package: "tree-sitter-cpp"),
                .product(name: "TreeSitterRuby", package: "tree-sitter-ruby"),
            ],
            path: "Sources/CodeParse",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // The repository code graph in SQLite. Its own target because the module targets must not
        // link SQLite; `Work` reaches it through a closure the app sets.
        .target(
            name: "CodeGraphKit",
            dependencies: [
                "CodeParse",
                .product(name: "GRDB", package: "GRDB.swift"),
                // For `CodeSymbolsParser`, which fills `CodeSymbols.parsedSymbols`.
                .product(name: "KnowledgeBase", package: "BicycleCore"),
            ],
            path: "Sources/CodeGraphKit",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Builds or updates a folder's code graph and prints its stats: `swift run CodeGraphProbe
        // <folder>`.
        .executableTarget(
            name: "CodeGraphProbe",
            dependencies: ["CodeGraphKit", "CodeParse", .product(name: "KnowledgeBase", package: "BicycleCore")],
            path: "Sources/CodeGraphProbe",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Read-only queries over a graph.sqlite and the Claude bash gate. SQLite3 C API and
        // Foundation only, so `CanvasGraph` stays small.
        .target(
            name: "CodeGraphQuery",
            path: "Sources/CodeGraphQuery",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // `CanvasGraph <command>`: the `graph` tool; `CanvasGraph gate`: the PreToolUse hook.
        .executableTarget(
            name: "CanvasGraph",
            dependencies: ["CodeGraphQuery"],
            path: "Sources/CanvasGraph",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Agent work: lookups, harnesses, sessions, consent, dispatch and knowledge base writers. A
        // peer module: it never imports another peer.
        .target(name: "Work", dependencies: [.product(name: "Base", package: "BicycleCore"), "Runtime", .product(name: "KnowledgeBase", package: "BicycleCore"), .product(name: "VoiceTurn", package: "BicycleCore"), "TelemetryKit"], path: "Sources/Work", swiftSettings: [.swiftLanguageMode(.v6)]),
        // What Canvas hears and reads: voice activity, barge-in, recogniser processors, turn-end
        // detection, echo cancelling seam, typed turns, pastes and the hotkey.
        .target(name: "Perceive", dependencies: [.product(name: "Base", package: "BicycleCore"), "Runtime", .product(name: "KnowledgeBase", package: "BicycleCore"), .product(name: "PerceiveCore", package: "BicycleCore")], path: "Sources/Perceive", swiftSettings: [.swiftLanguageMode(.v6)]),
        // Wiring above the peers: code that joins two or more of them. Routing only, no decisions.
        // A library so tests can import it.
        .target(
            name: "CanvasAssembly",
            dependencies: [.product(name: "Base", package: "BicycleCore"), "Runtime", .product(name: "KnowledgeBase", package: "BicycleCore"), .product(name: "VoiceTurn", package: "BicycleCore"), .product(name: "Whiteboard", package: "BicycleCore"), "Perceive", .product(name: "PerceiveCore", package: "BicycleCore"), .product(name: "Decide", package: "BicycleCore"), .product(name: "Compose", package: "BicycleCore"), .product(name: "Stage", package: "BicycleCore"), "Work",
                           // The portable wiring, re-exported (Exports.swift).
                           .product(name: "AssemblyCore", package: "BicycleCore")],
            path: "Sources/CanvasAssembly",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // The LocalVQE C API: a module map over the header; the library is built from the pinned
        // submodule by `scripts/build-localvqe.sh`. Not a `Perceive` dependency: the GGML
        // implementation lives in `EchoKit`.
        .systemLibrary(name: "CLocalVQE", path: "Sources/CLocalVQE"),
        // Smart Turn v3 over ONNX Runtime, a library because `VoiceCheck` and `CanvasMac` both need
        // it and executables cannot be imported. Not in `Perceive`, which stays Foundation +
        // Accelerate; the mel extractor stays there.
        .target(
            name: "SmartTurnKit",
            dependencies: [
                "Perceive",
                // Product is `onnxruntime`; the module you import is `OnnxRuntimeBindings`.
                .product(name: "onnxruntime", package: "onnxruntime-swift-package-manager"),
            ],
            path: "Sources/SmartTurnKit",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // The GGML-backed `EchoCancelling` implementation, a library so `CanvasMac`, `VoiceCheck`
        // and `EchoKitTests` can all reach it. Linker settings live here so depending on it links
        // the library.
        .target(
            name: "EchoKit",
            dependencies: ["Perceive", "CLocalVQE"],
            path: "Sources/EchoKit",
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [
                // Where `scripts/build-localvqe.sh` leaves the dylib, relative to the package root.
                .unsafeFlags([
                    "-L", "third_party/LocalVQE/ggml/build",
                    // Two rpaths: `@executable_path/../Frameworks` for the bundled app, the
                    // absolute build path for `swift run`.
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                    "-Xlinker", "-rpath",
                    "-Xlinker", "\(packageRoot)/third_party/LocalVQE/ggml/build",
                ])
            ]
        ),
        // VoxLock target-speaker extraction: keeps the person's voice and removes others after
        // LocalVQE. A library so the app and `VoiceCheck` both run it without `Perceive` linking
        // ONNX.
        .target(
            name: "IsolationKit",
            dependencies: [
                "Perceive",
                .product(name: "onnxruntime", package: "onnxruntime-swift-package-manager"),
            ],
            path: "Sources/IsolationKit",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "CanvasMac",
            // FluidAudio is a dependency of the app target only; `Base` defines the seams and the
            // CoreML implementations live here.
            dependencies: [
                .product(name: "Base", package: "BicycleCore"),
                "Runtime",
                .product(name: "KnowledgeBase", package: "BicycleCore"),
                .product(name: "VoiceTurn", package: "BicycleCore"),
                .product(name: "Whiteboard", package: "BicycleCore"),
                "Perceive",
                .product(name: "Decide", package: "BicycleCore"),
                .product(name: "Compose", package: "BicycleCore"),
                .product(name: "Stage", package: "BicycleCore"),
                "Work",
                "CanvasAssembly",
                "JournalKit",
                "EmbeddingKit",
                // Echo cancelling, so the recogniser hears the user through our own reply.
                "EchoKit",
                // VoxLock voice isolation after LocalVQE.
                "IsolationKit",
                "SettingsKit",
                // The same Smart Turn runtime `VoiceCheck` measures.
                "SmartTurnKit",
                // Anonymous performance telemetry and the local debug log.
                "TelemetryKit",
                // The page tools for browser tabs.
                "BrowserKit",
                // The repository code graph.
                "CodeGraphKit",
                // The knowledge base run's build targets (`RepoBuildTargets`).
                "CodeGraphQuery",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "ChatGPTAuth", package: "swift-chatgpt-auth"),
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "PostHog", package: "posthog-ios"),
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            path: "Sources/CanvasMac",
            resources: [
                // The Excalidraw island bundle, shipped as a directory so `Bundle.module` hands the
                // island host its read-access root. `.copy`, not `.process`: index.html resolves
                // ./fonts/ relative to itself.
                .copy("Resources/ExcalidrawIsland"),
                // The OpenUI island bundle, shipped the same way.
                .copy("Resources/OpenUIIsland"),
                // The document island bundle (the editable document
                // component), shipped the same way.
                .copy("Resources/DocumentIsland"),
                // Agent marks for the onboarding session cards (sources and
                // licenses in its README).
                .copy("Resources/AgentLogos")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                // Embeds Info.plist into the executable so a plain `swift build` product carries
                // NSMicrophoneUsageDescription and a bundle identifier.
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Resources/Info.plist",
                ])
            ]
        ),
        .executableTarget(
            name: "CanvasVoiceNarrator",
            dependencies: [
                .product(name: "Base", package: "BicycleCore"),
                "Runtime",
                .product(name: "Stage", package: "BicycleCore"),
                "SettingsKit",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/CanvasVoiceNarrator",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Diagnostic tool for measured numbers (model-load time, resident memory) that the audio
        // path cannot get from tests.
        .executableTarget(
            name: "VoiceCheck",
            dependencies: [
                .product(name: "Base", package: "BicycleCore"),
                "Runtime",
                .product(name: "KnowledgeBase", package: "BicycleCore"),
                .product(name: "VoiceTurn", package: "BicycleCore"),
                .product(name: "Whiteboard", package: "BicycleCore"),
                "Perceive",
                .product(name: "Decide", package: "BicycleCore"),
                .product(name: "Compose", package: "BicycleCore"),
                .product(name: "Stage", package: "BicycleCore"),
                "Work",
                "CanvasAssembly",
                // The same runtime the app links, not a copy of it.
                "SmartTurnKit",
                // So `bargein --aec localvqe` measures the canceller the app ships.
                "EchoKit",
                // `voxlock` times the isolator the app ships.
                "IsolationKit",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/VoiceCheck",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // The journal: one SQLite database, the source of truth for what Canvas has done, with
        // views it maintains. Its own target so the module targets never link SQLite.
        .target(
            name: "EmbeddingKit",
            dependencies: [
                .product(name: "Base", package: "BicycleCore"),
                .product(name: "KnowledgeBase", package: "BicycleCore"),
                .product(name: "Tokenizers", package: "swift-transformers"),
                // `Config`, to build the ColBERT tokenizer from its `tokenizer.json` alone.
                .product(name: "Hub", package: "swift-transformers"),
                // Product `onnxruntime`, module `OnnxRuntimeBindings`, as in
                // SmartTurnKit.
                .product(name: "onnxruntime", package: "onnxruntime-swift-package-manager"),
            ],
            path: "Sources/EmbeddingKit",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "JournalKit",
            dependencies: [
                .product(name: "Base", package: "BicycleCore"),
                "Runtime",
                .product(name: "KnowledgeBase", package: "BicycleCore"),
                "Work",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "AssemblyCore", package: "BicycleCore"),
            ],
            path: "Sources/JournalKit",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Settings: a second SQLite database, since settings are current machine state overwritten
        // in place while the journal is append-only board history. Its own target so the module
        // targets never link SQLite.
        .target(
            name: "SettingsKit",
            dependencies: [
                .product(name: "Base", package: "BicycleCore"),
                "Runtime",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Sources/SettingsKit",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Telemetry: device identity, OTLP/HTTP JSON export and the local JSONL debug log.
        // Foundation, IOKit and CryptoKit only.
        .target(
            name: "TelemetryKit",
            dependencies: [.product(name: "Base", package: "BicycleCore"), "Runtime"],
            path: "Sources/TelemetryKit",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // The page tools for the board's browser tabs and the MCP server agents reach them through.
        // A library so the app and `BrowserProbe` share one copy.
        .target(
            name: "BrowserKit",
            dependencies: [.product(name: "Base", package: "BicycleCore"), "Runtime"],
            path: "Sources/BrowserKit",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Serves the page tools from offscreen web views with no app, to run and measure them.
        .executableTarget(
            name: "BrowserProbe",
            dependencies: ["BrowserKit"],
            path: "Sources/BrowserProbe",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Disposable probe: drives the bundled Excalidraw island over a WKWebView bridge. AppKit +
        // WebKit only.
        .executableTarget(
            name: "IslandProbe",
            path: "Sources/IslandProbe",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Test helpers shared across test areas. A `.target`, not a `.testTarget`, because test
        // targets cannot import each other; tests reach its internal symbols with `@testable`, so
        // its sources carry `#if DEBUG`.
        .target(
            name: "TestSupport",
            dependencies: [.product(name: "Base", package: "BicycleCore"), "Runtime", .product(name: "VoiceTurn", package: "BicycleCore"), .product(name: "Compose", package: "BicycleCore"), .product(name: "Stage", package: "BicycleCore"), "Work",
                           // The portable wiring, re-exported (Exports.swift).
                           .product(name: "AssemblyCore", package: "BicycleCore"),
                           // The perception replay plays the shipped chain into a journal.
                           .product(name: "PerceiveCore", package: "BicycleCore"),
                           .product(name: "KnowledgeBase", package: "BicycleCore"), "JournalKit"],
            path: "Tests/TestSupport",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SettingsKitTests",
            dependencies: ["SettingsKit", .product(name: "Base", package: "BicycleCore"), "Runtime"],
            path: "Tests/SettingsKitTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "TelemetryKitTests",
            dependencies: ["TelemetryKit", .product(name: "Base", package: "BicycleCore"), "Runtime"],
            path: "Tests/TelemetryKitTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "JournalKitTests",
            // EmbeddingKit for the board benchmark, which runs the real embedding model only when
            // asked.
            dependencies: ["JournalKit", "EmbeddingKit", .product(name: "Base", package: "BicycleCore"), "Runtime", .product(name: "KnowledgeBase", package: "BicycleCore"), .product(name: "VoiceTurn", package: "BicycleCore"), .product(name: "Decide", package: "BicycleCore"), .product(name: "Compose", package: "BicycleCore"), .product(name: "Stage", package: "BicycleCore"), "Work", "CanvasAssembly", "TelemetryKit"],
            path: "Tests/JournalKitTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Slow: it loads a GGUF and the real streaming recogniser, so heavy cases are tagged
        // `.slow` and excluded by default.
        .testTarget(
            name: "EchoKitTests",
            dependencies: ["EchoKit", .product(name: "Base", package: "BicycleCore"), "Perceive"],
            path: "Tests/EchoKitTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Tests are split into per-area targets that compile alone, since `--filter` filters at
        // runtime and Swift type-checks a whole target. Only `TestSupport` helpers cross areas.
        .testTarget(
            name: "CanvasIslandTests",
            dependencies: [.product(name: "Base", package: "BicycleCore"), "Runtime", .product(name: "KnowledgeBase", package: "BicycleCore"), .product(name: "VoiceTurn", package: "BicycleCore"), .product(name: "Whiteboard", package: "BicycleCore"), "Perceive", .product(name: "PerceiveCore", package: "BicycleCore"), .product(name: "Decide", package: "BicycleCore"), .product(name: "Compose", package: "BicycleCore"), .product(name: "Stage", package: "BicycleCore"), "Work", "CanvasAssembly", "TestSupport"],
            path: "Tests/CanvasIslandTests",
            // Read from disk by DesignLintTests via #filePath, so `exclude`, not `resources`.
            exclude: ["design-lint-allow.txt"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "VoiceTests",
            dependencies: [.product(name: "Base", package: "BicycleCore"), "Runtime", .product(name: "KnowledgeBase", package: "BicycleCore"), .product(name: "VoiceTurn", package: "BicycleCore"), .product(name: "Whiteboard", package: "BicycleCore"), "Perceive", .product(name: "PerceiveCore", package: "BicycleCore"), .product(name: "Decide", package: "BicycleCore"), .product(name: "Compose", package: "BicycleCore"), .product(name: "Stage", package: "BicycleCore"), "Work", "CanvasAssembly", "TestSupport"],
            path: "Tests/VoiceTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SpeechTests",
            dependencies: [.product(name: "Base", package: "BicycleCore"), "Runtime", .product(name: "KnowledgeBase", package: "BicycleCore"), .product(name: "VoiceTurn", package: "BicycleCore"), .product(name: "Whiteboard", package: "BicycleCore"), "Perceive", .product(name: "PerceiveCore", package: "BicycleCore"), .product(name: "Decide", package: "BicycleCore"), .product(name: "Compose", package: "BicycleCore"), .product(name: "Stage", package: "BicycleCore"), "Work", "CanvasAssembly", "TestSupport"],
            path: "Tests/SpeechTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SessionTests",
            dependencies: [.product(name: "Base", package: "BicycleCore"), "Runtime", .product(name: "KnowledgeBase", package: "BicycleCore"), .product(name: "VoiceTurn", package: "BicycleCore"), .product(name: "Whiteboard", package: "BicycleCore"), "Perceive", .product(name: "PerceiveCore", package: "BicycleCore"), .product(name: "Decide", package: "BicycleCore"), .product(name: "Compose", package: "BicycleCore"), .product(name: "Stage", package: "BicycleCore"), "Work", "CanvasAssembly", "TestSupport"],
            path: "Tests/SessionTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // Everything that spawns a real subprocess, in one target on purpose: the suites nest under
        // the `.serialized` `ProcessGlobalStateTests`, which must share a module with its children.
        .testTarget(
            name: "RunnerTests",
            dependencies: [.product(name: "Base", package: "BicycleCore"), "Runtime", .product(name: "KnowledgeBase", package: "BicycleCore"), .product(name: "VoiceTurn", package: "BicycleCore"), .product(name: "Whiteboard", package: "BicycleCore"), "Perceive", .product(name: "PerceiveCore", package: "BicycleCore"), .product(name: "Decide", package: "BicycleCore"), .product(name: "Compose", package: "BicycleCore"), .product(name: "Stage", package: "BicycleCore"), "Work", "CanvasAssembly", "TestSupport",
                           // CoreParityTests drives CoreAssembler.
                           .product(name: "AssemblyCore", package: "BicycleCore")],
            path: "Tests/RunnerTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "LookupWorkTests",
            dependencies: [.product(name: "Base", package: "BicycleCore"), "Runtime", .product(name: "KnowledgeBase", package: "BicycleCore"), .product(name: "VoiceTurn", package: "BicycleCore"), .product(name: "Whiteboard", package: "BicycleCore"), "Perceive", .product(name: "PerceiveCore", package: "BicycleCore"), .product(name: "Decide", package: "BicycleCore"), .product(name: "Compose", package: "BicycleCore"), .product(name: "Stage", package: "BicycleCore"), "Work", "CanvasAssembly", "TestSupport"],
            path: "Tests/LookupWorkTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
