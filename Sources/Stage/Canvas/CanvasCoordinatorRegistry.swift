import Foundation
import Base
import KnowledgeBase

/// The seam between the voice pipeline and the view-owned `BoardCanvasCoordinator`s, held weakly.
/// The mirrored rows are read off the main actor by the prompt builder, under one `NSLock`.
public final class CanvasCoordinatorRegistry: @unchecked Sendable {
    private final class WeakBox { weak var coordinator: BoardCanvasCoordinator?; init(_ c: BoardCanvasCoordinator) { coordinator = c } }

    private let lock = NSLock()
    private var boxes: [UUID: WeakBox] = [:]
    private var summaries: [UUID: String] = [:]
    /// Each sentence carries its arrival time; see `expireNarration(for:)`.
    private struct Narration { let sentence: String; let at: Date }
    private var narrations: [UUID: [Narration]] = [:]
    private struct Selection {
        let anchor: IslandDocument.Anchor?
        let text: String?
        let sketch: [SketchSelection]
    }
    private var selections: [UUID: Selection] = [:]
    private var laser: [UUID: LaserMarks] = [:]
    private var laserHolds: Set<UUID> = []
    public var onLaserReleased: (@Sendable () -> Void)?
    private var pastes: [UUID: [PastedItem]] = [:]
    /// Told after the lock is released, on whatever thread made the change.
    private var pasteObserver: (@Sendable (UUID) -> Void)?
    /// Mirrored because `ConfirmationGate` reads it from a nonisolated closure and `coordinator(for:)` is `@MainActor`.
    private var plans: [UUID: DrawnPlan] = [:]
    private var mirrors: [UUID: BoardContextMirror] = [:]
    /// Main actor only; held weakly.
    private final class WeakObserver {
        weak var observer: (any BoardEventObserver)?
        init(_ observer: any BoardEventObserver) { self.observer = observer }
    }
    private var observers: [UUID: [WeakObserver]] = [:]
    private static let narrationLimit = 5
    static let pasteLimit = 5

