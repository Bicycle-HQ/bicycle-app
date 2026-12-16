import Foundation
import Base
import RuntimeCore
import KnowledgeBase
import Decide
import Compose
import Stage

// The whiteboard is laid out in Swift; each batch goes to the host with its operations and frames, so the host never lays out.

@MainActor
public final class WhiteboardMirror {
    private var sent: [UUID: [String: CoreRect]] = [:]

    public init() {}

    /// Islands, edges (laid out by their ends) and hidden elements are not frames the host places.
    public func changedFrames(boardID: UUID, document: CanvasDocument?) -> [String: CoreRect] {
        guard let document else { return [:] }
        var last = sent[boardID] ?? [:]
        var changed: [String: CoreRect] = [:]
        var present: Set<String> = []
        for object in document.objects.values where object.kind != .island && object.kind != .edge && !object.hidden {
            present.insert(object.id)
            let rect = CoreRect(object.frame)
            if last[object.id] != rect {
                changed[object.id] = rect
                last[object.id] = rect
            }
        }
        for id in last.keys where !present.contains(id) { last[id] = nil }
        sent[boardID] = last
        return changed
    }
}

/// A walk step's `move`s reach the host with the item's new frame.
public struct RecordingCanvasDrawer: CanvasDrawing {
    let inner: any CanvasDrawing
    let registry: CanvasCoordinatorRegistry
    let boardID: UUID
    let mirror: WhiteboardMirror
    let emit: @Sendable (CoreCommand) -> Void

    public init(inner: any CanvasDrawing, registry: CanvasCoordinatorRegistry, boardID: UUID,
                mirror: WhiteboardMirror, emit: @escaping @Sendable (CoreCommand) -> Void) {
        self.inner = inner
        self.registry = registry
        self.boardID = boardID
        self.mirror = mirror
        self.emit = emit
    }

    public func draw(_ operations: [DrawOperation], cancellation: CancelToken?) async -> DrawOutcome {
        await draw(operations, allowingClear: false, cancellation: cancellation)
    }

    public func draw(_ operations: [DrawOperation], allowingClear: Bool,
                     cancellation: CancelToken?) async -> DrawOutcome {
        let outcome = await inner.draw(operations, allowingClear: allowingClear, cancellation: cancellation)
        guard outcome.wrote else { return outcome }
        let applied = allowingClear ? operations : operations.filter { $0.op != DrawOperation.clear }
        let registry = registry, boardID = boardID, mirror = mirror
        let frames = await MainActor.run {
            mirror.changedFrames(boardID: boardID, document: registry.coordinator(for: boardID)?.document)
        }
        Trace.line("whiteboard: sent board=\(boardID.uuidString.prefix(8)) ops=\(applied.count) frames=\(frames.count)"
                   + " moves=\(applied.filter { $0.op == DrawOperation.move }.count)")
        emit(.whiteboard(WhiteboardCommand(boardID: boardID, operations: applied, frames: frames)))
        return outcome
    }
}

struct EngineSnapshotSources: BoardSnapshotSources {
    func reports(board: UUID) -> [Decide.Report] { [] }
    func reportEntries(_ reports: [Decide.Report],
                       resolve: (Address) -> (address: Address, shown: Address?, name: String)) -> [Decide.ReportEntry] {
        []
    }
    func followUpQuestions(in document: String) -> [String] {
        AuthoringFollowUps.questions(in: document)
    }
}

@MainActor
final class EngineWalkSpeaking: WalkSpeaking {
    let walkSpeaker: any Speaker
    init(_ speaker: any Speaker) { walkSpeaker = speaker }
}

@MainActor
final class NoConsents: ConsentAnswering {
    func answerConsentDecision(actionType: String, paramsJSON: String) -> Bool { false }
}
