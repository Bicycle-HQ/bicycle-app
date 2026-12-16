import Base
import Foundation

/// Wraps the `entire graph` CLI; always requests `--format json` and maps every failure onto `GraphUnavailable`.
public final class EntireCodeGraph: CodeGraphQuerying, @unchecked Sendable {

    public struct Options: Sendable {
        /// Tests set `binaryOverride` so they never depend on `entire` being on PATH.
        public var candidateBinaries: [String]
        public var binaryOverride: String?
        /// The spoken path uses `CanvasDrawer.graphIdleTimeout` instead, since a draw waits on up to three children.
        public var idleTimeout: TimeInterval
        public var readerGrace: TimeInterval

        public init(
            candidateBinaries: [String] = ["/opt/homebrew/bin/entire", "/usr/local/bin/entire"],
            binaryOverride: String? = nil,
            idleTimeout: TimeInterval = 10,
            readerGrace: TimeInterval = 5
        ) {
            self.candidateBinaries = candidateBinaries
            self.binaryOverride = binaryOverride
            self.idleTimeout = idleTimeout
            self.readerGrace = readerGrace
        }
    }

    public static let label = "codegraph"

    private let options: Options

    public init(options: Options = Options()) {
        self.options = options
    }

    private func resolveBinary() -> String? {
        if let override = options.binaryOverride { return override }
        return options.candidateBinaries.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: - resolve

    public func resolve(label rawLabel: String, cwd: String, cancellation: ProcessRunner.CancelToken?)
        async -> Result<Resolution, GraphUnavailable> {
        let start = Date()
        guard let binary = resolveBinary() else {
            return unavailable(.binaryMissing)
        }

        // `--top-k 25`: the CLI's default 10 dropped one of four exact-name matches, making `.ambiguous` unreliable.
        let args = [
            "graph", "search",
            "--repo", cwd,
            "--head",
            "--query", rawLabel,
            "--format", "json",
            "--top-k", "25",
        ]

        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(
                binary: binary,
                args: args,
                idleTimeout: options.idleTimeout,
                readerGrace: options.readerGrace,
                label: Self.label,
                input: .devNull,
                currentDirectory: URL(fileURLWithPath: cwd, isDirectory: true),
                cancellation: cancellation
            )
        } catch let error as ProcessRunner.RunError {
            return unavailable(map(error))
        } catch {
            return unavailable(.failed(exit: -1, stderr: error.localizedDescription))
        }

        guard output.status == 0 else {
            return unavailable(.failed(exit: output.status, stderr: String(decoding: output.stderr, as: UTF8.self)))
        }

        guard let response = try? JSONDecoder().decode(SearchResponse.self, from: output.stdout) else {
            return unavailable(.unparseable)
        }

        // Exact, case-sensitive name match; rows are chunks, so dedupe by `symbol_id` (a long symbol is not ambiguous).
        var seen = Set<String>()
        let exact = response.results
            .filter { $0.symbol_name == rawLabel }
            .filter { seen.insert($0.identity).inserted }

        let resolution: Resolution
        switch exact.count {
        case 0:
            resolution = .none
        case 1:
            resolution = .one(exact[0].resolved)
        default:
            resolution = .ambiguous(exact.map { $0.resolved })
        }

        let ms = Int(Date().timeIntervalSince(start) * 1000)
        Trace.line("graph: resolve label=\"\(rawLabel)\" result=\(describe(resolution)) ms=\(ms)")
        return .success(resolution)
    }

    // MARK: - search

