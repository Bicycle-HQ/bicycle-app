import Foundation

extension AppModel {
    /// Open Folder: the board already in that folder if there is one (the
    /// most recently active), else a new board there.
    func openFolder(_ path: String, source: String = "menu_open_folder") {
        let standard = URL(fileURLWithPath: path).standardizedFileURL.path
        if let existing = boards
            .filter({ URL(fileURLWithPath: $0.cwd).standardizedFileURL.path == standard })
            .max(by: { $0.lastActivity < $1.lastActivity }) {
            if existing.isArchived { setBoardArchived(false, existing) }
            selectedSessionID = existing.id.uuidString
            return
        }
        createBoard(inFolder: standard, source: source)
    }

    func openChosenFolder() {
        guard let path = FolderPicker.choose(startingAt: lastFolder(), title: "Open Folder", prompt: "Open")
        else { return }
        openFolder(path)
    }

    func newBoardInChosenFolder() {
        guard let path = FolderPicker.choose(startingAt: lastFolder(), title: "New Board in Folder",
                                             prompt: "Create Board")
        else { return }
        createBoard(inFolder: path, source: "menu_new_board_in_folder")
    }

    /// Open Recent: the ten most recently active boards' folders that still exist.
    func recentFolders(limit: Int = 10) -> [String] {
        var seen = Set<String>()
        return boards.sorted { $0.lastActivity > $1.lastActivity }
            .map(\.cwd)
            .filter { !$0.isEmpty && seen.insert($0).inserted && FileManager.default.fileExists(atPath: $0) }
            .prefix(limit).map { $0 }
    }
}
