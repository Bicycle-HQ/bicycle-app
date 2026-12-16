import Base
import Foundation
import Observation

public struct ServePolicy: Sendable {
    public var logCapacity = 500
    public var readyTimeout: [ServeRecipe.Kind: TimeInterval] =
        [.code: 2, .devServer: 120, .openSlide: 60, .mockup: 2]
    public var pollInterval: TimeInterval = 0.05
    public var autoRestart = false
    public init() {}
}

public enum ServeStatus: Equatable, Sendable {
    case starting
    case running(readyAfter: TimeInterval)
    case crashed(exitCode: Int32)
    case notReady // timed out while alive
    case stopped
    case failed(String) // could not launch at all
}

public struct ServeHolder: Hashable, Sendable {
    public let boardID: UUID
    public let token: String // the island id, or "px0" for a board's px0 hold

    public init(boardID: UUID, token: String) {
        self.boardID = boardID
        self.token = token
    }
}

public struct ServeHandle: Sendable, Equatable {
    public let key: ServeKey
    /// 127.0.0.1 until the log names another loopback host.
    public let url: URL
}

public protocol ServeLauncher: Sendable {
    func launch(_ launch: ServeLaunch, folder: URL, port: Int, log: LogRing,
                onExit: @escaping @Sendable (Int32) -> Void) throws -> ServedUnit
}

public struct SystemServeLauncher: ServeLauncher {
    public init() {}

    public func launch(_ launch: ServeLaunch, folder: URL, port: Int, log: LogRing,
                       onExit: @escaping @Sendable (Int32) -> Void) throws -> ServedUnit {
        if case let .staticRoot(root) = launch {
            let unit = StaticServeUnit(server: StaticFileServer(root: root, log: log))
            unit.begin(port: port, log: log, onExit: onExit)
            return unit
        }
        let process = ServedProcess(launch: launch, folder: folder,
                                    environment: ["PORT": "\(port)", "HOST": "127.0.0.1"],
                                    log: log, onExit: onExit)
        try process.start()
        return process
    }
}

/// Started off the caller's thread because `StaticFileServer.start` blocks for up to 5 s.
private final class StaticServeUnit: ServedUnit, @unchecked Sendable {
    private let server: StaticFileServer
    private let lock = NSLock()
    private var stopped = false

    init(server: StaticFileServer) { self.server = server }

    var isAlive: Bool { server.isAlive }

    func begin(port: Int, log: LogRing, onExit: @escaping @Sendable (Int32) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                try server.start(port: port)
                // A stop that arrived before the listener existed did nothing; finish it now.
                if lock.withLock({ stopped }) { server.stop() }
            } catch {
                guard !lock.withLock({ stopped }) else { return }
                log.append(Data("could not serve the folder: \(error)\n".utf8))
                onExit(1)
            }
        }
    }

    func stop() {
        lock.withLock { stopped = true }
        server.stop()
    }
}

/// A unit is never restarted on its own: an exit while held shows as `crashed` until Restart.
/// Releasing the last holder stops the unit and forgets the key.
@MainActor @Observable
public final class ServeSupervisor {
    public enum StartError: Error, Equatable {
        case noFreePort
    }

    private struct Entry {
        let kind: ServeRecipe.Kind
        var launch: ServeLaunch
        var folder: URL
        var portHint: Int?
        var readyPath: String
        var holders: [ServeHolder: String] = [:]
        var unit: ServedUnit?
        var log: LogRing
        var baseURL: URL?
        var status: ServeStatus = .stopped
        /// Incremented on each launch, so a callback from an older unit is ignored.
        var generation = 0
        var launchedAt = Date()
    }

    @ObservationIgnored private let policy: ServePolicy
    @ObservationIgnored private let launcher: ServeLauncher
    @ObservationIgnored private let probe: @Sendable (URL, ServeRecipe.Kind) async -> Bool
    private var entries: [ServeKey: Entry] = [:]
    @ObservationIgnored private var holderKeys: [ServeHolder: ServeKey] = [:]
    @ObservationIgnored private var readiness: [ServeKey: Task<Bool, Never>] = [:]

    /// The URL is the base URL (path `/`); callers add their own readyPath.
    @ObservationIgnored public var onURLChange: (@MainActor (ServeKey, URL) -> Void)?
    @ObservationIgnored public var onUnitStarted: (@MainActor (ServeKey, ServeRecipe.Kind) -> Void)?
    @ObservationIgnored public var onUnitForgotten: (@MainActor (ServeKey) -> Void)?
    @ObservationIgnored public var onUnitCrashed: (@MainActor (ServeKey, Int32, _ beforeReady: Bool) -> Void)?

