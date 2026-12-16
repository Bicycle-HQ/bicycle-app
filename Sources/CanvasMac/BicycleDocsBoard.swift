import Base
import CoreGraphics
import Foundation
import KnowledgeBase
import Runtime
import Stage
import Work

/// Seeded once per install; a deleted board is not made again.
/// The voice reads the page through working memory, not the knowledge base, which needs the RAG switch (off by default).
@MainActor
enum BicycleDocsBoard {

    static let boardName = "Bicycle docs"
    /// No trailing slash: "/docs/" is a 404 on the site.
    static let docsURL = "https://usebicycle.app/docs"
    /// Boards seeded before the fix carry this; their tab moves to `docsURL` on next open.
    static let oldDocsURL = "https://usebicycle.app/docs/"
    static let boardKey = "bicycleDocsBoardID"
    static let tabIslandID = "browser-bicycle-docs"
    static let tabSize = BoardSize(width: 1200, height: 860)
    static let memoryEntryID = "bicycle-docs-page"
    /// Working memory is capped at 30,000 characters per turn; this leaves room for other entries.
    static let pageCharacterLimit = 20_000

    static var boardID: UUID? {
        guard let raw = try? AppSettings.shared.value(.app, boardKey) else { return nil }
        return UUID(uuidString: raw)
    }

    static func seedIfNeeded(_ app: AppModel) {
        guard (try? AppSettings.shared.value(.app, boardKey)) == nil else { return }
        let folder = SupportDirectories.defaultWorkspaceDirectory
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            Trace.line("bicycle docs board not made: workspace not made: \(error.localizedDescription)")
            return
        }
        let template = Board.headless(name: boardName, cwd: folder.path, agent: AppSettings.baseHarness)
        let board = app.createBoard(name: template.name, cwd: template.cwd, target: template.target,
                                    source: "bicycle_docs", selects: false)
        do {
            try AppSettings.shared.set(.app, boardKey, board.id.uuidString)
        } catch {
            Trace.line("bicycle docs board id not saved: \(error.localizedDescription)")
        }
        Trace.line("bicycle docs board made board=\(board.id.uuidString.prefix(8)) agent=\(AppSettings.baseHarness.rawValue)")
    }

    static func canvasOpened(_ app: AppModel, boardID: UUID) {
        guard boardID == Self.boardID,
              let coordinator = app.canvasRegistry.coordinator(for: boardID)
        else { return }
        if let existing = coordinator.document[tabIslandID] {
            guard existing.island?.preview?.url.absoluteString == oldDocsURL else { return }
            do {
                _ = try coordinator.registerPreview(url: docsURL, title: boardName, viewport: .desktop,
                                                    trust: .browser, islandID: tabIslandID, author: .user)
                Trace.line("bicycle docs tab repaired board=\(boardID.uuidString.prefix(8))")
            } catch {
                Trace.line("bicycle docs tab not repaired: \(error)")
            }
            return
        }
        do {
            try coordinator.revealPreview(url: docsURL, title: boardName, viewport: .desktop, trust: .browser,
                                          islandID: tabIslandID, author: .user, size: tabSize)
        } catch {
            Trace.line("bicycle docs tab not placed: \(error)")
            return
        }
        Trace.line("bicycle docs tab placed board=\(boardID.uuidString.prefix(8))")
        Task { @MainActor in
            for _ in 0..<40 {
                let size = coordinator.canvas.viewportSize
                if size.width > 0, size.height > 0 { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            _ = coordinator.canvas.fit(tabIslandID)
        }
    }

    /// Replaces the last entry. Pages off the docs, and error pages, are left out.
    static func pageLoaded(_ app: AppModel, page: LoadedPreviewPage, boardID: UUID) {
        guard boardID == Self.boardID, isDocsPage(page.url),
              page.status.map({ $0 < 400 }) ?? true,
              let writer = app.workingMemoryCacheWriter
        else { return }
        let body = page.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        let clipped = body.count > pageCharacterLimit
            ? String(body.prefix(pageCharacterLimit)) + " … [rest of the page not included]"
            : body
        let title = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = "The Bicycle docs page open on this board"
            + (title.isEmpty ? "" : ", \"\(title)\"") + " (\(page.url.absoluteString)). "
            + "Answer questions about Bicycle from it.\n\n" + clipped
        writer.upsert(boardID: boardID, id: memoryEntryID, text: text, source: "Bicycle docs tab", kind: .note)
        Trace.line("bicycle docs page kept board=\(boardID.uuidString.prefix(8)) url=\(page.url.absoluteString) "
                   + "chars=\(body.count) kept=\(clipped.count)")
    }

    static func isDocsPage(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), ["usebicycle.app", "www.usebicycle.app", "bysicle.com", "www.bysicle.com"].contains(host) else {
            return false
        }
        return url.path == "/docs" || url.path.hasPrefix("/docs/")
    }
}
