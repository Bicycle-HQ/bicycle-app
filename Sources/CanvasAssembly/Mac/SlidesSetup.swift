import Foundation
import Observation
import Base
import Runtime
import Stage

/// Nothing at launch; the first slide request copies the template and installs packages. A failed
/// install keeps written decks; a lockfile change reinstalls in the background.
@MainActor @Observable
public final class SlidesSetup {
    public enum State: Equatable, Sendable {
        case idle
        case working(SlidesWorkspace.Phase)
        case failed(String)
        case needsNode(String)
        case ready
    }

    @ObservationIgnored public var onNeedsNode: (@MainActor (String) -> Void)?

    public static let needsNodeLine = "Slides need Node.js. I've put a download link on the island."
    public static let nodeDownloadURL = URL(string: "https://nodejs.org/en/download")!

    public private(set) var state: State = .idle
    @ObservationIgnored private let log = LogRing(capacity: 200)
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var cancel: ProcessRunner.CancelToken?
    @ObservationIgnored private let handoffs: PreviewHandoffDriver
    @ObservationIgnored private let supervisor: ServeSupervisor
    @ObservationIgnored private let registry: CanvasCoordinatorRegistry
    @ObservationIgnored private let boardIDs: @MainActor () -> [UUID]
    @ObservationIgnored private let trace: @Sendable (String) -> Void

    public init(handoffs: PreviewHandoffDriver, supervisor: ServeSupervisor, registry: CanvasCoordinatorRegistry,
                boardIDs: @escaping @MainActor () -> [UUID],
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.handoffs = handoffs
        self.supervisor = supervisor
        self.registry = registry
        self.boardIDs = boardIDs
        self.trace = trace
        handoffs.canvasDeck = { [weak self] folder in self?.deck(folder) }
        handoffs.prepareCanvasDeck = { [weak self] in self?.prepare() }
        supervisor.onUnitCrashed = { [weak self] key, code, beforeReady in
            self?.unitCrashed(key, code: code, beforeReady: beforeReady)
        }
    }

    /// So a node that keeps failing is not cleared again and again.
    @ObservationIgnored private var nodeRechecked: String?

    /// Exit 126/127 or an exec error in the log: forget the recorded node and search again.
    private func unitCrashed(_ key: ServeKey, code: Int32, beforeReady: Bool) {
        guard beforeReady, Self.same(key.folder, workspace.folder.path),
              let recorded = SlidesNode.recorded(in: workspace.folder) else { return }
        let tail = supervisor.logTail(key, lines: 20).joined(separator: "\n")
        let execFailed = code == 126 || code == 127 || tail.contains("env: ") || tail.contains("dyld")
            || tail.contains("Bad CPU type")
        guard execFailed, nodeRechecked != recorded.node.path else { return }
        nodeRechecked = recorded.node.path
        trace("slides node failed to start path=\(recorded.node.path) exit=\(code); checking for Node again")
        try? FileManager.default.removeItem(at: workspace.folder.appendingPathComponent(SlidesNode.recordFile))
        // The launch names the old node; setup restarts the islands on the one it finds.
        for holder in supervisor.holders(key) { supervisor.release(holder) }
        prepare()
    }

    /// Read each time: a scenario run moves the support folder before anything starts.
    public var workspace: SlidesWorkspace { .shared }

    // MARK: - What the hand-off and the island read

    /// `.ready` once any packages exist (an older install serves during a reinstall).
    func deck(_ folder: String) -> PreviewHandoffDriver.CanvasDeck? {
        guard Self.same(folder, workspace.folder.path) else { return nil }
        return servable ? .ready : .installing
    }

    var servable: Bool { workspace.hasPackages && SlidesNode.recorded(in: workspace.folder) != nil }

    /// Nil when the folder is not Canvas's workspace or it can serve.
    public func waitingState(folder: String) -> State? {
        guard Self.same(folder, workspace.folder.path), !servable else { return nil }
        switch state {
        case .working, .failed, .needsNode: return state
        case .idle, .ready: return .working(.settingUp)
        }
    }

    public func logTail(lines: Int) -> [String] { log.last(lines) }

    // MARK: - Starting

    /// Returns false when even the template could not be copied.
    @discardableResult
    public func prepare() -> Bool {
        let workspace = workspace
        do {
            try workspace.syncTemplate()
        } catch {
            fail("Couldn't set up the slide folder: \(error.localizedDescription)")
            return false
        }
        if workspace.installState == .current, SlidesNode.recorded(in: workspace.folder) != nil {
            state = .ready
        } else {
            install()
        }
        return true
    }

    public func retry() {
        prepare()
    }

    /// Deletes the workspace, decks included.
    public func remove() throws {
        cancel?.cancel()
        cancel = nil
        task = nil
        let folder = workspace.folder.path
        for key in servedKeys(folder: folder) { supervisor.stop(key) }
        try workspace.remove()
        state = .idle
        trace("slides workspace removed \(folder)")
    }

