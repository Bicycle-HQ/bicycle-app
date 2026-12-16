import Base
import Darwin
import Foundation

/// "The writer returned" and "every byte arrived" are different facts; only the second makes a run successful.
private final class StdinState: @unchecked Sendable {
    private let lock = NSLock()
    private var expected = false
    private var complete = false
    private var cancelled = false
    private let done = DispatchGroup()

    /// Set before the descriptor is acquired, so a failed `dup` cannot report a successful run.
    func expect() { lock.lock(); expected = true; lock.unlock() }
    func begin() { done.enter() }
    func finish() { done.leave() }
    func markComplete() { lock.lock(); complete = true; lock.unlock() }

    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    var isExpected: Bool { lock.lock(); defer { lock.unlock() }; return expected }
    /// `.interactive`: the writer drained the queue and saw the channel closed.
    var deliveredOK: Bool { lock.lock(); defer { lock.unlock() }; return !expected || complete }

    func wait(_ seconds: TimeInterval) { _ = done.wait(timeout: .now() + seconds) }
}

/// Bounds how long reader and writer threads outlive `run()` to about 1 s.
private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func cancel() { lock.lock(); flag = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

/// A background agent has no maximum duration, only an idle window. Progress is any byte on stdout
/// or stderr.
extension ProcessRunner {
    /// `cap` bounds how many idle windows a quiet child may be held.
    public struct StillWorking: Sendable {
        public var cap: Int
        public var check: @Sendable (_ pid: pid_t, _ cpuSinceActivity: Double) -> String?
        public init(cap: Int, check: @escaping @Sendable (_ pid: pid_t, _ cpuSinceActivity: Double) -> String?) {
            self.cap = cap
            self.check = check
        }
    }

    public static func treeCPUSeconds(_ pid: pid_t) -> Double {
        guard pid > 0 else { return 0 }
        var total = 0.0
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        if proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size {
            var timebase = mach_timebase_info_data_t()
            mach_timebase_info(&timebase)
            let ticks = Double(info.pti_total_user + info.pti_total_system)
            total += ticks * Double(timebase.numer) / Double(timebase.denom) / 1e9
        }
        var children = [pid_t](repeating: 0, count: 64)
        let count = proc_listchildpids(pid, &children, Int32(children.count * MemoryLayout<pid_t>.size))
        // The return is a count or a byte count depending on the SDK; unused slots stay 0 either way.
        if count > 0 {
            for child in children.prefix(min(Int(count), children.count)) where child > 0 && child != pid {
                total += treeCPUSeconds(child)
            }
        }
        return total
    }
}

/// Monotonic `DispatchTime`, never `Date`, so an NTP step cannot move a deadline.
private final class ActivityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last: DispatchTime

    init(start: DispatchTime) { last = start }

    func stamp(_ now: DispatchTime = .now()) { lock.lock(); last = now; lock.unlock() }

    /// Waiters re-read this on every wake; that recomputation is the idle rule.
    func deadline(after window: TimeInterval) -> DispatchTime {
        lock.lock(); defer { lock.unlock() }
        return last + window
    }
}

private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var errData = Data()
    private var outEOF = false
    private var errEOF = false

    public func append(_ data: Data, stdout: Bool) {
        lock.lock(); defer { lock.unlock() }
        if stdout { out.append(data) } else { errData.append(data) }
    }
    public var stdout: Data { lock.lock(); defer { lock.unlock() }; return out }
    public var stderr: Data { lock.lock(); defer { lock.unlock() }; return errData }

    /// Call only from the EOF branch: thread exit is not end-of-file.
    public func markEOF(stdout: Bool) {
        lock.lock(); defer { lock.unlock() }
        if stdout { outEOF = true } else { errEOF = true }
    }

    /// The sole success criterion for the post-exit drain; the shared lock makes every appended byte visible.
    public var fullyDrained: Bool { lock.lock(); defer { lock.unlock() }; return outEOF && errEOF }
}

