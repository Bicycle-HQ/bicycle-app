import Foundation

/// Every field is optional so a host that omits the cache breakdown still reports its totals.
public struct VoiceUsage: Sendable, Equatable {
    public let promptTokens: Int?
    public let completionTokens: Int?
    /// Chat completions: `prompt_tokens_details.cached_tokens`.
    public let cachedTokens: Int?

    public init(promptTokens: Int?, completionTokens: Int?, cachedTokens: Int?) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.cachedTokens = cachedTokens
    }

    /// An empty object still returns a value: "told us nothing" differs from "never told us" in a trace.
    public init?(chatCompletionsJSON json: Any?) {
        guard let object = json as? [String: Any] else { return nil }
        promptTokens = object["prompt_tokens"] as? Int
        completionTokens = object["completion_tokens"] as? Int
        cachedTokens = (object["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
    }

    public var cacheHitPercent: Int? {
        guard let promptTokens, promptTokens > 0, let cachedTokens else { return nil }
        return Int((Double(cachedTokens) / Double(promptTokens) * 100).rounded())
    }

    /// A missing usage chunk still gets a line, with `n/a`, so it differs from a turn that never reached the model.
    public static func traceLine(_ usage: VoiceUsage?) -> String {
        func count(_ value: Int?) -> String { value.map(String.init) ?? "n/a" }
        var line = "llm usage: prompt=\(count(usage?.promptTokens))"
            + " cached=\(count(usage?.cachedTokens))"
            + " completion=\(count(usage?.completionTokens))"
        if let percent = usage?.cacheHitPercent { line += " (cache hit \(percent)%)" }
        return line
    }
}
