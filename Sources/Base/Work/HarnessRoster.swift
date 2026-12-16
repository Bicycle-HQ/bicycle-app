import Foundation

/// The dispatchable harnesses, the default, and what is said about each. `HarnessRosterTests` keeps it in step
/// with `HarnessRegistry`.
public struct HarnessRoster: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let id: HarnessID
        public let displayName: String
        public let departureSentence: String?

        public init(id: HarnessID, displayName: String, departureSentence: String?) {
            self.id = id
            self.displayName = displayName
            self.departureSentence = departureSentence
        }
    }

    public let entries: [Entry]
    public let defaultID: HarnessID

    public init(_ entries: [Entry], default defaultID: HarnessID) {
        self.entries = entries
        self.defaultID = defaultID
    }

    /// The built-ins, then the agents the person added; read on every use so a change in Settings applies at once.
    public static var current: HarnessRoster {
        HarnessRoster(builtIn.entries + CustomAgents.current.value.map {
            Entry(id: $0.id, displayName: $0.name, departureSentence: "I'll hand this to \($0.name).")
        }, default: builtIn.defaultID)
    }

    /// In `HarnessRegistry.builtIn` order.
    public static let builtIn = HarnessRoster([
        Entry(id: .claude, displayName: "Claude", departureSentence: nil),
        Entry(id: .codex, displayName: "Codex", departureSentence: "I'll hand this to Codex."),
        Entry(id: .cursor, displayName: "Cursor", departureSentence: "I'll hand this to Cursor."),
        Entry(id: .opencode, displayName: "OpenCode", departureSentence: "I'll hand this to OpenCode."),
        Entry(id: .pi, displayName: "Pi", departureSentence: "I'll hand this to Pi."),
    ], default: .claude)

    public var ids: [HarnessID] { entries.map(\.id) }

    public func entry(for id: HarnessID) -> Entry? {
        entries.first { $0.id == id }
    }

    /// Lowercased; same rule as `HarnessRegistry.resolve`.
    public func resolve(_ raw: String?) -> HarnessID? {
        guard let raw else { return nil }
        let id = HarnessID(rawValue: raw.lowercased())
        return entry(for: id) == nil ? nil : id
    }

    /// The raw value for an id this roster does not hold.
    public func displayName(for id: HarnessID) -> String {
        entry(for: id)?.displayName ?? id.rawValue
    }

    /// `nil` for the board's own agent or an unregistered id.
    public func departureSentence(for id: HarnessID) -> String? {
        entry(for: id)?.departureSentence
    }
}
