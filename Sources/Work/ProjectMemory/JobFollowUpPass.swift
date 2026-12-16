import Base
import Runtime
import KnowledgeBase
import Foundation

/// A fact writer that reports its own failures, so a caller does not log them twice.
public protocol MemoryManagerReporting {
    func runsManager(for job: BackgroundJobResult) -> Bool
}

extension WorkingMemoryPass: MemoryManagerReporting {}

/// Runs after every finished job (dispatch Stop, typed turn, answered lookup), never from a voice turn.
/// Follow-ups are submitted after the writer and never delay or fail it; draining waits for the writer only.
public final class JobFollowUpPass: FactStoreDraining, MemoryManagerReporting, @unchecked Sendable {
    public let base: any FactStoreWriting
    public let index: BoardRetrievalIndex?
    public let archivist: Archivist?

    public let kbScheduler: KnowledgeBaseScheduler?
    let migrationGate: KnowledgeBaseMigrationGate?

    public init(base: any FactStoreWriting, index: BoardRetrievalIndex?, archivist: Archivist? = nil,
                kbScheduler: KnowledgeBaseScheduler? = nil, migrationGate: KnowledgeBaseMigrationGate? = nil) {
        self.kbScheduler = kbScheduler
        self.migrationGate = migrationGate
        self.base = base
        self.index = index
        self.archivist = archivist
    }

    public func recordDispatched(sessionID: String, repoPath: String?, turnID: String, digest: Digest,
                                 at: Date) -> FactStorePass.PassResult {
        base.recordDispatched(sessionID: sessionID, repoPath: repoPath, turnID: turnID, digest: digest, at: at)
    }

    public func recordTyped(sessionID: String, repoPath: String?, turnID: String, message: String,
                            at: Date) -> FactStorePass.PassResult {
        base.recordTyped(sessionID: sessionID, repoPath: repoPath, turnID: turnID, message: message, at: at)
    }

    public func recordJobFinished(_ job: BackgroundJobResult,
                                  completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
        base.recordJobFinished(job, completion: completion)
        guard let boardID = job.boardID else { return }
        if let repoPath = job.repoPath, !repoPath.isEmpty {
            index?.scanDocuments(boardID: boardID, repoPath: repoPath)
            if let kbScheduler {
                let refresh: @Sendable () -> Void = { kbScheduler.refresh(boardID: boardID, repoPath: repoPath) }
                if let migrationGate { migrationGate.after(refresh) } else { refresh() }
            }
        }
        archivist?.submit(job)
    }

    public func runsManager(for job: BackgroundJobResult) -> Bool {
        (base as? any MemoryManagerReporting)?.runsManager(for: job) ?? false
    }

    public func drain(timeout: TimeInterval) -> Bool {
        (base as? any FactStoreDraining)?.drain(timeout: timeout) ?? true
    }
}
