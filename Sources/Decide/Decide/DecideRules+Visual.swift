import Foundation
import Base

// Prefer visual: a non-visual thing already on the board does not cover a question that wants a
// picture.

extension Decide.TurnRules {

    // MARK: What covers a question

    /// A pasted card, a file, a note or a prose island is not a visual answer.
    func isVisualAnswer(_ address: Address) -> Bool {
        if isWhiteboard(address) { return address.part != nil || board.visualSurfaces.contains(address.surface) }
        if board.places.contains(where: { $0.address == address && $0.structure == .diagram }) { return true }
        return board.visualSurfaces.contains(address.surface)
    }

    /// The place Jev says already answers the turn, and whether it is a visual answer. `nil` when
    /// the rule does not apply.
    var boardCover: (place: Address, visual: Bool)? {
        guard !wantsNewIsland, choice(answers?.namedPlace) != .whiteboard, turn.anchors.isEmpty,
              let covered = thingOnBoard else { return nil }
        return (covered, isVisualAnswer(covered))
    }

    func coverNote(_ cover: (place: Address, visual: Bool)) -> String {
        "[canvas island-plan] covered-by=\(cover.place.surface)\(cover.place.part.map { "#\($0)" } ?? "")"
            + " visual=\(cover.visual)" + (cover.visual ? " action=show" : " action=answer")
    }

    // MARK: Visual by default

    /// The turn wants a visual answer: not a click or a pure acknowledgement, not one fact, and
    /// `needs_images` or `explanation_need` at its cut. Returns the trace reason.
    var visualDefaultReason: String? {
        guard turn.source != .click, !onlyAcknowledges, let answers else { return nil }
        if choice(answers.purpose) == .getOneFact { return nil }
        let images = answers.needsImages
        let need = answers.explanationNeed?.score
        let byImages = (images ?? 0) >= t.visualNeedsImagesCut
        let byNeed = (need ?? 0) >= t.visualExplanationNeedCut
        guard byImages || byNeed else { return nil }
        func f(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "unanswered" }
        return "needs_images=\(f(images)) cut=\(t.visualNeedsImagesCut) explanation_need=\(f(need))"
            + " cut=\(t.visualExplanationNeedCut)"
    }

    func visualDefault(instead of: String) -> Decide.TurnPlan? {
        guard let reason = visualDefaultReason else { return nil }
        var made = codeChangePlan() ?? island(amend: nil)
        guard made.pieces.contains(where: { if case .island = $0.content { true } else { false } }) else {
            return nil
        }
        made.planNotes.append("[canvas island-plan] visual-default \(reason) instead=\(of) action=island")
        return made
    }

    func preferVisual(_ plan: Decide.TurnPlan) -> Decide.TurnPlan {
        let voiceAlone = plan.pieces.allSatisfy { $0.content == .voice } && plan.actions.isEmpty
            && plan.offer == nil
        guard voiceAlone, var made = visualDefault(instead: "voice") else { return plan }
        made.combinedDecisions = plan.combinedDecisions
        return made
    }

    // MARK: The code-change skill

    /// The turn is about a code change: Jev picked the `code-change` skill at the skill floor, or
    /// picked none and a pull request link is on the board.
    var codeChangeSkill: Bool {
        guard let prSkill = pullRequestPack else { return false }
        if let skill = answers?.skill, skill.confidence >= PresentationSkill.confidenceFloor {
            return PresentationSkill.normalisedID(skill.value) == prSkill
        }
        return board.pullRequest?.source == .paste
    }

    /// The turn asks to understand. One fact is not.
    var asksToUnderstand: Bool {
        guard let purpose = choice(answers?.purpose) else {
            return (choice(answers?.turnKind) ?? .respond) == .respond
        }
        return [.understandConcept, .followProcess, .seeThing].contains(purpose)
    }

    /// On a code change the first island is written now from what was already read; Jev decides any
    /// research run, which amends it in place.
    func codeChangePlan(inGuessBand: Bool = false) -> Decide.TurnPlan? {
        // Jev's `wants_walk` at its cut counts as asking to understand.
        let asksForWalk = (answers?.wantsWalk ?? 0) >= t.wantsWalkCut
        guard turn.source != .click, !onlyAcknowledges, codeChangeSkill,
              asksToUnderstand || inGuessBand || asksForWalk else { return nil }
        // A second overview island of the same pull request is never opened here.
        if let island = board.skillIsland, sameSubject(island) {
            if let feedback = explanationFeedbackPlan() { return feedback }
            return continueSkillIsland()
        }
        return newCodeChangeIsland(prSkill: pullRequestPack, walkAlways: asksForWalk)
    }

    /// "Walk me through it" writes the code-change island with its walk, or replays the walk.
    func walkPullRequestClick() -> Decide.TurnPlan? {
        guard turn.source == .click, turn.text == Decide.BoardState.PullRequestInPlay.walkClickText,
              let pr = board.pullRequest, let prSkill = pullRequestPack else { return nil }
        if let held = board.skillIsland, sameSubject(held) {
            let walkAnchor = held.walkAnchor.flatMap { held.anchors.contains($0) ? $0 : nil }
            let about = Address(surface: held.surface, part: walkAnchor)
            var made = plan(.answer, pieces: [voice(about: about)], budget: .oneAcknowledgingLine,
                            actions: [.show(about)])
            if let walkAnchor {
                var section = Decide.SkillSection(island: held.surface, anchor: walkAnchor, walksLoop: true)
                section.startsOver = true
                made.skillSection = section
            }
            made.authorSkill = PresentationSkill.normalisedID(held.skill)
            made.planNotes.append("[canvas island-plan] walk-pr click pr=\(pr.ref.shortName) island=\(held.surface)"
                                  + " walk=\(walkAnchor == nil ? "none" : "replay")")
            return made
        }
        guard var made = newCodeChangeIsland(prSkill: prSkill, walkAlways: true) else { return nil }
        made.planNotes.append("[canvas island-plan] walk-pr click pr=\(pr.ref.shortName) island=new"
                              + " walk=\(made.skillSection?.walksLoop == true ? "step" : "none")")
        return made
    }

