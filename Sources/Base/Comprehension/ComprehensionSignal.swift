import Foundation

/// What a person did with a brief, proposal, PR or topic: the only evidence that anything was learned. Never re-evaluated.
public enum ComprehensionSignal: Codable, Sendable, Equatable {

    /// A gap the reader reported, with where (block id, span or turn). The highest-quality signal.
    case askedAbout(location: String)

    /// A pick from an option set the system needed answered; `because` only when volunteered.
    case chose(option: String, because: String?)

    /// An answer to a known question. Rare on purpose: it is the only shape that scores.
    case answered(correctly: Bool)

    /// The reader fixed something the system got wrong (already a canvas revision). Stronger than any answer.
    case corrected(what: String)
}
