import Foundation

/// One open board's canvas, as island-writing code sees it.
/// `updateDocument(journal: true)` bumps `revision` once, which an amendment's `previousRevision` check reads.
@MainActor
public protocol IslandSurface: AnyObject {
    var document: CanvasDocument { get }

    /// Journaled, placed beside its parent.
    @discardableResult
    func mintIsland(id: String, type: String, title: String, document: IslandDocument?,
                    parentIslandID: String?, size: BoardSize?, cause: String) -> ApplyResult

    /// `journal: true` bumps the revision and journals; `false` is the mid-stream write. `title` renames in the same write.
    @discardableResult
    func updateDocument(islandID: String, journal: Bool, title: String?,
                        _ mutate: (inout IslandDocument) -> Void) -> ApplyResult

    /// Also removes its edges. Journaled.
    @discardableResult
    func removeIsland(islandID: String) -> ApplyResult

    /// Journaled.
    @discardableResult
    func setMinimized(islandID: String, _ minimized: Bool) -> ApplyResult

    /// Journaled.
    @discardableResult
    func addConversationEdge(from: String, to: String, label: String) -> ApplyResult

    /// `takeCamera` takes the view from a clicked or full-screen island.
    func show(_ address: Address, takeCamera: Bool)

    var islandInViewID: String? { get }

    func parentForNewWorkingIsland(clickedIslandID: String?) -> (parent: String?, rule: IslandParentRule)

    var selectedAnchor: IslandDocument.Anchor? { get }

    /// Called once a question asked of the selection is answered.
    func clearSelection(in islandID: String)

    /// Journaled, like the model's own `draw`.
    @discardableResult
    func applyModelWriteBatch(_ writes: [CanvasWrite], focus: [String]?) -> BatchResult

    /// The island becomes the next turn's default subject.
    func voiceTurnWrote(_ islandID: String)

    /// The header expand button's state (fills the board). Returns whether it is in that state now.
    @discardableResult
    func expandIsland(_ islandID: String) -> Bool

    func islandAmended(_ islandID: String, changed: [String])

    /// Returns how many web hosts were freed.
    func tearDownIslandHosts() -> Int

    /// Side by side. Returns whether the split is on.
    @discardableResult
    func presentSplit(main: String, companion: String) -> Bool
}

/// A board whose canvas is not open has no surface.
@MainActor
public protocol BoardSurfaces: AnyObject {
    func surface(for boardID: UUID) -> (any IslandSurface)?

    /// Also drops its summary, narration, selection, pastes and plan mirrors.
    func unregister(_ boardID: UUID)
}

extension IslandSurface {
    @discardableResult
    public func presentSplit(main: String, companion: String) -> Bool { false }

    @discardableResult
    public func expandIsland(_ islandID: String) -> Bool { false }
}
