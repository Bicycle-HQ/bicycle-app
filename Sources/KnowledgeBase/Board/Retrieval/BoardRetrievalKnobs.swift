import Foundation

/// Stored values apply only while dev mode is on; otherwise `shipped`, built from the retriever's
/// own defaults. Read once per query.
public struct BoardRetrievalKnobs: Sendable, Equatable {
    public var lexicalLimit: Int
    public var semanticLimit: Int
    /// Cosine similarity.
    public var minimumSimilarity: Double
    public var rrfK: Double
    public var rerankPool: Int
    public var maxPassages: Int
    public var recallPassages: Int

    public init(lexicalLimit: Int, semanticLimit: Int, minimumSimilarity: Double, rrfK: Double,
                rerankPool: Int, maxPassages: Int, recallPassages: Int) {
        self.lexicalLimit = lexicalLimit
        self.semanticLimit = semanticLimit
        self.minimumSimilarity = minimumSimilarity
        self.rrfK = rrfK
        self.rerankPool = rerankPool
        self.maxPassages = maxPassages
        self.recallPassages = recallPassages
    }

    public static let shipped: BoardRetrievalKnobs = {
        let options = BoardRetrievalOptions()
        return BoardRetrievalKnobs(
            lexicalLimit: options.lexicalLimit, semanticLimit: options.semanticLimit,
            minimumSimilarity: Double(options.minimumSimilarity), rrfK: options.fusion.rrfK,
            rerankPool: options.rerankPool, maxPassages: options.maxPassages,
            recallPassages: BoardRetriever.recallPassages)
    }()

    public static func effective(devModeOn: Bool, stored: BoardRetrievalKnobs) -> BoardRetrievalKnobs {
        devModeOn ? stored : .shipped
    }

    // MARK: - Bounds

    public static let limitRange = 1...100
    public static let similarityRange = 0.0...1.0
    public static let rrfKRange = 1.0...200.0
    public static let passageRange = 1...20

    /// Never more than the rerank pool, the larger candidate lane, or 20.
    public var passageCeiling: Int {
        Swift.max(Swift.min(Self.passageRange.upperBound, rerankPool, Swift.max(lexicalLimit, semanticLimit)),
                  Self.passageRange.lowerBound)
    }

    /// Similarity to two places, the fusion constant to a whole number.
    public var bounded: BoardRetrievalKnobs {
        var copy = self
        copy.lexicalLimit = Self.clamp(lexicalLimit, Self.limitRange)
        copy.semanticLimit = Self.clamp(semanticLimit, Self.limitRange)
        copy.rerankPool = Self.clamp(rerankPool, Self.limitRange)
        copy.minimumSimilarity = (Self.clamp(minimumSimilarity, Self.similarityRange) * 100).rounded() / 100
        copy.rrfK = Self.clamp(rrfK, Self.rrfKRange).rounded()
        let ceiling = copy.passageCeiling
        copy.maxPassages = Swift.min(Self.clamp(maxPassages, Self.passageRange), ceiling)
        copy.recallPassages = Swift.min(Self.clamp(recallPassages, Self.passageRange), ceiling)
        return copy
    }

    private static func clamp<T: Comparable>(_ value: T, _ range: ClosedRange<T>) -> T {
        Swift.min(Swift.max(value, range.lowerBound), range.upperBound)
    }

    public func applied(to base: BoardRetrievalOptions) -> BoardRetrievalOptions {
        let knobs = bounded
        var options = base
        options.lexicalLimit = knobs.lexicalLimit
        options.semanticLimit = knobs.semanticLimit
        options.minimumSimilarity = Float(knobs.minimumSimilarity)
        options.fusion.rrfK = knobs.rrfK
        options.rerankPool = knobs.rerankPool
        options.maxPassages = knobs.maxPassages
        options.recallPassages = knobs.recallPassages
        return options
    }

    // MARK: - Storage

    public enum Knob: String, CaseIterable, Sendable {
        case lexicalLimit, semanticLimit, minimumSimilarity, rrfK, rerankPool, maxPassages, recallPassages

        public var storageKey: String { "devRetrieval." + rawValue }

        var keyPath: WritableKeyPath<BoardRetrievalKnobs, Double> {
            switch self {
            case .lexicalLimit: \.lexicalLimitValue
            case .semanticLimit: \.semanticLimitValue
            case .minimumSimilarity: \.minimumSimilarity
            case .rrfK: \.rrfK
            case .rerankPool: \.rerankPoolValue
            case .maxPassages: \.maxPassagesValue
            case .recallPassages: \.recallPassagesValue
            }
        }

        public var isWhole: Bool { self != .minimumSimilarity }
    }

    public subscript(knob: Knob) -> Double {
        get { self[keyPath: knob.keyPath] }
        set { self[keyPath: knob.keyPath] = newValue }
    }

    public func setting(_ knob: Knob, to value: Double) -> BoardRetrievalKnobs {
        var copy = self
        copy[knob] = value
        return copy.bounded
    }

    public static var storageKeys: [String] { Knob.allCases.map(\.storageKey) }

    /// A missing or unreadable row is the shipped value.
    public init(rows: [String: String]) {
        var knobs = BoardRetrievalKnobs.shipped
        for knob in Knob.allCases {
            guard let raw = rows[knob.storageKey],
                  let value = Double(raw.trimmingCharacters(in: .whitespaces)), value.isFinite
            else { continue }
            knobs[knob] = value
        }
        self = knobs.bounded
    }

    public var rows: [String: String] {
        var rows: [String: String] = [:]
        for knob in Knob.allCases {
            rows[knob.storageKey] = knob.isWhole ? String(Int(self[knob])) : String(self[knob])
        }
        return rows
    }

    /// Clamps far outside every bound instead of trapping on a huge value.
    private static func whole(_ value: Double) -> Int {
        Int(Swift.min(Swift.max(value, -1_000_000), 1_000_000).rounded())
    }

    private var lexicalLimitValue: Double {
        get { Double(lexicalLimit) }
        set { lexicalLimit = Self.whole(newValue) }
    }
    private var semanticLimitValue: Double {
        get { Double(semanticLimit) }
        set { semanticLimit = Self.whole(newValue) }
    }
    private var rerankPoolValue: Double {
        get { Double(rerankPool) }
        set { rerankPool = Self.whole(newValue) }
    }
    private var maxPassagesValue: Double {
        get { Double(maxPassages) }
        set { maxPassages = Self.whole(newValue) }
    }
    private var recallPassagesValue: Double {
        get { Double(recallPassages) }
        set { recallPassages = Self.whole(newValue) }
    }
}
