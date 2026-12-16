import Base
import Foundation

/// `relation` is direction-folded plain English ("calls", "called_by") because callers speak it aloud.
public struct GraphNode: Sendable, Equatable, Codable {
    public var symbol: String
    public var kind: String
    public var file: String
    public var relation: String

    public init(symbol: String, kind: String, file: String, relation: String) {
        self.symbol = symbol
        self.kind = kind
        self.file = file
        self.relation = relation
    }
}

/// Every CLI failure lands here, never in a thrown error: a drill-down that cannot reach the graph must decline, not invent.
public enum GraphUnavailable: Error, Sendable, Equatable {
    case binaryMissing
    case timedOut
    case failed(exit: Int32, stderr: String)
    case unparseable
    /// A barge-in: separate from `.timedOut` because the spoken reply differs.
    case cancelled
}

public struct ResolvedSymbol: Sendable, Equatable {
    public var symbol: String
    public var kind: String
    public var file: String

    public init(symbol: String, kind: String, file: String) {
        self.symbol = symbol
        self.kind = kind
        self.file = file
    }
}

public enum Resolution: Sendable, Equatable {
    case one(ResolvedSymbol)
    case ambiguous([ResolvedSymbol])   // several exact-name matches of different kinds/files
    case none
}

/// Every query is a subprocess on the spoken path; the token lets a barge-in kill it instead of stalling the data queue.
public protocol CodeGraphQuerying: Sendable {
    func resolve(label: String, cwd: String, cancellation: CancelToken?)
        async -> Result<Resolution, GraphUnavailable>
    func neighbors(symbol: String, cwd: String, cancellation: CancelToken?)
        async -> Result<[GraphNode], GraphUnavailable>
}

extension CodeGraphQuerying {
    /// A protocol requirement cannot carry a default argument.
    public func resolve(label: String, cwd: String) async -> Result<Resolution, GraphUnavailable> {
        await resolve(label: label, cwd: cwd, cancellation: nil)
    }

    public func neighbors(symbol: String, cwd: String) async -> Result<[GraphNode], GraphUnavailable> {
        await neighbors(symbol: symbol, cwd: cwd, cancellation: nil)
    }
}

/// Answers `.binaryMissing` to every query; for hosts with no `entire` CLI.
public struct NoCodeGraph: CodeGraphQuerying {
    public init() {}

    public func resolve(label: String, cwd: String, cancellation: CancelToken?)
        async -> Result<Resolution, GraphUnavailable> { .failure(.binaryMissing) }

    public func neighbors(symbol: String, cwd: String, cancellation: CancelToken?)
        async -> Result<[GraphNode], GraphUnavailable> { .failure(.binaryMissing) }
}
