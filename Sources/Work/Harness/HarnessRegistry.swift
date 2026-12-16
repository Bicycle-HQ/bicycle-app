import Base
import Runtime
import KnowledgeBase
import Foundation

/// `SessionManager` and `LookupCoordinator` take one as an init parameter so a test can register its
/// own harness.
public struct HarnessRegistry: Sendable {
    private let builtIns: [any HarnessAdapter]
    /// Read on every lookup, so an agent added or changed in Settings is used by the next run.
    private let includesCustomAgents: Bool
    public let defaultID: HarnessID

    public init(_ adapters: [any HarnessAdapter], default defaultID: HarnessID, includesCustomAgents: Bool = false) {
        self.builtIns = adapters
        self.defaultID = defaultID
        self.includesCustomAgents = includesCustomAgents
    }

    public static let builtIn = HarnessRegistry(
        [ClaudeHarness(), CodexHarness(), CursorHarness(), OpenCodeHarness(), PiHarness()], default: .claude)

    /// The built-ins and the agents the person added.
    public static let current = HarnessRegistry(builtIn.builtIns, default: builtIn.defaultID, includesCustomAgents: true)

    private var adapters: [any HarnessAdapter] {
        guard includesCustomAgents else { return builtIns }
        return builtIns + CustomAgents.current.value.map(Self.adapter(for:))
    }

    static func adapter(for agent: CustomAgent) -> any HarnessAdapter {
        switch agent.kind {
        case .acp: AcpHarness(agent: agent)
        case .cli: ManifestHarness(agent: agent)
        }
    }

    public var ids: [HarnessID] { adapters.map(\.id) }

    public func adapter(for id: HarnessID) -> (any HarnessAdapter)? {
        adapters.first { $0.id == id }
    }

    /// For unvalidated input: a tool call's `agent` field, a saved setting.
    public func resolve(_ raw: String?) -> HarnessID? {
        guard let raw else { return nil }
        let id = HarnessID(rawValue: raw.lowercased())
        return adapter(for: id) == nil ? nil : id
    }

    public func displayName(for id: HarnessID) -> String {
        adapter(for: id)?.displayName ?? id.rawValue
    }
}
