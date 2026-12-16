import Runtime
import KnowledgeBase
import Foundation
import Base

extension ReasoningEffort {
    /// Never `allCases`: Codex validates effort against the model before it starts.
    public static func available(
        for verb: LookupVerb,
        model: String? = nil
    ) -> [ReasoningEffort] {
        HarnessRegistry.current.adapter(for: verb)?.reasoningEfforts(model: model) ?? [.modelDefault]
    }

    /// For a saved selection that predates the model's effort vocabulary.
    public func compatible(for verb: LookupVerb, model: String) -> ReasoningEffort {
        HarnessRegistry.current.adapter(for: verb)?.compatibleEffort(self, model: model) ?? .modelDefault
    }

    public func flagValue(for verb: LookupVerb, model: String) -> String? {
        compatible(for: verb, model: model).flagValue
    }

    /// Settings stores one default for both agents, so only efforts Claude and the Codex model both
    /// accept are offered.
    public static func availableForSharedDefault(codexModel: String) -> [ReasoningEffort] {
        let claude = Set(available(for: .claude))
        return available(for: .codex, model: codexModel).filter(claude.contains)
    }
}
