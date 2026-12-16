import Foundation
import RuntimeCore

/// Filesystem names only: never reads project contents or follows symlinks.
public enum ProjectDirectoryLayout {
    public static func read(root: String, maximumEntries: Int = 120, maximumCharacters: Int = 6000) -> BoardContext.Fact? {
        let rootURL = URL(fileURLWithPath: root).standardizedFileURL
        // The default workspace holds leftovers from earlier boards; listing them made the voice treat them as this board's project.
        if rootURL.resolvingSymlinksInPath().path
            == SupportDirectories.defaultWorkspaceDirectory.standardizedFileURL.resolvingSymlinksInPath().path {
            return BoardContext.Fact(title: "Project directory layout",
                                     text: "This board has no project. Its folder is Bicycle's default workspace;"
                                         + " any files there are left over from other boards and are not this board's"
                                         + " work. Answer from what you know, and say a look-up is on its way when one is.",
                                     source: rootURL.path)
        }
        let manager = FileManager.default
        guard let attributes = try? manager.attributesOfItem(atPath: rootURL.path),
              attributes[.type] as? FileAttributeType == .typeDirectory else { return nil }
        let omitted: Set<String> = ["node_modules", "vendor", "Models", "DerivedData", "build", "dist", "coverage", "__pycache__"]
        let heading = "Project root: \(rootURL.path)\nLive directory layout (bounded listing; file names only, not evidence that a server is running):\n"
        let omittedLine = "\nAdditional entries omitted."
        let pathBudget = max(0, maximumCharacters - heading.count - omittedLine.count)
        var pathCharacters = 0
        var paths: [String] = []
        var bounded = false
        func visit(_ directory: URL, relative: String, depth: Int, limit: Int, characterLimit: Int) {
            guard paths.count < limit else { bounded = true; return }
            guard let children = try? manager.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) else { return }
            let entries = children.compactMap { child -> (URL, Bool)? in
                guard !omitted.contains(child.lastPathComponent),
                      let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isSymbolicLink != true else { return nil }
                return (child, values.isDirectory == true)
            }.sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 }
                return lhs.0.lastPathComponent < rhs.0.lastPathComponent
            }
            for (child, isDirectory) in entries {
                guard paths.count < limit else { bounded = true; break }
                let name = relative + child.lastPathComponent
                let path = name + (isDirectory ? "/" : "")
                let lineCharacters = path.count + 3 // Bullet prefix and newline.
                guard pathCharacters + lineCharacters <= characterLimit else { bounded = true; continue }
                paths.append(path)
                pathCharacters += lineCharacters
                if isDirectory && depth < 3 {
                    // Share both budgets at every depth so a large sibling cannot hide another project.
                    let remainingDirectories = entries.filter { $0.1 && $0.0.lastPathComponent >= child.lastPathComponent }.count
                    let siblings = max(1, remainingDirectories)
                    let branchLimit = min(limit, paths.count + max(0, (limit - paths.count) / siblings))
                    let branchCharacters = min(characterLimit, pathCharacters + max(0, (characterLimit - pathCharacters) / siblings))
                    visit(child, relative: name + "/", depth: depth + 1, limit: branchLimit, characterLimit: branchCharacters)
                }
                else if isDirectory { bounded = true }
            }
        }
        visit(rootURL, relative: "", depth: 0, limit: max(0, maximumEntries), characterLimit: pathBudget)
        let text = heading + paths.map { "- " + $0 }.joined(separator: "\n")
            + (bounded ? omittedLine : "")
        return BoardContext.Fact(title: "Project directory layout", text: text, source: rootURL.path)
    }
}
