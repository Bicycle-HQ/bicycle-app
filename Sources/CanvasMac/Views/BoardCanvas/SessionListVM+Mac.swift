import Foundation
import Base
import Work
import AssemblyCore

// A linked worktree's board is listed under its main checkout (`BoardFolders.sidebarFolder`).
extension SessionListVM.Source {
    init(board: Board, status: BoardRunSummary = .idle) {
        let cwd = board.cwd.trimmingCharacters(in: .whitespaces)
        self.init(id: board.id, title: board.name, folder: cwd.isEmpty ? "" : BoardFolders.sidebarFolder(board.cwd),
                  createdAt: board.createdAt, updatedAt: board.lastActivity, archivedAt: board.archivedAt,
                  status: status)
    }

    static func macDateLabel(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day())
    }
}
