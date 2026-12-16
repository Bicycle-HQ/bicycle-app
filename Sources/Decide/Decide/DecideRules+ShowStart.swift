import Foundation
import Base
import VoiceTurn

// The show, picture and code group: board facts propose, `which_action` ranks. The ready PR change
// map goes before the held offer, and a named source question beats the offer.

extension Decide.TurnRules {

    // MARK: Eligibility: rules propose

    /// As `readyMaterial()` reads it.
    var readyItemPicked: Decide.BoardState.ReadyItem? {
        guard !board.ready.isEmpty else { return nil }
        return [answers?.thingOnBoard, answers?.target].lazy
            .compactMap { self.choice($0).flatMap { self.board.readyItem(key: $0) } }.first
    }

    /// Board facts only; `which_action` decides among them.
    var showBoardEligible: [String] {
        var eligible: [String] = []
        let hasPlaces = !board.places.isEmpty
        // A show can always be answered: with nothing to move to, the voice says so.
        eligible.append("show")
        // A mockup can always be drawn, also while a loop or decision is live, so a loop's show move uses the same mockup path.
        eligible.append("render_mockup")
        if hasPlaces { eligible.append("walk") }
        if Self.heldPack(board)?.skill.presentation.walksOnWhiteboard() == true { eligible.append("whiteboard_walk") }
        if changeMapCardInView != nil || board.codeLook != nil || board.subjectCode != nil { eligible.append("open_code") }
        if board.pullRequest != nil { eligible.append("change_map") }
        if Self.heldPack(board) != nil { eligible.append("pack_next_layer") }
        if board.skillIsland.map({ !$0.jobs.isEmpty }) == true { eligible.append("pack_job") }
        if t.browsesWebByVoice { eligible.append("browser_tab") }
        if board.pendingOffer == nil, board.justMadeRequest != nil || !board.unsentBriefs.isEmpty {
            eligible.append("attach")
        }
        if board.source != nil { eligible.append("source_answer") }
        if board.skillIsland != nil { eligible.append("what_if") }
        if board.pausedWalk != nil { eligible.append("answer_on_frame") }
        if board.packWalk?.record != nil { eligible.append("example_answer") }
        if board.skillIsland != nil || board.pullRequest != nil || board.codebaseInPlay != nil
            || board.ready.contains(where: { $0.kind == .opening }) {
            eligible.append("skill_island")
        }
        if board.previewSelection?.projectPath != nil { eligible.append("edit_preview") }
        // A held pack's options are `pack_layer`'s, not ranked by `which_action`.
        if Self.heldPack(board) != nil { eligible.removeAll { Self.packOwnedActions.contains($0) } }
        return eligible
    }

    // MARK: Building the chosen action

    /// `nil` when the rule finds nothing to act on.
    func buildShow(_ key: String) -> Decide.TurnPlan? {
        switch key {
        case "open_code":
            // The change map walk's card: its file opens.
            if let card = changeMapCardInView {
                return plan(.answer, pieces: [], budget: .none, actions: [.changeMap(.openFile(card))])
            }
            if let look = board.codeLook { return openCode(look) }
            return codeBySubject()
        case "change_map":
            return turn.source == .click ? nil : mapPlan()
        case "browser_tab":
            return browserTab()
        case "attach":
            return attach()
        case "pack_job":
            if let made = packJobPlan() { return made }
            // Said in other words than the button's: the one job there is.
            guard let jobs = board.skillIsland?.jobs, jobs.count == 1 else { return nil }
            var rules = self
            rules.turn.text = jobs[0]
            return rules.packJobPlan()
        case "whiteboard_walk":
            return packWhiteboardWalkPlan()
        case "source_answer":
            return sourceQuestion().map(askToDraw)
        case "what_if":
            return whatIfOnExample()
        case "answer_on_frame":
            return answerOnFrame()
        case "example_answer":
            return answerHeldExampleQuestion()
        case "pack_next_layer":
            // The reply to the depth ask is `chosenAction`'s.
            return heldPackFollowUp()
        case "skill_island":
            if readyItemPicked?.kind == .opening, let made = readyMaterial() { return made }
            return continueSkillIsland() ?? subjectInSkill() ?? codebasePackPlan()
        case "show":
            return showRankedPlan()
        case "render_mockup":
            return renderMockupPlan()
        case "walk":
            let kind = choice(answers?.turnKind)
            return walkThrough(kind == .control ? .control : (kind == .show ? .show : .respond))
        case "edit_preview":
            return editPreviewSource()
        default:
            return nil
        }
    }

    /// A show always moves the view or says why not.
    func showRankedPlan() -> Decide.TurnPlan {
        if readyItemPicked?.kind == .deepDive, let made = readyMaterial() { return made }
        if let made = showThingOnBoard() { return made }
        // A picture asked for on the other surface is drawn there; the place layer names the surface.
        if turn.anchors.isEmpty, let named = jevTarget ?? topTarget, let made = redrawOnPlace(named) {
            return made
        }
        if answers?.turnKind?.value == .show, let named = topTarget { return show(named) }
        if jevTarget != nil || choice(answers?.turnKind) == .show { return show() }
        if !Decide.asksForNew(answers, t: t), let look = lookTarget {
            let place = look.0
            var made = show(place)
            made.lookDecision = "[canvas island-plan] look moves the view to=\(place.surface)"
                + "\(place.part.map { "#\($0)" } ?? "") by=\(look.1)"
            return made
        }
        return show()
    }

    // MARK: The two early places

    /// The top action, when it clears its floor.
    var rankedTake: String? {
        if case let .take(key) = actionRanking.outcome { return key }
        return nil
    }

    /// When `which_action` takes `change_map` and the turn did not answer the held offer.
    func rankedCodeMapFirst() -> Decide.TurnPlan? {
        guard rankedTake == "change_map", let made = codeMapFirst() else { return nil }
        return noted(made, actionRanking.traceLine(group: "show"))
    }
}
