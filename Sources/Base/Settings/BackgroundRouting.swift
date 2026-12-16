import Foundation

/// A background task's harness. Distinct from a model name: a model can imply a harness but never change one.
public typealias BackgroundHarness = HarnessID

/// A finite capability label, so voice controls and Jev cannot invent a model id.
public enum BackgroundModelTier: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case haiku
    case sonnet
    case opus
    case fable
    case luna
    case terra
    case sol
    case astra

    public var displayName: String { rawValue.capitalized }

    /// Haiku is left out of Jev's automatic pick: it skipped MCP tools and invented figures. A spoken lock can still choose it.
    public var isOfferedAutomatically: Bool { self != .haiku }
}

/// A model belongs to exactly one harness and has one spoken tier.
public struct BackgroundModel: Sendable, Equatable, Hashable {
    public let id: String
    public let harness: BackgroundHarness
    public let tier: BackgroundModelTier
    /// A known tier is not evidence this installed harness accepts the model.
    public let isDispatchSupported: Bool

    public init(id: String, harness: BackgroundHarness, tier: BackgroundModelTier,
                isDispatchSupported: Bool) {
        self.id = id
        self.harness = harness
        self.tier = tier
        self.isDispatchSupported = isDispatchSupported
    }

    public var displayName: String { "\(tier.displayName) (\(id))" }
}

/// A spoken command can only select a model in this list; settings may still hold a custom id.
public enum BackgroundModelCatalog {
    public static let models: [BackgroundModel] = [
        .init(id: ModelCatalog.ID.claudeHaiku55, harness: .claude, tier: .haiku,
              isDispatchSupported: true),
        .init(id: ModelCatalog.ID.claudeHaiku45, harness: .claude, tier: .haiku,
              isDispatchSupported: true),
        .init(id: ModelCatalog.ID.claudeSonnet55, harness: .claude, tier: .sonnet,
              isDispatchSupported: true),
        .init(id: ModelCatalog.ID.claudeSonnet5, harness: .claude, tier: .sonnet,
              isDispatchSupported: true),
        .init(id: ModelCatalog.ID.claudeOpus5, harness: .claude, tier: .opus,
              isDispatchSupported: true),
        .init(id: ModelCatalog.ID.claudeFable51, harness: .claude, tier: .fable,
              isDispatchSupported: true),
        // Luna, Sol and Astra verified with `codex exec -m <id>`.
        .init(id: ModelCatalog.ID.gpt56Luna, harness: .codex, tier: .luna,
              isDispatchSupported: true),
        .init(id: ModelCatalog.ID.gpt56Terra, harness: .codex, tier: .terra,
              isDispatchSupported: true),
        .init(id: ModelCatalog.ID.gpt56Sol, harness: .codex, tier: .sol,
              isDispatchSupported: true),
        .init(id: ModelCatalog.ID.gpt56Astra, harness: .codex, tier: .astra,
              isDispatchSupported: true),
    ]

    public static func models(for harness: BackgroundHarness) -> [BackgroundModel] {
        models.filter { $0.harness == harness && $0.isDispatchSupported }
    }

    /// Filtered by `isOfferedAutomatically`, but never empty when the harness has any dispatchable model.
    public static func automaticModels(for harness: BackgroundHarness) -> [BackgroundModel] {
        let all = models(for: harness)
        let offered = all.filter { $0.tier.isOfferedAutomatically }
        return offered.isEmpty ? all : offered
    }

    public static func model(id: String) -> BackgroundModel? {
        if let known = models.first(where: { $0.id == id }) { return known }
        // Settings may pin a newer version of a known family; keep its harness and tier.
        guard let family = models.first(where: { model in
            if model.harness == .claude {
                let prefix = model.id.split(separator: "-").prefix(2).joined(separator: "-") + "-"
                let suffix = id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : ""
                return !suffix.isEmpty && suffix.first?.isNumber == true
                    && suffix.allSatisfy { $0.isNumber || $0 == "-" || $0 == "." }
            }
            if model.harness == .codex {
                let prefix = "gpt" + "-"
                let tail = "-" + model.tier.rawValue
                guard id.hasPrefix(prefix), id.hasSuffix(tail) else { return false }
                let version = id.dropFirst(prefix.count).dropLast(tail.count)
                return !version.isEmpty && version.first?.isNumber == true
                    && version.allSatisfy { $0.isNumber || $0 == "." || $0 == "-" }
            }
            return false
        }) else { return nil }
        return BackgroundModel(id: id, harness: family.harness, tier: family.tier,
                               isDispatchSupported: family.isDispatchSupported)
    }

    public static func model(tier: BackgroundModelTier, harness: BackgroundHarness? = nil) -> BackgroundModel? {
        models.first { $0.tier == tier && (harness == nil || $0.harness == harness) }
    }
}

/// A nil field is the only field Jev may choose; non-nil values are user locks.
public struct BackgroundRouteRequest: Sendable, Equatable {
    public let harness: BackgroundHarness?
    public let model: BackgroundModel?
    public let effort: ReasoningEffort?

    public init(harness: BackgroundHarness? = nil, model: BackgroundModel? = nil,
                effort: ReasoningEffort? = nil) {
        self.harness = harness
        self.model = model
        self.effort = effort
    }

    /// A contradictory explicit harness is rejected by the candidate builder, not reinterpreted.
    public var resolvedHarness: BackgroundHarness? { harness ?? model?.harness }
}

/// Jev returns one of the supplied candidates, never free text.
public struct BackgroundRouteDecision: Sendable, Equatable {
    public let harness: BackgroundHarness
    public let model: BackgroundModel
    public let effort: ReasoningEffort

    public init(harness: BackgroundHarness, model: BackgroundModel, effort: ReasoningEffort) {
        self.harness = harness
        self.model = model
        self.effort = effort
    }
}
