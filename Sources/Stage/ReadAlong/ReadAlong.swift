#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation
import Base

/// When the voice says what is written on the board, the words are highlighted, sentence level
/// only.
public enum ReadAlong {
    /// Nil: read-along is off.
    @MainActor public static var driver: ReadAlongDriver?

    private static let sequence = Counter()

    /// `text` is the sentence as written so far. The plan's `surfaces` are matched first, then those in view.
    public static func sentenceStarted(_ text: String, surfaces: [Surface] = []) {
        let number = sequence.next()
        Task { @MainActor in driver?.receive(number, .sentence(text, surfaces: surfaces)) }
    }

    public enum Surface: Sendable, Hashable {
        case island(SurfaceID)
        /// A draw action can reserve an id before the whiteboard exists, so the kind names it.
        case whiteboard
    }

    public static func surfaces(of plan: Decide.TurnPlan) -> [Surface] {
        var out: [Surface] = []
        for action in plan.actions {
            let surface: Surface
            switch action {
            case let .openIsland(address), let .amend(address):
                surface = .island(address.surface)
            case .draw:
                surface = .whiteboard
            default:
                continue
            }
            if !out.contains(surface) { out.append(surface) }
        }
        return out
    }

    public static func traceName(_ surfaces: [Surface]) -> String {
        guard !surfaces.isEmpty else { return "none" }
        return surfaces.map { surface in
            switch surface {
            case let .island(id): return "island:" + id
            case .whiteboard: return "whiteboard"
            }
        }.joined(separator: ",")
    }

    public static func ended(reason: String) {
        let number = sequence.next()
        Task { @MainActor in driver?.receive(number, .ended(reason: reason)) }
    }

    enum Event {
        case sentence(String, surfaces: [Surface])
        case ended(reason: String)
    }

    /// Each main-actor hop may run late, so a report older than one already handled is dropped.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value
        }
    }
}

/// Off while a walk or the reply's own cues are lit; the plan's surfaces first, then the one in
/// view; first match lit; one highlight at a time.
@MainActor
public final class ReadAlongDriver {
    private let registry: CanvasCoordinatorRegistry
    private let activeBoardID: @MainActor () -> UUID?
    private let loopWalking: @MainActor (UUID) -> Bool

    private struct Lit {
        let boardID: UUID
        let surface: String
        let id: String
        let whiteboard: Bool
    }
    private var lit: Lit?
    private var lastNumber = 0

    public init(registry: CanvasCoordinatorRegistry,
                activeBoardID: @escaping @MainActor () -> UUID?,
                loopWalking: @escaping @MainActor (UUID) -> Bool) {
        self.registry = registry
        self.activeBoardID = activeBoardID
        self.loopWalking = loopWalking
    }

    func receive(_ number: Int, _ event: ReadAlong.Event) {
        guard number > lastNumber else { return }
        lastNumber = number
        switch event {
        case let .sentence(text, surfaces):
            sentenceStarted(text, planned: surfaces)
        case let .ended(reason):
            turnOff(reason: reason)
        }
    }

    private func sentenceStarted(_ text: String, planned: [ReadAlong.Surface]) {
        turnOff(reason: "next_sentence")
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let boardID = activeBoardID(), let coordinator = registry.coordinator(for: boardID) else { return }
        if coordinator.walkHoldsCamera {
            Trace.line("read-along skip reason=whiteboard_walk")
            return
        }
        if loopWalking(boardID) {
            Trace.line("read-along skip reason=loop_walk")
            return
        }
        // The whiteboard and its island id are one surface.
        let sketch = coordinator.sketchIslandID
        func resolved(_ surface: ReadAlong.Surface) -> SurfaceID {
            switch surface {
            case let .island(id): return id
            case .whiteboard: return sketch
            }
        }
        var tried: Set<SurfaceID> = []
        let ordered: [(SurfaceID, String)] = planned.map { (resolved($0), "plan") }
            + Self.surfacesInView(coordinator).map { ($0, "view") }
        for (surface, source) in ordered {
            guard tried.insert(surface).inserted else { continue }
            switch attempt(text, surface: surface, source: source, boardID: boardID, coordinator: coordinator) {
            case .next: continue
            case .done: return
            }
        }
    }

    private enum Attempt {
        case next
        /// Lit, or stopped (cues lit, page not ready).
        case done
    }

