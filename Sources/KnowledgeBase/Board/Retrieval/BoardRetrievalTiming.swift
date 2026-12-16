import Foundation

/// Where one retrieval's time went, logged as one line. The lanes run concurrently, so steps can
/// sum to more than `total`.
public struct BoardRetrievalTiming: Sendable, Equatable {
    public var wait: Duration = .zero
    public var fts: Duration = .zero
    public var embed: Duration = .zero
    public var vectors: Duration = .zero
    public var scan: Duration = .zero
    public var fuse: Duration = .zero
    public var total: Duration = .zero
    public var passages = 0
    public var vectorCount = 0
    public var ftsSource: BoardLexicalSource = .off
    /// 0–1; `nil` when nothing reranked or the rerank kept the fused order.
    public var rerankTop: Double?

    public init() {}

    public static let linePrefix = "board retrieval timing"

    /// In milliseconds.
    public var line: String {
        "\(Self.linePrefix) wait=\(Self.ms(wait)) fts=\(Self.ms(fts)) fts_source=\(ftsSource.rawValue) "
            + "embed=\(Self.ms(embed)) "
            + "vectors=\(Self.ms(vectors)) scan=\(Self.ms(scan)) fuse=\(Self.ms(fuse)) total=\(Self.ms(total)) "
            + "passages=\(passages) scanned=\(vectorCount)"
    }

    public static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }

    public static func ms(_ duration: Duration) -> String {
        String(format: "%.1fms", milliseconds(duration))
    }
}

extension Array where Element == BoardPassage {
    public var topRerankScore: Double? { compactMap(\.rerankScore).max() }
}

/// Read `current` before handing work to another queue: a task-local is not visible there.
public final class BoardRetrievalProbe: @unchecked Sendable {
    @TaskLocal public static var current: BoardRetrievalProbe?

    private let lock = NSLock()
    private var waited: Duration = .zero

    public init() {}

    public func addWait(_ duration: Duration) {
        lock.lock(); waited += duration; lock.unlock()
    }

    public var wait: Duration {
        lock.lock(); defer { lock.unlock() }
        return waited
    }
}
