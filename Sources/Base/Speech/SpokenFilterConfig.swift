import Foundation

/// Every per-reply input of the spoken-text chain, as JSON for the Bicycle server's port. The cue table is excluded.
public struct SpokenFilterConfig: Codable, Sendable, Equatable {
    /// On: `SpokenShapeStream`, plan-echo guard, reply guard and their only-words filter. Off: the only-words filter alone.
    public var shaped: Bool
    /// Plan sentences normalised as `Decide.normalised` does; a reply sentence matching one is not spoken. `shaped` only.
    public var planSentences: [String]
    /// `shaped` only.
    public var replyLimit: ReplyLimit
    /// Naming the recall tool drops what was not yet spoken.
    public var canRecall: Bool
    /// With `canRecall`, text after the first sentence is held until the stream shows whether a recall follows.
    public var holdsUnspokenTail: Bool
    public var chunker: Chunker
    /// The plan sends no agent, so a sentence claiming one is sent is not spoken. `nil`: off. `shaped` only.
    public var agentClaims: AgentClaims?
    /// Guide tour on the board: a `sentences` budget keeps the reply's question. `nil`: off. `shaped` only.
    public var keepsQuestion: Bool?

    public init(shaped: Bool = true, planSentences: [String] = [], replyLimit: ReplyLimit = .none,
                canRecall: Bool = false, holdsUnspokenTail: Bool = true, chunker: Chunker = .bicycle,
                agentClaims: AgentClaims? = nil, keepsQuestion: Bool? = nil) {
        self.shaped = shaped
        self.planSentences = planSentences
        self.replyLimit = replyLimit
        self.canRecall = canRecall
        self.holdsUnspokenTail = holdsUnspokenTail
        self.chunker = chunker
        self.agentClaims = agentClaims
        self.keepsQuestion = keepsQuestion
    }

    enum CodingKeys: String, CodingKey {
        case shaped
        case planSentences = "plan_sentences"
        case replyLimit = "reply_limit"
        case canRecall = "can_recall"
        case holdsUnspokenTail = "holds_unspoken_tail"
        case chunker
        case agentClaims = "agent_claims"
        case keepsQuestion = "keeps_question"
    }

    public struct AgentClaims: Codable, Sendable, Equatable {
        /// `false` is the same as no `agent_claims`.
        public var remove: Bool
        /// Spoken when claims were removed and no sentence was kept. Empty: nothing.
        public var fallback: String

        public init(remove: Bool = true, fallback: String) {
            self.remove = remove
            self.fallback = fallback
        }
    }

    public struct ReplyLimit: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable {
            case none
            /// At most two sentences, then one question, which ends the reply.
            case gist
            case sentences
        }

        public var kind: Kind
        public var count: Int?

        public init(kind: Kind, count: Int? = nil) {
            self.kind = kind
            self.count = count
        }

        public static let none = ReplyLimit(kind: .none)
        public static let gist = ReplyLimit(kind: .gist)
        public static func sentences(_ count: Int) -> ReplyLimit { ReplyLimit(kind: .sentences, count: count) }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(kind, forKey: .kind)
            if let count { try container.encode(count, forKey: .count) } else { try container.encodeNil(forKey: .count) }
        }

        enum CodingKeys: String, CodingKey { case kind, count }
    }

    /// `SpeechChunker`'s inputs. `nil` length means no limit (`Int.max`).
    public struct Chunker: Codable, Sendable, Equatable {
        public var granularity: SpeechGranularity
        /// The first chunk leaves at the last space at or before this, even mid-sentence. Adaptive only.
        public var firstChunkCharacters: Int?
        /// Past this with no sentence end, a chunk leaves at the last space. Adaptive and sentence only.
        public var maximumCharacters: Int?

        public init(granularity: SpeechGranularity, firstChunkCharacters: Int?, maximumCharacters: Int?) {
            self.granularity = granularity
            self.firstChunkCharacters = firstChunkCharacters
            self.maximumCharacters = maximumCharacters
        }

        /// What `SpeechChunker(settings:)` picks for Bicycle on automatic granularity.
        public static let bicycle = Chunker(granularity: .word, firstChunkCharacters: nil, maximumCharacters: nil)

        enum CodingKeys: String, CodingKey {
            case granularity
            case firstChunkCharacters = "first_chunk_characters"
            case maximumCharacters = "maximum_characters"
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(granularity, forKey: .granularity)
            if let firstChunkCharacters { try container.encode(firstChunkCharacters, forKey: .firstChunkCharacters) }
            else { try container.encodeNil(forKey: .firstChunkCharacters) }
            if let maximumCharacters { try container.encode(maximumCharacters, forKey: .maximumCharacters) }
            else { try container.encodeNil(forKey: .maximumCharacters) }
        }
    }
}
