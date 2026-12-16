import Base
import Foundation

/// Blocking process runner; reads stdout to the end before waiting.
enum Shell {
    struct Output { let status: Int32; let stdout: Data }

    /// Canvas does not bundle git.
    static let git = "/usr/bin/git"

    static func run(_ binary: String, _ arguments: [String], environment: [String: String] = [:]) -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        let args = arguments
        SpawnLog.note(label: "repo-notes", binary: binary, args: args,
                      directory: args.firstIndex(of: "-C").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil })
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return Output(status: -1, stdout: Data()) }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Output(status: process.terminationStatus, stdout: data)
    }
}
