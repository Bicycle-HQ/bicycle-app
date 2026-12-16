import Base
import Foundation
import KnowledgeBase
import Runtime

/// Removes what the module map left behind. Steps 1–2 run once per install at launch; steps 3–4 per repository
/// after its first saved full run, so Talk keeps the old notes until the new knowledge base exists. Blocking.
public enum KnowledgeBaseCleanup {
    /// Bump when the cleanup changes, so a later version runs once more.
    public static let version = 1
    public static var markerName: String { ".kb-cleanup-v\(version)" }
    public static let repoMarkerName = ".module-notes-removed"
    static let moduleKind = "module"
    static let snapshotFolder = "repo-map-files"

    public static func markerURL(repos: URL) -> URL { repos.appendingPathComponent(markerName) }

    static func repoMarkerURL(repoID: String, repos: URL) -> URL {
        RepoKnowledgeBase.repoDirectory(repoID: repoID, in: repos).appendingPathComponent(repoMarkerName)
    }

    /// Steps 1 and 2. Returns false when the marker said it had already run.
    @discardableResult
    public static func runOnce(boards: [Board], archivist: Archivist) -> Bool {
        let repos = archivist.reposDirectory
        let files = FileManager.default
        let marker = markerURL(repos: repos)
        guard !files.fileExists(atPath: marker.path) else { return false }

        // 1. Snapshot folders under every base and overlay.
        var snapshots = 0
        let repoNames = (try? files.contentsOfDirectory(atPath: repos.path)) ?? []
        for name in repoNames where !name.hasPrefix(".") {
            let repo = repos.appendingPathComponent(name, isDirectory: true)
            var folders = [repo.appendingPathComponent("base", isDirectory: true)]
            let overlays = repo.appendingPathComponent("overlays", isDirectory: true)
            for worktree in (try? files.contentsOfDirectory(atPath: overlays.path)) ?? [] where !worktree.hasPrefix(".") {
                folders.append(overlays.appendingPathComponent(worktree, isDirectory: true))
            }
            for folder in folders where removeIfPresent(folder.appendingPathComponent(snapshotFolder)) {
                snapshots += 1
            }
        }

        // 2. Each board's module notes: rows, chunks and folder.
        let boardIDs = boards.map(\.id)
        var rows = 0
        if !boardIDs.isEmpty {
            rows = removeModuleRows(boardIDs: boardIDs, archivist: archivist)
        }
        for board in boardIDs {
            let folder = archivist.boardDirectory(boardID: board)
            removeIfPresent(folder.appendingPathComponent(ArchivistLayout.modulesFolder))
            if removeIfPresent(folder.appendingPathComponent(snapshotFolder)) { snapshots += 1 }
            removeIfPresent(folder.appendingPathComponent(KnowledgeBaseScheduler.stateFileName))
        }

        do {
            try files.createDirectory(at: repos, withIntermediateDirectories: true)
            try Data().write(to: marker, options: .atomic)
        } catch {
            archivist.trace("[canvas memory] kb cleanup marker not written: \(error.localizedDescription)")
        }
        archivist.trace("[canvas memory] kb cleanup v\(version): snapshotFolders=\(snapshots) "
                        + "boardModuleRows=\(rows) boards=\(boardIDs.count)")
        return true
    }

    /// Steps 3 and 4. Does nothing once the repository's marker is there.
    static func afterFullRun(repoID: String, boards: [UUID], archivist: Archivist) {
        let repos = archivist.reposDirectory
        let marker = repoMarkerURL(repoID: repoID, repos: repos)
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }

        // 3. The base owner and every overlay owner.
        var owners = [RepoKnowledgeBase.baseOwnerID(repoID: repoID, in: repos)]
        let overlays = RepoKnowledgeBase.repoDirectory(repoID: repoID, in: repos)
            .appendingPathComponent("overlays", isDirectory: true)
        for worktree in (try? FileManager.default.contentsOfDirectory(atPath: overlays.path)) ?? []
            where !worktree.hasPrefix(".") {
            owners.append(RepoKnowledgeBase.overlayOwnerID(repoID: repoID, worktreeID: worktree, in: repos))
        }
        let rows = removeModuleRows(boardIDs: owners, archivist: archivist)
        for owner in owners {
            let folder = archivist.ownerDirectory(ownerID: owner)
            removeIfPresent(folder.appendingPathComponent(ArchivistLayout.modulesFolder))
            removeIfPresent(folder.appendingPathComponent(KnowledgeBaseScheduler.stateFileName))
            removeIfPresent(folder.appendingPathComponent(snapshotFolder))
        }

        // 4. Board-level overviews: they would shadow the base's new overview.
        for board in boards { removeBoardOverview(board, archivist: archivist) }

        do {
            try Data().write(to: marker, options: .atomic)
        } catch {
            archivist.trace("[canvas memory] kb cleanup repo=\(repoID) marker not written: "
                            + error.localizedDescription)
        }
        archivist.trace("[canvas memory] kb cleanup repo=\(repoID) owners=\(owners.count) moduleRows=\(rows) "
                        + "boards=\(boards.count)")
    }

    /// Step 4 for a board that subscribes after its repository was cleaned.
    static func removeBoardOverviewIfCleaned(boardID: UUID, repoID: String, archivist: Archivist) {
        guard FileManager.default.fileExists(atPath: repoMarkerURL(repoID: repoID,
                                                                   repos: archivist.reposDirectory).path) else { return }
        removeBoardOverview(boardID, archivist: archivist)
    }

    /// The base's overview is under the base owner and is not touched.
    private static func removeBoardOverview(_ board: UUID, archivist: Archivist) {
        let ids = ((try? archivist.documents.boardDocuments(boardID: board, kind: .overview)) ?? []).map(\.docID)
        guard !ids.isEmpty else { return }
        archivist.remove(boardID: board, kind: .overview, docIDs: ids)
        archivist.trace("[canvas memory] kb cleanup board=\(board.uuidString) board overview removed")
    }

    private static func removeModuleRows(boardIDs: [UUID], archivist: Archivist) -> Int {
        guard let store = archivist.documents as? any LegacyBoardDocumentStore else { return 0 }
        let removed: [UUID: [String]]
        do {
            removed = try store.removeLegacyBoardDocuments(kind: moduleKind, boardIDs: boardIDs)
        } catch {
            archivist.trace("[canvas memory] kb cleanup could not remove module rows: \(error.localizedDescription)")
            return 0
        }
        for (board, docIDs) in removed {
            archivist.index?.submit(.remove(boardID: board, sourceIDs: docIDs.map { "\(moduleKind):\($0)" }))
        }
        return removed.values.reduce(0) { $0 + $1.count }
    }

    @discardableResult
    private static func removeIfPresent(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }
}
