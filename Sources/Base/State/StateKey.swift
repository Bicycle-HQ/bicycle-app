import Foundation

// Keys of the app-global conversation store. The store itself is `Runtime.InMemoryStateStore`.

/// The raw value is the key's prefix.
public enum StateEntityKind: String, Sendable, Hashable, CaseIterable, Codable {
    case session
    case signal
    case turn
    case question = "q"
    case run
    case task
    case offer
    case island
    case walk
    case speaker
    case deep
    case index
}

/// `<entity>:<scope>:<id>`, e.g. `q:cee39d8f:556049f3`. The scope is the shard, so a transaction never spans two boards.
public struct StateKey: Hashable, Sendable, Codable, CustomStringConvertible, Comparable {
    public enum Scope: Hashable, Sendable, Codable, CustomStringConvertible {
        case board(UUID)
        /// The floor belongs to the speaker, not a board.
        case device(String)
        case app

        /// Eight characters for a board, the device name, or `app`.
        public var description: String {
            switch self {
            case let .board(id): String(id.uuidString.lowercased().prefix(8))
            case let .device(name): name
            case .app: "app"
            }
        }

        public var board: UUID? {
            if case let .board(id) = self { return id }
            return nil
        }
    }

    public let entity: StateEntityKind
    public let scope: Scope
    public let id: String

    public init(_ entity: StateEntityKind, _ scope: Scope, _ id: String) {
        self.entity = entity
        self.scope = scope
        self.id = id
    }

    public var description: String {
        id.isEmpty ? "\(entity.rawValue):\(scope)" : "\(entity.rawValue):\(scope):\(id)"
    }

    public static func < (lhs: StateKey, rhs: StateKey) -> Bool { lhs.description < rhs.description }

    public static func short(_ id: UUID) -> String { String(id.uuidString.lowercased().prefix(8)) }

    // MARK: Builders (call sites never spell a key)

    public static func session(board: UUID) -> StateKey { StateKey(.session, .board(board), "") }
    public static func signal(_ name: String, board: UUID) -> StateKey { StateKey(.signal, .board(board), name) }
    public static func turn(_ op: UUID, board: UUID) -> StateKey { StateKey(.turn, .board(board), op.uuidString.lowercased()) }
    public static func question(_ id: UUID, board: UUID) -> StateKey { StateKey(.question, .board(board), id.uuidString.lowercased()) }
    public static func run(_ id: UUID, board: UUID) -> StateKey { StateKey(.run, .board(board), id.uuidString.lowercased()) }
    public static func offer(board: UUID) -> StateKey { StateKey(.offer, .board(board), "") }
    public static func island(_ id: String, board: UUID) -> StateKey { StateKey(.island, .board(board), id) }
    public static func walk(_ island: String, board: UUID) -> StateKey { StateKey(.walk, .board(board), island) }
    public static func speaker(device: String) -> StateKey { StateKey(.speaker, .device(device), "") }
    public static func deep(board: UUID) -> StateKey { StateKey(.deep, .board(board), "") }
    /// e.g. `run:<id>:owns`.
    public static func index(_ name: String, _ scope: Scope) -> StateKey { StateKey(.index, scope, name) }
    public static func runOwns(_ run: UUID, board: UUID) -> StateKey { .index("run:\(run.uuidString.lowercased()):owns", .board(board)) }
    public static func ownedQuestions(board: UUID) -> StateKey { .index("q:owned", .board(board)) }
}

/// `*` matches any run of characters, `?` one, against `StateKey.description`.
public struct KeyPattern: Hashable, Sendable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let pattern: String
    public init(_ pattern: String) { self.pattern = pattern }
    public init(stringLiteral value: String) { pattern = value }
    public var description: String { pattern }

    public static let all = KeyPattern("*")

    /// e.g. `q:cee39d8f:*`.
    public static func entity(_ entity: StateEntityKind, _ scope: StateKey.Scope) -> KeyPattern {
        KeyPattern("\(entity.rawValue):\(scope)*")
    }

    public static func key(_ key: StateKey) -> KeyPattern { KeyPattern(key.description) }

    public func matches(_ key: StateKey) -> Bool { Self.glob(Array(pattern.utf8), Array(key.description.utf8)) }

    private static func glob(_ p: [UInt8], _ s: [UInt8]) -> Bool {
        var pi = 0, si = 0, star = -1, mark = 0
        while si < s.count {
            if pi < p.count, p[pi] == UInt8(ascii: "?") || p[pi] == s[si] {
                pi += 1; si += 1
            } else if pi < p.count, p[pi] == UInt8(ascii: "*") {
                star = pi; mark = si; pi += 1
            } else if star >= 0 {
                pi = star + 1; mark += 1; si = mark
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == UInt8(ascii: "*") { pi += 1 }
        return pi == p.count
    }
}
