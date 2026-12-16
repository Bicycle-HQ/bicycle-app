import Foundation
import Base
import Runtime
import RuntimeCore
import Stage
import Work
import AssemblyCore

/// The shared engine for boards a remote device holds; local typing and Talk stay on the old path. `commands` taps the engine, `send` feeds it.
@MainActor
final class SharedCoreTypedLane {
    private let registry: @MainActor () -> CanvasCoordinatorRegistry?
    private let speak: @MainActor (String) async -> Heard
    private let capabilities: @MainActor () -> CapabilitySet

    private var engine: BicycleEngine?
    /// Boards another device holds, each time that changes.
    var onHeldElsewhere: (@MainActor (Set<UUID>) -> Void)?
    private var pump: Task<Void, Never>?
    private var applier: BoardCommandApplier?
    private var taps: [UUID: AsyncStream<CoreCommand>.Continuation] = [:]
    /// Boards another holder has (`boardSync` `heldElsewhere`): their speech and listening are the holder's, not this Mac's.
    private var heldElsewhere: Set<UUID> = []

    init(registry: @escaping @MainActor () -> CanvasCoordinatorRegistry?,
         speak: @escaping @MainActor (String) async -> Heard,
         capabilities: @escaping @MainActor () -> CapabilitySet) {
        self.registry = registry
        self.speak = speak
        self.capabilities = capabilities
    }

    /// Runs go to the boards' own machinery. `blobs` keeps only working memory; boards are the person's real ones.
    static func macCapabilities(boards: (any BoardStorage)?, runs: (any BoardRunHost)?) -> CapabilitySet {
        let blobs = FileBlobStore(root: SupportDirectories.supportDirectory.appendingPathComponent("shared-core",
                                                                                                    isDirectory: true))
        let jev = SystemOneClient(endpoint: { SystemOneConfiguration.current.resolvedEndpoint },
                                  trace: { AppModel.trace($0) }, callLog: { nil })
        return CapabilitySet(
            models: HTTPModelClient(traceComponent: "shared-core"),
            http: URLSessionHTTPClient(),
            sockets: URLSessionWebSocketConnector(),
            jev: jev,
            blobs: blobs,
            boards: boards,
            sessions: NoSessions(),
            runHost: runs,
            events: NoProductEvents(),
            hostFlags: CapabilityFlags(hasLocalModels: true, hasFolders: true))
    }

    /// Everything the engine emits, from now on, for each subscriber; the lane's own apply is not disturbed.
    var commands: AsyncStream<CoreCommand> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<CoreCommand>.makeStream(bufferingPolicy: .bufferingNewest(512))
        taps[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.taps[id] = nil }
        }
        return stream
    }

    /// The one entry for outside events; starts the engine if needed.
    func send(_ event: CoreEvent) async {
        await running().handle(event)
    }

    private func running() async -> BicycleEngine {
        if let engine { return engine }
        let engine = CoreAssembler.make(capabilities: capabilities())
        self.engine = engine
        applier = BoardCommandApplier(board: { [registry] boardID in registry()?.coordinator(for: boardID) })
        pump = Task { @MainActor [weak self, engine] in
            for await command in engine.commands {
                guard let self else { return }
                for tap in self.taps.values { tap.yield(command) }
                await self.apply(command)
            }
        }
        await engine.handle(.start(StartConfig()))
        Trace.line("shared-core: engine started")
        return engine
    }

    private func apply(_ command: CoreCommand) async {
        switch command {
        case let .board(board):
            if applier?.apply(board) != true { Trace.line("shared-core: board \(Self.op(board)) not applied") }
        case let .speak(id, text, _, _, boardID):
            guard let engine, !heldElsewhere(boardID) else { return }
            // Played beside the pump, so taps and `apply` keep their order while the Mac speaks.
            let speak = speak
            Task { @MainActor in
                await engine.handle(.speechStarted(id: id))
                let heard = await speak(text)
                await engine.handle(.speechEnded(id: id, heard: heard))
            }
        case let .whiteboard(batch):
            guard let registry = registry(), await applier?.apply(batch, registry: registry) == true else {
                Trace.line("shared-core: whiteboard batch not applied")
                return
            }
        case let .boardSync(boardID, state, _):
            if state == .heldElsewhere { heldElsewhere.insert(boardID) } else { heldElsewhere.remove(boardID) }
            onHeldElsewhere?(heldElsewhere)
        case let .trace(lines):
            for line in lines { Trace.line(line) }
        default:
            break
        }
    }

    /// Another holder plays and listens for this board.
    private func heldElsewhere(_ boardID: UUID?) -> Bool {
        boardID.map(heldElsewhere.contains) ?? false
    }

    private static func op(_ command: BoardCommand) -> String {
        String(describing: command).prefix(while: { $0 != "(" }).description
    }

    func finish() async {
        pump?.cancel()
        for tap in taps.values { tap.finish() }
        taps = [:]
        await engine?.finish()
        engine = nil
        applier = nil
    }
}