    /// The voice's goal when a change's own run report answers.
    static let changeReportTask = "- An agent run on this board made this change, and its report is in your context. "
        + "Answer what it changed from that report and from what git shows. No new agent is sent for this."

    private func newCodeChangeIsland(prSkill: String?, walkAlways: Bool) -> Decide.TurnPlan? {
        var made = island(amend: nil)
        guard made.pieces.contains(where: { if case .island = $0.content { true } else { false } }) else {
            return nil
        }
        made.authorSkill = prSkill
        // The first explain turn on a PR sends one background analysis that updates this island in
        // place.
        let skill = prSkill.flatMap { PresentationSkillRegistry.shared.skill($0) }
        let deeper = skill.map(deeperCheck) ?? .noBrief
        // A question about a change whose run report is held, and that the context answers, is answered from the report; no agent is sent.
        let fromReport = skill.flatMap { subjectInPlay(for: $0)?.revisionKey }
            .map { $0 == board.changeReportSubject } == true
            && !board.reports.isEmpty
            && (answers?.answerInContext.map { $0 >= t.answerInContextCut } ?? false)
        if fromReport {
            made.voiceTask = [made.voiceTask, Self.changeReportTask].compactMap { $0 }.filter { !$0.isEmpty }
                .joined(separator: "\n")
            made.planNotes.append("[canvas island-plan] code-change deep run not sent reason=run report answers"
                                  + " subject=\(board.changeReportSubject ?? "none")"
                                  + " answer_in_context=\(answers?.answerInContext.map { String($0) } ?? "unanswered")")
        } else if case let .send(ref) = deeper { made.actions.append(.dispatch(ref)) }
        // The walk is a step of this plan, decided from the skill's recipe; it waits for its Loops.
        // No timer starts it.
        var walks = false
        if let skill, let walkAnchor = skill.walkAnchor, skill.hasWalk || board.planHasWalk || walkAlways,
           let surface = made.pieces.lazy.compactMap({ piece -> SurfaceID? in
            if case .island = piece.content { return piece.reserved?.surface } else { return nil }
        }).first {
            // The opening (gist, scene, walk) plays once per subject.
            let opening = !board.openingGiven
            let scene = skill.hasScene && opening ? skill.sceneAnchor : nil
            made.skillSection = Decide.SkillSection(island: surface, anchor: walkAnchor,
                                                    walksLoop: true, scene: scene, opening: opening)
            walks = true
        }
        made.planNotes.append("[canvas island-plan] code-change skill=\(prSkill ?? "none")"
                              + " action=island recipe=without-plan deeper_check=\(fromReport ? "no reason=run-report" : Self.deepCheckNote(deeper))"
                              + " wants_walk=\(answers?.wantsWalk.map(String.init(describing:)) ?? "unanswered")"
                              + " cut=\(t.wantsWalkCut) purpose=\(choice(answers?.purpose)?.rawValue ?? "unanswered")"
                              + " walk=\(walks ? "step" : "none")")
        // The change's old and new rule on one small input may go on the whiteboard when
        // `on_data_structure` passes its cut.
        if let skill, let picture = picturePlan(skill) {
            guard var drawn = picture.plan else {
                made.planNotes.append(picture.note)
                return made
            }
            if picture.pending {
                var alternative = made
                alternative.planNotes.append("[canvas island-plan] pack picture skill=\(skill.tag)"
                                             + " exchange_from=form exchange=yes place=island")
                drawn.pictureIfExchange = alternative
                drawn.planNotes.append("[canvas island-plan] picture pending skill=\(skill.tag)"
                                       + " decided_by=example_form alternative=island")
            }
            return withSectionIsland(drawn, island: made, skill: skill)
        }
        return made
    }

    /// A turn about a skill's subject goes through the skill before any rule that moves the view or sends work. No words are read.
    func subjectInSkill() -> Decide.TurnPlan? {
        let asksForWalk = (answers?.wantsWalk ?? 0) >= t.wantsWalkCut
        guard board.pullRequest != nil, board.skillIsland == nil, let kind = choice(answers?.turnKind),
              kind == .respond || kind == .show || asksForWalk else { return nil }
        guard var made = codeChangePlan() else { return nil }
        made.planNotes.append("[canvas island-plan] subject in skill turn_kind=\(kind.rawValue)")
        return made
    }

    /// In the guess band, a turn Jev places on the skill subject follows the skill; every other turn gets `guess_meaning`.
    func skillRequestInGuessBand(intelligible: Double) -> Decide.TurnPlan? {
        guard turn.source != .click, !onlyAcknowledges, !asksForWorkNow else { return nil }
        if let kind = choice(answers?.turnKind), kind != .respond, kind != .show { return nil }
        let held = board.skillIsland.flatMap { sameSubject($0) ? $0 : nil }
        let subjectSkill = held.map { PresentationSkill.normalisedID($0.skill) }
            ?? board.pullRequest.flatMap { PresentationSkillRegistry.shared.skill(presenting: $0.ref) }
                .map { PresentationSkill.normalisedID($0.id) }
        guard let subjectSkill else { return nil }
        let reviews = answers?.reviewsPullRequest ?? 0
        let byPick = skillPick == subjectSkill
        let byReview = board.pullRequest != nil && reviews >= t.reviewsPullRequestCut
        guard byPick || byReview else { return nil }
        var made: Decide.TurnPlan
        let action: String
        if let held {
            // Answered inside the skill; never replays the opening.
            if let inSkill = continueSkillIsland() {
                made = inSkill
            } else {
                let root = Address(surface: held.surface)
                made = plan(.answer, pieces: [voice(about: root)], budget: .full, actions: [.show(root)])
                made.skillSection = Decide.SkillSection(island: held.surface, anchor: nil)
                made.authorSkill = subjectSkill
            }
            action = "in-skill-answer"
        } else if let opened = codeChangePlan(inGuessBand: true) {
            made = opened
            action = "open-island"
        } else {
            return nil
        }
        made.planNotes.append("[canvas island-plan] skill request in guess band skill=\(subjectSkill)"
                              + String(format: " intelligible=%.2f reviews_pull_request=%.2f", intelligible, reviews)
                              + " by=\(byPick ? "skill" : "reviews_pull_request") action=\(action)"
                              + " instead_of=guess_meaning")
        return made
    }

