import Foundation

/// The decision a turn made and the alternatives it rejected. Parsing degrades to `nil`/`[]`, never an invented answer.
public struct WhyBlock: Codable, Equatable, Sendable {
    /// `nil` when the turn made no real decision (a rename, a formatting pass).
    public var decision: String?
    /// Only options the transcript shows being weighed and rejected. Empty is the common answer.
    public var alternatives: [Alternative]

    public struct Alternative: Codable, Equatable, Sendable {
        public var option: String
        /// As the transcript states it.
        public var ruledOutBy: String

        enum CodingKeys: String, CodingKey {
            case option
            case ruledOutBy = "ruled_out_by"
        }

        public init(option: String, ruledOutBy: String) {
            self.option = option
            self.ruledOutBy = ruledOutBy
        }
    }

    /// What a mechanical turn or an empty window comes back as.
    public static let empty = WhyBlock(decision: nil, alternatives: [])

    public init(decision: String?, alternatives: [Alternative]) {
        self.decision = decision
        self.alternatives = alternatives
    }

    /// Absent fields mean empty, so `{}` or `"decision": null` decode to `.empty` rather than throwing.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        decision = try container.decodeIfPresent(String.self, forKey: .decision)
        alternatives = try container.decodeIfPresent([Alternative].self, forKey: .alternatives) ?? []
    }
}