/// Bounded reader threads, a bounded exit wait, group-only termination, and success only on EOF on both streams.
public enum ProcessRunner {

    /// Reader accounting is keyed by label so one caller's readers never move another's count.
    public static let digestLabel = "digest"
    public static let lookupLabel = "lookup"

    public struct Output: Sendable {
        public let stdout: Data
        public let stderr: Data
        public let status: Int32
        /// `status` is then the signal number, not an exit code.
        public var signaled: Bool = false
    }

    public enum RunError: Error, LocalizedError {
        case binaryNotFound(String)
        case launchFailed(String)
        /// There is deliberately no total-duration case.
        case idle(seconds: Double)
        /// One tool call never answered within the tool cap.
        case toolStalled(tool: String, seconds: Double)
        case incompleteOutput
        case incompleteInput
        /// Every thread this call started was joined before the throw.
        case cancelled

        public var errorDescription: String? {
            switch self {
            case .cancelled:
                return "The process was cancelled."
            case let .toolStalled(tool, seconds):
                return "The agent's \(tool) call ran for "
                    + "\(ProcessRunner.spokenDuration(seconds)) without finishing."
            case let .binaryNotFound(binary):
                return "Could not find an executable at `\(binary)`."
            case let .launchFailed(detail):
                return "Failed to launch the process: \(detail)"
            case let .idle(seconds):
                return "The process said nothing for \(Int(seconds))s and was terminated."
            case .incompleteInput:
                return "The child exited before its input was fully delivered."
            case .incompleteOutput:
                return "The process exited before its output was fully read."
            }
        }
    }

    /// So "600" is never read aloud as a number of seconds.
    package static func spokenDuration(_ seconds: Double) -> String {
        guard seconds >= 60 else { return "\(Int(seconds.rounded())) seconds" }
        let minutes = Int((seconds / 60).rounded())
        return minutes == 1 ? "a minute" : "\(minutes) minutes"
    }

    /// A CLI is silent while a tool runs, so an outstanding call holds the idle clock. Filled by
    /// `AgentConversation`; the runner keeps no parser.
    public final class ToolFlight: @unchecked Sendable {
        private let lock = NSLock()
        private var outstanding: [String: (tool: String, since: DispatchTime)] = [:]

        public init() {}

        public func began(id: String, tool: String, at: DispatchTime = .now()) {
            guard !id.isEmpty else { return }
            lock.lock(); outstanding[id] = (tool: tool, since: at); lock.unlock()
        }

        public func ended(id: String) {
            lock.lock(); outstanding[id] = nil; lock.unlock()
        }

        /// The oldest call is the first that can expire.
        func oldest() -> (tool: String, since: DispatchTime)? {
            lock.lock(); defer { lock.unlock() }
            return outstanding.values.min { $0.since < $1.since }
        }
    }

    /// Lives in RuntimeCore so portable code can carry one.
    public typealias CancelToken = RuntimeCore.CancelToken

    /// For protocols like `claude --permission-prompt-tool stdio`. Thread-safe (called from the
    /// reader thread); `send` adds the newline; a `send` after `close()` is dropped.
    public final class StdinChannel: @unchecked Sendable {
        private let lock = NSLock()
        private var queued: [Data] = []
        private var closed = false
        private let arrival = DispatchSemaphore(value: 0)

        public init() {}

        public func send(_ line: String) {
            lock.lock()
            guard !closed else { lock.unlock(); return }
            queued.append(Data((line + "\n").utf8))
            lock.unlock()
            arrival.signal()
        }

        /// Idempotent; the child gets EOF once the queue is written.
        public func close() {
            lock.lock()
            guard !closed else { lock.unlock(); return }
            closed = true
            lock.unlock()
            arrival.signal()
        }

        public var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

        var hasQueuedWork: Bool { lock.lock(); defer { lock.unlock() }; return !queued.isEmpty }