    /// The pack that presents a pull request (its `subjects` name
    /// `pull-request`), normalised. The subject decides the pack.
    var pullRequestPack: String? {
        PresentationSkillRegistry.shared.packID(forSubject: PresentationSkill.pullRequestSubject)
    }
}

// MARK: - The skill island on the board

// A turn about the same subject as the board's skill island goes on that island, never a new one. Jev decides; no words are read.

extension Decide.TurnRules {

    func sameSubject(_ island: Decide.BoardState.SkillIsland) -> Bool {
        if asksNewIdea(island) { return false }
        // An architecture island is only about the codebase in the board's folder.
        if let subject = island.subject, subject.hasPrefix(CodebaseSource.subjectKey(root: "")) {
            return board.codebaseInPlay.map { $0 == subject } ?? false
        }
        guard let subject = island.subject, let pr = board.pullRequest else { return true }
        return pr.ref.shortName == subject
    }

    /// The skill island teaches an idea and the turn asks about another idea with nothing on the board holding it: it gets its own island.
    func asksNewIdea(_ island: Decide.BoardState.SkillIsland) -> Bool {
        let registry = PresentationSkillRegistry.shared
        guard turn.source != .click, turn.anchors.isEmpty,
              registry.skill(island.skill)?.subjects.contains(PresentationSkill.ideaSubject) == true,
              let pick = skillPick, registry.skill(pick)?.subjects.contains(PresentationSkill.ideaSubject) == true,
              choice(answers?.thingOnBoard) == JevAnswers.noneKey, jevTarget == nil,
              Decide.PlaceWalk.namedPart(answers, under: Address(surface: island.surface), board: board) == nil,
              (answers?.wantsWalk ?? 0) < t.wantsWalkCut,
              (answers?.explanationFeedback ?? 0) < t.explanationFeedbackCut else { return false }
        // A turn Jev names one of the pack's layers for, at the follow-up cut, is about this island.
        let layers = answers?.probabilities[JevAnswers.Key.packLayer.rawValue] ?? [:]
        if let top = layers.max(by: { $0.value < $1.value }), top.key != JevAnswers.noneKey,
           top.value >= t.packFollowUpCut {
            return false
        }
        return true
    }

    var skillPick: String? {
        guard let skill = answers?.skill, skill.confidence >= PresentationSkill.confidenceFloor else { return nil }
        return PresentationSkill.normalisedID(skill.value)
    }

