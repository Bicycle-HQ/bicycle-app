import Foundation

/// How hard a lookup's agent is asked to think. No CLI accepts `auto`; `.modelDefault` sends no flag.
public enum ReasoningEffort: String, Sendable, Equatable, Codable, CaseIterable {
    /// No flag.
    case modelDefault
    /// GPT-5.6 Codex models only.
    case none
    /// Kept so saved settings decode: `none` on GPT-5.6, the model default elsewhere.
    case minimal
    case low
    case medium
    case high
    case xhigh
    /// Claude, and Codex models that list it (not GPT-5.5).
    case max
    /// Codex only: GPT-6 Astra/Sol, GPT-5.6 Sol/Terra (`~/.codex/models_cache.json`).
    case ultra

    public var displayName: String {
        switch self {
        case .modelDefault: return "Model default"
        case .none: return "None"
        case .minimal: return "Minimal"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "Extra high"
        case .max: return "Max"
        case .ultra: return "Ultra"
        }
    }

    public var consequence: String {
        switch self {
        case .modelDefault:
            return "No effort flag is sent; the model thinks as much as it normally would."
        case .none:
            return "No additional reasoning. Fastest and cheapest; best for direct look-ups."
        case .minimal:
            return "A legacy Codex setting. Bicycle converts it to the closest level the model accepts."
        case .low:
            return "A short think. Good for a question the repository answers directly."
        case .medium:
            return "A balanced think — slower than low, steadier on multi-step questions."
        case .high:
            return "A long think. Noticeably slower to answer, and better on questions that "
                + "need several files held at once."
        case .xhigh:
            return "Longer still, and more expensive. Worth it for a genuinely hard question, "
                + "wasted on a lookup."
        case .max:
            return "The most the model will think on its own. Very slow and expensive."
        case .ultra:
            return "Maximum reasoning, and the model may hand parts of the task to agents of its own. "
                + "Slowest and most expensive of all."
        }
    }

    /// `nil` omits the flag.
    public var flagValue: String? {
        switch self {
        case .modelDefault: return nil
        default: return rawValue
        }
    }
}
