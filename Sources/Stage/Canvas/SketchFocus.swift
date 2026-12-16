import Foundation
import Base

/// `show`, not focus: moving the camera is for the eye; taking the trackpad is a click's job.
public struct RegistrySketchFocus: Sendable {
    private let registry: CanvasCoordinatorRegistry
    private let boardID: UUID?

    public init(registry: CanvasCoordinatorRegistry, boardID: UUID?) {
        self.registry = registry
        self.boardID = boardID
    }

    public func focusSketch() async {
        await focusDrawing(around: [])
    }

    /// The view fits the drawing holding `parts` (empty: the last drawn), maximizing if too small.
    public func focusDrawing(around parts: [String]) async {
        await MainActor.run {
            guard let boardID, let coordinator = registry.coordinator(for: boardID) else { return }
            // Every caller is a voice-requested drawing, so it takes the camera from a clicked or full-screen island.
            coordinator.focusDrawing(around: parts)
        }
    }
}

/// Never blocks: a surface not on the board drops the cue; an island holding the camera keeps it and the block is marked.
public enum RegistryCueFiring {
    /// A cue for any board but the one on screen is dropped, so a board's camera never moves behind the person's back.
    public static func make(registry: CanvasCoordinatorRegistry, boardID: UUID?,
                            activeBoardID: (@MainActor @Sendable () -> UUID?)? = nil)
        -> @Sendable (Address) -> Void {
        { address in
            Task { @MainActor in
                let active = activeBoardID.map { $0() } ?? boardID
                fire(address, registry: registry, boardID: boardID, activeBoardID: active)
            }
        }
    }

    public static func makeCodeLine(registry: CanvasCoordinatorRegistry, boardID: UUID?)
        -> @Sendable (Int?) -> Void {
        { line in
            Task { @MainActor in
                guard let boardID, let islandID = ExplainCodeIslands.latest[boardID],
                      let host = registry.coordinator(for: boardID)?.hosts.existingHost(for: islandID) else { return }
                host.send(.codeLine(line))
            }
        }
    }

    /// A walk holds the whiteboard camera on its whole drawing, so a cue glows without moving it.
    public static func makeWalkCamera(registry: CanvasCoordinatorRegistry, boardID: UUID?)
        -> @Sendable (Address, Bool, [String]) -> Void {
        { root, hold, parts in
            Task { @MainActor in
                guard let boardID, let coordinator = registry.coordinator(for: boardID),
                      root.surface == coordinator.sketchIslandID else { return }
                coordinator.walkCamera(hold: hold, parts: parts)
            }
        }
    }

    public static func makeWalkStep(registry: CanvasCoordinatorRegistry, boardID: UUID?)
        -> @Sendable (Address, Bool) -> Void {
        { root, applying in
            Task { @MainActor in
                guard let boardID, let coordinator = registry.coordinator(for: boardID),
                      root.surface == coordinator.sketchIslandID else { return }
                coordinator.walkStepApplying(applying)
            }
        }
    }

    @MainActor @discardableResult
    static func fire(_ address: Address, registry: CanvasCoordinatorRegistry, boardID: UUID?,
                     activeBoardID: UUID?) -> Bool {
        // A window control is circled in the window's overlay, whichever board is on screen.
        if let key = ControlPointer.key(of: address) {
            let shown = ControlPointer.point?(key) ?? false
            Trace.line("cue pointer control=\(key) shown=\(shown)")
            return shown
        }
        guard let boardID, let coordinator = registry.coordinator(for: boardID) else { return false }
        guard activeBoardID == boardID else {
            Trace.line(
                "cue dropped surface=\(address.surface) part=\(address.part ?? "-") — board not active")
            return false
        }
        guard coordinator.showCue(address) else {
            Trace.line(
                "cue dropped surface=\(address.surface) part=\(address.part ?? "-") — not on the board")
            return false
        }
        return true
    }

    /// Not gated on the board being on screen: its old cues are stale either way.
    public static func makeReset(registry: CanvasCoordinatorRegistry, boardID: UUID?)
        -> @Sendable (CueReset) -> Void {
        { reason in
            Task { @MainActor in
                guard let boardID, let coordinator = registry.coordinator(for: boardID) else { return }
                coordinator.resetCues(reason)
            }
        }
    }
}