    /// Where the turn goes on the board's skill island, or `nil` when it is not about it.
    func continueSkillIsland() -> Decide.TurnPlan? {
        guard turn.source != .click, let held = board.skillIsland, sameSubject(held),
              !wantsNewIsland, choice(answers?.namedPlace) != .whiteboard, !onlyAcknowledges else { return nil }
        if let kind = choice(answers?.turnKind), kind != .respond, kind != .show { return nil }
        // A turn whose target or thing on board is the map shows (or walks) the map.
        if let map = board.pullRequest?.mapOnBoard, held.mapAnchor != nil,
           [jevTarget, thingOnBoard].contains(where: { $0?.surface == map }),
           var made = mapPlan() {
            made.planNotes.append("[canvas island-plan] skill-island=\(held.surface) action=map-on-board map=\(map)")
            return made
        }
        // Matching the skill is not enough when Jev names another island.
        if namesOtherIsland(than: held.surface, preview: held.preview) { return nil }
        let root = Address(surface: held.surface)
        let named = [jevTarget, thingOnBoard].compactMap { $0 }
        // `names_part` and `which_part` say which section the turn is about.
        let picked = Decide.PlaceWalk.namedPart(answers, under: root, board: board)
        let onIsland = named.first { $0.surface == held.surface && $0.part != nil } ?? picked
            ?? named.first { $0.surface == held.surface }
        let onPreview = held.preview.map { preview in named.contains { $0.surface == preview } } ?? false
        // A turn naming another place, and no part of this island, goes to the rules that show it.
        if onIsland == nil, !onPreview, named.contains(where: { $0.surface != held.surface }) { return nil }
        // A turn asking for a drawing ("Can you draw it?") goes to the rules
        // that draw, not to a section of this island.
        if visualScore.band != .none, choice(answers?.namedPlace) != .island { return nil }
        let skillMatches: Bool
        if let skillPick {
            skillMatches = skillPick == PresentationSkill.normalisedID(held.skill)
        } else {
            skillMatches = (PresentationSkill.normalisedID(held.skill) == pullRequestPack
                && board.pullRequest?.source == .paste)
                || (board.codebaseInPlay != nil && held.subject == board.codebaseInPlay)
        }
        guard onIsland != nil || onPreview || skillMatches else { return nil }
        // Something outside the board answers it: the lookup rules decide,
        // and the research run's answer amends this held.
        if choice(answers?.answerSource) == .outside { return nil }
        // On the skill island the walk score combines `wants_walk` with `walk_subject`; `walk_subject` alone never asks for a walk.
        let walkAnchor = held.walkAnchor.flatMap { held.anchors.contains($0) ? $0 : nil }
        let skillWalks = walkAnchor != nil
        let walkScore = skillIslandWalkScore(held)
        let wantsWalk = (answers?.wantsWalk ?? 0) >= t.wantsWalkCut
            || (skillWalks && walkScore.band == .act && (answers?.wantsWalk ?? 0) >= walkScore.ask)
        // A part under a section maps to its section (`sectionOf`); the
        // part stays the block to show, unless it is the section anchor.
        var anchor = onIsland?.part.flatMap { held.anchors.contains($0) ? $0 : held.sectionOf[$0] }
        var block = onIsland?.part.flatMap { held.anchors.contains($0) ? nil : $0 }
        if wantsWalk, anchor == nil, block == nil { anchor = walkAnchor }
        // The walk of the before-after section: the part when it holds its own Loops, else the
        // section.
        let walkPart = block.flatMap { held.walkBlocks.contains($0) ? $0 : nil } ?? walkAnchor
        if anchor != nil, block.map(held.walkBlocks.contains) == false, anchor == walkAnchor {
            block = nil
        }
        func note(_ action: String) -> String {
            "[canvas island-plan] skill-island=\(held.surface) skill=\(held.skill)"
                + " section=\(anchor ?? "none") part=\(block ?? "none") which_part=\(picked?.part ?? "none")"
                + " writing=\(held.writing) action=\(action)"
        }
        func continued(_ budget: Decide.VoiceBudget, about: Address, action: String,
                       section: Decide.SkillSection?) -> Decide.TurnPlan {
            var made = plan(.answer, pieces: [voice(about: about)], budget: budget, actions: [.show(about)])
            made.skillSection = section
            made.authorSkill = PresentationSkill.normalisedID(held.skill)
            made.planNotes.append(note(action) + " walk=\(section?.walksLoop == true ? "step" : "none")")
            if wantsWalk { made.combinedDecisions.append(walkScore.traceLine) }
            return made
        }
        // The section bound to the map data: the map is built, shown or walked, not drawn on the island.
        if let mapAnchor = held.mapAnchor, anchor == mapAnchor, let made = mapPlan() {
            return made
        }
        // "What changed": the `#changes` diffs, one step each, with the
        // walk machinery the islands use.
        if let steps = held.stepsAnchor, anchor == steps, !held.changeSteps.isEmpty {
            let walk = Walk(root: root, steps: held.changeSteps.map { Address(surface: held.surface, part: $0) },
                                   label: "the changes")
            var made = narrated(walk, startOver: true)
            made.skillSection = Decide.SkillSection(island: held.surface, anchor: steps)
            made.planNotes.append(note("walk-changes steps=\(held.changeSteps.count)"))
            return made
        }
        // A walk of the `#before-after` Loop. A same-island pack writes a missing section on request, once nothing writes into the island.
        if let anchor, !held.drawn.contains(anchor), !held.writing, !held.deepRunOpen,
           let pack = PresentationSkillRegistry.shared.skill(held.skill), pack.fillsSameIsland,
           pack.presentation.offers.first(where: { $0.section == anchor }).map({ Self.runs($0, on: board) }) ?? true {
            return sectionAmend(held, anchor: anchor, says: nil)
        }
        if let walkAnchor, anchor == walkAnchor, wantsWalk || choice(answers?.answerShape) == .process {
            let walkSection = Decide.SkillSection(island: held.surface, anchor: walkPart, walksLoop: skillWalks)
            if held.loop != nil, !held.walkCaptions.isEmpty {
                // A turn that also asks to understand gets the full reply
                // (the spoken gist when the plan has one) before the walk.
                return continued(asksToUnderstand ? .full : .oneAcknowledgingLine,
                                 about: Address(surface: held.surface, part: walkPart),
                                 action: "walk-loop", section: walkSection)
            }
            return continued(.full, about: root, action: skillWalks ? "walk-when-drawn" : "walk-from-plan",
                             section: walkSection)
        }
        // Naming a section changes where the answer is shown, not how much is heard. Only a show takes the navigation gist.
        if let anchor {
            let drawn = held.drawn.contains(anchor)
            let walks = drawn && anchor == walkAnchor && skillWalks
            return continued(drawn && choice(answers?.turnKind) == .show ? .gistAndNudge : .full,
                             about: drawn ? Address(surface: held.surface, part: walks ? walkPart ?? anchor : block ?? anchor)
                                 : root,
                             action: drawn ? (walks ? "reveal-and-walk" : "reveal") : "reveal-when-drawn",
                             section: Decide.SkillSection(island: held.surface, anchor: walks ? walkPart ?? anchor : anchor,
                                                          walksLoop: walks))
        }
        // A block of the island Jev named.
        if let block {
            return continued(choice(answers?.turnKind) == .show ? .gistAndNudge : .full,
                             about: Address(surface: held.surface, part: block), action: "show-block",
                             section: nil)
        }
        // While the deep run works and the context does not answer in full, the question is queued
        // for it.
        if held.deepRunOpen, board.source == nil, onIsland == nil, !onPreview, asksToUnderstand,
           let coverage = choice(answers?.contextCoverage), coverage != .complete {
            // A spoken answer is never queued for the run; only a section answer is.
            return continued(.full, about: root, action: "spoken-during-deep-run coverage=\(coverage.rawValue)",
                             section: nil)
        }
        // Jev says nothing on the board holds it: a new section on the same
        // island, once no job writes into it.
        let nothingHoldsIt = choice(answers?.thingOnBoard) == JevAnswers.noneKey && onIsland == nil && !onPreview
        if nothingHoldsIt, asksToUnderstand {
            if !held.writing {
                var made = island(amend: root)
                made.authorSkill = PresentationSkill.normalisedID(held.skill)
                made.planNotes.append(note("amend-new-section"))
                return made
            }
            // Answered now while the deep run writes; spoken, so not queued.
            return continued(.full, about: root, action: "answer-while-writing", section: nil)
        }
        // About the island as a whole: the voice answers and the view moves there. A walk plays again only when `wants_walk` passes its cut.
        let opening = !board.openingGiven
        if asksToUnderstand, skillWalks, opening ? (answers?.wantsWalk ?? 0) >= walkScore.ask : wantsWalk {
            let scene = opening ? held.sceneAnchor.flatMap { held.anchors.contains($0) ? $0 : nil } : nil
            return continued(.full, about: root, action: opening ? "explain-and-walk" : "walk-again",
                             section: Decide.SkillSection(island: held.surface, anchor: walkAnchor,
                                                          walksLoop: true, scene: scene, opening: opening))
        }
        if asksToUnderstand, skillWalks {
            return continued(.full, about: root, action: "explain-no-walk wants_walk="
                                 + (answers?.wantsWalk.map { String(format: "%.2f", $0) } ?? "unanswered")
                                 + String(format: " ask=%.2f", walkScore.ask),
                             section: Decide.SkillSection(island: held.surface, anchor: nil))
        }
        return continued(.full, about: root, action: "show",
                         section: Decide.SkillSection(island: held.surface, anchor: nil))
    }

