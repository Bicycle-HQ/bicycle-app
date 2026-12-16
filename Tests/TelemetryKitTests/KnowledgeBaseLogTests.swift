import Foundation
import Testing
@testable import TelemetryKit

// The knowledge base indexing log: always written, one line per event, rotated at 5 MB, never deleted.
@Suite("KnowledgeBaseLog")
struct KnowledgeBaseLogTests {
    static let board = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    static func lines(_ directory: URL) -> [[String: Any]] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        return names.flatMap { name -> [[String: Any]] in
            let data = FileManager.default.contents(atPath: directory.appendingPathComponent(name).path) ?? Data()
            return data.split(separator: 0x0A).compactMap {
                try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
            }
        }
    }

    @Test("writes with Debug mode off: the log has no Debug switch and lands under logs/knowledge-base")
    func writesWithDebugOff() throws {
        let temp = TempDir()
        defer { temp.remove() }
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let log = KnowledgeBaseLog(root: temp.url, now: clock.closure)
        log.run(repoID: "repo-1", boardID: Self.board).write(.refreshDeferred(reason: "debounce"))
        let directory = temp.url.appendingPathComponent("logs/knowledge-base")
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(names == ["repo-1-\(KnowledgeBaseLog.day(clock.now)).jsonl"])
        let mode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
    }

    @Test("rotates at 5 MB into .1, .2 and keeps every file")
    func rotatesAt5MBAndKeepsOldFiles() throws {
        let temp = TempDir()
        defer { temp.remove() }
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let log = KnowledgeBaseLog(root: temp.url, now: clock.closure)
        let run = log.run(repoID: "r", boardID: Self.board)
        let reason = String(repeating: "x", count: 100_000)
        for _ in 0..<130 { run.write(.refreshDeferred(reason: reason)) }
        let day = KnowledgeBaseLog.day(clock.now)
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: log.directory.path))
        #expect(names == ["r-\(day).jsonl", "r-\(day).1.jsonl", "r-\(day).2.jsonl"])
        for name in names {
            let size = try FileManager.default.attributesOfItem(
                atPath: log.directory.appendingPathComponent(name).path)[.size] as? Int ?? 0
            #expect(size <= KnowledgeBaseLog.defaultMaxFileBytes)
        }
        #expect(Self.lines(log.directory).count == 130)
    }

    @Test("one line per event, each with repoID, worktreeID, boardID, runID, timestamp and event name")
    func oneLinePerEventWithIDs() throws {
        let temp = TempDir()
        defer { temp.remove() }
        let log = KnowledgeBaseLog(root: temp.url)
        let runID = UUID()
        let run = log.run(repoID: "repo", worktreeID: "wt", boardID: Self.board, runID: runID)
        let producer = KnowledgeBaseProducer(harness: "claude", model: "m", effort: "low", route: "cli",
                                             promptVersion: "0123456789ab")
        run.write(.runStart(trigger: "board.opened", scope: "full", mode: "full", producer: producer))
        run.write(.agentRunEnd(KnowledgeBaseAgentRun(scope: "full", mode: "full", harness: "claude", outcome: "saved",
                                                     turns: 12, durationMs: 34, tokens: ["output": 7], costUSD: nil,
                                                     subsystems: 3, flows: 2, bytes: 100, repaired: false)))
        run.write(.runEnd(totals: KnowledgeBaseTotals(written: 6)))
        let lines = Self.lines(log.directory)
        #expect(lines.map { $0["event"] as? String } == ["run.start", "agent.run.end", "run.end"])
        for line in lines {
            #expect(line["repoID"] as? String == "repo")
            #expect(line["worktreeID"] as? String == "wt")
            #expect(line["boardID"] as? String == Self.board.uuidString)
            #expect(line["runID"] as? String == runID.uuidString)
            #expect(line["ts"] is String)
        }
        let agentRun = lines[1]["agentRun"] as? [String: Any]
        #expect(agentRun?["outcome"] as? String == "saved")
        #expect((agentRun?["tokens"] as? [String: Any])?["output"] as? Int == 7)
        #expect(lines[0]["trigger"] as? String == "board.opened")
        #expect(lines[0]["scope"] as? String == "full")
        #expect(lines[0]["mode"] as? String == "full")
        do {
            let logged = lines[0]["producer"] as? [String: Any]
            #expect(logged?["harness"] as? String == "claude")
            #expect(logged?["model"] as? String == "m")
            #expect(logged?["effort"] as? String == "low")
            #expect(logged?["route"] as? String == "cli")
            #expect(logged?["promptVersion"] as? String == "0123456789ab")
        }
    }

    @Test("latestRun reads the newest run.end or refresh.deferred across days and rotations")
    func latestRunReadsNewestEnd() {
        let temp = TempDir()
        defer { temp.remove() }
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let log = KnowledgeBaseLog(root: temp.url, now: clock.closure)
        #expect(log.latestRun(repoID: "repo") == nil)
        let first = log.run(repoID: "repo", boardID: Self.board)
        first.write(.runEnd(totals: KnowledgeBaseTotals(written: 1)))
        clock.advance(86_400)
        let second = log.run(repoID: "repo", boardID: Self.board)
        second.write(.runEnd(totals: KnowledgeBaseTotals(written: 3)))
        clock.advance(60)
        second.write(.graphFailed(reason: "later", durationMs: 1))
        log.run(repoID: "other", boardID: Self.board).write(.refreshDeferred(reason: "debounce"))
        let latest = log.latestRun(repoID: "repo")
        #expect(latest?.event == "run.end")
        #expect(latest?.runID == second.runID.uuidString)
        #expect(latest?.totals?.written == 3)
        clock.advance(60)
        log.run(repoID: "repo", boardID: Self.board).write(.refreshDeferred(reason: "head.unsettled"))
        #expect(log.latestRun(repoID: "repo")?.reason == "head.unsettled")
    }

    @Test("model.changed records the repo, the old and new model, and who changed it")
    func modelChangedLogged() throws {
        let temp = TempDir()
        defer { temp.remove() }
        let log = KnowledgeBaseLog(root: temp.url)
        let old = KnowledgeBaseModel(harness: "claude", model: "opus", effort: nil, route: nil)
        let new = KnowledgeBaseModel(harness: "codex", model: "sol", effort: "high", route: nil)
        log.run(repoID: "repo", boardID: Self.board)
            .write(.modelChanged(old: old, new: new, changedBy: "settings"))
        let names = try FileManager.default.contentsOfDirectory(atPath: log.directory.path)
        let data = try #require(FileManager.default.contents(atPath: log.directory.appendingPathComponent(names[0]).path))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["event"] as? String == "model.changed")
        #expect(json["repoID"] as? String == "repo")
        #expect(json["changedBy"] as? String == "settings")
        #expect((json["oldProducer"] as? [String: Any])?["model"] as? String == "opus")
        #expect((json["newProducer"] as? [String: Any])?["harness"] as? String == "codex")
        #expect((json["newProducer"] as? [String: Any])?["effort"] as? String == "high")
        #expect(log.latestRun(repoID: "repo") == nil, "a model change is not a run")
    }
}
