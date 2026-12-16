import Foundation

// `EditableDocumentEditor` (Stage) calls it; `BlockEditComposer` (Compose) implements it on the voice route.

public struct BlockEditInput: Sendable, Equatable {
    public enum Mode: Sendable, Equatable {
        /// The composer cleans up the words.
        case dictate
        /// `selected` is the highlighted passage, if any.
        case instruct(selected: String?)
    }

    public var mode: Mode
    /// When the edit started.
    public var blockMarkdown: String
    /// Without its `#`.
    public var section: String?
    public var words: String
    /// Not sent to the model; the rewrite is checked against it so it cannot repeat other blocks.
    public var documentMarkdown: String
    /// For spelling.
    public var terms: [String]
    public var conversation: [ConversationMessage]
    /// `nil` keeps its shape.
    public var shape: JevAnswers.BlockShape?

    public init(mode: Mode, blockMarkdown: String, section: String?, words: String, documentMarkdown: String,
                terms: [String] = [], conversation: [ConversationMessage] = [], shape: JevAnswers.BlockShape? = nil) {
        self.shape = shape == .keep ? nil : shape
        self.mode = mode
        self.blockMarkdown = blockMarkdown
        self.section = section
        self.words = words
        self.documentMarkdown = documentMarkdown
        self.terms = terms
        self.conversation = conversation
    }
}

public protocol BlockEditComposing: Sendable {
    /// Dictate: the cleaned words only. Instruct: the block's new Markdown. `nil` on failure or timeout.
    func compose(_ input: BlockEditInput) async -> String?
}
