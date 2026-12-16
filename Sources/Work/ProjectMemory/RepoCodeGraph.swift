import Foundation
import TelemetryKit

/// `hashes`: repo-relative path → SHA-256 hex. Throws `CancellationError` once `shouldContinue` is false.
/// `Work` does not link SQLite; the app passes `CodeGraphKit`'s update.
public typealias RepoCodeGraphUpdate = @Sendable (_ root: URL, _ hashes: [String: String], _ database: URL,
                                                  _ shouldContinue: @escaping @Sendable () -> Bool) throws
    -> KnowledgeBaseGraphStats

extension KnowledgeBaseScheduler {
    public static let graphFileName = "graph.sqlite"

    func graphURL(boardID: UUID) -> URL {
        archivist.ownerDirectory(ownerID: boardID).appendingPathComponent(Self.graphFileName)
    }

    /// A failure is logged and the run goes on without a graph. Returns false only when the run was cancelled.
    func updateCodeGraph(boardID: UUID, root: URL, hashes: [String: String], generation: Int,
                         log: RunLog) async -> Bool {
        guard let codeGraph else { return true }
        let database = graphURL(boardID: boardID)
        let started = Date()
        let outcome: Result<KnowledgeBaseGraphStats, any Error> = await offPool { [self] in
            Result {
                try codeGraph(root, hashes, database, { [self] in self.generation(boardID) == generation })
            }
        }
        let durationMs = Int(Date().timeIntervalSince(started) * 1_000)
        guard self.generation(boardID) == generation else { return false }
        switch outcome {
        case let .success(stats):
            log.run.write(.graphBuilt(stats: stats, durationMs: durationMs))
            let unresolved = stats.references == 0 ? 0
                : Double(stats.ambiguous + stats.external) * 100 / Double(stats.references)
            trace("[canvas memory] code graph board=\(boardID.uuidString) files=\(stats.files) parsed=\(stats.parsed) "
                  + "removed=\(stats.removed) symbols=\(stats.symbols) references=\(stats.references) "
                  + "symbolEdges=\(stats.symbolEdges) fileEdges=\(stats.fileEdges) "
                  + "unresolved=\(String(format: "%.1f", unresolved))% took=\(durationMs)ms")
        case let .failure(error):
            let reason = error is CancellationError ? "cancelled" : String(describing: error)
            log.run.write(.graphFailed(reason: String(reason.prefix(300)), durationMs: durationMs))
            trace("[canvas memory] code graph board=\(boardID.uuidString) failed after \(durationMs)ms: \(reason)")
        }
        return true
    }
}
