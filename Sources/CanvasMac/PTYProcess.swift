import Runtime
import Darwin
import Foundation

/// `claude setup-token` (Ink) prints nothing without a tty, so it runs under a pty. Holds no judgement: decisions live in `SetupTokenFlow` and `ConnectClaudeModel`.
@MainActor
final class PTYProcess {

    enum Failure: LocalizedError {
        case noPTY(String)
        case binaryNotFound([String])
        case spawnFailed(Int32)

        var errorDescription: String? {
            switch self {
            case let .noPTY(detail):
                return "Bicycle could not open a terminal for the command (\(detail))."
            case let .binaryNotFound(paths):
                return "Could not find the `claude` binary. Looked in \(paths.joined(separator: ", "))."
            case let .spawnFailed(code):
                return "Bicycle could not start the command (error \(code))."
            }
        }
    }

    private var master: Int32 = -1
    private var pid: pid_t = -1
    private var readSource: DispatchSourceRead?
    private var exitSource: DispatchSourceProcess?

    private(set) var isRunning = false

    /// No line buffering: the CLI redraws mid-line, so waiting for a newline would hold the paste prompt back.
    func launch(
        executable: String,
        arguments: [String],
        environment: [String: String],
        onOutput: @escaping @MainActor (String) -> Void,
        onExit: @escaping @MainActor (Int32) -> Void
    ) throws {
        precondition(!isRunning, "PTYProcess runs one child at a time")

        // `openpty` lives in <util.h>, which Swift's Darwin module does not surface.
        let fd = posix_openpt(O_RDWR | O_NOCTTY)
        guard fd >= 0 else { throw Failure.noPTY("posix_openpt: \(errno)") }
        guard grantpt(fd) == 0 else { close(fd); throw Failure.noPTY("grantpt: \(errno)") }
        guard unlockpt(fd) == 0 else { close(fd); throw Failure.noPTY("unlockpt: \(errno)") }
        guard let slaveName = ptsname(fd).map({ String(cString: $0) }) else {
            close(fd)
            throw Failure.noPTY("ptsname: \(errno)")
        }

        // 512 columns so nothing wraps: at 120 a repaint split the OAuth token across rows.
        var size = winsize(ws_row: 40, ws_col: 512, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(fd, TIOCSWINSZ, &size)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // The child must not hold the master open, or the read side never sees EOF.
        posix_spawn_file_actions_addclose(&actions, fd)
        // Opened by path in the child with SETSID so the pty becomes its controlling terminal, needed for raw-mode input.
        posix_spawn_file_actions_addopen(&actions, 0, slaveName, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))

        let argv: [String] = [executable] + arguments
        let cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        let cEnv: [UnsafeMutablePointer<CChar>?] =
            environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in cArgs where pointer != nil { free(pointer) }
            for pointer in cEnv where pointer != nil { free(pointer) }
        }

        var childPID: pid_t = 0
        let result = posix_spawn(&childPID, executable, &actions, &attributes, cArgs, cEnv)
        guard result == 0 else {
            close(fd)
            throw Failure.spawnFailed(result)
        }

        master = fd
        pid = childPID
        isRunning = true

        startReading(onOutput: onOutput)
        startWatchingForExit(onOutput: onOutput, onExit: onExit)
    }

    private func startReading(onOutput: @escaping @MainActor (String) -> Void) {
        let fd = master
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        // `@Sendable` explicitly: otherwise the closure is main-actor-isolated and traps when the source fires it off the main queue.
        source.setEventHandler { @Sendable in
            var scratch = [UInt8](repeating: 0, count: 8192)
            let count = scratch.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            guard count > 0 else { return }
            // Lossy on purpose: a read can split a multi-byte character; nothing downstream matches non-ASCII.
            let text = String(decoding: scratch[0..<count], as: UTF8.self)
            Task { @MainActor in onOutput(text) }
        }
        source.resume()
        readSource = source
    }

    private func startWatchingForExit(onOutput: @escaping @MainActor (String) -> Void,
                                      onExit: @escaping @MainActor (Int32) -> Void) {
        let childPID = pid
        let fd = master
        let source = DispatchSource.makeProcessSource(
            identifier: childPID, eventMask: .exit, queue: .global(qos: .utility)
        )
        source.setEventHandler { @Sendable in
            var status: Int32 = 0
            waitpid(childPID, &status, 0)
            let code = (status & 0x7F) == 0 ? (status >> 8) & 0xFF : status & 0x7F
            // Drain the master here and hand text then exit to the main actor in one task: the read source can stop before EOF.
            var drained = [UInt8]()
            var scratch = [UInt8](repeating: 0, count: 8192)
            let flags = fcntl(fd, F_GETFL)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            while true {
                let count = scratch.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if count > 0 { drained.append(contentsOf: scratch[0..<count]); continue }
                break
            }
            let tail = drained.isEmpty ? nil : String(decoding: drained, as: UTF8.self)
            Task { @MainActor in
                if let tail { onOutput(tail) }
                onExit(Int32(code))
            }
        }
        source.resume()
        exitSource = source
    }

    func write(line: String) {
        guard isRunning, master >= 0 else { return }
        let payload = Array((line + "\n").utf8)
        _ = payload.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) }
    }

    /// Safe to call twice.
    func terminate() {
        guard isRunning else { return }
        isRunning = false

        if pid > 0 {
            // Signal the whole group: the CLI spawns helpers that would hold the pty open. SETSID made the child its group leader.
            kill(-pid, SIGTERM)
            kill(pid, SIGTERM)
        }
        readSource?.cancel()
        readSource = nil
        exitSource?.cancel()
        exitSource = nil
        if master >= 0 { close(master); master = -1 }
        pid = -1
    }

    // MARK: - Finding the CLI

    /// A Finder-launched app has a minimal PATH; candidates come from `SessionDiscovery`.
    static func claudeBinary() -> String? {
        SessionDiscovery.candidateBinaries.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// `TERM` is load-bearing: without it the renderer prints nothing.
    static func terminalEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "xterm-256color"
        environment["PATH"] = (environment["PATH"].map { $0 + ":" } ?? "")
            + LoginShellPath.pathValue
        // The CLI treats these as "do not draw a screen".
        environment.removeValue(forKey: "CI")
        environment.removeValue(forKey: "NO_COLOR")
        return environment
    }
}
