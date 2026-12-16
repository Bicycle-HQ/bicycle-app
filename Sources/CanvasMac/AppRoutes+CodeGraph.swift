import CodeGraphKit
import CodeGraphQuery
import Foundation
import TelemetryKit
import Work

extension AppRoutes {
    /// Parses at most two files at once.
    nonisolated static let codeGraphUpdate: RepoCodeGraphUpdate = { root, hashes, database, shouldContinue in
        let stats = try CodeGraph.update(root: root, hashes: hashes, database: database, parallelism: 2,
                                         shouldContinue: shouldContinue)
        return KnowledgeBaseGraphStats(files: stats.files, parsed: stats.parsedFiles, removed: stats.removedFiles,
                                       symbols: stats.symbols, references: stats.references,
                                       resolved: stats.resolved, ambiguous: stats.ambiguous,
                                       external: stats.external, symbolEdges: stats.symbolEdges,
                                       fileEdges: stats.fileEdges, languages: stats.languages)
    }

    nonisolated static let buildTargets: KnowledgeBaseBuildTargets = { root, paths in
        RepoBuildTargets.detect(root: root, paths: paths)
    }

    nonisolated static let graphNeighbours: KnowledgeBaseNeighbours = { database, paths, limit in
        CodeGraphNeighbours.neighbours(databasePath: database.path, paths: paths, limit: limit)
    }

    /// Once at launch, before any knowledge base or code index work; KnowledgeBase does not link the parser itself.
    nonisolated static func installCodeSymbolsParser() {
        CodeSymbolsParser.install()
    }
}
