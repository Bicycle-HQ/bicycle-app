import Runtime
import KnowledgeBase
import Base
import Foundation

extension VoiceTuningSettings {
    /// Both permission fields travel whatever the verb: the runner reads the one it needs, and the
    /// dialog may change the verb.
    public func dispatchDefaults(for verb: LookupVerb) -> DispatchChoice {
        let effort: ReasoningEffort
        switch verb {
        case .codex: effort = codexLookupEffort
        case .opencode: effort = opencodeLookupEffort
        case .pi: effort = piLookupEffort
        case .cursor: effort = .modelDefault
        default: effort = lookupEffort
        }
        return DispatchChoice(
            model: HarnessRegistry.current.adapter(for: verb)?.defaultModel(in: self) ?? lookupModel,
            effort: effort,
            permissionMode: backgroundPermissionMode,
            codexSandbox: codexSandbox
        )
    }
}
