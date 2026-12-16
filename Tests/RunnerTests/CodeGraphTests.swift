import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Stage
@testable import Work

// `EntireCodeGraph` wraps the `entire graph` CLI so a drill-down into a drawn system diagram comes from the
// local code graph, never from the voice model's memory.

/// A `entire` stand-in that answers `graph search` with `searchJSON` and `graph neighbors` with `callsJSON`
/// (when `--relation CALLS`) or `inheritsJSON` (otherwise), branching on argv the same way `ProcessRunner`
/// hands it to a real `Process` — no shell re-parsing, so no quoting to get wrong.
private func fakeEntire(
    searchJSON: String = #"{"results":[]}"#,
    callsJSON: String = #"{"matches":[]}"#,
    inheritsJSON: String = #"{"matches":[]}"#
) throws -> String {
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("fake-entire-\(UUID()).sh").path
    let script = """
        #!/bin/sh
        if [ "$2" = "search" ]; then
            printf '%s' '\(searchJSON)'
            exit 0
        fi
        if [ "$2" = "neighbors" ]; then
            relation=""
            prev=""
            for arg in "$@"; do
                if [ "$prev" = "--relation" ]; then relation="$arg"; fi
                prev="$arg"
            done
            if [ "$relation" = "CALLS" ]; then
                printf '%s' '\(callsJSON)'
            else
                printf '%s' '\(inheritsJSON)'
            fi
            exit 0
        fi
        exit 9
        """
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
}

/// A fixed-behaviour `entire` stand-in for the failure-mode tests, where `graph search` vs. `graph neighbors`
/// makes no difference to the answer.
private func writeEntireScript(_ body: String) throws -> String {
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("fake-entire-\(UUID()).sh").path
    try "#!/bin/sh\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
}

/// Whether a real `entire` binary is on this machine, at one of `EntireCodeGraph.Options`'s default candidate paths.
private let entireIsOnPATH: Bool =
    EntireCodeGraph.Options().candidateBinaries.contains { FileManager.default.isExecutableFile(atPath: $0) }

extension ProcessGlobalStateTests {

@Suite(.serialized)
struct CodeGraphTests {

    // MARK: - Resolve: exact-match rules

