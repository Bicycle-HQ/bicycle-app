import SwiftUI

/// The File menu: New Board, Open Folder, Open Recent, Resume Session, and
/// the open board's Duplicate, Share Link and Archive.
struct BoardCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Board") { model.createNewBoard(source: "menu_new_board") }
                .keyboardShortcut("n", modifiers: .command)
            Button("New Board in Folder…") { model.newBoardInChosenFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Open Folder…") { model.openChosenFolder() }
                .keyboardShortcut("o", modifiers: .command)
            Menu("Open Recent") {
                let recent = model.recentFolders()
                ForEach(recent, id: \.self) { path in
                    Button(Self.label(for: path)) { model.openFolder(path, source: "menu_open_recent") }
                }
                if recent.isEmpty { Button("No Recent Folders") {}.disabled(true) }
            }
            Divider()
            Button("Resume Session…") { model.isShowingMenuResume = true }
                .keyboardShortcut("n", modifiers: [.command, .option])
            Button("Duplicate Board") {
                if let board = model.selectedBoard { model.duplicateBoard(board) }
            }
            .disabled(model.selectedBoard == nil)
            Button("Share Link…") {
                if let board = model.selectedBoard { model.shareLink(board) }
            }
            .disabled(!(model.selectedBoard.map(model.canShareLink) ?? false))
            Button("Archive Board") {
                if let board = model.selectedBoard { model.setBoardArchived(true, board) }
            }
            .disabled(model.selectedBoard == nil)
        }
    }

    /// "geui — ~/Documents/teste", so two folders with one name stay apart.
    private static func label(for path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let parent = (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        return "\(url.lastPathComponent) — \(parent)"
    }
}