    /// Long enough to draw, say hello, then ask about the drawing; short enough to forget a change from minutes ago.
    public static let narrationRetention: TimeInterval = 90

    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = Date.init) {
        self.now = now
    }

    @MainActor
    public func register(_ coordinator: BoardCanvasCoordinator, for boardID: UUID) {
        lock.lock(); defer { lock.unlock() }
        boxes[boardID] = WeakBox(coordinator)
        mirrors[boardID] = coordinator.contextMirror
        coordinator.boardEvents = self
    }

    @MainActor
    public func unregister(_ boardID: UUID) {
        lock.lock()
        boxes[boardID] = nil
        summaries[boardID] = nil
        narrations[boardID] = nil
        selections[boardID] = nil
        laser[boardID] = nil
        let hadPastes = pastes.removeValue(forKey: boardID) != nil
        plans[boardID] = nil
        mirrors[boardID] = nil
        let observer = pasteObserver
        lock.unlock()
        if hadPastes { observer?(boardID) }
    }

    public func contextMirror(for boardID: UUID) -> BoardContextMirror? {
        lock.lock(); defer { lock.unlock() }
        return mirrors[boardID]
    }

    @MainActor
    public func coordinator(for boardID: UUID) -> BoardCanvasCoordinator? {
        lock.lock(); defer { lock.unlock() }
        return boxes[boardID]?.coordinator
    }

    /// Tracing only. Counts boxes, not live coordinators: a box with a nil reference counts until `unregister`.
    public func registeredCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return boxes.count
    }

    public func updateSummary(_ text: String?, for boardID: UUID) {
        lock.lock(); defer { lock.unlock() }
        summaries[boardID] = (text?.isEmpty == false) ? text : nil
    }

    public func summary(for boardID: UUID) -> String? {
        lock.lock(); defer { lock.unlock() }
        return summaries[boardID]
    }

    // MARK: - Selection

    public func updateSelection(
        anchor: IslandDocument.Anchor?, text: String?,
        sketch: [SketchSelection], for boardID: UUID
    ) {
        lock.lock(); defer { lock.unlock() }
        // Nothing selected keeps no row, so never-selected and just-cleared read the same.
        if anchor == nil, sketch.isEmpty {
            selections[boardID] = nil
        } else {
            selections[boardID] = Selection(anchor: anchor, text: text, sketch: sketch)
        }
    }

    public func islandSelection(for boardID: UUID) -> (anchor: IslandDocument.Anchor, text: String?)? {
        lock.lock(); defer { lock.unlock() }
        guard let anchor = selections[boardID]?.anchor else { return nil }
        return (anchor, selections[boardID]?.text)
    }

    public func sketchSelection(for boardID: UUID) -> [SketchSelection] {
        lock.lock(); defer { lock.unlock() }
        return selections[boardID]?.sketch ?? []
    }

    // MARK: - The laser (pointing while speaking)

    public func updateLaser(_ marks: LaserMarks?, holdsEvents: Bool = false, for boardID: UUID) {
        lock.lock()
        laser[boardID] = marks
        let held = !laserHolds.isEmpty
        if holdsEvents { laserHolds.insert(boardID) } else { laserHolds.remove(boardID) }
        let released = held && laserHolds.isEmpty
        let callback = onLaserReleased
        lock.unlock()
        if released { callback?() }
    }

    public var laserHoldsEvents: Bool {
        lock.lock(); defer { lock.unlock() }
        return !laserHolds.isEmpty
    }

    public func laserMarks(for boardID: UUID) -> LaserMarks? {
        lock.lock(); defer { lock.unlock() }
        return laser[boardID]
    }

    // MARK: - The drawn plan

    public func updateDrawnPlan(_ plan: DrawnPlan?, for boardID: UUID) {
        lock.lock(); defer { lock.unlock() }
        plans[boardID] = (plan?.isEmpty == false) ? plan : nil
    }

    /// Narrowed under the one lock that holds both halves, so a selection cannot name nodes the
    /// plan no longer has.
    public func drawnPlan(for boardID: UUID) -> DrawnPlan? {
        lock.lock(); defer { lock.unlock() }
        guard let plan = plans[boardID] else { return nil }
        let selected = Set((selections[boardID]?.sketch ?? []).map(\.id))
        let narrowed = plan.narrowed(to: selected)
        return narrowed.isEmpty ? nil : narrowed
    }

    // MARK: - Paste

    /// Bounded to `pasteLimit`; `nil` clears the list (the voice model passes it when the conversation ends).
    public func updatePastedItem(_ item: PastedItem?, for boardID: UUID) {
        lock.lock()
        if let item {
            var items = pastes[boardID] ?? []
            items.append(item)
            if items.count > Self.pasteLimit {
                items.removeFirst(items.count - Self.pasteLimit)
            }
            pastes[boardID] = items
        } else {
            pastes[boardID] = nil
        }
        let observer = pasteObserver
        lock.unlock()
        observer?(boardID)
    }

    /// The × on a paste chip. Returns the paste removed, or `nil`.
    @discardableResult
    public func removePastedItem(id: UUID, for boardID: UUID) -> PastedItem? {
        lock.lock()
        guard var items = pastes[boardID], let index = items.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return nil
        }
        let removed = items.remove(at: index)
        pastes[boardID] = items.isEmpty ? nil : items
        let observer = pasteObserver
        lock.unlock()
        observer?(boardID)
        return removed
    }

    public func observePastes(_ observer: @escaping @Sendable (UUID) -> Void) {
        lock.lock(); defer { lock.unlock() }
        pasteObserver = observer
    }

    public func pastedItem(for boardID: UUID) -> PastedItem? {
        lock.lock(); defer { lock.unlock() }
        return pastes[boardID]?.last
    }

    public func pastedItems(for boardID: UUID) -> [PastedItem] {
        lock.lock(); defer { lock.unlock() }
        return pastes[boardID] ?? []
    }

    /// Keeps the last `narrationLimit`, oldest dropped.
    public func appendNarration(_ sentence: String, for boardID: UUID) {
        let stamp = now()
        lock.lock(); defer { lock.unlock() }
        var sentences = narrations[boardID] ?? []
        sentences.append(Narration(sentence: sentence, at: stamp))
        if sentences.count > Self.narrationLimit {
            sentences.removeFirst(sentences.count - Self.narrationLimit)
        }
        narrations[boardID] = sentences
    }

    public func narration(for boardID: UUID) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return (narrations[boardID] ?? []).map(\.sentence)
    }

    /// Drops sentences older than `narrationRetention`. Age decides, not a commit: a turn can
    /// commit without using the drawing's sentence.
    public func expireNarration(for boardID: UUID) {
        let cutoff = now().addingTimeInterval(-Self.narrationRetention)
        lock.lock(); defer { lock.unlock() }
        guard let sentences = narrations[boardID] else { return }
        let kept = sentences.filter { $0.at > cutoff }
        narrations[boardID] = kept.isEmpty ? nil : kept
    }
}

// MARK: - Board ports

extension CanvasCoordinatorRegistry: BoardSurfaces {
    @MainActor
    public func surface(for boardID: UUID) -> (any IslandSurface)? {
        coordinator(for: boardID)
    }
}

extension CanvasCoordinatorRegistry: BoardEvents {
    @MainActor
    public func addObserver(_ observer: any BoardEventObserver, board boardID: UUID) {
        lock.lock(); defer { lock.unlock() }
        var list = (observers[boardID] ?? []).filter { $0.observer != nil }
        guard !list.contains(where: { $0.observer === observer }) else {
            observers[boardID] = list
            return
        }
        list.append(WeakObserver(observer))
        observers[boardID] = list
    }

    @MainActor
    func publish(_ event: BoardEvent, board boardID: UUID) {
        lock.lock()
        let live = (observers[boardID] ?? []).compactMap(\.observer)
        lock.unlock()
        for observer in live { observer.boardEvent(event, board: boardID) }
    }
}

extension CanvasCoordinatorRegistry: BoardContextMirrorReading {}
