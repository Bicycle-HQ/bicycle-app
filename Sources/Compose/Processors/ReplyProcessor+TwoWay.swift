import Base
import Foundation

// "Answer now, go deeper": instructions to the voice model, never lines to read out.

extension ReplyProcessor {

    /// On a turn whose quick answer is on an island, the line says the agent fills that same island.
    static func answerAndCheckLines(_ plan: Decide.TurnPlan) -> String {
        let island = plan.pieces.contains { if case .island = $0.content { true } else { false } }
        // With grounding uncovered the context holds none of the answer.
        guard island, plan.twoWaySubject != nil, plan.grounding != .uncovered else { return answerAndCheckLine }
        return answerNowGoDeeperLine
    }

    /// The budget line of a two-way turn with a quick island.
    static let answerNowGoDeeperLine = "- Your context holds part of the answer to this question, not all of it. "
        + "In one or two sentences, say what your context states about it. Do not state any fact, name, path, "
        + "number or rule your context does not hold, and do not guess the rest.\n"
        + "- An island shows this quick answer now, with the open questions marked as being checked. When the "
        + "BACKGROUND WORK block says a background check started, say in a few words of your own that you are "
        + "checking the rest in the background, and that the same island fills in as answers come; when it says "
        + "nothing started, say nothing about background work. Do not read the open questions aloud. Do not ask a "
        + "question."

    /// The voice says only what happened, so it is told the background state on any turn whose words may touch it.
    static func toldBackgroundState(_ plan: Decide.TurnPlan, board: Decide.BoardState) -> Bool {
        plan.authorSkill != nil || plan.skillSection != nil || plan.sourceAnswer != nil || board.skillIsland != nil
            || plan.voiceBudget == .answerAndCheck || startsDeeperCheck(plan)
    }

    /// `handedThisTurn`: a dispatch from this turn is not in the ledger until the agent starts, so it is told as starting.
    static func backgroundStateBlock(_ items: [TurnLedger.Background], handedThisTurn: Bool = false) -> String {
        var lines = ["BACKGROUND WORK (what Bicycle has really started; say nothing else about background work):"]
        if handedThisTurn, !items.contains(where: \.thisTurn) {
            lines.append("- A background agent (sent this turn): started and still starting up. You may say in one"
                         + " short clause that an agent is checking the rest. Do not say it is done or what it found.")
        }
        guard !items.isEmpty || lines.count > 1 else {
            lines.append("- Nothing was started in the background. Do not say that anything is being read, checked or"
                         + " explored in the background, and do not say that anything was read in full.")
            return lines.joined(separator: "\n")
        }
        for item in items {
            let what = item.name == "deep_read" ? "The background read of the source" : "A background agent"
            let when = item.thisTurn ? " (sent this turn)" : " (sent earlier)"
            switch item.state {
            case .queued, .started, .firstOutput:
                lines.append("- \(what)\(when): started and still working. You may say in one short clause that you"
                             + " are reading or checking the rest in the background. Do not say it is done.")
            case .done:
                lines.append("- \(what)\(when): finished. Its results are on the island or in your context.")
            case .failed, .cancelled, .timedOut:
                lines.append("- \(what)\(when): did not finish (\(item.state.rawValue)). Do not say it is running or"
                             + " that it read anything; say it stopped only when the person asks.")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// What the pack island shows, the section this turn shows, the paused frame and the example's facts. The voice may point only at what it lists. `nil` when none.
    static func onScreenBlock(_ plan: Decide.TurnPlan, ran: [Decide.Action], board: Decide.BoardState,
                              includeFacts: Bool) -> (text: String, trace: String)? {
        var lines: [String] = []
        var trace: [String] = []
        let shown = Set(ran.compactMap { action -> Address? in
            if case let .show(address) = action { return address }
            return nil
        })
        if let island = board.skillIsland {
            let inView = board.islandInView == island.surface
            let name = board.places.first { $0.address == Address(surface: island.surface) }?.label ?? island.surface
            lines.append("- The \(island.skill) island \"\(name)\" (\(island.surface)): "
                         + (inView ? "in view" : "not in view") + (island.writing ? "; still being written" : "") + ".")
            if island.sections.isEmpty {
                lines.append("  It has no sections yet. Do not point at any part of it.")
            } else {
                lines.append("  Its sections now, in order (anchor: what it says):")
                for section in island.sections {
                    let showing = shown.contains(Address(surface: island.surface, part: section.anchor))
                    lines.append("  #\(section.anchor): \(section.line.isEmpty ? "(no text yet)" : section.line)"
                                 + (showing ? " (the view moves here this turn)" : ""))
                }
                let missing = island.anchors.filter { anchor in !island.sections.contains { $0.anchor == anchor } }
                if !missing.isEmpty {
                    lines.append("  Not on the island (do not point at them or say they are shown): "
                                 + missing.map { "#" + $0 }.joined(separator: ", ") + ".")
                }
            }
            trace.append("island=\(island.surface) in_view=\(inView ? "yes" : "no") sections=\(island.sections.count)")
        }
        if let frame = board.pausedWalk {
            lines.append("- A walk \(frame.ended ? "ended" : "is paused") on frame \(frame.frame + 1) of \(frame.frameCount)"
                         + " on \(frame.surface == .whiteboard ? "the whiteboard" : frame.island).")
            trace.append("frame=\(frame.frame + 1)/\(frame.frameCount)")
        }
        var facts: String?
        if includeFacts, let block = board.exampleFactsBlock {
            facts = block
            trace.append("example_facts=\(block.count)")
        }
        guard !lines.isEmpty || facts != nil else { return nil }
        var text = "ON SCREEN NOW (point only at what this lists; never say something else is shown):"
        if !lines.isEmpty { text += "\n" + lines.joined(separator: "\n") }
        if let facts { text += "\n" + facts }
        return (text, trace.joined(separator: " "))
    }
}