    /// The way deeper picked from the walk's offer, by the contract's action. Picking the map is not asking to be walked through it.
    func wayDeeper(_ id: String, pr: PullRequestRef?) -> Decide.TurnPlan? {
        // The pack's picture is on the whiteboard and no island of it exists yet: a layer goes on the companion island; "code" plays the code walk.
        if let (skill, _) = packWalkWithoutIsland, id == "code",
           !skill.presentation.offers.contains(where: { $0.id == id }) {
            var made = whiteboardWalk(skill, code: true)
            made.planNotes.append("[canvas island-plan] pack walk way deeper picked=code action=code_layer by=offer_choice")
            return made
        }
        if let (skill, _) = packWalkWithoutIsland,
           let offer = skill.presentation.offers.first(where: { $0.id == id && Self.runs($0, on: board) }) {
            var made: Decide.TurnPlan?
            switch offer.action {
            case "section": made = companionLayerPlan(offer)
            case "walk": made = whiteboardWalk(skill, code: false)
            default: made = nil
            }
            if var made {
                made.planNotes.append("[canvas island-plan] pack walk way deeper picked=\(id) action=\(offer.action)"
                                      + " by=offer_choice")
                return made
            }
        }
        guard let held = board.skillIsland, sameSubject(held),
              let skill = PresentationSkillRegistry.shared.skill(held.skill),
              let offer = skill.presentation.offers.first(where: { $0.id == id && Self.runs($0, on: board) })
        else { return nil }
        let root = Address(surface: held.surface)
        var made: Decide.TurnPlan
        switch offer.action {
        case "steps":
            guard let steps = held.stepsAnchor, !held.changeSteps.isEmpty else { return nil }
            let walk = Walk(root: root, steps: held.changeSteps.map { Address(surface: held.surface, part: $0) },
                            label: skill.presentation.sectionLabels[steps] ?? steps)
            made = narrated(walk, startOver: true)
            made.skillSection = Decide.SkillSection(island: held.surface, anchor: steps)
        case "map":
            guard let mapped = mapPlan(pr) else { return nil }
            made = mapped
        // The real hunk from the held source, never the change map's cards.
        case "source_unit":
            guard let (record, _) = heldSource(), record.isCode,
                  let shown = sourceUnitPlan(record, held: held, locators: record.locatorUnits(in: turn.text))
            else { return nil }
            made = shown
        case "walk":
            if packWalksOnWhiteboard(skill) {
                made = packWhiteboardWalk(skill)
                made.planNotes.append("[canvas island-plan] pack walk place=whiteboard route=walk_offer"
                                      + " skill=\(skill.tag)")
                break
            }
            guard let walkAnchor = held.walkAnchor else { return nil }
            made = plan(.answer, pieces: [voice(about: root)], budget: .oneAcknowledgingLine, actions: [.show(root)])
            made.skillSection = Decide.SkillSection(island: held.surface, anchor: walkAnchor, walksLoop: true)
        // A section of the island: shown when drawn, else written into the island.
        case "section":
            guard let anchor = offer.section, held.anchors.contains(anchor) else { return nil }
            if held.drawn.contains(anchor) {
                let address = Address(surface: held.surface, part: anchor)
                made = plan(.answer, pieces: [voice(about: address)], budget: .gistAndNudge, actions: [.show(address)])
                made.skillSection = Decide.SkillSection(island: held.surface, anchor: anchor)
            } else {
                made = sectionAmend(held, anchor: anchor, says: offer.says)
            }
        // The island's explainer video; the voice says in one line that it is being made.
        case "video":
            made = plan(.answer, pieces: [voice(about: root)], budget: .short, actions: [.show(root)])
            made.videoOfIsland = held.surface
            made.voiceTask = "A short narrated video of this island is being made now: " + offer.says
                + " Say in one line, in your own words, that it is being made and shows on the island when it is ready."
        // The voice puts the offer to the person as a question.
        case "ask":
            made = plan(.answer, pieces: [voice(about: root)], budget: .short, actions: [])
            made.voiceTask = "Ask the person one question, in your own words, to get what this needs: " + offer.says
                + " Then stop and wait for the answer."
        // Another pack takes the subject on a new island; an unloaded target pack degrades to
        // `general`.
        case "hand-off":
            let target = offer.target.flatMap { PresentationSkillRegistry.shared.skill($0) }.flatMap { $0.isGeneral ? nil : $0 }
            made = island(amend: nil)
            made.authorSkill = target.map { PresentationSkill.normalisedID($0.id) } ?? PresentationSkill.generalID
            made.pieces = made.pieces.map { piece in
                guard case let .island(request) = piece.content else { return piece }
                var changed = piece
                changed.content = .island(request: request + "\n" + offer.says)
                return changed
            }
            // A detour from a source comes back to it.
            if PresentationSkillRegistry.shared.skill(held.skill)?.subjects.contains(PresentationSkill.documentSubject) == true {
                made.voiceTask = "This is a short detour from the source on the board: " + offer.says
                    + " Teach the idea the person asked for. Then offer, in one line, to go back to the source."
            }
            made.planNotes.append("[canvas island-plan] hand-off target=\(offer.target ?? "none")"
                                  + " opened=\(target.map(\.id) ?? PresentationSkill.generalID)")
        default:
            return nil
        }
        made.planNotes.append("[canvas island-plan] skill-island=\(held.surface) way deeper picked=\(id)"
                              + " action=\(offer.action) by=offer_choice")
        return made
    }