    /// Fixture: `entire graph search --query "CanvasDrawer"` against this repo.
    private static let searchCanvasDrawerJSON = #"""
        {"results":[
          {"symbol_name":"CanvasDrawer","kind":"struct","file_path":"Sources/CanvasCore/Canvas/CanvasDrawer.swift"},
          {"symbol_name":null,"kind":null,"file_path":"Sources/CanvasCore/Canvas/CanvasCoordinatorRegistry.swift"},
          {"symbol_name":"built","kind":"field","file_path":"Sources/CanvasMac/VoiceModel.swift"},
          {"symbol_name":"drawsAndReports","kind":"method","file_path":"Tests/CanvasIslandTests/CanvasDrawerTests.swift"}
        ]}
        """#

    /// Fixture: `entire graph search --query "Options"` against this repo, trimmed to two of the four real
    /// exact-name `Options` structs it returns (`WhyExtractor.swift`, `LookupRunner.swift` — the CLI also has
    /// more, in `BoardNamer.swift` among others) plus one near miss (`parse`, not an exact name match).
    private static let searchOptionsAmbiguousJSON = #"""
        {"results":[
          {"symbol_name":"Options","kind":"struct","file_path":"Sources/CanvasCore/WhyExtractor.swift"},
          {"symbol_name":"parse","kind":"method","file_path":"Sources/VoiceCheck/LiveConfig.swift"},
          {"symbol_name":"Options","kind":"struct","file_path":"Sources/CanvasCore/Lookup/LookupRunner.swift"}
        ]}
        """#

    /// Fixture: near misses only, none named exactly what is being resolved.
    private static let searchNoExactMatchJSON = #"""
        {"results":[
          {"symbol_name":"name","kind":"field","file_path":"Sources/CanvasCore/Board/BoardNamer.swift"},
          {"symbol_name":null,"kind":null,"file_path":"Sources/CanvasCore/Canvas/CanvasDrawer.swift"},
          {"symbol_name":"BoardNamer","kind":"class","file_path":"Sources/CanvasCore/Board/BoardNamer.swift"}
        ]}
        """#

    /// Fixture: the shape a LONG symbol comes back as.
    private static let searchChunkedSymbolJSON = #"""
        {"results":[
          {"symbol_name":"CanvasDrawer","kind":"struct","file_path":"Sources/CanvasCore/Canvas/CanvasDrawer.swift",
           "symbol_id":"gh/o/r:Swift:Sources/CanvasCore/Canvas/CanvasDrawer.swift:struct:CanvasDrawer"},
          {"symbol_name":"CanvasDrawer","kind":"struct","file_path":"Sources/CanvasCore/Canvas/CanvasDrawer.swift",
           "symbol_id":"gh/o/r:Swift:Sources/CanvasCore/Canvas/CanvasDrawer.swift:struct:CanvasDrawer"}
        ]}
        """#

    @Test("one symbol returned as several chunks resolves to .one, not .ambiguous")
    func chunkedSymbolResolvesToOne() async throws {
        let graph = EntireCodeGraph(options: .init(binaryOverride: try fakeEntire(searchJSON: Self.searchChunkedSymbolJSON)))
        let result = await graph.resolve(label: "CanvasDrawer", cwd: "/tmp")
        #expect(result == .success(.one(ResolvedSymbol(
            symbol: "CanvasDrawer", kind: "struct", file: "Sources/CanvasCore/Canvas/CanvasDrawer.swift"))))
    }

    @Test("an exact name among near misses resolves to .one")
    func exactMatchResolvesToOne() async throws {
        let graph = EntireCodeGraph(options: .init(binaryOverride: try fakeEntire(searchJSON: Self.searchCanvasDrawerJSON)))
        let result = await graph.resolve(label: "CanvasDrawer", cwd: "/tmp")
        #expect(result == .success(.one(ResolvedSymbol(
            symbol: "CanvasDrawer", kind: "struct", file: "Sources/CanvasCore/Canvas/CanvasDrawer.swift"))))
    }

    @Test("two exact-name matches of different files resolve to .ambiguous")
    func twoExactMatchesResolveToAmbiguous() async throws {
        let graph = EntireCodeGraph(options: .init(binaryOverride: try fakeEntire(searchJSON: Self.searchOptionsAmbiguousJSON)))
        let result = await graph.resolve(label: "Options", cwd: "/tmp")
        #expect(result == .success(.ambiguous([
            ResolvedSymbol(symbol: "Options", kind: "struct", file: "Sources/CanvasCore/WhyExtractor.swift"),
            ResolvedSymbol(symbol: "Options", kind: "struct", file: "Sources/CanvasCore/Lookup/LookupRunner.swift"),
        ])))
    }

    @Test("zero exact-name matches resolve to .none")
    func noExactMatchResolvesToNone() async throws {
        let graph = EntireCodeGraph(options: .init(binaryOverride: try fakeEntire(searchJSON: Self.searchNoExactMatchJSON)))
        let result = await graph.resolve(label: "TotallyMadeUpSymbolNameZZZ999", cwd: "/tmp")
        #expect(result == .success(.none))
    }

    // MARK: - Neighbors: fixture parsed, relation preserved

    /// Fixture: the CALLS-family query against `CanvasDrawer` in this repo really does return a `CONSTRUCTS`
    /// incoming edge (its only caller, `VoiceModel`, constructs it rather than "calling" a struct) — the
    /// `outgoing` edge is added here to exercise the `out`-direction label too, in the same shape the CLI
    /// uses for one.
    private static let neighborsCallsJSON = #"""
        {"matches":[{
          "symbol":{"id":"x","name":"CanvasDrawer","kind":"struct","file_path":"Sources/CanvasCore/Canvas/CanvasDrawer.swift"},
          "incoming":[{"direction":"in","relation":"CONSTRUCTS","endpoint":{"id":"y","name":"VoiceModel","qualified_name":"VoiceModel","kind":"tool","file_path":"Sources/CanvasMac/VoiceModel.swift"},"confidence":0.68,"resolution":"name_only"}],
          "outgoing":[{"direction":"out","relation":"CALLS","endpoint":{"id":"z","name":"draw","qualified_name":"CanvasDrawer.draw","kind":"method","file_path":"Sources/CanvasCore/Canvas/CanvasDrawer.swift"},"confidence":0.9,"resolution":"exact"}]
        }]}
        """#

    @Test("a fixture neighbors response parses into nodes with the relation preserved")
    func neighborsFixtureParsesNodesWithRelationPreserved() async throws {
        let graph = EntireCodeGraph(options: .init(binaryOverride: try fakeEntire(callsJSON: Self.neighborsCallsJSON)))
        let result = await graph.neighbors(symbol: "CanvasDrawer", cwd: "/tmp")
        guard case let .success(nodes) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        #expect(nodes.count == 2)
        #expect(nodes.contains(GraphNode(
            symbol: "VoiceModel", kind: "tool", file: "Sources/CanvasMac/VoiceModel.swift", relation: "constructed_by")))
        #expect(nodes.contains(GraphNode(
            symbol: "draw", kind: "method", file: "Sources/CanvasCore/Canvas/CanvasDrawer.swift", relation: "calls")))
    }

    // MARK: - Failure modes

    @Test("a binary that is not there declines with .binaryMissing")
    func missingBinaryDeclines() async {
        let graph = EntireCodeGraph(options: .init(binaryOverride: "/nonexistent/entire-graph-fake-\(UUID())"))
        let result = await graph.resolve(label: "CanvasDrawer", cwd: "/tmp")
        #expect(result == .failure(.binaryMissing))
    }

    @Test("a non-zero exit declines with .failed, carrying status and stderr")
    func nonZeroExitDeclines() async throws {
        let script = try writeEntireScript("echo 'boom' 1>&2\nexit 1")
        let graph = EntireCodeGraph(options: .init(binaryOverride: script))
        let result = await graph.resolve(label: "CanvasDrawer", cwd: "/tmp")
        guard case let .failure(.failed(exit, stderr)) = result else {
            Issue.record("expected .failed, got \(result)")
            return
        }
        #expect(exit == 1)
        #expect(stderr.contains("boom"))
    }

    @Test("an idle child declines with .timedOut")
    func idleChildDeclines() async throws {
        let script = try writeEntireScript("sleep 5")
        let graph = EntireCodeGraph(options: .init(binaryOverride: script, idleTimeout: 1, readerGrace: 1))
        let result = await graph.resolve(label: "CanvasDrawer", cwd: "/tmp")
        #expect(result == .failure(.timedOut))
    }

    @Test("output that is not JSON declines with .unparseable")
    func garbageOutputDeclines() async throws {
        let script = try writeEntireScript("printf 'not json at all'\nexit 0")
        let graph = EntireCodeGraph(options: .init(binaryOverride: script))
        let result = await graph.resolve(label: "CanvasDrawer", cwd: "/tmp")
        #expect(result == .failure(.unparseable))
    }

    // MARK: - Cancellation

    /// A barge-in has to be able to stop a graph query, because the query runs inside one `DrawSink.process`
    /// delivery on the spoken path.
    @Test("a token already cancelled declines with .cancelled, and no child is launched")
    func preCancelledTokenDeclines() async throws {
        let script = try writeEntireScript("sleep 5")
        let graph = EntireCodeGraph(options: .init(binaryOverride: script, idleTimeout: 10, readerGrace: 1))
        let token = ProcessRunner.CancelToken()
        token.cancel()
        let started = Date()
        let result = await graph.resolve(label: "CanvasDrawer", cwd: "/tmp", cancellation: token)
        #expect(result == .failure(.cancelled))
        #expect(Date().timeIntervalSince(started) < 2, "it declined without waiting for a child")
    }

    /// The case barge-in actually produces: the child is already running. Cancelled from a non-cooperative
    /// queue on purpose — `ProcessRunner .run` is synchronous and holds the thread it was called on, so a
    /// canceller scheduled onto the same cooperative pool could be waiting behind it.
    @Test("a token cancelled while the child runs kills it and declines with .cancelled")
    func cancelledMidRunDeclines() async throws {
        // `exec`, so the process the runner spawns IS the sleep.
        let script = try writeEntireScript("exec sleep 5")
        let graph = EntireCodeGraph(options: .init(binaryOverride: script, idleTimeout: 10, readerGrace: 1))
        let token = ProcessRunner.CancelToken()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { token.cancel() }
        let started = Date()
        let result = await graph.neighbors(symbol: "CanvasDrawer", cwd: "/tmp", cancellation: token)
        #expect(result == .failure(.cancelled))
        #expect(Date().timeIntervalSince(started) < 4,
                "the child died on the cancel, not at its own five-second sleep")
    }

    // MARK: - Live smoke test

    /// Against the REAL `entire` binary on this machine, resolving a symbol (`CanvasDrawer`) known to exist
    /// in this repo at a fixed location. Parallel-only-flake-safe: it shells out, but through the same
    /// `ProcessRunner` idle-timeout bound every other test here uses (10s default), against `--head` (the
    /// committed-tree cache this worktree built with `entire graph index --repo .`), so it neither hangs nor
    /// races a live parse under contention from sibling suites.
    @Test("live: resolves CanvasDrawer in this repo", .enabled(if: entireIsOnPATH, "entire is not on PATH"))
    func liveResolvesCanvasDrawerInThisRepo() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // RunnerTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repo root
        let graph = EntireCodeGraph()
        let result = await graph.resolve(label: "CanvasDrawer", cwd: repoRoot.path)
        guard case let .success(resolution) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        guard case let .one(symbol) = resolution else {
            Issue.record("expected .one, got \(resolution)")
            return
        }
        #expect(symbol.symbol == "CanvasDrawer")
        #expect(symbol.kind == "struct")
        #expect(symbol.file == "Sources/Stage/Canvas/CanvasDrawer.swift")
    }
}

}
