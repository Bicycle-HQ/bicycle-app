import Foundation
import Base

/// Typed blocks, not a string: the canvas renders each kind differently and the router needs to
/// know which are speakable.
public struct BriefDocument: Sendable, Equatable {
    public enum CalloutKind: Sendable, Equatable { case verified, notVerified, risk }
    public enum Block: Sendable, Equatable {
        case prose(String)
        case code(language: String?, text: String)
        case callout(kind: CalloutKind, text: String)
        case question(id: String, stem: String, options: [String])
    }
    public let title: String
    public let blocks: [Block]

    public init(title: String, blocks: [Block]) {
        self.title = title
        self.blocks = blocks
    }
}

public protocol BriefComposing: Sendable {
    func compose(from bundle: EvidenceBundle) async throws -> BriefDocument
}
