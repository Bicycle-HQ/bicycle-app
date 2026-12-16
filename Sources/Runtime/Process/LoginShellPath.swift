import Base
import Foundation

/// A Finder-launched app never reads `~/.zshrc`, so this reads PATH from the login shell once.
public enum LoginShellPath {
    /// Always searched after the login PATH: a fresh install's rc change is invisible to an earlier PATH read.
    public static var fixedDirectories: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
                home + "/.local/bin", home + "/.opencode/bin"]
    }

    static let beginMarker = "__CANVAS_PATH_BEGIN__"
    static let endMarker = "__CANVAS_PATH_END__"
    static let probeTimeout: TimeInterval = 10

    public static var directories: [String] { cache.value() }

    public static var pathValue: String { directories.joined(separator: ":") }

    public static func find(_ name: String) -> String? {
        directories.lazy.map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func warm() {
        DispatchQueue.global(qos: .utility).async { _ = directories }
    }

    /// Only text between the markers is read, since rc files may print banners.
    static func parse(_ output: String) -> [String]? {
        guard let begin = output.range(of: beginMarker),
              let end = output.range(of: endMarker, range: begin.upperBound..<output.endIndex)
        else { return nil }
        return output[begin.upperBound..<end.lowerBound]
            .split(separator: ":")
            .map(String.init)
            .filter { $0.hasPrefix("/") }
    }

    static func merged(_ login: [String]?) -> [String] {
        var seen = Set<String>()
        return ((login ?? []) + fixedDirectories).filter { seen.insert($0).inserted }
    }

    static func probe() -> String? {
        let environment = ProcessInfo.processInfo.environment
        // The user record first: an app launched from Finder may have no `SHELL`.
        let recorded = getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) }
        let shell = [recorded, environment["SHELL"]].compactMap { $0 }.first { !$0.isEmpty } ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-i", "-c", "printf '\(beginMarker)%s\(endMarker)' \"$PATH\""]
        process.environment = environment
        SpawnLog.note(label: "login-shell-path", binary: shell, args: ["-l", "-i"], directory: nil)
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        // Read while it runs, so a chatty rc file cannot fill the pipe and stall it.
        let collected = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var data = Data()
        DispatchQueue.global(qos: .utility).async {
            data = output.fileHandleForReading.readDataToEndOfFile()
            collected.signal()
        }
        guard finished.wait(timeout: .now() + probeTimeout) == .success else {
            process.terminate()
            kill(process.processIdentifier, SIGKILL)
            return nil
        }
        // A background job started by an rc file can keep the pipe open; do not wait on it.
        guard collected.wait(timeout: .now() + 1) == .success else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static let cache = Cache()

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String]?

        func value() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            if let stored { return stored }
            let computed = LoginShellPath.merged(LoginShellPath.probe().flatMap(LoginShellPath.parse))
            stored = computed
            return computed
        }
    }
}
