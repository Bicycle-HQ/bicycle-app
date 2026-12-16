import Base
import Foundation
import Runtime
import TelemetryKit

public struct KnowledgeBaseSummary: Sendable, Equatable, Identifiable {
    public var id: String { repoID }
    public let repoID: String
    public let name: String
    public let producer: RepoRecord.Producer?
    /// The newest `run.end` or `refresh.deferred`.
    public let latestRun: KnowledgeBaseRecord?
    public let trigger: String?
    public let talkOpen: Bool

    public init(repoID: String, name: String, producer: RepoRecord.Producer?, latestRun: KnowledgeBaseRecord?,
                trigger: String?, talkOpen: Bool) {
        self.repoID = repoID
        self.name = name
        self.producer = producer
        self.latestRun = latestRun
        self.trigger = trigger
        self.talkOpen = talkOpen
    }

    /// e.g. "Indexed · 7 documents · 12 min ago · HEAD moved". nil before any run.
    public func statusLine(now: Date) -> String? {
        guard let run = latestRun else { return nil }
        if run.event == "refresh.deferred" {
            switch run.reason {
            case "no.cleanWorktree": return "Waiting: no clean checkout of main"
            case "no.baseCommit": return "Waiting: the default branch has no commit"
            case "baseSnapshot.failed": return "Waiting: could not copy the default branch"
            case "agent.unavailable": return "Waiting: \(Self.agentName(producer?.harness)) unavailable"
            case "debounce": return talkOpen ? "Waiting: Talk is open" : "Waiting: indexed recently"
            case "head.unsettled", "git.operation": return "Waiting: git is busy"
            case "run.out": return "Waiting: plan limit reached"
            default: return "Waiting: \(run.reason ?? "deferred")"
            }
        }
        let written = run.totals?.written ?? 0
        let failed = (run.totals?.failed ?? 0) > 0
        var parts = [failed ? "Last run did not save"
                         : "Indexed · \(written) document\(written == 1 ? "" : "s")",
                     Self.ago(run.ts, now: now)]
        if let trigger { parts.append(Self.triggerLabel(trigger)) }
        return parts.joined(separator: " · ")
    }

    static func agentName(_ harness: String?) -> String {
        switch harness {
        case "codex": "Codex"
        case "claude", nil: "Claude"
        case "opencode": "OpenCode"
        case let other?: other.prefix(1).uppercased() + other.dropFirst()
        }
    }

    static func triggerLabel(_ trigger: String) -> String {
        switch trigger {
        case "head.moved": return "HEAD moved"
        case "board.created": return "Board created"
        case "board.opened": return "Board opened"
        case "base.refreshed": return "Base refreshed"
        case "rebuild": return "Rebuild"
        case "rewrite": return "Rewrite project overview"
        case "agent.ready": return "Agent ready"
        case "migration": return "Migration"
        default:
            let words = trigger.replacingOccurrences(of: ".", with: " ")
            return words.prefix(1).uppercased() + words.dropFirst()
        }
    }

    static func ago(_ date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        switch seconds {
        case ..<60: return "just now"
        case ..<3_600: return "\(seconds / 60) min ago"
        case ..<86_400: return "\(seconds / 3_600) h ago"
        default: return "\(seconds / 86_400) d ago"
        }
    }
}

extension SessionManager {
    public func knowledgeBases() -> [KnowledgeBaseSummary] {
        guard let kbScheduler else { return [] }
        let repos = kbScheduler.repos
        let log = kbScheduler.knowledgeBaseLog
        let names = (try? FileManager.default.contentsOfDirectory(atPath: repos.path)) ?? []
        return names.compactMap { repoID -> KnowledgeBaseSummary? in
            guard let record = RepoKnowledgeBase.readRecord(repoID: repoID, in: repos) else { return nil }
            let latest = log.latestRun(repoID: repoID)
            let trigger = latest.flatMap { run in
                run.event == "run.end" ? log.record(repoID: repoID, runID: run.runID, event: "run.start")?.trigger : nil
            }
            return KnowledgeBaseSummary(repoID: repoID, name: Self.mainFolderName(record, repoID: repoID),
                                        producer: record.producer, latestRun: latest, trigger: trigger,
                                        talkOpen: isTalkOpen(repoID: repoID))
        }.sorted { ($0.name.lowercased(), $0.repoID) < ($1.name.lowercased(), $1.repoID) }
    }

    /// Writes `repo.json` and logs `model.changed`; nothing is re-indexed.
    public func setKnowledgeBaseModel(repoID: String, producer: RepoRecord.Producer) {
        guard let kbScheduler,
              var record = RepoKnowledgeBase.readRecord(repoID: repoID, in: kbScheduler.repos),
              record.producer != producer else { return }
        let old = record.producer
        record.producer = producer
        do {
            try RepoKnowledgeBase.writeRecord(record, repoID: repoID, in: kbScheduler.repos)
        } catch {
            append(.failure, "Knowledge base", "Could not save the model: \(error.localizedDescription)")
            return
        }
        func model(_ p: RepoRecord.Producer?) -> KnowledgeBaseModel? {
            p.map { KnowledgeBaseModel(harness: $0.harness, model: $0.model, effort: $0.effort, route: $0.route) }
        }
        kbScheduler.knowledgeBaseLog
            .run(repoID: repoID, boardID: RepoKnowledgeBase.baseOwnerID(repoID: repoID, in: kbScheduler.repos))
            .write(.modelChanged(old: model(old), new: model(producer), changedBy: "settings"))
        Trace.line("knowledge base model changed repo=\(repoID) model=\(producer.model ?? "default")")
    }

    nonisolated static func mainFolderName(_ record: RepoRecord, repoID: String) -> String {
        let key = URL(fileURLWithPath: record.repoKey)
        if key.lastPathComponent == ".git" { return key.deletingLastPathComponent().lastPathComponent }
        if let folder = record.foldersSeen.first { return URL(fileURLWithPath: folder).lastPathComponent }
        return key.lastPathComponent.isEmpty ? repoID : key.lastPathComponent
    }
}
