import Foundation

/// Turns text into vectors. Without one, retrieval reads the conversation only.
public protocol Embedding: Sendable {
    /// Fixed per implementation, so an index can be sized before the first call.
    var dimension: Int { get }

    /// One vector per text, in order.
    func embed(_ texts: [String]) async throws -> [[Float]]
}
