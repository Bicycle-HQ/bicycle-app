import Base
import Foundation

extension Decide.TurnRules {
    /// A follow-up on the island in view adds to it; a named what-if becomes a compiled
    /// `what-if-<id>` section, walked, with no author call.
    func whatIfOnExample() -> Decide.TurnPlan? {
        guard let held = board.skillIsland, !onlyAcknowledges, !wantsNewIsland, !namesOtherIsland(than: held.surface, preview: held.preview) else { return nil }
        guard let example = board.islandExample, example.island == held.surface,
              !example.record.alternatives.isEmpty else { return authoredWhatIf(held) }
        // The stored alternative plays only when Jev's `what_if_case` names it at the choice floor; otherwise the changed case is authored.
        let (matched, by) = whatIfCaseNamed(example.record)
        guard let alternative = matched, !alternative.steps.isEmpty else {
            Trace.line("what-if not matched island=\(held.surface) alternatives=\(example.record.alternatives.count)")
            return authoredWhatIf(held)
        }
        let anchor = "what-if-" + alternative.id
        var made = sectionAmend(held, anchor: anchor, says: alternative.asks)
        made.authorWhatIf = alternative.id
        made.authorExampleRecord = example.record
        made.skillSection = Decide.SkillSection(island: held.surface, anchor: anchor, walksLoop: true)
        made.planNotes.append("[canvas island-plan] what-if island=\(held.surface) section=\(anchor)"
                              + " matched_by=\(by) alternatives=\(example.record.alternatives.count) walk=step")
        return made
    }

    /// The trace line holds the probabilities, the cut and the outcome.
    func whatIfCaseNamed(_ record: ExampleRecord) -> (alternative: ExampleRecord.Alternative?, matchedBy: String) {
        let shares = answers?.probabilities[JevAnswers.Key.whatIfCase.rawValue] ?? [:]
        let top: (String, Double)? = shares.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }
            .map { ($0.key, $0.value) } ?? answers?.whatIfCase.map { ($0.value, $0.confidence) }
        let floor = t.choiceConfidenceFloor
        let found = top.flatMap { named in named.1 >= floor ? record.alternatives.first { $0.id == named.0 } : nil }
        Trace.line("what-if case what_if_case=" + (shares.isEmpty ? (top.map { "\($0.0)@\(String(format: "%.2f", $0.1))" } ?? "unanswered")
                    : shares.sorted { $0.key < $1.key }.map { "\($0.key)=\(String(format: "%.2f", $0.value))" }.joined(separator: ","))
                   + " cut=\(floor) outcome=\(found?.id ?? "none")")
        return (found, found == nil ? "what_if_case:none" : "what_if_case")
    }

    /// Only for a what-if question it covers at least three quarters of; one or two shared words played the wrong picture.
    static func matchedWhatIf(_ record: ExampleRecord, asked: String)
        -> (alternative: ExampleRecord.Alternative?, matchedBy: String) {
        guard asksWhatIf(asked) else { return (nil, "naive") }
        let (lexical, by) = record.contrast(for: asked)
        guard let lexical else { return (nil, by) }
        let words = whatIfContentWords(asked)
        guard !words.isEmpty else { return (nil, "naive") }
        let covered = whatIfContentWords(lexical.asks + " " + lexical.change).intersection(words).count
        guard Double(covered) >= 0.75 * Double(words.count) else { return (nil, "naive") }
        return (lexical, by)
    }

    static func asksWhatIf(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["what if", "what happens if", "what happens when", "what would happen", "what happens to", "suppose",
                "instead", "and if", "imagine"].contains { lower.contains($0) }
    }

    /// Three letters or more, without frame or common words.
    static func whatIfContentWords(_ text: String) -> Set<String> {
        let skip: Set<String> = ["the", "and", "you", "why", "what", "how", "does", "did", "not", "this", "that", "with",
                                 "for", "are", "was", "can", "its", "then", "than", "from", "into", "instead", "would",
                                 "will", "there", "they", "them", "about", "when", "which", "who", "have", "has", "our",
                                 "your", "but", "just", "only", "some", "any", "each", "all", "one", "way", "happen",
                                 "happens", "happened", "suppose", "imagine", "get", "gets", "got", "goes", "went",
                                 "were", "case", "say", "let"]
        let words = text.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init)
        return Set(words.filter { $0.count >= 3 && !skip.contains($0) })
    }

    /// With no stored alternative, a what-if gets an authored section showing the changed case; the old walk is never the answer.
    func authoredWhatIf(_ held: Decide.BoardState.SkillIsland) -> Decide.TurnPlan? {
        // Only an island holding the example's walk; a whiteboard walk's what-if is answered on that picture.
        let slug = Self.whatIfSlug(turn.text)
            ?? Self.whatIfContentWords(turn.text).sorted().prefix(4).joined(separator: "-")
        guard held.loop != nil, !slug.isEmpty else { return nil }
        let anchor = "what-if-" + slug
        var made = sectionAmend(held, anchor: anchor,
                                says: "the changed case the person asks about (\(turn.text.prefix(120))), drawn "
                                    + "with the same parts and labels as the example, as a short walk of what "
                                    + "happens instead and where it differs; then one sentence on why")
        made.skillSection = Decide.SkillSection(island: held.surface, anchor: anchor, walksLoop: true)
        made.planNotes.append("[canvas island-plan] what-if island=\(held.surface) section=\(anchor)"
                              + " source=authored matched_by=none walk=new-section")
        return made
    }

    static func whatIfSlug(_ text: String) -> String? {
        let lower = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let leads = ["what happens if ", "what happens when ", "what if ", "what would happen if ", "suppose ",
                     "what happens to ", "and if "]
        guard let lead = leads.first(where: { lower.hasPrefix($0) || lower.contains(" " + $0) }) else { return nil }
        let rest = lower.components(separatedBy: lead).last ?? ""
        let skip: Set<String> = ["the", "a", "an", "we", "it", "is", "are", "was", "to", "of"]
        let words = rest.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            .filter { !skip.contains($0) }.prefix(4)
        guard !words.isEmpty else { return nil }
        return words.joined(separator: "-")
    }
}