    private func attempt(_ text: String, surface: SurfaceID, source: String, boardID: UUID,
                         coordinator: BoardCanvasCoordinator) -> Attempt {
        let sketch = coordinator.sketchIslandID
        let whiteboard = surface == sketch
        let kind = whiteboard ? "whiteboard" : "island"
        let candidates: [ReadAlongMatcher.Candidate]
        if whiteboard {
            guard coordinator.document[sketch]?.kind == .island else { return .next }
            guard coordinator.keptCueIDs.isEmpty, coordinator.parkedCueParts.isEmpty else {
                Trace.line("read-along skip reason=cues_lit surface=whiteboard source=\(source)")
                return .done
            }
            candidates = Self.whiteboardCandidates(coordinator)
        } else {
            guard let document = coordinator.document[surface]?.island?.document?.text, !document.isEmpty else {
                Trace.line("read-along skip reason=no_text surface=island island=\(surface) source=\(source)")
                return .next
            }
            guard (coordinator.keptIslandCues[surface] ?? []).isEmpty else {
                Trace.line("read-along skip reason=cues_lit surface=island island=\(surface) source=\(source)")
                return .done
            }
            candidates = ReadAlongMatcher.islandCandidates(document: document)
        }
        guard !candidates.isEmpty else { return .next }
        let result = ReadAlongMatcher.best(sentence: text, in: candidates)
        Trace.line("read-along match surface=\(kind) island=\(surface) id=\(result.bestID ?? "-")"
                   + " score=\(String(format: "%.2f", result.bestScore))"
                   + " cut=\(String(format: "%.2f", ReadAlongMatcher.cut))"
                   + " outcome=\(result.match == nil ? "none" : "on")"
                   + " words=\(result.spokenWords) candidates=\(candidates.count) source=\(source)")
        guard let match = result.match else { return .next }
        // A page not ready would replay the message later, against a sentence long over.
        guard let host = coordinator.hosts.existingHost(for: surface), case .ready = host.state else {
            Trace.line("read-along skip reason=page_not_ready surface=\(kind) island=\(surface)")
            return .done
        }
        if whiteboard {
            host.send(.readAlongElement(id: match.id))
        } else {
            host.send(.readAlong(blockID: match.id, text: match.text))
        }
        lit = Lit(boardID: boardID, surface: surface, id: match.id, whiteboard: whiteboard)
        Trace.line("read-along highlight on id=\(match.id) surface=\(kind) island=\(surface)"
                   + " source=\(source) reason=sentence_start")
        return .done
    }

    static func surfacesInView(_ coordinator: BoardCanvasCoordinator) -> [SurfaceID] {
        let sketch = coordinator.sketchIslandID
        let inView = coordinator.islandInViewID
        if let inView, inView != sketch,
           let document = coordinator.document[inView]?.island?.document?.text, !document.isEmpty {
            return [inView]
        }
        if inView == nil || inView == sketch, coordinator.document[sketch]?.kind == .island {
            return [sketch]
        }
        return []
    }

    private func turnOff(reason: String) {
        guard let current = lit else { return }
        lit = nil
        guard let coordinator = registry.coordinator(for: current.boardID),
              let host = coordinator.hosts.existingHost(for: current.surface) else {
            Trace.line("read-along highlight off id=\(current.id) reason=\(reason) page=gone")
            return
        }
        if current.whiteboard {
            // `clearShow` fades every kept glow; when a cue or walk lit something since, leave it to their clear.
            guard coordinator.keptCueIDs.isEmpty, coordinator.parkedCueParts.isEmpty,
                  !coordinator.walkHoldsCamera else {
                Trace.line("read-along highlight off id=\(current.id) reason=\(reason) left_to=cues")
                return
            }
            host.send(.clearShow)
        } else {
            host.send(.clearReadAlong)
        }
        Trace.line("read-along highlight off id=\(current.id) reason=\(reason)")
    }

    static func whiteboardCandidates(_ coordinator: BoardCanvasCoordinator) -> [ReadAlongMatcher.Candidate] {
        let sketch = coordinator.sketchIslandID
        guard let island = coordinator.document[sketch] else { return [] }
        let visible = visibleSceneRect(island: island, displaySize: coordinator.canvas.displayFrame(of: island).size)
        var result: [ReadAlongMatcher.Candidate] = []
        for object in coordinator.document.objects.values where object.kind != .island && !object.hidden {
            guard let label = object.label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            if let visible, !visible.contains(BoardPoint(x: object.frame.midX, y: object.frame.midY)) { continue }
            result.append(ReadAlongMatcher.Candidate(id: object.id, text: label))
        }
        // Stable order, so a tie picks the same element each run.
        return result.sorted { $0.id < $1.id }
    }

    /// Excalidraw draws scene point p at `(p + scroll) × zoom`. Nil when the viewport is unknown.
    static func visibleSceneRect(island: CanvasObject, displaySize: BoardSize) -> BoardRect? {
        guard let state = island.island?.scene?.appState, state.isUsable, state.zoom > 0,
              displaySize.width > 0, displaySize.height > 0 else { return nil }
        return BoardRect(x: -state.scrollX, y: -state.scrollY,
                         width: displaySize.width / state.zoom, height: displaySize.height / state.zoom)
    }
}
