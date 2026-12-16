import Foundation

/// A proposed edit to a session's `MetadataBlock`. `field` is `architecture`, `keyDecisions`, `invariants` or
/// `openQuestions`. `add`: `text`. `amend`: `id` and new `text`. `retire`: `id` and `text` as the reason.
/// `source` always passes through `SourceResolver` before it is trusted.
public struct MetadataOp: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case add
        case amend
        case retire
    }

    public let kind: Kind
    public let field: String
    public let id: String?
    public let text: String?
    public let source: String

    public init(kind: Kind, field: String, id: String? = nil, text: String? = nil, source: String) {
        self.kind = kind
        self.field = field
        self.id = id
        self.text = text
        self.source = source
    }
}
