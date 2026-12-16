import Base
import Foundation

/// The registry's per-board mirrors, read from nonisolated code. Every member is a lock-guarded read safe from any thread.
public protocol BoardContextMirrorReading: Sendable {
    func contextMirror(for boardID: UUID) -> BoardContextMirror?
    func pastedItems(for boardID: UUID) -> [PastedItem]
    /// `nil` when the board's canvas has not been opened this launch.
    func summary(for boardID: UUID) -> String?
}
