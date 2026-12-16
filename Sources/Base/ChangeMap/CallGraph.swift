import Foundation

// The call graph the change map is laid out over, as values; the web build lays out with an empty graph.

/// A symbol the graph found: a function, method or type, with its lines.
public struct GraphSymbol: Sendable, Equatable {
    public var id: String
    public var kind: String
    public var name: String
    public var path: String
    public var startLine: Int
    public var endLine: Int

    public init(id: String, kind: String, name: String, path: String, startLine: Int, endLine: Int) {
        self.id = id
        self.kind = kind
        self.name = name
        self.path = path
        self.startLine = startLine
        self.endLine = endLine
    }
}

/// A call (or construction) from one symbol, or a file's top level, to another.
public struct GraphCall: Sendable, Equatable {
    public var from: String
    public var to: String
    public var confidence: Double

    public init(from: String, to: String, confidence: Double) {
        self.from = from
        self.to = to
        self.confidence = confidence
    }
}

public struct CallGraph: Sendable {
    public var symbols: [String: GraphSymbol] = [:]
    public var calls: [GraphCall] = []
    /// True when the time limit stopped the graph before it finished.
    public var partial = false

    public init(symbols: [String: GraphSymbol] = [:], calls: [GraphCall] = [], partial: Bool = false) {
        self.symbols = symbols
        self.calls = calls
        self.partial = partial
    }
}
