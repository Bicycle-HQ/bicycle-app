import Foundation
import Testing
@testable import Base
@testable import Work

/// Architecture pack: the tiered code graph of the `graph` quick source.
@Suite
struct DependencyGraphTests {

    /// Answers each tool from a table; records what was asked.
    final class FakeRunner: CommandRunning, @unchecked Sendable {
        var answers: [String: String]
        var hangs: Set<String>
        private(set) var asked: [String] = []
        private let lock = NSLock()
        init(_ answers: [String: String] = [:], hangs: Set<String> = []) { self.answers = answers; self.hangs = hangs }
        func run(_ tool: String, _ args: [String], in folder: String, idleTimeout: TimeInterval, cap: Int) -> String? {
            let key = ([tool] + args).joined(separator: " ")
            lock.withLock { asked.append(key) }
            // A hang is a timeout: the live runner returns nil after idleTimeout.
            if hangs.contains(tool) { return nil }
            return answers.first { key.hasPrefix($0.key) }.map { String($0.value.prefix(cap)) }
        }
    }

    static func folder(_ files: [String: String]) throws -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("graph-\(UUID().uuidString)")
        for (path, body) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: url, atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.path
    }

    @Test("the entire provider is skipped when .entire is absent")
    func entireProviderSkippedWhenAbsent() throws {
        let root = try Self.folder(["a.swift": "import Foundation"])
        let runner = FakeRunner(["entire": "anything"])
        #expect(EntireGraphProvider().summary(root: root, run: runner, cap: 6_000) == nil)
        #expect(runner.asked.isEmpty)
    }

    @Test("the manifest provider reads Swift package targets and their dependencies")
    func manifestProviderReadsSwiftPackageTargets() throws {
        let root = try Self.folder(["Package.swift": "// swift-tools-version:5.9"])
        let dump = #"{"targets":[{"name":"App","type":"executable","dependencies":[{"byName":["Core",null]}]},{"name":"Core","type":"regular","dependencies":[{"target":["Base",null]}]},{"name":"Base","type":"regular","dependencies":[]},{"name":"CoreTests","type":"test","dependencies":[{"byName":["Core",null]}]}]}"#
        let summary = try #require(ManifestGraphProvider().summary(root: root, run: FakeRunner(["swift package dump-package": dump]), cap: 6_000))
        #expect(summary.tier == .manifest)
        #expect(summary.modules.map(\.name) == ["App", "Core", "Base"])
        #expect(summary.edges.contains(.init(from: "App", to: "Core", kind: .dependency)))
        #expect(summary.edges.contains(.init(from: "Core", to: "Base", kind: .dependency)))
        #expect(summary.entryPoints == ["App"])
    }

    @Test("the manifest provider reads npm workspaces and their sibling dependencies")
    func manifestProviderReadsNpmWorkspaces() throws {
        let root = try Self.folder([
            "package.json": #"{"name":"mono","workspaces":["packages/*"]}"#,
            "packages/web/package.json": #"{"name":"@m/web","dependencies":{"@m/core":"1","react":"18"}}"#,
            "packages/core/package.json": #"{"name":"@m/core","dependencies":{}}"#,
        ])
        let summary = try #require(ManifestGraphProvider().summary(root: root, run: FakeRunner(), cap: 6_000))
        #expect(Set(summary.modules.map(\.name)) == ["@m/web", "@m/core"])
        #expect(summary.edges == [.init(from: "@m/web", to: "@m/core", kind: .dependency)])
    }

    @Test("the import scan folds imports to directories")
    func importScanFoldsToDirectories() throws {
        let root = try Self.folder(["src/web/a.ts": "", "src/core/b.ts": ""])
        let rg = """
        src/web/app/a.ts:from './../../core/x'
        src/web/app/b.ts:from '../../core/y'
        src/web/c.ts:from './local'
        """
        let summary = try #require(ImportScanGraphProvider().summary(root: root, run: FakeRunner(["rg": rg]), cap: 6_000))
        #expect(summary.tier == .imports)
        #expect(summary.edges.first == .init(from: "src/web", to: "src/core", kind: .imports))
        #expect(!summary.edges.contains { $0.from == $0.to })
    }

    @Test("the tree provider never fails, and skips build folders")
    func treeProviderNeverFails() throws {
        let root = try Self.folder(["Sources/A/a.swift": "1\n2\n", "node_modules/x/y.js": "z", ".build/q": "q"])
        let summary = try #require(TreeGraphProvider().summary(root: root, run: FakeRunner(), cap: 6_000))
        #expect(summary.tier == .tree)
        #expect(summary.modules.map(\.path) == ["Sources/A"])
        let empty = try Self.folder([:])
        #expect(TreeGraphProvider().summary(root: empty, run: FakeRunner(), cap: 6_000) != nil)
    }

    @Test("the builder takes the first tier that answers")
    func builderPicksFirstTier() throws {
        let root = try Self.folder(["Package.swift": "", "Sources/A/a.swift": "x"])
        let dump = #"{"targets":[{"name":"A","type":"regular","dependencies":[]}]}"#
        let summary = DependencyGraphBuilder().summary(root: root, run: FakeRunner(["swift package dump-package": dump]), cap: 6_000)
        #expect(summary.tier == .manifest)
        #expect(summary.text.hasPrefix("Graph tier: manifest"))
        let bare = DependencyGraphBuilder().summary(root: root, run: FakeRunner(), cap: 6_000)
        #expect(bare.tier == .tree)
    }

    @Test("the summary is cut at the cap")
    func summaryCappedAtQuickSourceCap() throws {
        var files: [String: String] = [:]
        for i in 0..<300 { files["Sources/Module\(i)/f.swift"] = "x" }
        let root = try Self.folder(files)
        let summary = DependencyGraphBuilder().summary(root: root, run: FakeRunner(), cap: 500)
        #expect(summary.text.count <= 501)
    }

    @Test("a tool that hangs falls through to the next tier")
    func providerTimesOutCleanly() throws {
        let root = try Self.folder(["Package.swift": "", ".entire/x": "", "Sources/A/a.swift": "x"])
        let summary = DependencyGraphBuilder().summary(root: root, run: FakeRunner(hangs: ["entire", "swift", "rg"]), cap: 6_000)
        #expect(summary.tier == .tree)
    }
}
