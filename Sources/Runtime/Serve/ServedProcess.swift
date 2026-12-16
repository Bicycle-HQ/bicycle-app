import Base
import Foundation

/// `stop()` signals the child's own process group, never Canvas's group.
public final class ServedProcess: ServedUnit, @unchecked Sendable {
    public static var stopGrace: TimeInterval { 3 }

    private let launch: ServeLaunch
    private let folder: URL
    private let environment: [String: String]
    private let log: LogRing
    private let onExit: @Sendable (Int32) -> Void

    private let lock = NSLock()
    private var process: Process?
    private var processID: pid_t = 0
    private var leadsGroup = false
    private var stopping = false
    // `onExit` runs once both the process has ended and the pipe has reached EOF.
    private var exitStatus: Int32?
    private var drained = false
    private var reported = false

    public init(launch: ServeLaunch, folder: URL, environment: [String: String], log: LogRing,
                onExit: @escaping @Sendable (Int32) -> Void) {
        self.launch = launch
        self.folder = folder
        self.environment = environment
        self.log = log
        self.onExit = onExit
    }

    public var pid: pid_t { lock.withLock { processID } }

    public var isAlive: Bool { lock.withLock { process != nil && exitStatus == nil } }

    public func start() throws {
        let process = Process()
        switch launch {
        case let .argv(executable, arguments):
            process.executableURL = executable
            process.arguments = arguments
        case let .shell(command):
            let shell = ProcessInfo.processInfo.environment["SHELL"]
                .flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil } ?? "/bin/zsh"
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = ["-lc", command]
        case .staticRoot:
            preconditionFailure("staticRoot is served by StaticFileServer")
        }
        process.currentDirectoryURL = folder
        SpawnLog.note(label: "served-process", binary: process.executableURL?.path ?? "?",
                      args: process.arguments ?? [], directory: folder.path)
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        // Handlers hold `self` strongly so a running child stays alive; each clears itself on its event.
        pipe.fileHandleForReading.readabilityHandler = { [log, self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                self.pipeDrained()
            } else {
                log.append(data)
            }
        }
        process.terminationHandler = { [self] ended in
            ended.terminationHandler = nil
            self.processExited(ended.terminationStatus)
        }
        lock.withLock { precondition(self.process == nil, "ServedProcess.start() called twice") }
        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            throw error
        }
        let pid = process.processIdentifier
        let leads = pid > 0 && getpgid(pid) == pid
        lock.withLock {
            self.process = process
            processID = pid
            leadsGroup = leads
        }
        // Recorded so a crashed Canvas's child is stopped at next launch.
        ChildProcessLedger.record(pid: pid, leadsGroup: leads)
    }

    /// The group check from start is reused: the leader may have exited while a grandchild still runs.
    public func stop() {
        let (pid, leads): (pid_t, Bool) = lock.withLock {
            guard processID > 0, !stopping else { return (0, false) }
            stopping = true
            return (processID, leadsGroup)
        }
        guard pid > 0 else { return }
        kill(leads ? -pid : pid, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.stopGrace) {
            if leads { kill(-pid, SIGKILL) }
            kill(pid, SIGKILL)
        }
    }

    private func processExited(_ status: Int32) {
        let pid = lock.withLock { exitStatus = status; return processID }
        ChildProcessLedger.remove(pid: pid)
        reportIfFinished()
    }

    private func pipeDrained() {
        lock.withLock { drained = true }
        reportIfFinished()
    }

    private func reportIfFinished() {
        let status: Int32? = lock.withLock {
            guard let exitStatus, drained, !reported else { return nil }
            reported = true
            return exitStatus
        }
        if let status { onExit(status) }
    }
}