    private func install() {
        guard task == nil else { return }
        let workspace = workspace
        let wasMissing = !servable
        state = .working(.settingUp)
        record(SlidesWorkspace.Phase.settingUp.rawValue)
        let began = Date()
        let log = log
        trace("slides install started folder=\(workspace.folder.path) missing=\(wasMissing)")
        let phase: @Sendable (SlidesWorkspace.Phase) -> Void = { [weak self] phase in
            Task { @MainActor in self?.phaseChanged(phase) }
        }
        let ended: @Sendable (Result<Void, Error>) -> Void = { [weak self] result in
            Task { @MainActor in
                self?.installEnded(result, wasMissing: wasMissing, seconds: Date().timeIntervalSince(began))
            }
        }
        let token = ProcessRunner.CancelToken()
        cancel = token
        task = Task.detached(priority: .userInitiated) {
            do {
                let node = try Self.node(for: workspace, phase: phase)
                if workspace.installState == .current {
                    try node.record(in: workspace.folder)
                } else {
                    try workspace.install(node: node, cancel: token, phase: phase,
                                          log: { line in log.append(Data((line + "\n").utf8)) })
                }
                ended(.success(()))
            } catch {
                ended(.failure(error))
            }
        }
    }

    private func phaseChanged(_ phase: SlidesWorkspace.Phase) {
        guard task != nil else { return }
        state = .working(phase)
    }

    private func installEnded(_ result: Result<Void, Error>, wasMissing: Bool, seconds: TimeInterval) {
        // Removed from Settings while it ran.
        guard task != nil else { return }
        task = nil
        cancel = nil
        switch result {
        case let .failure(NodeNeeded.reason(reason)):
            trace("slides needs node: \(reason)")
            state = .needsNode(reason)
            record(reason)
            onNeedsNode?(reason)
        case let .failure(error):
            let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            trace("slides install failed after \(String(format: "%.1f", seconds)) s: \(reason)")
            fail(reason)
        case .success:
            let bytes = workspace.installedBytes()
            trace("slides install finished in \(String(format: "%.1f", seconds)) s"
                  + " bytes=\(bytes) folder=\(workspace.folder.path)")
            state = .working(.starting)
            record(SlidesWorkspace.Phase.starting.rawValue)
            if wasMissing {
                startWaitingIslands()
            } else {
                for key in servedKeys(folder: workspace.folder.path) { try? supervisor.restart(key) }
            }
            state = .ready
        }
    }

    enum NodeNeeded: Error { case reason(String) }

    /// Throws `NodeNeeded` when there is no usable one.
    nonisolated static func node(for workspace: SlidesWorkspace,
                                 phase: @Sendable (SlidesWorkspace.Phase) -> Void) throws -> SlidesNode {
        if let recorded = SlidesNode.recorded(in: workspace.folder) { return recorded }
        phase(.checkingNode)
        switch SlidesNode.find() {
        case let .found(node):
            Trace.line("slides node found path=\(node.node.path) version=\(node.version)")
            return node
        case let .tooOld(path, version):
            throw NodeNeeded.reason("Slides need Node.js 20.19 or 22.12 or newer. This Mac has \(version) at \(path).")
        case .missing:
            throw NodeNeeded.reason("Slides need Node.js, and this Mac doesn't have it.")
        }
    }

    private func fail(_ reason: String) {
        state = .failed(reason)
        record(reason)
    }

    private func record(_ line: String) {
        log.append(Data((line + "\n").utf8))
    }

    private func startWaitingIslands() {
        let folder = workspace.folder.path
        for boardID in boardIDs() {
            guard let coordinator = registry.coordinator(for: boardID) else { continue }
            for island in coordinator.canvas.islands where island.kind == .island {
                guard let descriptor = coordinator.previewDescriptor(for: island.id),
                      let recipe = descriptor.recipe, recipe.kind == .openSlide,
                      let projectPath = descriptor.projectPath,
                      let resolved = try? recipe.resolved(projectRoot: projectPath),
                      Self.same(resolved.folder, folder),
                      supervisor.key(for: ServeHolder(boardID: boardID, token: island.id)) == nil
                else { continue }
                let outcome = handoffs.start(islandID: island.id, boardID: boardID)
                trace("slides island started island=\(island.id) outcome=\(outcome)")
            }
        }
    }

    private func servedKeys(folder: String) -> [ServeKey] {
        Set(boardIDs().flatMap { supervisor.keys(boardID: $0) }).filter { Self.same($0.folder, folder) }
    }

    public static func key(_ folder: String) -> String {
        URL(fileURLWithPath: folder).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static func same(_ a: String, _ b: String) -> Bool {
        URL(fileURLWithPath: a).resolvingSymlinksInPath().standardizedFileURL.path
            == URL(fileURLWithPath: b).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
