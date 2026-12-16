import Base
import Runtime
import KnowledgeBase
import TelemetryKit
import Foundation

/// `SessionManager` builds the pass so `onIssue` uses its weak relay and the fallback can see the board; the app supplies settings, credentials and the registry.
public struct WorkingMemoryWiring: Sendable {
    public var config: @Sendable () -> WorkingMemoryConfig
    /// `nil` board means it was deleted.
    public var route: @Sendable (Board?) async -> MemoryRoute?
    /// `nil` board means it was deleted.
    public var resolveFallback: @Sendable (Board?) async -> ModelFallbackRoute?
    /// `nil` leaves the section out.
    public var ledger: (any ConversationLedger)?
    public var boardItems: @Sendable (UUID) -> String
    /// `nil` is the default `FactStore()`, shared with `FactStorePass`.
    public var store: FactStore?
    public var project: @Sendable (String) -> String
    public var transcriptPath: @Sendable (String, String) -> String?
    public var transport: any ModelCalling
    /// With one, every finished job rescans the project's documents into it.
    public var boardRetrieval: BoardRetrievalIndex?
    /// `nil` leaves the archivist out.
    public var boardDocuments: (any BoardDocumentStore)?
    public var archivistRunner: ArchivistRunning
    /// `nil` is `~/.canvas-mac/boards`.
    public var archivistDirectory: URL?
    /// `nil` writes nothing: the board starts with no L1 of its own.
    public var boardMemoryPlan: @Sendable (Board?) -> ArchivistPlan?
    public var boardMemoryRunner: ArchivistRunning
    /// `nil` makes no check.
    public var jevEndpoint: @Sendable () -> JevEndpoint?
    /// nil is `SupportDirectories.reposDirectory`.
    public var reposDirectory: URL?
    /// nil is the app's.
    public var knowledgeBaseLog: KnowledgeBaseLog?

    /// A wiring with a redirected archive never reaches `~/.canvas-mac/repos`.
    public var resolvedReposDirectory: URL {
        if let reposDirectory { return reposDirectory }
        if let archivistDirectory { return Self.sibling(archivistDirectory, "repos") }
        return SupportDirectories.reposDirectory
    }

    public var resolvedKnowledgeBaseLog: KnowledgeBaseLog {
        if let knowledgeBaseLog { return knowledgeBaseLog }
        if let archivistDirectory { return KnowledgeBaseLog(root: Self.sibling(archivistDirectory, "support")) }
        return KnowledgeBaseLog()
    }

    private static func sibling(_ directory: URL, _ suffix: String) -> URL {
        directory.deletingLastPathComponent()
            .appendingPathComponent(directory.lastPathComponent + "-" + suffix, isDirectory: true)
    }
    public var knowledgeBaseAgentAvailable: @Sendable (HarnessID) async -> Bool
    public var knowledgeBaseRunInterval: TimeInterval
    /// nil leaves it out.
    public var codeGraph: RepoCodeGraphUpdate?
    public var knowledgeBasePlan: @Sendable (Board?) -> KnowledgeBasePlan?
    /// nil gives the top folder only.
    public var buildTargets: KnowledgeBaseBuildTargets?
    public var neighbours: KnowledgeBaseNeighbours?

    public init(
        config: @escaping @Sendable () -> WorkingMemoryConfig,
        route: @escaping @Sendable (Board?) async -> MemoryRoute?,
        resolveFallback: @escaping @Sendable (Board?) async -> ModelFallbackRoute? = { _ in nil },
        ledger: (any ConversationLedger)? = nil,
        boardItems: @escaping @Sendable (UUID) -> String = { _ in "" },
        store: FactStore? = nil,
        project: @escaping @Sendable (String) -> String = WorkingMemoryPass.readProject,
        transcriptPath: @escaping @Sendable (String, String) -> String? = {
            DispatchActivityMonitor.transcriptPath(sessionID: $0, cwd: $1)
        },
        transport: any ModelCalling = HTTPModelClient(traceComponent: "working-memory.http"),
        boardRetrieval: BoardRetrievalIndex? = nil,
        boardDocuments: (any BoardDocumentStore)? = nil,
        archivistRunner: @escaping ArchivistRunning = ArchivistAgentCLI.run,
        archivistDirectory: URL? = nil,
        boardMemoryPlan: @escaping @Sendable (Board?) -> ArchivistPlan? = { _ in nil },
        boardMemoryRunner: @escaping ArchivistRunning = ArchivistAgentCLI.run,
        jevEndpoint: @escaping @Sendable () -> JevEndpoint? = { nil },
        reposDirectory: URL? = nil,
        knowledgeBaseLog: KnowledgeBaseLog? = nil,
        knowledgeBaseAgentAvailable: @escaping @Sendable (HarnessID) async -> Bool = { _ in true },
        knowledgeBaseRunInterval: TimeInterval = KnowledgeBaseScheduler.defaultBaseRunInterval,
        codeGraph: RepoCodeGraphUpdate? = nil,
        knowledgeBasePlan: @escaping @Sendable (Board?) -> KnowledgeBasePlan? = { _ in nil },
        buildTargets: KnowledgeBaseBuildTargets? = nil,
        neighbours: KnowledgeBaseNeighbours? = nil
    ) {
        self.neighbours = neighbours
        self.codeGraph = codeGraph
        self.knowledgeBasePlan = knowledgeBasePlan
        self.buildTargets = buildTargets
        self.reposDirectory = reposDirectory
        self.knowledgeBaseLog = knowledgeBaseLog
        self.knowledgeBaseAgentAvailable = knowledgeBaseAgentAvailable
        self.knowledgeBaseRunInterval = knowledgeBaseRunInterval
        self.config = config
        self.route = route
        self.resolveFallback = resolveFallback
        self.ledger = ledger
        self.boardItems = boardItems
        self.store = store
        self.project = project
        self.transcriptPath = transcriptPath
        self.transport = transport
        self.boardRetrieval = boardRetrieval
        self.boardDocuments = boardDocuments
        self.archivistRunner = archivistRunner
        self.archivistDirectory = archivistDirectory
        self.boardMemoryPlan = boardMemoryPlan
        self.boardMemoryRunner = boardMemoryRunner
        self.jevEndpoint = jevEndpoint
    }
}

extension WorkingMemoryConfig {
    /// The model is resolved per board; the RAG switch comes from the retrieval rows.
    public init(settings: VoiceTuningSettings, retrievalEnabled: Bool = false) {
        self.init(effort: settings.workingMemoryEffort, retrievalEnabled: retrievalEnabled,
                  knowledgeBaseEffort: settings.knowledgeBaseEffort)
    }
}
