import Base
import Foundation

/// The board half of the central record, read by `BoardContextProvider` once per turn. Lock-backed:
/// written on the main actor, read from the voice pipeline's nonisolated closures.
public final class BoardContextMirror: @unchecked Sendable {

    public struct Snapshot: Sendable, Equatable {
        public var objects: [CanvasObject]
        public var provenance: [String: BoardContextBuilder.Provenance]
        public var changes: ChangeLog
    }

    private let lock = NSLock()
    private var objects: [CanvasObject] = []
    private var provenance: [String: BoardContextBuilder.Provenance] = [:]
    private var changeLog: ChangeLog
    private var islandInView: String?
    private var patches: [String: [String]] = [:]
    private var sketchSelection: [String] = []
    private var whiteboardLitIDs: [String] = []
    /// Kept across `reset`, which a board's reopen calls with the same islands.
    private var voiceTurnIsland: String?
    private var editingSurface: String?

    public init(cap: Int = ChangeLog.defaultCap) {
        changeLog = ChangeLog(cap: cap)
    }

    public func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return Snapshot(objects: objects, provenance: provenance, changes: changeLog)
    }

    public func reset(objects: [CanvasObject], journal: [JournalEvent]) {
        let folded = BoardContextBuilder.provenance(fromJournal: journal)
        lock.lock(); defer { lock.unlock() }
        self.objects = objects
        provenance = folded
        // An amendment's patches belong to the session that made them.
        patches = [:]
    }

    /// `appended` is `nil` for an unjournaled write.
    public func update(objects: [CanvasObject], appended event: JournalEvent?) {
        lock.lock(); defer { lock.unlock() }
        self.objects = objects
        if let event { BoardContextBuilder.fold(event, into: &provenance) }
        // A removed island's patches go with it.
        if !patches.isEmpty {
            let ids = Set(objects.map(\.id))
            patches = patches.filter { ids.contains($0.key) }
        }
    }

    // MARK: - Cue targets

    public func islandInViewChanged(_ id: String?) {
        lock.lock(); defer { lock.unlock() }
        islandInView = id
    }

    public var islandInViewID: String? {
        lock.lock(); defer { lock.unlock() }
        return islandInView
    }

    public func editingChanged(focus: String?, caretSurface: String?) {
        lock.lock(); defer { lock.unlock() }
        editingSurface = focus ?? caretSurface
    }

    public var editingSurfaceID: String? {
        lock.lock(); defer { lock.unlock() }
        return editingSurface
    }

    /// It is the default subject of the next turn.
    public func voiceTurnWrote(_ islandID: String) {
        lock.lock(); defer { lock.unlock() }
        voiceTurnIsland = islandID
    }

    public var subjectIslandID: String? {
        lock.lock(); defer { lock.unlock() }
        guard let id = voiceTurnIsland,
              objects.contains(where: { $0.id == id && $0.kind == .island }) else { return nil }
        return id
    }

    public func amended(_ islandID: String, changed blockIDs: [String]) {
        lock.lock(); defer { lock.unlock() }
        patches[islandID] = blockIDs
    }

    public func sketchSelectionChanged(_ ids: [String]) {
        lock.lock(); defer { lock.unlock() }
        sketchSelection = ids
    }

    public func whiteboardLit(_ ids: [String]) {
        lock.lock(); defer { lock.unlock() }
        whiteboardLitIDs = ids
    }

    /// Lets the board state say which drawing is the latest.
    public var lastWhiteboardLit: [String] {
        lock.lock(); defer { lock.unlock() }
        return whiteboardLitIDs
    }

    /// The ids the voice model may point at this turn, on one surface: a whiteboard turn's
    /// whiteboard, else the anchor document island, else the island in view.
    public func cueTable(anchor: TurnAnchor?, whiteboardTurn: Bool = false) -> CueTable? {
        lock.lock()
        let objects = self.objects
        let inView = islandInView
        let patches = self.patches
        let selection = sketchSelection
        let lit = whiteboardLitIDs
        lock.unlock()
        let sketchID = objects.first { $0.kind == .island
            && $0.island?.islandType == NativeIslandCatalog.excalidraw.type }?.id
            ?? NativeIslandCatalog.excalidraw.objectID
        func whiteboard(reserving: Bool) -> CueTable {
            CueTable.whiteboard(sketchID, objects: objects, selected: selection, lit: lit, reserving: reserving)
        }
        if whiteboardTurn { return whiteboard(reserving: true) }
        for id in [anchor?.islandID, inView].compactMap({ $0 }) {
            if id == sketchID {
                let table = whiteboard(reserving: false)
                return table.isEmpty ? nil : table
            }
            guard let object = objects.first(where: { $0.id == id && $0.kind == .island }),
                  let text = object.island?.document?.text,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let table = CueTable.island(id, document: text,
                                        anchorBlockID: anchor?.islandID == id ? anchor?.blockID : nil,
                                        patches: patches[id] ?? [])
            return table.isEmpty ? nil : table
        }
        return nil
    }

    public func record(_ event: ChangeLog.Event) {
        lock.lock(); defer { lock.unlock() }
        changeLog.record(event)
    }

    public func topicChanged(to topic: String?) {
        lock.lock(); defer { lock.unlock() }
        changeLog.topicChanged(to: topic)
    }

    public func movedAfter(_ id: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return Self.movedAfter(id, in: objects)
    }

    // MARK: - Where a moved object now sits

    /// Nearest upstream neighbour by edge, else the nearest labelled object left of or above it.
    public static func movedAfter(_ id: String, in objects: [CanvasObject]) -> String? {
        let visible = objects.filter { !$0.hidden }
        guard let moved = visible.first(where: { $0.id == id }) else { return nil }
        let labels = Dictionary(visible.compactMap { object in object.label.map { (object.id, $0) } },
                                uniquingKeysWith: { first, _ in first })

        let upstream = visible
            .filter { $0.kind == .edge && $0.edge?.to == id }
            .sorted { $0.id < $1.id }
            .compactMap { $0.edge.flatMap { labels[$0.from] } }
        if let first = upstream.first { return first }

        let center = BoardPoint(x: moved.frame.midX, y: moved.frame.midY)
        let candidates = visible.filter { other in
            guard other.id != id, other.label != nil, other.kind != .edge,
                  other.kind != .island, other.kind != .note else { return false }
            return other.frame.midX < center.x || other.frame.midY < center.y
        }
        let nearest = candidates.min { a, b in
            let da = hypot(a.frame.midX - center.x, a.frame.midY - center.y)
            let db = hypot(b.frame.midX - center.x, b.frame.midY - center.y)
            return da == db ? a.id < b.id : da < db
        }
        return nearest?.label
    }
}
