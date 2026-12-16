import Base
import Foundation

/// From the best tier that answers: entire-graph, build manifests, an import scan, or the directory tree.
/// Blocking: call off the main actor.
public struct DependencyGraphSummary: Sendable, Equatable {
    public enum Tier: String, Sendable { case entire, manifest, imports, tree }

    public struct Module: Sendable, Equatable {
        public var name: String
        public var path: String
        public var fileCount: Int
        public var lines: Int
        public init(name: String, path: String, fileCount: Int = 0, lines: Int = 0) {
            self.name = name; self.path = path; self.fileCount = fileCount; self.lines = lines
        }
    }

    public struct Edge: Sendable, Equatable, Hashable {
        public enum Kind: String, Sendable { case calls, imports, dependency }
        public var from: String
        public var to: String
        public var kind: Kind
        public init(from: String, to: String, kind: Kind) { self.from = from; self.to = to; self.kind = kind }
    }

    public var tier: Tier
    public var modules: [Module]
    public var edges: [Edge]
    public var entryPoints: [String]
    public var notes: String

    public init(tier: Tier, modules: [Module] = [], edges: [Edge] = [], entryPoints: [String] = [], notes: String = "") {
        self.tier = tier; self.modules = modules; self.edges = edges; self.entryPoints = entryPoints; self.notes = notes
    }

    public static let edgeLimit = 40

    public func text(cap: Int) -> String {
        var lines = ["Graph tier: \(tier.rawValue)"]
        if tier == .imports || tier == .tree { lines.append("(Edges are imports or folders, not calls.)") }
        if !modules.isEmpty {
            lines.append("Modules:")
            lines += modules.map { m in
                "- \(m.name)" + (m.path == m.name ? "" : " (\(m.path))")
                    + (m.fileCount > 0 ? ", \(m.fileCount) files" : "") + (m.lines > 0 ? ", \(m.lines) lines" : "")
            }
        }
        if !edges.isEmpty {
            lines.append("Edges:")
            lines += edges.map { "- \($0.from) -> \($0.to) (\($0.kind.rawValue))" }
        }
        if !entryPoints.isEmpty { lines.append("Entry points: " + entryPoints.joined(separator: ", ")) }
        if !notes.isEmpty { lines.append(notes) }
        let text = lines.joined(separator: "\n")
        return text.count > cap ? String(text.prefix(cap)) + "…" : text
    }
}

/// `nil` when the tier cannot answer.
public protocol DependencyGraphProviding: Sendable {
    var tier: DependencyGraphSummary.Tier { get }
    func summary(root: String, run: any CommandRunning, cap: Int) -> DependencyGraphSummary?
}

/// The first tier that answers wins; the tree never fails.
public struct DependencyGraphBuilder: Sendable {
    public var providers: [any DependencyGraphProviding]

    public static let `default`: [any DependencyGraphProviding] =
        [EntireGraphProvider(), ManifestGraphProvider(), ImportScanGraphProvider(), TreeGraphProvider()]

    public init(providers: [any DependencyGraphProviding] = DependencyGraphBuilder.default) {
        self.providers = providers
    }

    public struct Result: Sendable, Equatable {
        public var summary: DependencyGraphSummary
        public var text: String
        public var tier: DependencyGraphSummary.Tier { summary.tier }
    }

    public func summary(root: String, run: any CommandRunning = LiveCommandRunner(), cap: Int) -> Result {
        for provider in providers {
            if let found = provider.summary(root: root, run: run, cap: cap) {
                return Result(summary: found, text: found.text(cap: cap))
            }
        }
        let floor = DependencyGraphSummary(tier: .tree)
        return Result(summary: floor, text: floor.text(cap: cap))
    }
}
