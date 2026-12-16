import Foundation

/// Beside the app's executable, else the debug product of the running checkout; nil when neither is executable.
public enum CanvasGraphBinary {
    public static let name = "CanvasGraph"

    public static func url(fileManager: FileManager = .default) -> URL? {
        let besideExecutable = (Bundle.main.executableURL?.deletingLastPathComponent()
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent())
            .appendingPathComponent(name)
        let cwd = URL(fileURLWithPath: fileManager.currentDirectoryPath)
        let candidates = [besideExecutable,
                          cwd.appendingPathComponent(".build/out/Products/Debug/\(name)"),
                          cwd.appendingPathComponent(".build/debug/\(name)")]
        return candidates.first { fileManager.isExecutableFile(atPath: $0.path) }
    }
}