        /// `nil` means nothing arrived; the caller rechecks its deadline, cancel flag and `isClosed`.
        func take(waiting seconds: TimeInterval) -> Data? {
            lock.lock()
            if !queued.isEmpty {
                let next = queued.removeFirst()
                lock.unlock()
                return next
            }
            lock.unlock()
            _ = arrival.wait(timeout: .now() + max(0, seconds))
            lock.lock(); defer { lock.unlock() }
            return queued.isEmpty ? nil : queued.removeFirst()
        }
    }

    /// `.data` keeps large payloads out of argv (ARG_MAX) and `ps`; `.interactive` answers questions the child asks later.
    public enum InputSource {
        case inherited
        case devNull
        case data(Data)
        case interactive(StdinChannel)
    }

    /// Time for reader threads to leave the group after their deadline; not drain budget and not a success term.
    private static let joinSlack: TimeInterval = 0.5

    /// Monotonic `DispatchTime` only: a stepped wall clock would make a deadline look farther away.
    package static func remainingSeconds(until deadline: DispatchTime, from now: DispatchTime = .now()) -> TimeInterval {
        guard deadline > now else { return 0 }
        return TimeInterval(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
    }

    /// Partitioned by label so concurrent callers cannot make each other's "no stranded threads" check flaky.
    private static let readerCountLock = NSLock()
    nonisolated(unsafe) private static var readersRunning: [String: Int] = [:]

    public static func activeReaders(label: String) -> Int {
        readerCountLock.lock(); defer { readerCountLock.unlock() }
        return readersRunning[label, default: 0]
    }

    private static func adjustReaders(_ delta: Int, label: String) {
        readerCountLock.lock()
        readersRunning[label, default: 0] += delta
        readerCountLock.unlock()
    }

    public struct LaunchEvent: Sendable {
        public let label: String
        public let binary: String
    }

    /// Test-only: fires once per launch for every label, unlike the live, label-partitioned `activeReaders`.
    private static let launchObserversLock = NSLock()
    nonisolated(unsafe) private static var launchObservers: [UUID: @Sendable (LaunchEvent) -> Void] = [:]

    /// Called synchronously on the launching thread.
    @discardableResult
    public static func addLaunchObserver(_ observer: @escaping @Sendable (LaunchEvent) -> Void) -> UUID {
        let token = UUID()
        launchObserversLock.lock()
        launchObservers[token] = observer
        launchObserversLock.unlock()
        return token
    }

    public static func removeLaunchObserver(_ token: UUID) {
        launchObserversLock.lock()
        launchObservers.removeValue(forKey: token)
        launchObserversLock.unlock()
    }

    /// `dup`, `O_NONBLOCK` and `F_SETNOSIGPIPE` so a child exiting early gives EPIPE instead of
    /// killing Canvas. `nil` on fd exhaustion.
    private static func writableDescriptor(of pipe: Pipe?) -> Int32? {
        guard let pipe else { return nil }
        let fd = dup(pipe.fileHandleForWriting.fileDescriptor)
        try? pipe.fileHandleForWriting.close()
        guard fd >= 0 else { return nil }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var noSigPipe: Int32 = 1
        _ = fcntl(fd, F_SETNOSIGPIPE, &noSigPipe)
        return fd
    }

    /// The idle window is re-derived on every wake; shared by both writers so EINTR/EAGAIN/EPIPE handling cannot diverge.
    private static func writeAll(
        fd: Int32, base: UnsafeRawPointer, count: Int,
        idleWindow: TimeInterval, activity: ActivityClock, state: StdinState
    ) -> Bool {
        var written = 0
        while written < count {
            if state.isCancelled { return false }        // owner has given up
            let remaining = remainingSeconds(until: activity.deadline(after: idleWindow))
            if remaining <= 0 { return false }           // deadline: leave incomplete
            var request = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&request, 1, Int32(min(remaining, 1) * 1000))
            if ready < 0 { if errno == EINTR { continue }; return false }
            if ready == 0 { continue }
            let n = write(fd, base + written, count - written)
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return false                             // EPIPE etc: child is gone
            }
            written += n
        }
        return true
    }

    private static func notifyLaunchObservers(label: String, binary: String) {
        launchObserversLock.lock()
        let observers = launchObservers.values
        launchObserversLock.unlock()
        guard !observers.isEmpty else { return }
        let event = LaunchEvent(label: label, binary: binary)
        for observer in observers { observer(event) }
    }

    /// The shared logger also sanitizes embedded credentials in prompts and JSON.
    package static func traceArguments(_ arguments: [String]) -> [String] {
        var redactNext = false
        return arguments.map { argument in
            if redactNext { redactNext = false; return "[REDACTED]" }
            let lower = argument.split(separator: "=", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
            let sensitive = ["api_key", "api-key", "apikey", "token", "password", "secret", "authorization"]
                .contains { lower.contains($0) }
            guard sensitive, argument.hasPrefix("-") || (argument.contains("=") && !lower.contains(" ")) else { return argument }
            if argument.hasPrefix("-"), !argument.contains("=") {
                redactNext = true
                return argument
            }
            return "[REDACTED]"
        }
    }

    /// Blocking. `binary` must be resolved and absolute. `idleTimeout` is silence, not total
    /// duration; while `toolFlight` has a call out, the clock holds up to `toolCap`.
    public static func run(
        binary: String,
        args: [String],
        idleTimeout: TimeInterval,
        readerGrace: TimeInterval,
        label: String,
        deadlineOrigin: DispatchTime? = nil,
        input: InputSource = .devNull,
        currentDirectory: URL? = nil,
        environmentOverrides: [String: String] = [:],
        cancellation: CancelToken? = nil,
        toolFlight: ToolFlight? = nil,
        toolCap: TimeInterval = 600,
        stillWorking: StillWorking? = nil,
        onStdoutLine: (@Sendable (String) -> Void)? = nil,
        onStarted: (@Sendable (Process) -> Void)? = nil
    ) throws -> Output {
        let isModel = ModelTrace.enabled && ["codex", "claude"].contains(URL(fileURLWithPath: binary).lastPathComponent)
        let callID = ModelTrace.callLines && ["codex", "claude"].contains(URL(fileURLWithPath: binary).lastPathComponent)
            ? ModelTrace.cliStarted(binary: binary, args: args, label: label) : nil
        let traceID: String? = ModelTrace.enabled && isModel
            ? ModelTrace.start(component: "model.cli", input: [
                "binary": binary, "arguments": traceArguments(args), "label": label,
                "workingDirectory": currentDirectory?.path ?? "", "idleTimeout": idleTimeout,
                "toolCap": toolCap
            ]) : nil
        if let traceID {
            switch input {
            case let .data(payload):
                ModelTrace.event(traceID, stage: "stdin.submitted", data: ["text": String(decoding: payload, as: UTF8.self), "byteCount": payload.count])
            case .interactive:
                ModelTrace.event(traceID, stage: "stdin.mode", data: ["mode": "interactive"])
            case .inherited:
                ModelTrace.event(traceID, stage: "stdin.mode", data: ["mode": "inherited", "capture": "unavailable"])
            case .devNull:
                ModelTrace.event(traceID, stage: "stdin.mode", data: ["mode": "devNull"])
            }
        }
        do {
            let output = try runProcess(binary: binary, args: args, idleTimeout: idleTimeout,
                readerGrace: readerGrace, label: label, deadlineOrigin: deadlineOrigin,
                input: input, currentDirectory: currentDirectory, environmentOverrides: environmentOverrides,
                cancellation: cancellation, toolFlight: toolFlight, toolCap: toolCap,
                stillWorking: stillWorking,
                onStdoutLine: onStdoutLine, onStarted: onStarted, traceID: traceID)
            ModelTrace.cliEnded(callID, status: String(output.status))
            if let traceID {
                ModelTrace.event(traceID, stage: "process.exited", data: ["status": output.status])
                ModelTrace.finish(traceID, error: output.status == 0 ? nil : "Process exited with status \(output.status)")
            }
            return output
        } catch {
            ModelTrace.cliEnded(callID, status: "error")
            if let traceID { ModelTrace.finish(traceID, error: String(describing: error)) }
            throw error
        }
    }

    private static func runProcess(
        binary: String,
        args: [String],
        idleTimeout: TimeInterval,
        readerGrace: TimeInterval,
        label: String,
        deadlineOrigin: DispatchTime? = nil,
        input: InputSource = .devNull,
        currentDirectory: URL? = nil,
        environmentOverrides: [String: String] = [:],
        cancellation: CancelToken? = nil,
        toolFlight: ToolFlight? = nil,
        toolCap: TimeInterval = 600,
        stillWorking: StillWorking? = nil,
        onStdoutLine: (@Sendable (String) -> Void)? = nil,
        onStarted: (@Sendable (Process) -> Void)? = nil,
        traceID: String?
    ) throws -> Output {
        guard FileManager.default.isExecutableFile(atPath: binary) else {
            throw RunError.binaryNotFound(binary)
        }
        if cancellation?.isCancelled == true { throw RunError.cancelled }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = args
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        if let currentDirectory {
            process.currentDirectoryURL = currentDirectory
        }
        SpawnLog.note(label: label, binary: binary, args: args, directory: currentDirectory?.path)
        // A GUI app inherits a thin environment; add the login shell's PATH.
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"].map { $0 + ":" } ?? "") + LoginShellPath.pathValue
        // Additive only: callers cannot erase the base environment or the PATH above.
        for (key, value) in environmentOverrides { env[key] = value }
        process.environment = env

        var stdinPipe: Pipe?
        switch input {
        case .inherited:
            process.standardInput = FileHandle.standardInput
        case .devNull:
            process.standardInput = FileHandle.nullDevice
        case .data, .interactive:
            let pipe = Pipe()
            process.standardInput = pipe
            stdinPipe = pipe
        }

        do {
            try process.run()
        } catch {
            throw RunError.launchFailed(error.localizedDescription)
        }
        notifyLaunchObservers(label: label, binary: binary)
        // On the ledger until this call returns, so quit or next launch can stop it.
        let childPID = process.processIdentifier
        ChildProcessLedger.record(pid: childPID, leadsGroup: getpgid(childPID) == childPID,
                                  terminate: { process.terminate() }, label: label)
        defer { ChildProcessLedger.remove(pid: childPID) }
        // For a CLI that has answered but will not exit on its own. Called once, after launch.
        onStarted?(process)
        cancellation?.arm { process.terminate() }
        defer { cancellation?.disarm() }

        // Stdin is written from its own task: a payload past the ~64KB pipe buffer would deadlock if written inline.
        let activity = ActivityClock(start: deadlineOrigin ?? DispatchTime.now())
        let idleWindow = idleTimeout + readerGrace

        // Bounded and tracked: a `setsid()` descendant that never drains stdin must not strand this thread.
        let stdinState = StdinState()
        let cancelWork = CancelFlag()
        // `run()` closes it on exit, since the caller is blocked inside this call.
        var interactiveChannel: StdinChannel?
        switch input {
        case .inherited, .devNull:
            break
        case let .data(payload):
            // Before the dup: if acquiring the descriptor fails, delivery is still owed.
            stdinState.expect()
            if let fd = Self.writableDescriptor(of: stdinPipe) {
                stdinState.begin()
                DispatchQueue.global(qos: .utility).async {
                    defer { close(fd); stdinState.finish() }
                    let sent = payload.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> Bool in
                        guard let base = buf.baseAddress else { return true }
                        return Self.writeAll(fd: fd, base: base, count: buf.count,
                                             idleWindow: idleWindow, activity: activity, state: stdinState)
                    }
                    if sent { stdinState.markComplete() }
                }
            }
        case let .interactive(channel):
            interactiveChannel = channel
            // An undelivered permission answer leaves the child blocked, so delivery is part of success.
            stdinState.expect()
            if let fd = Self.writableDescriptor(of: stdinPipe) {
                stdinState.begin()
                DispatchQueue.global(qos: .utility).async {
                    defer { close(fd); stdinState.finish() }
                    // Wakes on the channel's semaphore; the quarter-second cap only rechecks cancel and deadline.
                    while true {
                        if stdinState.isCancelled { return }
                        let remaining = Self.remainingSeconds(until: activity.deadline(after: idleWindow))
                        if remaining <= 0 { return }
                        guard let chunk = channel.take(waiting: min(remaining, 0.25)) else {
                            // `isClosed` is checked only after an empty take, so a line sent just before close is not skipped.
                            if channel.isClosed { stdinState.markComplete(); return }
                            continue
                        }
                        if let traceID {
                            ModelTrace.event(traceID, stage: "stdin.submitted", data: ["text": String(decoding: chunk, as: UTF8.self), "byteCount": chunk.count])
                        }
                        let sent = chunk.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> Bool in
                            guard let base = buf.baseAddress else { return true }
                            return Self.writeAll(fd: fd, base: base, count: buf.count,
                                                 idleWindow: idleWindow, activity: activity, state: stdinState)
                        }
                        if !sent { return }
                    }
                }
            }
        }

        // Drain both pipes concurrently (a full stderr deadlocks a sequential read), each on its
        // own idle deadline, or a `setsid()` descendant holding the write end blocks a reader
        // forever.
        let box = OutputBox()
        let group = DispatchGroup()
        for (handle, isStdout) in [(out.fileHandleForReading, true), (err.fileHandleForReading, false)] {
            // dup, so a reader never polls a recycled fd after the Pipe deallocs.
            let fd = dup(handle.fileDescriptor)
            guard fd >= 0 else { continue }
            adjustReaders(1, label: label)
            let lineSink: (@Sendable (String) -> Void)?
            if let traceID {
                lineSink = { line in
                    ModelTrace.event(traceID, stage: isStdout ? "stdout.line" : "stderr.line", data: ["text": line])
                    if isStdout { onStdoutLine?(line) }
                }
            } else {
                lineSink = isStdout ? onStdoutLine : nil
            }
            DispatchQueue.global(qos: .utility).async(group: group) {
                // A read can end mid-line or hold two lines, so split over the accumulated bytes.
                var pending = Data()
                defer {
                    // A final line with no trailing newline is still a line (the CLIs end with the result object).
                    if let lineSink, !pending.isEmpty {
                        lineSink(String(decoding: pending, as: UTF8.self))
                    }
                    close(fd)
                    adjustReaders(-1, label: label)
                }
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let remaining = Self.remainingSeconds(until: activity.deadline(after: idleWindow))
                    if remaining <= 0 { break }
                    if cancelWork.isCancelled { break }
                    // Wake at least once a second so the deadline is honoured while the child is silent.
                    var request = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&request, 1, Int32(min(remaining, 1) * 1000))
                    if ready < 0 { if errno == EINTR { continue }; break }
                    if ready == 0 { continue }
                    let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                    if n < 0 { if errno == EINTR { continue }; break }
                    // The only break that calls markEOF: deadline, poll error and read error do not prove all bytes arrived.
                    if n == 0 { box.markEOF(stdout: isStdout); break }   // EOF
                    // Stamped on bytes, before line splitting, so any output counts as progress.
                    activity.stamp()
                    let chunk = Data(buffer[0..<n])
                    box.append(chunk, stdout: isStdout)
                    guard let lineSink else { continue }
                    pending.append(chunk)
                    while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                        let line = pending[pending.startIndex..<newline]
                        pending = pending[pending.index(after: newline)...]
                        lineSink(String(decoding: line, as: UTF8.self))
                    }
                }
            }
        }

        // Bounded wait, so a hung child is always reaped.
        let exited = DispatchGroup()
        exited.enter()
        DispatchQueue.global(qos: .utility).async {
            process.waitUntilExit()
            exited.leave()
        }

        // The idle wait, in ≤1 s slices. Exit is tested first so an exited child is never called
        // idle. A tool call in flight stamps the clock each slice, up to `toolCap`.
        var waitResult = exited.wait(timeout: .now())
        var stalledTool: String?
        var holds = 0
        var cpuStampedAt: DispatchTime?
        var cpuAtActivity = 0.0
        while waitResult == .timedOut {
            // Checked here as well as at `arm`, so a cancel lands against a child that never goes quiet.
            if cancellation?.isCancelled == true { break }
            if let call = toolFlight?.oldest() {
                let left = Self.remainingSeconds(until: call.since + toolCap)
                if left <= 0 { stalledTool = call.tool; break }
                activity.stamp()
                waitResult = exited.wait(timeout: .now() + min(left, 1))
                continue
            }
            let lastActivity = activity.deadline(after: 0)
            if stillWorking != nil, lastActivity != cpuStampedAt {
                cpuStampedAt = lastActivity
                cpuAtActivity = Self.treeCPUSeconds(process.processIdentifier)
            }
            let silence = Self.remainingSeconds(until: activity.deadline(after: idleTimeout))
            if silence <= 0 {
                // A quiet child is asked whether it is still working; a yes holds one more window, up to `stillWorking.cap`.
                if let stillWorking, holds < stillWorking.cap,
                   let reason = stillWorking.check(process.processIdentifier,
                                                   Self.treeCPUSeconds(process.processIdentifier) - cpuAtActivity) {
                    holds += 1
                    Trace.line("process idle held label=\(label) pid=\(process.processIdentifier) hold=\(holds)/\(stillWorking.cap)"
                               + " silent=\(Int(idleTimeout))s reason=\(reason)")
                    activity.stamp()
                    continue
                }
                break
            }
            waitResult = exited.wait(timeout: .now() + min(silence, 1))
        }
        let wasCancelled = cancellation?.isCancelled == true
        if waitResult == .timedOut || wasCancelled {
            // `terminate()` signals the task's own process group, so a shell wrapper takes its children with it.
            if waitResult == .timedOut { process.terminate() }
            if exited.wait(timeout: .now() + 2) == .timedOut {
                // SIGKILL goes to one pid, so also signal the group, but only after confirming the child leads one (never Canvas's).
                let pid = process.processIdentifier
                if pid > 0 {
                    if getpgid(pid) == pid { kill(-pid, SIGKILL) }
                    kill(pid, SIGKILL)
                }
                _ = exited.wait(timeout: .now() + 2)
            }
            // Cancel before joining, or readers poll on to their own much later deadline.
            cancelWork.cancel()
            interactiveChannel?.close()
            stdinState.cancel()
            _ = group.wait(timeout: .now() + 2)
            stdinState.wait(2)
            if wasCancelled { throw RunError.cancelled }
            if let stalledTool { throw RunError.toolStalled(tool: stalledTool, seconds: toolCap) }
            throw RunError.idle(seconds: idleTimeout)
        }
        // Exit alone is not success: a setsid() descendant can hold stdout open. Success is EOF on
        // both streams within the readers' deadline.
        let drainBudget = Self.remainingSeconds(until: activity.deadline(after: idleWindow))
        _ = group.wait(timeout: .now() + drainBudget + joinSlack)

        // Decide first, then join, so no reader is still live when `run()` returns.
        let drained = box.fullyDrained
        cancelWork.cancel()
        _ = group.wait(timeout: .now() + 2)

        // Both streams are at EOF, so no more answers are owed; closing here stops the writer living to its deadline.
        interactiveChannel?.close()

        guard drained else {
            throw RunError.incompleteOutput
        }

        // A child that read a partial prompt answered the wrong question. The join is short: the child has exited.
        stdinState.wait(2)
        if !stdinState.deliveredOK {
            // Cancel and join the writer so no thread outlives this call.
            stdinState.cancel()
            stdinState.wait(2)
            throw RunError.incompleteInput
        }

        return Output(stdout: box.stdout, stderr: box.stderr, status: process.terminationStatus,
                      signaled: process.terminationReason == .uncaughtSignal)
    }
}
