import Base
import Runtime
import KnowledgeBase
import Foundation

extension Archivist {
    public static let overviewFileName = ArchivistLayout.overviewFileName
    public static let overviewDocID = "project-overview"

    func saveOverview(_ markdown: String, boardID: UUID, jobID: String?, createdAt: Date, now: Date) {
        save(BoardDocument(boardID: boardID, docID: Self.overviewDocID, kind: .overview, title: "Project overview",
                           markdown: markdown, jobID: jobID, createdAt: createdAt, updatedAt: now))
    }
}

extension ArchivistMarkdown {
    /// Headed "Project overview" unless it already has a title.
    public static func overview(_ markdown: String) -> String {
        let body = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        return (body.hasPrefix("# ") ? body : "# Project overview\n\n\(body)") + "\n"
    }
}
