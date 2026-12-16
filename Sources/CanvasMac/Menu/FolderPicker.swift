import AppKit

/// The one folder chooser: New Board, New Project Folder and the File menu
/// all ask for a folder the same way.
@MainActor
enum FolderPicker {
    static func choose(startingAt start: String? = nil, title: String? = nil, prompt: String? = nil) -> String? {
        let panel = NSOpenPanel()
        if let title { panel.title = title }
        if let prompt { panel.prompt = prompt }
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let start, !start.isEmpty { panel.directoryURL = URL(fileURLWithPath: start) }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}
