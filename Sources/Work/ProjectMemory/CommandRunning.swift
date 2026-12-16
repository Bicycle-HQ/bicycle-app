import Base
import Foundation
import Runtime
import Synchronization

/// Stops after `idleTimeout` of silence or once output passes `cap` characters.
public protocol CommandRunning: Sendable {
    /// `nil` when the tool is missing, fails or times out; a run cut at `cap` ends in `…`.
    func run(_ tool: String, _ args: [String], in folder: String, idleTimeout: TimeInterval, cap: Int) -> String?
}

public struct LiveCommandRunner: CommandRunning {
    public init() {}

    static let bins = ["/usr/bin", "/opt/homebrew/bin", "/usr/local/bin", "/bin"]

    public static func locate(_ tool: String) -> String? {
        if tool.hasPrefix("/") { return FileManager.default.isExecutableFile(atPath: tool) ? tool : nil }
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return (bins + path + [home + "/.local/bin", home + "/go/bin", home + "/.cargo/bin"])
            .map { $0 + "/" + tool }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public func run(_ tool: String, _ args: [String], in folder: String, idleTimeout: TimeInterval, cap: Int) -> String? {
        guard let binary = Self.locate(tool) else { return nil }
        let stop = ProcessRunner.CancelToken()
        let lines = Mutex<(text: String, full: Bool)>(("", false))
        let output = try? ProcessRunner.run(
            binary: binary, args: args, idleTimeout: idleTimeout, readerGrace: 1, label: ProcessRunner.lookupLabel,
            currentDirectory: URL(fileURLWithPath: folder, isDirectory: true), cancellation: stop,
            onStdoutLine: { line in
                let full = lines.withLock { held -> Bool in
                    guard !held.full else { return true }
                    held.text += line + "\n"
                    if held.text.count >= cap { held.full = true }
                    return held.full
                }
                if full { stop.cancel() }
            })
        let read = lines.withLock { $0 }
        if read.full { return String(read.text.prefix(cap)) + "…" }
        guard let output, output.status == 0 else { return nil }
        return read.text.trimmingCharacters(in: .newlines)
    }
}
