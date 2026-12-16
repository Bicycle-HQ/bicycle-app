import Foundation

public enum WorkingMemoryTrace {

    /// ` memory off`, ` memory none`, or ` memory v=<n> <chars> chars` (`v=0` is the unsaved repository seed).
    public static func contextSuffix(enabled: Bool, memoryVersion: Int?, memoryCharacters: Int) -> String {
        guard enabled else { return " memory off" }
        guard let memoryVersion else { return " memory none" }
        return " memory v=\(memoryVersion) \(memoryCharacters) chars"
    }

    public static func conversationLine(boardID: UUID, memoryVersion: Int?) -> String {
        let state = switch memoryVersion {
        case nil: "none"
        case 0?: "seed"
        case let version?: "v=\(version)"
        }
        return "working memory for board=\(boardID.uuidString): \(state)"
    }
}
