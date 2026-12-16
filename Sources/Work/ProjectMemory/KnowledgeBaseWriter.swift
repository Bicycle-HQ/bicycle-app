import Foundation
import KnowledgeBase
import Runtime

/// Order, so a failure leaves no half state: stage files, write rows in one transaction, rename files into
/// place, make the index equal the rows, then replace the L1. The rows are the source of truth.
public struct KnowledgeBaseWriter: Sendable {
    public struct Result: Sendable, Equatable {
        public let ownerID: UUID
        public let ownerDirectory: URL
        public var written: [String]
        public var removed: [String]
        /// "written", "kept", "changed" (another writer saved first) or "failed: <reason>".
        public var l1: String
        public var citations: [String: [String]]
        /// Rows saved but the file did not move into place; the next save repairs it.
        public var fileErrors: [String]
    }

    public enum Failure: Error, LocalizedError, Equatable {
        case staging(String)
        case rows(String)

        public var errorDescription: String? {
            switch self {
            case let .staging(detail): "knowledge base files could not be written: \(detail)"
            case let .rows(detail): "knowledge base rows could not be saved: \(detail)"
            }
        }
    }

    let archivist: Archivist
    let clock: @Sendable () -> Date

    public init(archivist: Archivist, clock: @escaping @Sendable () -> Date = Date.init) {
        self.archivist = archivist
        self.clock = clock
    }

    static let kinds: [BoardDocumentKind] = [.overview, .subsystem, .flow]

    public func owner(repoID: String) -> (id: UUID, directory: URL) {
        let id = RepoKnowledgeBase.baseOwnerID(repoID: repoID, in: archivist.reposDirectory)
        return (id, RepoKnowledgeBase.baseDirectory(repoID: repoID, in: archivist.reposDirectory))
    }

    public func current(repoID: String) throws -> (overview: String, documents: [String: String]) {
        let ownerID = owner(repoID: repoID).id
        var overview = ""
        var documents: [String: String] = [:]
        for document in try archivist.documents.boardDocuments(boardID: ownerID, kind: nil) {
            switch document.kind {
            case .overview where document.docID == Archivist.overviewDocID: overview = document.markdown
            case .subsystem, .flow: documents[Self.key(document)] = document.markdown
            default: break
            }
        }
        return (overview, documents)
    }

    /// The overlay holds only the documents the answer returns; unchanged overview sections come from
    /// `baseOverview`. An overlay never writes the L1.
    public struct OverlayTarget: Sendable {
        public let ownerID: UUID
        public let ownerDirectory: URL
        public let baseOverview: String?

        public init(ownerID: UUID, ownerDirectory: URL, baseOverview: String?) {
            self.ownerID = ownerID
            self.ownerDirectory = ownerDirectory
            self.baseOverview = baseOverview
        }
    }