    public init(policy: ServePolicy = ServePolicy(), launcher: ServeLauncher = SystemServeLauncher(),
                probe: @escaping @Sendable (URL, ServeRecipe.Kind) async -> Bool = ReadinessProbe.answers) {
        self.policy = policy
        self.launcher = launcher
        self.probe = probe
    }

    // MARK: - Holders

    /// When the launch throws, the holder stays registered with status `.failed` so the island can offer Restart.
    public func acquire(_ recipe: ResolvedServeRecipe, launch: ServeLaunch, holder: ServeHolder) throws -> ServeHandle {
        let key = recipe.key
        if let previous = holderKeys[holder], previous != key { release(holder) }
        if entries[key] == nil {
            entries[key] = Entry(kind: recipe.kind, launch: launch, folder: URL(fileURLWithPath: recipe.folder),
                                 portHint: recipe.portHint, readyPath: recipe.readyPath, log: LogRing(capacity: policy.logCapacity))
        }
        entries[key]?.holders[holder] = recipe.readyPath
        holderKeys[holder] = key
        if !isLive(key) {
            entries[key]?.launch = launch
            entries[key]?.portHint = recipe.portHint
            entries[key]?.readyPath = recipe.readyPath
            try launchUnit(key)
        }
        return handle(key, readyPath: recipe.readyPath)
    }

    public func release(_ holder: ServeHolder) {
        guard let key = holderKeys.removeValue(forKey: holder) else { return }
        entries[key]?.holders[holder] = nil
        guard let entry = entries[key], entry.holders.isEmpty else { return }
        readiness.removeValue(forKey: key)?.cancel()
        entry.unit?.stop()
        entries[key] = nil
        Trace.line("serve \(key) forgotten")
        onUnitForgotten?(key)
    }

    public func releaseAll(boardID: UUID) {
        for holder in holderKeys.keys where holder.boardID == boardID { release(holder) }
    }

    // MARK: - Buttons

    /// Status moves to `.stopped` here because the exit callback may never come when a grandchild holds the pipe.
    public func stop(_ key: ServeKey) {
        guard let entry = entries[key] else { return }
        readiness.removeValue(forKey: key)?.cancel()
        entry.unit?.stop()
        setStatus(.stopped, key)
    }

    public func restart(_ key: ServeKey) throws {
        guard let entry = entries[key] else { return }
        readiness.removeValue(forKey: key)?.cancel()
        entry.unit?.stop()
        try launchUnit(key)
    }

    public func stopAll() {
        for key in entries.keys {
            stop(key)
            Trace.line("serve \(key) stopped (stopAll)")
        }
    }

    // MARK: - Reading

    public func status(_ key: ServeKey) -> ServeStatus { entries[key]?.status ?? .stopped }

    public func url(_ key: ServeKey) -> URL? { entries[key]?.baseURL }

    public func logTail(_ key: ServeKey, lines: Int) -> [String] { entries[key]?.log.last(lines) ?? [] }

    public func key(for holder: ServeHolder) -> ServeKey? { holderKeys[holder] }

    public func holders(_ key: ServeKey) -> Set<ServeHolder> { Set(entries[key].map { Array($0.holders.keys) } ?? []) }

    public func keys(boardID: UUID) -> [ServeKey] {
        Set(holderKeys.filter { $0.key.boardID == boardID }.values).sorted { $0.description < $1.description }
    }

    public func waitUntilReady(_ key: ServeKey) async -> Bool {
        if let task = readiness[key] { _ = await task.value }
        if case .running = status(key) { return true }
        return false
    }

    // MARK: - Launching

    private func isLive(_ key: ServeKey) -> Bool {
        switch entries[key]?.status {
        case .starting, .running, .notReady: true
        default: false
        }
    }

