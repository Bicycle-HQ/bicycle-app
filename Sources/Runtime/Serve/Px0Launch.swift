import Base
import Foundation

public enum Px0Launch {

    /// `-no-open` keeps px0 from opening a browser; `-no-lsp` skips a language server for a read-only view.
    public static func launch(binary: URL, root: String) -> ServeLaunch {
        .argv(executable: binary, arguments: [
            "-port", "{port}", "-no-open", "-no-lsp",
            "-no-agent", "-no-telemetry", "-quiet", root,
        ])
    }

    /// The bundled copy first, then px0's installer folders, Homebrew, then `PATH` via `/usr/bin/env`.
    public static func locateBinary() -> URL? {
        if let bundled = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("px0"),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        var candidates = [
            home.appendingPathComponent(".local/bin/px0"),
            home.appendingPathComponent("bin/px0"),
            URL(fileURLWithPath: "/usr/local/bin/px0"),
            URL(fileURLWithPath: "/opt/homebrew/bin/px0"),
        ]
        for name in ["PX0_INSTALL_DIR", "INSTALL_DIR"] {
            guard let dir = ProcessInfo.processInfo.environment[name], !dir.isEmpty else { continue }
            candidates.insert(URL(fileURLWithPath: dir).appendingPathComponent("px0"), at: 0)
        }
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) {
            return found
        }
        return whichOnPath()
    }

    private static func whichOnPath() -> URL? {
        let which = Process()
        which.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        which.arguments = ["which", "px0"]
        SpawnLog.note(label: "px0-which", binary: "/usr/bin/env", args: ["which", "px0"], directory: nil)
        let pipe = Pipe()
        which.standardOutput = pipe
        which.standardError = FileHandle.nullDevice
        guard (try? which.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        which.waitUntilExit()
        guard which.terminationStatus == 0 else { return nil }
        let path = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }
}