    @discardableResult
    public func write(_ answer: KnowledgeBaseAnswer, mode: KnowledgeBaseRunMode, repoID: String,
                      overlay: OverlayTarget? = nil) throws -> Result {
        let (ownerID, ownerDirectory) = overlay.map { ($0.ownerID, $0.ownerDirectory) } ?? owner(repoID: repoID)
        let now = clock()
        let existing: [BoardDocument]
        do {
            existing = try archivist.documents.boardDocuments(boardID: ownerID, kind: nil)
                .filter { Self.kinds.contains($0.kind) }
        } catch {
            throw Failure.rows(error.localizedDescription)
        }
        func current(_ kind: BoardDocumentKind, _ docID: String) -> BoardDocument? {
            existing.first { $0.kind == kind && $0.docID == docID }
        }

        var upserts: [BoardDocument] = []
        let currentOverview = current(.overview, Archivist.overviewDocID)
        if let overlay {
            // The overlay's overview exists only while the answer changes a section.
            if !answer.overview.isUnchanged {
                upserts.append(BoardDocument(boardID: ownerID, docID: Archivist.overviewDocID, kind: .overview,
                                             title: "Project overview",
                                             markdown: answer.overview.fileText(keeping: overlay.baseOverview),
                                             jobID: nil, createdAt: currentOverview?.createdAt ?? now,
                                             updatedAt: now))
            }
        } else if mode != .patch || !answer.overview.isUnchanged || currentOverview == nil {
            let text = answer.overview.fileText(keeping: mode == .patch ? currentOverview?.markdown : nil)
            upserts.append(BoardDocument(boardID: ownerID, docID: Archivist.overviewDocID, kind: .overview,
                                         title: "Project overview", markdown: text, jobID: nil,
                                         createdAt: currentOverview?.createdAt ?? now, updatedAt: now))
        }
        for (kind, documents) in [(BoardDocumentKind.subsystem, answer.subsystems), (.flow, answer.flows)] {
            for document in documents {
                let slug = KnowledgeBaseAnswer.normalizeSlug(document.slug)
                guard !slug.isEmpty else { continue }
                let title = document.title.trimmingCharacters(in: .whitespacesAndNewlines)
                upserts.append(BoardDocument(boardID: ownerID, docID: slug, kind: kind,
                                             title: title.isEmpty ? slug : title, markdown: document.fileText,
                                             jobID: nil, createdAt: current(kind, slug)?.createdAt ?? now,
                                             updatedAt: now))
            }
        }
        // A full or document run replaces every subsystem and flow; a patch removes the slugs it names.
        var removals: [BoardDocumentKind: [String]] = [:]
        for kind in [BoardDocumentKind.subsystem, .flow] {
            let kept = Set(upserts.filter { $0.kind == kind }.map(\.docID))
            let held = existing.filter { $0.kind == kind }.map(\.docID)
            let named: [String]
            if mode == .patch, overlay == nil {
                let slugs = (kind == .subsystem ? answer.removed.subsystems : answer.removed.flows)
                    .map(KnowledgeBaseAnswer.normalizeSlug)
                named = held.filter { slugs.contains($0) && !kept.contains($0) }
            } else {
                named = held.filter { !kept.contains($0) }
            }
            if !named.isEmpty { removals[kind] = named }
        }
        if overlay != nil, currentOverview != nil, !upserts.contains(where: { $0.kind == .overview }) {
            removals[.overview] = [Archivist.overviewDocID]
        }

        // 1. Stage every file.
        let staging = ownerDirectory.appendingPathComponent(".kb-staging-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        var staged: [(from: URL, to: URL)] = []
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            for (index, document) in upserts.enumerated() {
                guard let target = archivist.fileURL(for: document) else { continue }
                let file = staging.appendingPathComponent("\(index).md")
                try Data(document.markdown.utf8).write(to: file, options: .atomic)
                staged.append((file, target))
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw Failure.staging(error.localizedDescription)
        }

        // 2. The rows, in one transaction.
        do {
            try archivist.documents.applyBoardDocuments(boardID: ownerID, upserting: upserts, removing: removals)
        } catch {
            try? fm.removeItem(at: staging)
            throw Failure.rows(error.localizedDescription)
        }

        // 3. Files into place, removed files out.
        var result = Result(ownerID: ownerID, ownerDirectory: ownerDirectory, written: [], removed: [], l1: "kept",
                            citations: [:], fileErrors: [])
        for (from, to) in staged {
            do {
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: to.path) {
                    _ = try fm.replaceItemAt(to, withItemAt: from)
                } else {
                    try fm.moveItem(at: from, to: to)
                }
                result.written.append(Self.relative(to, in: ownerDirectory))
            } catch {
                result.fileErrors.append("\(Self.relative(to, in: ownerDirectory)): \(error.localizedDescription)")
            }
        }
        try? fm.removeItem(at: staging)
        for document in existing where removals[document.kind]?.contains(document.docID) == true {
            guard let file = archivist.fileURL(for: document) else { continue }
            try? fm.removeItem(at: file)
            result.removed.append(Self.relative(file, in: ownerDirectory))
        }

        // 4. The index follows the rows.
        let saved = (try? archivist.documents.boardDocuments(boardID: ownerID, kind: nil)) ?? []
        if let index = archivist.index {
            for kind in Self.kinds {
                let sources = saved.filter { $0.kind == kind }.compactMap { document in
                    archivist.fileURL(for: document).map { document.retrievalSource(file: $0) }
                }
                index.submit(.replaceKind(boardID: ownerID, kind: kind.sourceKind, sources: sources))
            }
        }

        // 5. The L1, never from an overlay: the summary is the repository's.
        if overlay == nil, let l1 = answer.l1?.trimmingCharacters(in: .whitespacesAndNewlines), !l1.isEmpty {
            result.l1 = Self.saveL1(l1, ownerDirectory: ownerDirectory)
        }

        for document in saved where Self.kinds.contains(document.kind) {
            result.citations[Self.key(document)] = Self.citedPaths(in: document.markdown)
        }
        archivist.trace("[canvas memory] knowledge base saved repo=\(repoID) mode=\(mode.rawValue) "
                        + (overlay == nil ? "" : "overlay=\(ownerID.uuidString) ")
                        + "written=\(result.written.count) removed=\(result.removed.count) l1=\(result.l1)"
                        + (result.fileErrors.isEmpty ? "" : " fileErrors=\(result.fileErrors.count)"))
        return result
    }

    /// Retries once when another writer saved between the read and the save.
    static func saveL1(_ markdown: String, ownerDirectory: URL) -> String {
        for _ in 0..<2 {
            let current = RepoSummary.read(ownerDirectory: ownerDirectory)
            switch RepoSummary.save(ownerDirectory: ownerDirectory, markdown: markdown,
                                    expectedVersion: current?.version ?? 0, expectedText: current?.text ?? "") {
            case .written: return "written"
            case .changed: continue
            case let .failed(reason): return "failed: \(reason)"
            }
        }
        return "changed"
    }

    /// "overview", "subsystems/<slug>" or "flows/<slug>".
    static func key(_ document: BoardDocument) -> String {
        switch document.kind {
        case .subsystem: "\(ArchivistLayout.subsystemsFolder)/\(document.docID)"
        case .flow: "\(ArchivistLayout.flowsFolder)/\(document.docID)"
        default: "overview"
        }
    }

    /// A path has a `/` or a `.` in it, so `12:30` is not a citation.
    public static func citedPaths(in markdown: String) -> [String] {
        guard let regex = citation else { return [] }
        var paths = Set<String>()
        let range = NSRange(markdown.startIndex..., in: markdown)
        for match in regex.matches(in: markdown, range: range) {
            guard let found = Range(match.range(at: 1), in: markdown) else { continue }
            var path = String(markdown[found])
            while path.hasPrefix("./") { path.removeFirst(2) }
            guard path.contains("/") || path.contains("."),
                  path.rangeOfCharacter(from: .letters) != nil else { continue }
            paths.insert(path)
        }
        return paths.sorted()
    }

    private static let citation = try? NSRegularExpression(
        pattern: #"(?<![\w/.-])((?:\./)?[\w][\w./@+-]*):\d+(?:[-–]\d+)?"#)

    private static func relative(_ url: URL, in directory: URL) -> String {
        let base = directory.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        return path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : path
    }
}
