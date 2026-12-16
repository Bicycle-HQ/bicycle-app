import Foundation

// Read by Decide's edit response gate, the Stage coordinator's trace line and the app.

extension Decide.ChangeKind {
    /// `added_edge`, `moved_small`, ….
    public var traceName: String {
        switch self {
        case let .added(element): "added_" + element.rawValue
        case let .deleted(element): "deleted_" + element.rawValue
        case .movedIntoGroup: "moved_into_group"
        case .movedOutOfGroup: "moved_out_of_group"
        case let .moved(small): small ? "moved_small" : "moved_large"
        case .resized: "resized"
        case .restyled: "restyled"
        case .renamed: "renamed"
        case .rewired: "rewired"
        }
    }

    /// For naming the most meaningful change of a batch first. 0 for a cosmetic one.
    public var meaningRank: Int {
        switch self {
        case .deleted(.node): 8
        case .added(.edge): 7
        case .added(.node): 6
        case .deleted(.edge): 5
        case .rewired: 4
        case .movedIntoGroup: 3
        case .movedOutOfGroup: 2
        case .renamed: 1
        case .moved, .resized, .restyled: 0
        }
    }
}
