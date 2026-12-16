import Base
import Foundation

// "Answer now, go deeper": author lines for the `general` skill's island.

extension AuthorInstructions {

    /// The lines for a `general` recipe, or `nil` for any other skill.
    var twoWayPlanLines: [String]? {
        guard let skill = recipe, skill.isGeneral else { return nil }
        var lines = ["\(Self.recipeLead)\(skill.tag), answer now and go deeper. Follow its island recipe below. It "
                     + "replaces house rule 9 and decides the sections. The house rules still hold for everything "
                     + "the recipe does not cover."]
        if !skill.sectionAnchors.isEmpty {
            lines.append("Wrap each top-level section as `Part(\"<anchor>\", [...])`: the first argument is the "
                         + "anchor string exactly as the recipe writes it, the second is the array of the section's "
                         + "blocks. Put the Part statements in `root` in the order the recipe gives. Anchors: "
                         + skill.sectionAnchors.joined(separator: ", ") + ".")
        }
        lines.append("Island recipe (island.md):\n" + skill.islandRecipe.trimmingCharacters(in: .whitespacesAndNewlines))
        let named = (sections ?? []).map { "#" + $0 }.joined(separator: ", ")
        if rewritesOnlySections, replacesSections, !named.isEmpty {
            lines.append("The background agent has finished. Rewrite the sections " + named + " IN PLACE from the "
                         + "plan below and the agent's report: keep each Part anchor and the statement ids of the "
                         + "blocks you keep, and replace their content. Give each open question its status from the "
                         + "plan. Keep every other statement as it is. Add no section and no answer at the end.")
        } else if rewritesOnlySections, !named.isEmpty {
            lines.append("The background agent is still working and has filled part of the plan. Rewrite ONLY the "
                         + "sections " + named + " IN PLACE from the plan below: keep each Part anchor and the "
                         + "statement ids of the blocks you keep, and replace their content. Keep every other "
                         + "section and every other statement exactly as it is. Add no section and no answer at "
                         + "the end.")
        } else {
            lines.append("This is the quick answer, written now. Write `#answer` from the context (the "
                         + "conversation, the board and the knowledge base) and the voice's reply. Write each open "
                         + "question of the plan in `#checking` with the status checking. Do not answer an open "
                         + "question that the context does not answer: a background agent checks it, and its "
                         + "answer fills the same island later. Write `#sources` only from sources the context names.")
        }
        if let plan {
            lines.append("Plan (JSON). Its facts come from the context and, once it works, from the background "
                         + "agent. A field the agent wrote replaces the quick one:\n" + plan.json)
        }
        return lines
    }
}