    /// Unlike `resolve`, rows are not cut to an exact name; rows with no symbol keep their file.
    public func search(query: String, cwd: String, topK: Int = 8,
                       cancellation: ProcessRunner.CancelToken? = nil)
        async -> Result<[ResolvedSymbol], GraphUnavailable> {
        let start = Date()
        guard let binary = resolveBinary() else { return unavailable(.binaryMissing) }
        let args = ["graph", "search", "--repo", cwd, "--head", "--query", query,
                    "--format", "json", "--top-k", String(max(1, topK))]
        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(
                binary: binary, args: args, idleTimeout: options.idleTimeout, readerGrace: options.readerGrace,
                label: Self.label, input: .devNull,
                currentDirectory: URL(fileURLWithPath: cwd, isDirectory: true), cancellation: cancellation)
        } catch let error as ProcessRunner.RunError {
            return unavailable(map(error))
        } catch {
            return unavailable(.failed(exit: -1, stderr: error.localizedDescription))
        }
        guard output.status == 0 else {
            return unavailable(.failed(exit: output.status, stderr: String(decoding: output.stderr, as: UTF8.self)))
        }
        guard let response = try? JSONDecoder().decode(SearchResponse.self, from: output.stdout) else {
            return unavailable(.unparseable)
        }
        var seen = Set<String>()
        let hits = response.results.filter { seen.insert($0.identity).inserted }.map(\.resolved)
        Trace.line("graph: search chars=\(query.count) hits=\(hits.count) ms=\(Int(Date().timeIntervalSince(start) * 1000))")
        return .success(hits)
    }

    private func describe(_ resolution: Resolution) -> String {
        switch resolution {
        case .one: return "one"
        case let .ambiguous(matches): return "ambiguous(\(matches.count))"
        case .none: return "none"
        }
    }

    // MARK: - neighbors

    /// One relation family per CLI call. Swift does not populate INHERITS yet, so it comes back empty on Swift repos.
    private static let relationFamilies = ["CALLS", "INHERITS"]

    public func neighbors(symbol: String, cwd: String, cancellation: ProcessRunner.CancelToken?)
        async -> Result<[GraphNode], GraphUnavailable> {
        let start = Date()
        guard let binary = resolveBinary() else {
            return unavailable(.binaryMissing)
        }

        var nodes: [GraphNode] = []
        for family in Self.relationFamilies {
            let args = [
                "graph", "neighbors",
                "--repo", cwd,
                "--symbol", symbol,
                "--relation", family,
                "--direction", "both",
                "--format", "json",
                "--head",
            ]

            let output: ProcessRunner.Output
            do {
                output = try ProcessRunner.run(
                    binary: binary,
                    args: args,
                    idleTimeout: options.idleTimeout,
                    readerGrace: options.readerGrace,
                    label: Self.label,
                    input: .devNull,
                    currentDirectory: URL(fileURLWithPath: cwd, isDirectory: true),
                    cancellation: cancellation
                )
            } catch let error as ProcessRunner.RunError {
                return unavailable(map(error))
            } catch {
                return unavailable(.failed(exit: -1, stderr: error.localizedDescription))
            }

            guard output.status == 0 else {
                return unavailable(.failed(exit: output.status, stderr: String(decoding: output.stderr, as: UTF8.self)))
            }

            guard let response = try? JSONDecoder().decode(NeighborsResponse.self, from: output.stdout) else {
                return unavailable(.unparseable)
            }

            for match in response.matches {
                for edge in match.incoming ?? [] { nodes.append(edge.node) }
                for edge in match.outgoing ?? [] { nodes.append(edge.node) }
            }
        }

        let ms = Int(Date().timeIntervalSince(start) * 1000)
        Trace.line("graph: neighbors symbol=\(symbol) hits=\(nodes.count) ms=\(ms)")
        return .success(nodes)
    }

    // MARK: - shared

    private func unavailable<T>(_ reason: GraphUnavailable) -> Result<T, GraphUnavailable> {
        Trace.line("graph: unavailable reason=\(tag(reason))")
        return .failure(reason)
    }

    private func tag(_ reason: GraphUnavailable) -> String {
        switch reason {
        case .binaryMissing: return "binaryMissing"
        case .timedOut: return "timedOut"
        case .failed: return "failed"
        case .unparseable: return "unparseable"
        case .cancelled: return "cancelled"
        }
    }

    /// `.incompleteInput` cannot happen (input is `.devNull`); mapped so a future change stays a typed failure.
    private func map(_ error: ProcessRunner.RunError) -> GraphUnavailable {
        switch error {
        case .binaryNotFound:
            return .binaryMissing
        case .idle:
            return .timedOut
        case .toolStalled:
            // This client keeps no tool-call book, so the cap cannot fire here.
            return .timedOut
        case .incompleteOutput:
            return .unparseable
        case let .launchFailed(detail):
            return .failed(exit: -1, stderr: detail)
        case .incompleteInput:
            return .failed(exit: -1, stderr: "incomplete input (unexpected: this client sends no stdin)")
        case .cancelled:
            return .cancelled
        }
    }
}

// MARK: - `entire graph search --format json` response

private struct SearchResponse: Decodable {
    struct ResultRow: Decodable {
        let symbol_name: String?
        let kind: String?
        let file_path: String
        /// Two rows with the same id are two chunks of one symbol. Optional for CLI versions that drop it.
        let symbol_id: String?

        var identity: String { symbol_id ?? "\(symbol_name ?? "")|\(kind ?? "")|\(file_path)" }

        var resolved: ResolvedSymbol {
            ResolvedSymbol(symbol: symbol_name ?? "", kind: kind ?? "unknown", file: file_path)
        }
    }
    let results: [ResultRow]
}

// MARK: - `entire graph neighbors --format json` response

private struct NeighborsResponse: Decodable {
    struct Endpoint: Decodable {
        let name: String?
        let kind: String?
        let file_path: String?
    }
    struct Edge: Decodable {
        let direction: String   // "in" or "out"
        let relation: String // the graph's own relation type, e.g. "CONSTRUCTS"
        let endpoint: Endpoint

        /// Uses the edge's own relation type: the CALLS family also surfaces CONSTRUCTS edges.
        var node: GraphNode {
            GraphNode(
                symbol: endpoint.name ?? "?",
                kind: endpoint.kind ?? "unknown",
                file: endpoint.file_path ?? "",
                relation: Self.label(relation, direction: direction)
            )
        }

        /// A type outside this table is labelled `"<type>_by"`.
        private static let pastParticiples: [String: String] = [
            "calls": "called",
            "async_calls": "async_called",
            "constructs": "constructed",
            "extends": "extended",
            "implements": "implemented",
            "overrides": "overridden",
            "inherits": "inherited",
        ]

        private static func label(_ relation: String, direction: String) -> String {
            let lower = relation.lowercased()
            guard direction == "in" else { return lower }
            if let participle = pastParticiples[lower] { return "\(participle)_by" }
            return "\(lower)_by"
        }
    }
    struct Match: Decodable {
        let incoming: [Edge]?
        let outgoing: [Edge]?
    }
    let matches: [Match]
}
