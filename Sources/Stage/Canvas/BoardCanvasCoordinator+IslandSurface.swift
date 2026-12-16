import Foundation
import Base

// The coordinator is the board's `IslandSurface`; these members forward to `canvas`, `contextMirror` and `hosts`.
extension BoardCanvasCoordinator: IslandSurface {
    public func show(_ address: Address, takeCamera: Bool) {
        canvas.show(address, takeCamera: takeCamera)
    }

    public var islandInViewID: String? { canvas.islandInViewID }

    public func voiceTurnWrote(_ islandID: String) {
        contextMirror.voiceTurnWrote(islandID)
    }

    @discardableResult
    public func expandIsland(_ islandID: String) -> Bool {
        presentIsland(islandID)
    }

    public func islandAmended(_ islandID: String, changed: [String]) {
        contextMirror.amended(islandID, changed: changed)
    }

    public func tearDownIslandHosts() -> Int {
        let islands = hosts.islandIDs
        for islandID in islands { hosts.remove(islandID: islandID) }
        return islands.count
    }
}