    private func launchUnit(_ key: ServeKey) throws {
        guard var entry = entries[key] else { return }
        entry.generation += 1
        let generation = entry.generation
        let port: Int
        if let hint = entry.portHint, LoopbackPort.isFree(hint) {
            port = hint
        } else if let free = LoopbackPort.free() {
            port = free
        } else {
            entry.status = .failed("no free port")
            entries[key] = entry
            Trace.line("serve \(key) failed: no free port")
            throw StartError.noFreePort
        }
        let log = LogRing(capacity: policy.logCapacity)
        entry.log = log
        entry.unit = nil
        let previousURL = entry.baseURL
        entry.baseURL = URL(string: "http://127.0.0.1:\(port)/")
        entry.status = .starting
        entry.launchedAt = Date()
        entries[key] = entry
        Trace.line("serve \(key) starting on port \(port)")
        if let previousURL, let assignedURL = entry.baseURL, previousURL != assignedURL {
            onURLChange?(key, assignedURL)
        }

        log.onLine = { [weak self] line in
            guard let url = LoopbackPort.firstLoopbackURL(in: line) else { return }
            Self.onMain { self?.logNamed(url, key: key, generation: generation) }
        }
        do {
            let unit = try launcher.launch(Self.substitutingPort(port, in: entry.launch), folder: entry.folder,
                                           port: port, log: log) { [weak self] code in
                Self.onMain { self?.unitExited(key: key, generation: generation, code: code) }
            }
            entries[key]?.unit = unit
        } catch {
            log.onLine = nil
            setStatus(.failed(String(describing: error)), key)
            throw error
        }
        onUnitStarted?(key, entry.kind)
        startReadiness(key, generation: generation)
    }

    private func startReadiness(_ key: ServeKey, generation: Int) {
        guard let entry = entries[key] else { return }
        let timeout = policy.readyTimeout[entry.kind] ?? 2
        let interval = policy.pollInterval
        let kind = entry.kind
        let probe = probe
        readiness[key] = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let current = self?.entries[key], current.generation == generation,
                      current.status == .starting, let url = current.baseURL else { return false }
                let readyURL = self?.handle(key, readyPath: current.readyPath).url ?? url
                let answered = await probe(readyURL, kind)
                guard let self, let now = entries[key], now.generation == generation,
                      now.status == .starting else { return false }
                let elapsed = Date().timeIntervalSince(now.launchedAt)
                if answered {
                    setStatus(.running(readyAfter: elapsed), key)
                    return true
                }
                if elapsed >= timeout {
                    setStatus(.notReady, key)
                    return false
                }
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
            return false
        }
    }

    /// Within the start window, a different host or port becomes the unit's base URL.
    private func logNamed(_ url: URL, key: ServeKey, generation: Int) {
        guard let entry = entries[key], entry.generation == generation else { return }
        switch entry.status {
        case .starting, .running, .notReady: break
        default: return
        }
        let window = policy.readyTimeout[entry.kind] ?? 2
        guard Date().timeIntervalSince(entry.launchedAt) <= window else { return }
        guard url.host != entry.baseURL?.host || url.port != entry.baseURL?.port else { return }
        entries[key]?.baseURL = url
        Trace.line("serve \(key) url \(url.absoluteString)")
        onURLChange?(key, url)
    }

    private func unitExited(key: ServeKey, generation: Int, code: Int32) {
        guard let entry = entries[key], entry.generation == generation, !entry.holders.isEmpty else { return }
        switch entry.status {
        case .starting, .running, .notReady:
            let beforeReady = entry.status == .starting
            readiness.removeValue(forKey: key)?.cancel()
            setStatus(.crashed(exitCode: code), key)
            onUnitCrashed?(key, code, beforeReady)
        default:
            break
        }
    }

    private func setStatus(_ status: ServeStatus, _ key: ServeKey) {
        guard entries[key] != nil else { return }
        entries[key]?.status = status
        Trace.line("serve \(key) \(status)")
    }

    private func handle(_ key: ServeKey, readyPath: String) -> ServeHandle {
        let base = entries[key]?.baseURL?.absoluteString ?? "http://127.0.0.1/"
        let root = base.hasSuffix("/") ? String(base.dropLast()) : base
        return ServeHandle(key: key, url: URL(string: root + readyPath) ?? URL(string: base)!)
    }

    static func substitutingPort(_ port: Int, in launch: ServeLaunch) -> ServeLaunch {
        switch launch {
        case let .shell(command):
            .shell(command.replacingOccurrences(of: "{port}", with: "\(port)"))
        case let .argv(executable, arguments):
            .argv(executable: executable,
                  arguments: arguments.map { $0.replacingOccurrences(of: "{port}", with: "\(port)") })
        case .staticRoot:
            launch
        }
    }

    /// At once when already on the main thread (a test driving a fake unit), otherwise on the next turn.
    private nonisolated static func onMain(_ body: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(body)
        } else {
            Task { @MainActor in body() }
        }
    }
}
