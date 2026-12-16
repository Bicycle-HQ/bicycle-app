import Foundation

/// An element the voice cued before it was drawn: the key and the words said right after.
public struct ReservedPart: Sendable, Equatable {
    public let id: String
    public let words: String

    public init(id: String, words: String) {
        self.id = id
        self.words = words
    }
}
