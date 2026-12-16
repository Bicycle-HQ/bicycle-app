import Base
import Runtime
import KnowledgeBase
import Foundation

/// Writes a new board's detailed L1 with a read-only agent run over its folder; `SessionManager` holds Talk until it ends.
/// Saved only while L1's disk is unchanged since the start, so a newer L1 is never overwritten; a cache-only write does not block it.
public struct BoardMemoryWriter: Sendable {
    public static let timeout: TimeInterval = 1_200
    public static let producedBy = "board memory written at creation"
    /// Saved at once with no agent run, so Talk opens straight away.
    public static let emptyFolderL1 = "This folder is empty; there is nothing to describe yet."
    /// Opening the board checks for this and starts the full build once files appear.
    public static let emptyFolderProducedBy = "board memory for an empty folder"
    static let emptyWalkDepth = 3
    static let emptyWalkEntries = 200

    /// Every doubt reports not empty (unreadable, non-local volume, walk limit, packages), so the full build runs.
    /// Git is asked only after the walk finds nothing, so a repo with only hidden tracked files is not empty.
    public static func folderIsEmpty(_ repoPath: String) -> Bool {
        let root = URL(fileURLWithPath: repoPath, isDirectory: true).resolvingSymlinksInPath()
        if (try? root.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false { return false }
        guard (try? FileManager.default.contentsOfDirectory(atPath: root.path)) != nil,
              let walker = FileManager.default.enumerator(
                  at: root, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
                  options: [.skipsHiddenFiles, .skipsPackageDescendants]
              ) else { return false }
        var seen = 0
        for case let url as URL in walker {
            seen += 1
            if seen > emptyWalkEntries { return false }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            if values?.isDirectory != true || values?.isPackage == true { return false }
            if walker.level >= emptyWalkDepth { return false }
        }
        if let tracked = ProjectDocuments.gitListing(root: root, untrackedDocs: false), !tracked.isEmpty {
            return false
        }
        return true
    }

    public enum Outcome: Sendable, Equatable {
        case written(characters: Int, version: Int)
        case failed(String)
        /// A cache-only write meanwhile does not count.
        case newerExists
    }

    let store: any WorkingMemoryStore
    let runner: ArchivistRunning

    public init(store: any WorkingMemoryStore, runner: @escaping ArchivistRunning) {
        self.store = store
        self.runner = runner
    }

    public static let schemaJSON: String = {
        let schema: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": ["markdown"],
            "properties": [
                "markdown": [
                    "type": "string",
                    "description": "The board's whole knowledge base (L1), in Markdown, every claim citing its evidence.",
                ],
            ],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }()

    /// Blocking: call off the main actor.
    public func write(boardID: UUID, repoPath: String, plan: ArchivistPlan?) -> Outcome {
        guard let plan else { return .failed("the knowledge base model's route has no agent that can read the folder") }
        guard !repoPath.trimmingCharacters(in: .whitespaces).isEmpty else { return .failed("the board has no folder") }

        let start: WorkingMemory?
        do {
            start = try store.readMemoryRecord(boardID: boardID)
        } catch {
            return .failed(error.localizedDescription)
        }
        let prompt = MemoryManagerPrompt.boardCreation + "\n\n" + Self.inputs(repoPath: repoPath)
        let request = ArchivistRunRequest(harness: plan.harness, model: plan.model, cwd: repoPath, prompt: prompt,
                                          schema: Self.schemaJSON, timeout: Self.timeout, effort: plan.effort)
        let answer: String
        switch runner(request) {
        case let .success(text): answer = text
        case let .failure(error): return .failed(error.localizedDescription)
        }
        let markdown: String
        switch ArchivistOverviewOutput.parse(answer) {
        case let .success(text): markdown = text.trimmingCharacters(in: .whitespacesAndNewlines)
        case let .failure(error): return .failed(error.localizedDescription)
        }
        return save(markdown, boardID: boardID, repoPath: repoPath, start: start)
    }

    private func save(_ markdown: String, boardID: UUID, repoPath: String, start: WorkingMemory?) -> Outcome {
        guard !markdown.isEmpty else { return .failed("the answer was empty") }
        // Only a changed disk is a newer L1; a cache-only write is not.
        let (saved, version) = checkedSave(boardID: boardID, repoPath: repoPath, markdown: markdown,
                                           producedBy: Self.producedBy, expectedVersion: start?.version ?? 0) {
            ($0?.disk ?? "") == (start?.disk ?? "")
        }
        switch saved {
        case .written: return .written(characters: markdown.count, version: version ?? 0)
        case .changed: return .newerExists
        case let .failed(reason): return .failed(reason)
        }
    }

    public enum CheckedSave: Sendable, Equatable {
        case written
        case changed
        case failed(String)
    }

    /// A cache-only write moves the version but is not a change: the save retries at the new version.
    public func saveIfUnchanged(boardID: UUID, repoPath: String, markdown: String, producedBy: String,
                                expectedVersion: Int, expectedDisk: String) -> CheckedSave {
        checkedSave(boardID: boardID, repoPath: repoPath, markdown: markdown, producedBy: producedBy,
                    expectedVersion: expectedVersion) { ($0?.disk ?? "") == expectedDisk }.0
    }

    /// Keeps the cache, offsets and recorded jobs. On a stale version, retries if `unchanged` still holds.
    private func checkedSave(boardID: UUID, repoPath: String, markdown: String, producedBy: String,
                             expectedVersion: Int,
                             unchanged: (WorkingMemory?) -> Bool) -> (CheckedSave, Int?) {
        var version = expectedVersion
        for _ in 0..<5 {
            do {
                let saved = try store.update(boardID: boardID, expectedVersion: version) { next in
                    if next.repoPath == nil { next.repoPath = repoPath }
                    next.disk = markdown
                    next.producedByJob = producedBy
                    next.rebuildTranscriptionKeywords()
                }
                return (.written, saved.version)
            } catch WorkingMemoryStoreError.staleVersion {
                let current: WorkingMemory?
                do {
                    current = try store.readMemoryRecord(boardID: boardID)
                } catch {
                    return (.failed(error.localizedDescription), nil)
                }
                guard unchanged(current) else { return (.changed, nil) }
                version = current?.version ?? 0
            } catch {
                return (.failed(error.localizedDescription), nil)
            }
        }
        return (.failed("another writer kept saving the knowledge base"), nil)
    }

    /// Commit history is left to background agents.
    static func inputs(repoPath: String) -> String {
        var sections: [(String, String)] = []
        // `commitLimit: 1` keeps `read` from throwing on a repo with no README; the commit is not rendered.
        if let context = try? RepoContextReader.read(repoPath: repoPath, commitLimit: 1) {
            sections.append(("PROJECT (README and folders)", MemoryManagerInputs.projectText(context, history: false)))
        }
        sections.append(("PROJECT FOLDER", repoPath))
        return sections.map { "# \($0.0)\n\($0.1)" }.joined(separator: "\n\n")
    }

    public static func writtenLine(boardID: UUID, characters: Int, version: Int, seconds: Double) -> String {
        "working memory board memory written board=\(boardID.uuidString) v=\(version) disk=\(characters) chars "
            + "took=\(String(format: "%.1f", seconds))s"
    }

    public static func skippedLine(boardID: UUID) -> String {
        "working memory board memory write skipped: a newer L1 exists board=\(boardID.uuidString)"
    }

    public static func failedLine(boardID: UUID, reason: String) -> String {
        "working memory board memory failed board=\(boardID.uuidString) reason=\(reason)"
    }
}

extension ArchivistPlan {
    /// The same agent as the knowledge base's run. The custom endpoint has no CLI to read the folder, so it changes nothing here.
    public static func boardMemory(settings: VoiceTuningSettings, board: Board) -> ArchivistPlan? {
        guard let plan = KnowledgeBasePlan.resolve(settings: settings, board: board) else { return nil }
        return ArchivistPlan(harness: plan.harness, model: plan.model,
                             repoPath: board.cwd.isEmpty ? nil : board.cwd, effort: plan.effort)
    }
}