    /// The first pack layer the island has not drawn yet. `nil` when the pack has no layers or all
    /// are drawn.
    var nextLayer: String? {
        guard let held = board.skillIsland, sameSubject(held) else { return nil }
        return Decide.nextLayer(board)?.id
    }

    /// The same-subject pack's next layer as a named offer; `nil` when there is none.
    var nextLayerOffer: Decide.Offer? {
        guard let held = board.skillIsland, sameSubject(held), let layer = Decide.nextLayer(board),
              let section = layer.section, let skill = PresentationSkillRegistry.shared.skill(held.skill) else { return nil }
        let label = skill.presentation.sectionLabels[section] ?? section
        return Decide.Offer(asked: "Want the \(label.lowercased()) next?",
                            kind: .waysDeeper(island: held.surface, options: [JevAnswers.Option(key: layer.id, label: layer.says)],
                                              pr: board.pullRequest?.ref))
    }

    /// The held pack's next layer; `nil` when none is left.
    func nextLayerPlan() -> Decide.TurnPlan? {
        // Pack parity: after a whiteboard walk, the first layer goes on the companion island.
        if packWalkWithoutIsland != nil, var made = companionLayerPlan() {
            made.planNotes.append("[canvas island-plan] next layer after whiteboard walk")
            return made
        }
        guard let id = nextLayer, var made = wayDeeper(id, pr: nil) else { return nil }
        made.planNotes.append("[canvas island-plan] next layer picked=\(id)")
        return made
    }

    /// Writes `anchor` into the skill island as its recipe does. A walk section, or a layer whose offer walks, is walked once drawn.
    func sectionAmend(_ held: Decide.BoardState.SkillIsland, anchor: String, says: String?) -> Decide.TurnPlan {
        let root = Address(surface: held.surface)
        var made = island(amend: root)
        made.authorSkill = PresentationSkill.normalisedID(held.skill)
        made.authorSections = [anchor]
        made.pieces = made.pieces.map { piece in
            guard case let .island(request) = piece.content else { return piece }
            var changed = piece
            changed.content = .island(request: request + "\nAdd the section #\(anchor) to this island, as its recipe "
                                      + "writes it, and keep every other section." + (says.map { " It gives: " + $0 } ?? ""))
            return changed
        }
        // A walking layer replays the island's own walk, so it walks only when that walk is there or still being written.
        let walks = PresentationSkillRegistry.shared.skill(held.skill)?.presentation.offers
            .contains { $0.section == anchor && $0.walks } == true && (held.loop != nil || held.writing)
        if anchor == held.walkAnchor || walks {
            made.skillSection = Decide.SkillSection(island: held.surface, anchor: anchor, walksLoop: true)
        }
        made.planNotes.append("[canvas island-plan] skill-island=\(held.surface) skill=\(held.skill)"
                              + " section=\(anchor) action=write-section walk=\(made.skillSection == nil ? "none" : "step")")
        return made
    }

    /// Jev picked a pack that teaches one source, and the board has a document in play.
    var picksDocumentPack: Bool {
        guard board.documentInPlay != nil, let id = skillPick else { return false }
        return PresentationSkillRegistry.shared.skill(id)?.subjects.contains(PresentationSkill.documentSubject) == true
    }

