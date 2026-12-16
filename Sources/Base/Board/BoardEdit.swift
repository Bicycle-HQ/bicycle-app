import Foundation

// The person's whiteboard edits, classified by `BoardEditClassifier`.

extension Decide {
    /// The change in words for the voice ("added an arrow from A to F").
    public struct BoardEdit: Sendable, Equatable {
        public var address: Address
        public var kind: ChangeKind
        public var words: String

        public init(address: Address, kind: ChangeKind, words: String) {
            self.address = address
            self.kind = kind
            self.words = words
        }
    }
}
