import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import TelemetryKit
@testable import Work

// A knowledge base run logs how long each step before the code graph took,
// so a slow setup names its step in the app log. Real git and a real scan;
// the agent is a stub that fails, so no agent CLI runs.

/// Keeps the `kb ` trace lines a run writes.
private final class KBLines: Tracer, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [String] = []
    var isEnabled: Bool { true }
    func write(_ line: String) {
        guard line.contains("] kb ") else { return }
        lock.lock(); kept.append(line.trimmingCharacters(in: .whitespacesAndNewlines)); lock.unlock()
    }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return kept }
}

/// A `BoardDocumentStore` in memory.
private final class Rows: BoardDocumentStore, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [String: BoardDocument] = [:]
    func upsertBoardDocument(_ document: BoardDocument) throws {
        lock.lock(); defer { lock.unlock() }
        rows["\(document.boardID)|\(document.kind.rawValue)|\(document.docID)"] = document
    }
    func boardDocuments(boardID: UUID, kind: BoardDocumentKind?) throws -> [BoardDocument] {
        lock.lock(); defer { lock.unlock() }
        return rows.values.filter { $0.boardID == boardID && (kind == nil || $0.kind == kind) }
    }
    func removeBoardDocuments(boardID: UUID, kind: BoardDocumentKind, docIDs: [String]) throws {
        lock.lock(); defer { lock.unlock() }
        for docID in docIDs { rows["\(boardID)|\(kind.rawValue)|\(docID)"] = nil }
    }
}

@Suite("Knowledge base pre-graph step timings", .serialized)
struct KnowledgeBasePreGraphTimingTests {
    private static func dir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("kb-timing-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func git(_ args: [String], in root: URL) -> Int32 {
        Shell.run("/usr/bin/git", ["-C", root.path, "-c", "user.name=Test", "-c", "user.email=test@example.com",
                                   "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + args,
                  environment: ["GIT_LFS_SKIP_SMUDGE": "1"]).status
    }

    /// Every git file an hour old, so no run waits for git to settle.
    private static func settle(_ root: URL) {
        let old = Date().addingTimeInterval(-3_600)
        let files = FileManager.default
        guard let walk = files.enumerator(at: root.appendingPathComponent(".git"), includingPropertiesForKeys: nil)
        else { return }
        for case let url as URL in walk { try? files.setAttributes([.modificationDate: old], ofItemAtPath: url.path) }
        try? files.setAttributes([.modificationDate: old], ofItemAtPath: root.appendingPathComponent(".git").path)
    }

    /// Three modules of four Swift files and a README, committed on `main`.
    private static func repo() throws -> URL {
        let root = try dir("repo")
        for folder in ["A", "B", "C"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder),
                                                    withIntermediateDirectories: true)
            for file in ["a", "b", "c", "d"] {
                try "struct \(folder)\(file.uppercased()) {}\n"
                    .write(to: root.appendingPathComponent("\(folder)/\(file).swift"), atomically: true, encoding: .utf8)
            }
        }
        try "# Repo\n".write(to: root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        #expect(git(["init", "-q", "-b", "main"], in: root) == 0)
        #expect(git(["add", "-A"], in: root) == 0)
        #expect(git(["commit", "-q", "-m", "fixture"], in: root) == 0)
        settle(root)
        return root
    }

    /// A scheduler whose agent is a stub that fails: the run goes through
    /// every step before the code graph and stops at the agent.
    private static func scheduler(scratch: URL) -> KnowledgeBaseScheduler {
        let archivistPlan = ArchivistPlan(harness: .claude, model: "kb", repoPath: nil)
        let archivist = Archivist(enabled: { true }, plan: { _ in archivistPlan }, documents: Rows(), index: nil,
                                  runner: { _ in .success("{}") },
                                  directory: scratch.appendingPathComponent("boards", isDirectory: true),
                                  reposDirectory: scratch.appendingPathComponent("repos", isDirectory: true))
        return KnowledgeBaseScheduler(
            plan: { _ in archivistPlan }, archivist: archivist,
            knowledgeBaseLog: KnowledgeBaseLog(root: scratch.appendingPathComponent("kb-log")),
            knowledgeBasePlan: { _ in KnowledgeBasePlan(harness: .claude, model: "kb", effort: nil) },
            kbRunner: { request in
                KnowledgeBaseRunResult(outcome: .failed("stub agent"),
                                       stats: KnowledgeBaseRunStats(harness: request.harness.rawValue,
                                                                    mode: request.mode.rawValue),
                                       answerText: nil, soft: [], prompt: "")
            },
            runGate: KnowledgeBaseRunGate())
    }

    private static func run(_ root: URL, scratch: URL, timeout: TimeInterval) async -> (drained: Bool, lines: [String]) {
        let lines = KBLines()
        let attachment = Trace.add(lines)
        defer { Trace.remove(attachment) }
        let map = scheduler(scratch: scratch)
        map.build(boardID: UUID(), repoPath: root.path)
        let drained = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: map.drain(timeout: timeout)) }
        }
        return (drained, lines.lines)
    }

    @Test("a base run logs how long each step before the code graph took")
    func runLogsPreGraphSteps() async throws {
        let root = try Self.repo()
        let scratch = try Self.dir("scratch")
        defer { [root, scratch].forEach { try? FileManager.default.removeItem(at: $0) } }
        let (drained, seen) = await Self.run(root, scratch: scratch, timeout: 30)
        #expect(drained)
        for step in ["kb run begin", "kb step base_target", "kb step plan", "kb step agent_check", "kb step scan",
                     "kb step state_load", "kb step line_counts", "kb step record", "kb step gate_wait",
                     "kb pre-graph"] {
            #expect(seen.contains { $0.contains(step) }, "missing \(step) in \(seen)")
        }
        let scan = try #require(seen.first { $0.contains("kb step scan") })
        #expect(scan.contains("code=12"), "\(scan)")
        #expect(scan.contains("documents=1"), "\(scan)")
        for field in ["list_ms=", "hash_ms=", "lines_ms=", "digest_ms="] { #expect(scan.contains(field), "\(scan)") }
    }

    /// Hand-run timing on a real repository: KB_TIMING_REPO names a git
    /// checkout, which is cloned (sharing its objects) into scratch and run.
    @Test("timing: a base run on KB_TIMING_REPO",
          .enabled(if: ProcessInfo.processInfo.environment["KB_TIMING_REPO"] != nil))
    func timingOnRealRepo() async throws {
        let source = try #require(ProcessInfo.processInfo.environment["KB_TIMING_REPO"])
        let scratch = try Self.dir("scratch")
        let root = scratch.appendingPathComponent("repo", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let clone = Shell.run("/usr/bin/git", ["clone", "-q", "--shared", source, root.path],
                              environment: ["GIT_LFS_SKIP_SMUDGE": "1"])
        try #require(clone.status == 0, "git clone failed")
        Self.settle(root)
        let started = Date()
        let (drained, seen) = await Self.run(root, scratch: scratch, timeout: 1_800)
        print("KB-TIMING drained=\(drained) wall_s=\(Int(Date().timeIntervalSince(started)))")
        for line in seen { print("KB-TIMING \(line)") }
        #expect(drained)
    }
}