    /// The opening turn of a non-PR pack. The first pass is written with no depth; `lands_on` wins
    /// the view over a walk.
    func ideaPackPlan(opening forced: PresentationSkill? = nil) -> Decide.TurnPlan? {
        guard turn.source != .click, !onlyAcknowledges,
              let id = forced?.id ?? skillPick, id != PresentationSkill.generalID,
              let skill = PresentationSkillRegistry.shared.skill(id),
              !skill.islandRecipe.isEmpty, !skill.subjects.isEmpty,
              !skill.subjects.contains(PresentationSkill.pullRequestSubject),
              !skill.subjects.contains(PresentationSkill.diffSubject),
              !skill.subjects.contains(PresentationSkill.codebaseSubject),
              !skill.presentsLoop else { return nil }
        if forced == nil, let kind = choice(answers?.turnKind), kind != .respond, kind != .show { return nil }
        // The pack's picture is on the whiteboard and the turn is about it:
        // the next layer goes on the companion island.
        if let continued = continuePackWalk(skill) { return continued }
        let picture = picturePlan(skill)
        if var drawn = picture?.plan {
            // The picture is pending: the example form decides the surface when it arrives.
            if picture?.pending == true,
               var alternative = packIslandPlan(skill, exchange: true, pictureNote: nil) {
                alternative.planNotes.append("[canvas island-plan] pack picture skill=\(skill.tag)"
                                             + " exchange_from=form exchange=yes place=island")
                drawn.pictureIfExchange = alternative
                drawn.planNotes.append("[canvas island-plan] picture pending skill=\(skill.tag)"
                                       + " decided_by=example_form alternative=island")
            }
            // A pack that is not whiteboard-first opens its own island beside the walk.
            if let sections = packIslandPlan(skill, exchange: false, pictureNote: nil) {
                drawn = withSectionIsland(drawn, island: sections, skill: skill)
            }
            return drawn
        }
        // One island per pack subject: a follow-up adds to the held island; a new subject gets its
        // own.
        if forced == nil, let held = board.skillIsland, sameSubjectProbability == nil || continuesHeldSubject,
           PresentationSkill.normalisedID(held.skill) == PresentationSkill.normalisedID(skill.id) {
            if let continued = continueSkillIsland() { return continued }
            if !held.writing {
                var amended = island(amend: Address(surface: held.surface))
                amended.authorSkill = PresentationSkill.normalisedID(held.skill)
                amended.planNotes.append("[canvas island-plan] pack island amend skill=\(skill.tag)"
                                         + " island=\(held.surface) instead_of=new_island")
                return amended
            }
        }
        return packIslandPlan(skill, exchange: picture?.exchange == true, pictureNote: picture?.note)
    }

    /// The pack's opening on a new island of its own. `nil` when no island surface can be reserved.
    func packIslandPlan(_ skill: PresentationSkill, exchange: Bool, pictureNote: String?) -> Decide.TurnPlan? {
        var made = island(amend: nil)
        guard let surface = made.pieces.lazy.compactMap({ piece -> SurfaceID? in
            if case .island = piece.content { return piece.reserved?.surface } else { return nil }
        }).first else { return nil }
        made.authorSkill = PresentationSkill.normalisedID(skill.id)
        // An exchange on the pack's island is explained as a sequence from the example writer's exchange record.
        if exchange {
            // The selection's island way, else a sequence.
            let chosen = Decide.selectExplainWay(answers, namedWhiteboard: false, t: t).explanation?.main
            let main = chosen.flatMap { Decide.islandWays.contains($0) ? $0 : nil } ?? .sequence
            var way = Decide.Explanation(main: main, place: .island, newcomer: answers?.newcomer ?? 0)
            way.forced = true
            made.explanation = way
            made.pieces = made.pieces.map { piece in
                guard case .island = piece.content else { return piece }
                var changed = piece
                changed.way = main
                return changed
            }
        }
        // The first pass at every request; the author gets no depth.
        made.authorDepth = nil
        let landsOn = skill.presentation.landsOn
        // The opening walk plays while the voice speaks; the view moves to `lands_on` when it ends.
        let openingWalk = skill.presentation.openingWalk.flatMap { anchor in
            skill.sectionAnchors.contains(anchor)
                && (skill.presentation.firstPass.isEmpty || skill.presentation.firstPass.contains(anchor)) ? anchor : nil
        }
        let walks = openingWalk != nil || (landsOn == nil && skill.hasWalk
            && skill.walkAnchor.map { skill.presentation.firstPass.isEmpty || skill.presentation.firstPass.contains($0) } == true)
        if walks, let walkAnchor = openingWalk ?? skill.walkAnchor {
            made.skillSection = Decide.SkillSection(island: surface, anchor: walkAnchor, walksLoop: true)
        }
        made.voiceTask = packOpeningTask(skill, walks: walks)
        func f(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "unanswered" }
        if let pictureNote { made.planNotes.append(pictureNote) }
        made.planNotes.append("[canvas island-plan] pack opening skill=\(skill.tag) depth=first-pass"
                              + " explanation_need=\(f(answers?.explanationNeed?.score)) wants_walk=\(f(answers?.wantsWalk))"
                              + " walk=\(walks ? "step" : "none") walk_section=\(made.skillSection?.anchor ?? "none")"
                              + " lands_on=\(landsOn ?? "none")\(openingWalk == nil ? "" : " after=walk")"
                              + " gist_sentences=\(skill.presentation.gistSentences.map(String.init) ?? "budget")")
        return made
    }

    /// The voice's task on a pack's opening turn: the pack's goals, then its `voice_opening`
    /// prompt, else the shared line.
    func packOpeningTask(_ skill: PresentationSkill, walks: Bool) -> String {
        let goals = skill.voiceGoals.trimmingCharacters(in: .whitespacesAndNewlines)
        let count = skill.presentation.gistSentences ?? 2
        let opening = skill.presentation.prompt("voice_opening", filling: ["gist_sentences": String(count)])
            ?? (walks
                ? "This turn opens the island: set up its example in one or two sentences. The walk over the example"
                    + " then plays on the board with its captions spoken. Do not say the captions, and ask no question now."
                : "This turn opens the island on its first pass. Give the gist in at most \(count) short sentences, from"
                    + " what your context says. Then stop: ask no question. The ways deeper are on the island.")
        return "Presentation skill \(skill.tag). Goals for you, not lines to read out:\n" + goals + "\n" + opening
    }

    /// Architecture pack: Jev picked a pack whose subjects include
    /// `codebase`, and the board's folder is a git repo.
    var picksCodebasePack: Bool {
        guard board.codebaseInPlay != nil, let id = skillPick else { return false }
        return PresentationSkillRegistry.shared.skill(id)?.subjects.contains(PresentationSkill.codebaseSubject) == true
    }

