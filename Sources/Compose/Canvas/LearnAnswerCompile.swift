import Base
import Foundation

/// A completed answer about an existing example has one author, the voice; its companion panel copies that answer and the walk's snapshots.
@MainActor
enum LearnAnswerCompile {
    static func document(source: AuthoringRunner.Request.Source, title: String,
                         instructions: AuthorInstructions?) -> String? {
        guard let instructions, instructions.isCompanion,
              let record = instructions.exampleRecord,
              instructions.explanation == nil, instructions.whatIf == nil,
              !instructions.rewritesOnlySections, !instructions.replacesSections,
              let answer = AuthoringCoordinator.voiceTurnOutline(source),
              !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let sections = instructions.sections,
              sections.filter({ $0 != "questions" }).count == 1,
              let anchor = sections.first(where: { $0 != "questions" }) else { return nil }
        // Spoken prose cannot supply a formula, runnable code or an interactive figure; those keep the structured author route.
        let parts = LayerContract.contract(anchor)?.parts ?? []
        let spokenComponents: Set<String> = ["Prose", "Callout"]
        guard parts.allSatisfy({ part in
            part.component.split(separator: "/").contains {
                spokenComponents.contains($0.trimmingCharacters(in: .whitespaces))
            }
        }) else { return nil }
        let q = OpenUILang.string
        // The plan selects the record and section; no global last-example lookup can carry a previous subject in.
        let prefix = "recorded_" + String(anchor.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        let prose = prefix + "_answer"
        // The walk shows the states; the island keeps only the answer, with no `key=value` dumps.
        var statements = [OpenUILang.statement(prose, "Prose(\(q(answer)))")]
        var content = [prose]
        // One owner per part: the Prose owns the answer; a Callout only the record's own `failsWhen`.
        for (index, required) in parts.enumerated() where required.component == "Callout" {
            guard let fails = record.failsWhen?.trimmingCharacters(in: .whitespacesAndNewlines), !fails.isEmpty else {
                Trace.line("companion answer callout omitted section=\(anchor) part=\(required.id)"
                           + " reason=record has no fails_when; the prose owns the answer")
                continue
            }
            let id = prefix + "_callout_\(index)"
            statements.append(OpenUILang.statement(id,
                "Callout(\"info\", \(q(required.title ?? "")), \(q(fails)))"))
            content.append(id)
        }
        let part = OpenUILang.statement(prefix, "Part(\(q(anchor)), \(OpenUILang.list(content)))")
        let previous: String
        if case let .amend(document, _, _, _) = source {
            previous = document
        } else {
            previous = "root = Card([header])\nheader = CardHeader(\(q(title)), \"\")"
        }
        // An earlier section may use different ids: never append a second Part with the same anchor.
        if previous.split(separator: "\n").contains(where: {
            $0.contains("Part(\(q(anchor)),") && OpenUILang.statementID(of: String($0)) != prefix
        }) { return nil }
        // Replace only this section, preserving every other layer and statement id.
        let kept = previous.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            .filter { line in
                guard let id = OpenUILang.statementID(of: line) else { return true }
                return id != prefix && !id.hasPrefix(prefix + "_")
            }
            .joined(separator: "\n")
        var document = OpenUILang.upsertingRootChild(prefix, statement: part, in: kept)
            + "\n" + statements.joined(separator: "\n")
        if sections.contains("questions"), !AuthoringCoordinator.partAnchors(in: previous).contains("questions") {
            // Only owned content: the record's alternatives and the pack's layer offers.
            var questions = record.alternatives.map { ($0.asks, "") }
            questions += (instructions.recipe?.presentation.offers ?? []).filter {
                $0.section != anchor && instructions.recipe?.presentation.layers.contains($0.id) == true
            }.map { ($0.says, instructions.recipe?.presentation.sectionLabels[$0.section ?? ""] ?? "") }
            var seen: Set<String> = []
            questions = questions.filter { !$0.0.isEmpty && seen.insert($0.0).inserted }
            guard !questions.isEmpty else { return nil }
            let ids = questions.prefix(5).indices.map { "recorded_questions_\($0)" }
            var lines = zip(ids, questions.prefix(5)).map { id, question in
                OpenUILang.statement(id, "ListItem(\(q(question.0)), \(q(question.1)), null, \"Ask\", Action([@ToAssistant(\(q(question.0)))]))")
            }
            lines.append("recorded_questions_list = ListBlock(\(OpenUILang.list(ids)))")
            document = OpenUILang.upsertingRootChild("recorded_questions",
                statement: "recorded_questions = Part(\"questions\", [recorded_questions_list])", in: document)
                + "\n" + lines.joined(separator: "\n")
        }
        return AuthoringCoordinator.structuralErrors(in: document).isEmpty ? document : nil
    }
}
