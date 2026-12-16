import Foundation

/// Judges the shapes the report supplied, never topic words; explicit media intents win. No model call.
public enum LocalMediaJudge {
    /// A titled section with its own evidence and text, and nothing the reader controls.
    public static func videoSection(_ unit: LookupUnit) -> VideoSection? {
        guard protectedPayload(in: unit) == nil,
              !unit.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !unit.evidence.isEmpty else { return nil }
        let texts = sectionText(unit)
        guard !texts.isEmpty else { return nil }
        return VideoSection(unit: unit, texts: texts)
    }

    /// Reader-controlled content (tables, predictions, loops, variants, micro-worlds) stays on the island.
    public static func protectedPayload(in unit: LookupUnit) -> String? {
        if unit.kind == .world || !unit.inputs.isEmpty || !unit.readouts.isEmpty || !unit.function.isEmpty {
            return "micro-world"
        }
        if unit.predict != nil { return "prediction/reveal" }
        if unit.kind == .loop || !unit.frames.isEmpty || !unit.variants.isEmpty
            || !unit.tryThis.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "interactive loop"
        }
        if unit.kind == .table { return "reference table" }
        if unit.shape == .parameter || unit.shape == .alternatives { return "interactive shape" }
        return nil
    }

    /// Every word comes from the report; fragments may be joined, connective prose is never synthesised.
    private static func sectionText(_ unit: LookupUnit) -> [String] {
        let values = [unit.prose, unit.body, unit.summary]
        var seen = Set<String>()
        return values.compactMap { value in
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, seen.insert(text).inserted else { return nil }
            return text
        }
    }
}