    /// Architecture pack: `full` for a walk, trace or flow ask, `quick` for "what is", an overview
    /// or a map.
    var codebaseDepth: String {
        (answers?.wantsWalk ?? 0) >= t.wantsWalkCut || choice(answers?.purpose) == .followProcess ? "full" : "quick"
    }

    /// Opens or continues the codebase pack. Runs before the lookup gates: the repo answers an architecture question.
    func codebasePackPlan() -> Decide.TurnPlan? {
        guard turn.source != .click, !onlyAcknowledges,
              picksCodebasePack, let key = board.codebaseInPlay,
              let id = skillPick, let skill = PresentationSkillRegistry.shared.skill(id),
              !skill.islandRecipe.isEmpty else { return nil }
        // Asking for an overview is not agent work: with the pack picked, do_work below the needs-work cut still opens it.
        if let kind = choice(answers?.turnKind), kind != .respond, kind != .show,
           !(kind == .doWork && (answers?.needsWork ?? 0) < t.needsWork) { return nil }
        // The board's skill island is this pack on this codebase: continue it.
        if let held = board.skillIsland,
           PresentationSkill.normalisedID(held.skill) == PresentationSkill.normalisedID(skill.id),
           held.subject == nil || held.subject == key {
            if let feedback = explanationFeedbackPlan() { return feedback }
            if let continued = continueSkillIsland() { return continued }
            // A repo that has its island never gets another.
            return nil
        }
        var made = island(amend: nil)
        guard let surface = made.pieces.lazy.compactMap({ piece -> SurfaceID? in
            if case .island = piece.content { return piece.reserved?.surface } else { return nil }
        }).first else { return nil }
        let depth = codebaseDepth
        made.authorSkill = PresentationSkill.normalisedID(skill.id)
        made.authorDepth = depth
        let walks = depth == "full" && skill.hasWalk
        if walks, let anchor = skill.walkAnchor {
            made.skillSection = Decide.SkillSection(island: surface, anchor: anchor, walksLoop: true)
        }
        let goals = skill.voiceGoals.trimmingCharacters(in: .whitespacesAndNewlines)
        made.voiceTask = "Presentation skill \(skill.tag), at the \(depth) depth. Goals for you, not lines to read out:\n"
            + goals + "\n" + (walks
                ? "This turn is the full depth: give the gist and the layers top to bottom in one or two sentences."
                    + " The map comes onto the sketch when the background agent writes it; the walk of one request"
                    + " plays as soon as it is written, with its captions spoken. Do not say the captions, and ask no"
                    + " question now."
                : "This turn is the quick depth: give the gist and the layers top to bottom in one or two sentences,"
                    + " then offer to walk one request through the layers, and wait.")
        made.planNotes.append("[canvas island-plan] codebase pack skill=\(skill.tag) depth=\(depth) subject=\(key)"
                              + " walk=\(walks ? "step" : "none")")
        return made
    }

    /// The person reacts to the explanation: the voice answers, any walk stops, no gist and no new walk. Jev's `explanation_feedback` decides.
    func explanationFeedbackPlan() -> Decide.TurnPlan? {
        guard turn.source != .click, let held = board.skillIsland, sameSubject(held) else { return nil }
        // Chosen as `answer_feedback`, the ranking already read the turn as a reaction.
        let chosen = answerForm == "answer_feedback"
        let feedback = answers?.explanationFeedback
        guard chosen || (feedback.map { $0 >= t.explanationFeedbackCut } ?? false) else { return nil }
        let root = Address(surface: held.surface)
        var made = plan(.answer, pieces: [voice(about: root)], budget: .full, actions: [])
        made.answersFeedback = true
        made.stopsWalk = true
        made.planNotes.append("[canvas island-plan] skill-island=\(held.surface) skill=\(held.skill)"
                              + " explanation_feedback=\(feedback.map { String(format: "%.2f", $0) } ?? "unanswered")"
                              + String(format: " cut=%.2f", t.explanationFeedbackCut)
                              + " by=\(chosen ? "which_action" : "cut") action=answer-feedback walk=stop gist=none")
        return made
    }

    /// The walk score of the skill island: `wants_walk` and `walk_subject` naming this island,
    /// noisy-OR.
    func skillIslandWalkScore(_ held: Decide.BoardState.SkillIsland) -> Decide.Combined {
        let subject = answers?.walkSubject.flatMap { subject -> Double? in
            board.place(key: subject.value)?.address.surface == held.surface ? subject.confidence : nil
        }
        return Decide.Combined(.walkIsland, [("wants_walk", answers?.wantsWalk), ("walk_subject", subject)], t: t)
    }
}

// MARK: - A show of a Loop walks it

// A plan that shows a part of the skill island holding a Loop walks that Loop.

extension Decide {

    /// `plan` with a walk step on the skill island part it shows, when that
    /// part holds a Loop and the plan does not walk already.
    public static func walkingShownLoop(_ plan: TurnPlan, board: BoardState) -> TurnPlan {
        guard plan.skillSection?.walksLoop != true, let held = board.skillIsland else { return plan }
        var shown: [Address] = []
        if case let .show(address) = plan.intent { shown.append(address) }
        for case let .show(address) in plan.actions where !shown.contains(address) { shown.append(address) }
        guard let part = shown.lazy.compactMap({ address -> String? in
            guard address.surface == held.surface, let part = address.part, held.walkBlocks.contains(part) else {
                return nil
            }
            return part
        }).first else { return plan }
        var walked = plan
        walked.skillSection = SkillSection(island: held.surface, anchor: part, walksLoop: true)
        walked.planNotes.append("[canvas island-plan] skill-island=\(held.surface) walk on show part=\(part)")
        return walked
    }
}
