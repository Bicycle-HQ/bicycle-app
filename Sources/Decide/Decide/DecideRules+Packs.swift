import Foundation
import Base

// Read, code change and learn reach the same mechanics, opted into by each pack's `x-bicycle`
// block. No rule here names a pack.

extension Decide.TurnRules {

    // MARK: The subject in play

    /// The subject a pack presents: its key (what a deep run is known by) and its prompt values.
    struct PackSubject: Equatable {
        /// `pull-request`, `diff`, `document` or `idea`.
        var kind: String
        /// The pull request's short name, the document's path or URL, or
        /// the idea's island id (else the words that ask for it).
        var key: String
        /// The key with its revision, when the subject has revisions.
        var revisionKey: String?
        /// Text an agent already working on the subject has in its brief.
        var briefMarker: String
        /// `{subject}`, `{subject_kind}`, `{url}` for the pack's prompts.
        var values: [String: String]
    }

    /// The newest turn owns the subject. A matching skill is not a matching idea.
    var sameSubjectProbability: Double? {
        answers?.probabilities[JevAnswers.Key.continuesSubject.rawValue]?["same"]
            ?? answers?.continuesSubject.map { $0.value == "same" ? $0.confidence : 0 }
    }

    var continuesHeldSubject: Bool {
        (sameSubjectProbability ?? 0) >= t.continuesSubjectCut
    }

    func heldWalk(for skill: PresentationSkill) -> Decide.BoardState.PackWalk? {
        guard continuesHeldSubject, let walk = board.packWalk,
              PresentationSkill.normalisedID(walk.skill) == PresentationSkill.normalisedID(skill.id) else { return nil }
        return walk
    }

    /// Keeps the example that owns the companion, not the board-wide latest: another topic can share the skill and whiteboard.
    func continuingExampleAnswer(_ original: Decide.TurnPlan) -> Decide.TurnPlan {
        guard original.authorExampleRecord == nil, continuesHeldSubject,
              let held = board.skillIsland, let subject = held.subject,
              let walk = board.packWalk, subject == walk.subject,
              let record = walk.record,
              PresentationSkill.normalisedID(held.skill) == PresentationSkill.normalisedID(walk.skill),
              original.authorSkill.map(PresentationSkill.normalisedID) == PresentationSkill.normalisedID(held.skill),
              original.pieces.contains(where: {
                  guard case .island = $0.content else { return false }
                  return $0.target?.surface == held.surface
              }) else { return original }
        var made = original
        made.authorExampleRecord = record
        made.authorCompanionOf = walk.focus.flatMap { isWhiteboard($0) ? $0.surface : nil }
            ?? board.latestDrawing.flatMap { isWhiteboard($0) ? $0.surface : nil }
            ?? board.places.first { $0.kind == .whiteboardElement }?.address.surface
        if made.authorSections == nil {
            let named = Decide.PlaceWalk.namedPart(answers, under: Address(surface: held.surface), board: board)
            let anchor = made.skillSection?.anchor ?? named?.part
                ?? "ask-" + String(turn.id.uuidString.prefix(8)).lowercased()
            made.authorSections = [anchor]
        }
        made.planNotes.append("[canvas island-plan] companion record reused island=\(held.surface)"
                              + " subject=\(subject) sections=\(made.authorSections?.joined(separator: ",") ?? "none")")
        return made
    }

    var subjectContinuityNote: String {
        let p = sameSubjectProbability.map { String(format: "%.2f", $0) } ?? "unanswered"
        let distribution = answers?.probabilities[JevAnswers.Key.continuesSubject.rawValue] ?? [:]
        let listed = distribution.sorted { $0.key < $1.key }
            .map { "\($0.key)=\(String(format: "%.2f", $0.value))" }.joined(separator: " ")
        return "[canvas island-plan] subject continuity probabilities=[\(listed)] p_same=\(p) cut=\(t.continuesSubjectCut)"
            + " outcome=\(continuesHeldSubject ? "reuse" : "new")"
    }

    /// `nil` when the board holds none of the pack's subjects.
    func subjectInPlay(for skill: PresentationSkill) -> PackSubject? {
        if let pr = board.pullRequest,
           skill.subjects.contains(pr.ref.kind == .pullRequest ? PresentationSkill.pullRequestSubject
                                                                : PresentationSkill.diffSubject) {
            return PackSubject(kind: pr.ref.kind.rawValue, key: pr.ref.shortName,
                               revisionKey: board.openingRevision.isEmpty ? nil
                                   : pr.ref.shortName + "@" + board.openingRevision,
                               briefMarker: pr.ref.url, values: pr.ref.promptValues)
        }
        if skill.subjects.contains(PresentationSkill.documentSubject), let ref = board.documentInPlay {
            return PackSubject(kind: PresentationSkill.documentSubject, key: ref, revisionKey: nil, briefMarker: ref,
                               values: ["subject": ref, "subject_kind": PresentationSkill.documentSubject, "url": ref])
        }
        if skill.subjects.contains(PresentationSkill.codebaseSubject), let key = board.codebaseInPlay {
            let root = String(key.dropFirst("codebase:".count))
            return PackSubject(kind: PresentationSkill.codebaseSubject, key: key, revisionKey: nil,
                               briefMarker: root, values: ["subject": key,
                               "subject_kind": PresentationSkill.codebaseSubject, "url": root])
        }
        if skill.subjects.contains(PresentationSkill.ideaSubject) {
            let held = continuesHeldSubject ? board.skillIsland.flatMap { PresentationSkill.normalisedID($0.skill)
                == PresentationSkill.normalisedID(skill.id) ? $0 : nil } : nil
            let walk = heldWalk(for: skill)
            let words = walk?.subject ?? turn.text
            let key = held?.surface ?? words
            return PackSubject(kind: PresentationSkill.ideaSubject, key: key, revisionKey: nil, briefMarker: words,
                               values: ["subject": words, "subject_kind": PresentationSkill.ideaSubject, "url": ""])
        }
        return nil
    }

    // MARK: The deep run

    enum DeepCheck: Equatable {
        /// Send this agent: the pack's `deep_brief` filled with the subject.
        case send(Decide.TaskRef)
        /// An agent already works on or ran for the subject: no second run.
        case alreadyRun(String)
        /// The pack has no `deep_brief`, or the board holds no subject.
        case noBrief
    }

    /// One deep run per subject, its brief the pack's `deep_brief`. The subject's runs are checked before the brief, so a pack with no `deep_brief` still cannot start a second run.
    func deeperCheck(_ skill: PresentationSkill) -> DeepCheck {
        guard let subject = subjectInPlay(for: skill) else { return .noBrief }
        if board.openTasks.contains(where: { $0.brief.contains(subject.briefMarker) }) { return .alreadyRun("working") }
        // A deep run of the subject with no result yet is still working, whatever its brief holds.
        if board.deepRunsWorking.contains(subject.key) { return .alreadyRun("working") }
        if board.deepRunSubjects.contains(subject.revisionKey ?? subject.key) { return .alreadyRun("ran") }
        guard let brief = skill.presentation.prompt("deep_brief", filling: subject.values) else { return .noBrief }
        return .send(Decide.TaskRef(task: nil, action: .new, brief: brief))
    }

    func deepRunRefusedNote(_ skill: PresentationSkill, _ check: DeepCheck) -> String? {
        guard case let .alreadyRun(why) = check else { return nil }
        return "[canvas island-plan] deep run refused skill=\(skill.tag)"
            + " subject=\(subjectInPlay(for: skill).map { $0.revisionKey ?? $0.key } ?? "none") reason=\(why)"
    }

    static func deepCheckNote(_ check: DeepCheck) -> String {
        switch check {
        case .send: "dispatch"
        case let .alreadyRun(why): "no reason=\(why)"
        case .noBrief: "no reason=no-deep-brief"
        }
    }

    // MARK: The picture owner

    /// Any pack may put its picture on the whiteboard (`picture: island-only` opts out); an
    /// exchange goes on the island. Decided once per turn. `plan` is `nil` for the island.
    func picturePlan(_ skill: PresentationSkill)
        -> (plan: Decide.TurnPlan?, note: String, exchange: Bool, pending: Bool)?
    {
        guard skill.presentation.whiteboardMayOwnPicture, skill.hasWalk else { return nil }
        let form = heldWalk(for: skill)?.record?.primitives
        let heldIsland = continuesHeldSubject && board.skillIsland.map {
            PresentationSkill.normalisedID($0.skill) == PresentationSkill.normalisedID(skill.id)
        } == true
        // A non-whiteboard-first pack uses the ExplainWay selection; the whiteboard takes the
        // picture when the main way is drawn there and its U is at the cut.
        let structure = answers?.onDataStructure
        let way = Decide.selectExplainWay(answers, namedWhiteboard: false, t: t)
        let wayMain = way.explanation?.main
        let gate: String
        // A whiteboard-first pack follows the selection when its main way is an island way.
        let islandPick = wayMain.map(Decide.islandWays.contains) == true
        if skill.presentation.whiteboardFirst { gate = islandPick ? "island_way" : "none" }
        else {
            gate = wayMain.map(Decide.whiteboardWays.contains) == true && way.mainU >= t.learnWhiteboardCut
                ? "pass" : "below"
        }
        // One of Read's two whiteboard routes; the asked walk returns earlier in `decide`, so a turn takes one route.
        let runnerUp = way.runnerUp.map { "\($0.way.rawValue):\(String(format: "%.2f", $0.u))" } ?? "none"
        let gateNote = " route=opening_gate gate=\(gate)" + (gate == "none" ? ""
            : " way=\(wayMain?.rawValue ?? "none")" + String(format: " way_u=%.2f", way.mainU)
                + " runner_up=\(runnerUp)"
                + " on_data_structure=\(structure.map { String(format: "%.2f", $0) } ?? "unanswered")"
                + (gate == "island_way" ? " cut=none" : String(format: " cut=%.2f", t.learnWhiteboardCut)))
        // A pack with `opening_walk` draws its picture on its own island.
        if form == nil, !heldIsland, let opening = skill.presentation.openingWalk {
            return (nil, "[canvas island-plan] pack picture gate skill=\(skill.tag) place=island"
                        + " route=opening_walk section=\(opening) gate=skipped"
                        + " on_data_structure=\(structure.map { String(format: "%.2f", $0) } ?? "unanswered")",
                    false, false)
        }
        if form == nil, !heldIsland, gate == "below" {
            // Below the cut: the pack's island alone, no example writer, no owner locked.
            return (nil, "[canvas island-plan] pack picture gate skill=\(skill.tag) place=island" + gateNote,
                    false, false)
        }
        let from: String, exchange: Bool, pending: Bool
        if form == nil, !heldIsland, gate == "island_way" { (from, exchange, pending) = ("way", true, false) }
        else if let form { (from, exchange, pending) = ("form", form.isExchange, false) }
        else if heldIsland { (from, exchange, pending) = ("held_island", true, false) }
        else { (from, exchange, pending) = ("pending", false, true) }
        let place = pending ? "pending" : (exchange ? "island" : "whiteboard")
        let note = "[canvas island-plan] pack picture skill=\(skill.tag) exchange_from=\(from)"
            + " exchange=\(pending ? "pending" : (exchange ? "yes" : "no")) place=\(place)" + gateNote
        guard !exchange else { return (nil, note, exchange, pending) }
        var made = whiteboardWalk(skill, code: false)
        // The voice speaks first; the walk starts at the example.
        made.voiceTask = packOpeningTask(skill, walks: true)
        made.planNotes.append(note)
        return (made, note, exchange, pending)
    }

    /// When Jev's skill pick is at the skill floor and the pack declares `picture`, the pack's opening plans the turn (one owner).
    func packOwnsFreshPicture() -> Decide.TurnPlan? {
        guard let id = skillPick, let skill = PresentationSkillRegistry.shared.skill(id),
              skill.presentation.whiteboardMayOwnPicture, skill.hasWalk,
              var made = ideaPackPlan(opening: skill) else { return nil }
        made.planNotes.append("[canvas island-plan] fresh walk owner=pack skill=\(skill.tag)"
                              + String(format: " skill_confidence=%.2f", answers?.skill?.confidence ?? 0))
        return made
    }

    /// With `code`, the pseudocode is walked over the same example.
    func whiteboardWalk(_ skill: PresentationSkill, code: Bool) -> Decide.TurnPlan {
        let selection = explainSelection(namedWhiteboard: true)
        var explanation = selection.explanation
            ?? Decide.Explanation(main: .stateWalk, place: .whiteboard, newcomer: answers?.newcomer ?? 0)
        // A state machine stays one; anything else on the whiteboard walks as states.
        if !Decide.whiteboardWays.contains(explanation.main) { explanation.main = .stateWalk }
        explanation.place = .whiteboard
        // The pack's picture owner chose the walk: the example writer may not decline it.
        explanation.forced = true
        if code, !explanation.supports.contains(.code) { explanation.supports.append(.code) }
        var made = explained(Decide.ExplainWaySelection(scores: selection.scores, explanation: explanation,
                                                        forcedBy: selection.forcedBy),
                             budget: .gistAndNudge)
        made.authorSkill = PresentationSkill.normalisedID(skill.id)
        let held = code ? board.packWalk : heldWalk(for: skill)
        made.packWalk = .init(skill: PresentationSkill.normalisedID(skill.id),
                              subject: held?.subject ?? turn.text, record: held?.record, focus: held?.focus)
        made.planNotes.append(subjectContinuityNote)
        return made
    }

    /// The pack's island joins the whiteboard walk as a section island that does not walk its
    /// Loops.
    func withSectionIsland(_ drawn: Decide.TurnPlan, island: Decide.TurnPlan,
                           skill: PresentationSkill) -> Decide.TurnPlan {
        guard !skill.presentation.whiteboardFirst else { return drawn }
        var made = drawn
        let pieces = island.pieces.filter { if case .island = $0.content { true } else { false } }
        guard !pieces.isEmpty else { return drawn }
        made.pieces += pieces.map { piece in
            var marked = piece
            marked.holdsSections = true
            return marked
        }
        let held = made.actions
        made.actions += island.actions.filter { !held.contains($0) }
        let pointer = Self.pointerSection(skill)
        made.planNotes.append("[canvas island-plan] section island skill=\(skill.tag)"
                              + " island=\(pieces.first?.reserved?.surface ?? "none")"
                              + " walk_section=\(pointer ?? skill.walkAnchor ?? "none")"
                              + " as=\(pointer == nil ? "not_in_first_pass" : "prose_pointer")"
                              + " first_pass=\(skill.presentation.firstPass.count)")
        return made
    }

    /// `nil` when the first pass lacks the walk anchor (Read opens with `gist` and `questions` only).
    static func pointerSection(_ skill: PresentationSkill) -> String? {
        guard let anchor = skill.walkAnchor else { return nil }
        let firstPass = skill.presentation.firstPass
        return firstPass.isEmpty || firstPass.contains(anchor) ? anchor : nil
    }

    // MARK: Walks on the whiteboard, jobs for an agent

    /// Where the held pack walks: Jev naming the held island that has its own walk (`target`, `thing_on_board`,
    /// `walk_subject`) keeps the walk there.
    func packWalksOnWhiteboard(_ skill: PresentationSkill) -> Bool {
        let island = board.skillIsland.flatMap { $0.walkAnchor == nil ? nil : $0.surface }
        let walked = answers?.walkSubject.flatMap { $0.confidence >= t.walkSubjectCut ? board.place(key: $0.value)?.address.surface : nil }
        return skill.presentation.walksOnWhiteboard(subjectIslandWalks: island != nil && (namedIsland == island || walked == island))
    }

    /// On a `walk_place: whiteboard` pack's subject, an asked walk is drawn and walked on the
    /// whiteboard. `nil` for any other turn.
    func packWhiteboardWalkPlan() -> Decide.TurnPlan? {
        guard let held = Self.heldPack(board), packWalksOnWhiteboard(held.skill),
              choice(answers?.turnKind) != .control else { return nil }
        let place = choice(answers?.namedPlace)
        guard place != .island else { return nil }
        let wantsWalk = answers?.wantsWalk ?? 0
        let asked = wantsWalk >= t.wantsWalkCut
        if board.pausedWalk != nil, !asked { return nil }
        if turn.anchors.contains(where: { isWhiteboard($0) && $0.part != nil }) { return nil }
        if let subject = answers?.walkSubject, subject.confidence >= t.walkSubjectCut,
           drawingNamed(board.place(key: subject.value)?.address) != nil { return nil }
        var made = packWhiteboardWalk(held.skill)
        made.planNotes.append("[canvas island-plan] pack walk place=whiteboard route=asked_walk"
                              + " skill=\(held.skill.tag)"
                              + String(format: " wants_walk=%.2f cut=%.2f", wantsWalk, t.wantsWalkCut)
                              + " answer_shape=\(choice(answers?.answerShape)?.rawValue ?? "unanswered")"
                              + " named_place=\(place?.rawValue ?? "unanswered")")
        return made
    }

    /// A new example for this turn's words, with the pack's `whiteboard_walk` rules and `voice_walk` line.
    func packWhiteboardWalk(_ skill: PresentationSkill) -> Decide.TurnPlan {
        var made = whiteboardWalk(skill, code: false)
        made.packWalk = .init(skill: PresentationSkill.normalisedID(skill.id), subject: turn.text, record: nil,
                              focus: nil)
        let goals = skill.voiceGoals.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = skill.presentation.prompt("voice_walk")
            ?? "The walk is being drawn on the whiteboard now. Say one sentence that sets it up, then stop."
        made.voiceTask = "Presentation skill \(skill.tag). Goals for you, not lines to read out:\n" + goals + "\n" + line
        return made
    }

    /// A skill island's job item goes to a background agent without asking; the result amends the
    /// island it came from.
    func packJobPlan() -> Decide.TurnPlan? {
        guard let held = board.skillIsland, !held.jobs.isEmpty else { return nil }
        let words = Self.jobKey(turn.text)
        guard !words.isEmpty, let job = held.jobs.first(where: { Self.jobKey($0) == words }) else { return nil }
        let source = board.source.map { "\($0.data.title) (\($0.data.ref))" } ?? board.documentInPlay
        var brief = job
        if let source {
            brief += "\n\nThe job is about the source on the board: \(source). Search outside the source when the job"
                + " needs it: other papers, baselines, background. Name where each finding comes from."
        }
        var ref = newRequest(brief: brief)
        // The pack's own stated task is sent as it stands.
        ref.taskSpecified = 1
        ref.detailedBrief = 0
        var made = plan(.work(ref), pieces: [], budget: .none, actions: [.dispatch(ref)])
        made.planNotes.append("[canvas island-plan] pack job island=\(held.surface) skill=\(held.skill)"
                              + " source=\(turn.source == .click ? "click" : "words") action=dispatch")
        return made
    }

    /// A job's words for matching: lowercased letters and digits, single spaces.
    static func jobKey(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    // MARK: Layers after a whiteboard walk

    /// The pack whose picture the whiteboard owns while the board has no island of that pack.
    var packWalkWithoutIsland: (skill: PresentationSkill, walk: Decide.BoardState.PackWalk)? {
        guard board.skillIsland == nil, let walk = board.packWalk,
              let skill = PresentationSkillRegistry.shared.skill(walk.skill) else { return nil }
        return (skill, walk)
    }

    func firstLayer(_ skill: PresentationSkill) -> PresentationSkill.Presentation.Offer? {
        skill.presentation.layers.lazy.compactMap { id in
            skill.presentation.offers.first { $0.id == id && ($0.section != nil || $0.walks) && Self.runs($0, on: board) }
        }.first
    }

    /// A layer of the pack whose picture the whiteboard owns: the code layer walks over the same example on the whiteboard; other layers go on a companion island. `nil` when the pack has no layer.
    func companionLayerPlan(_ offer: PresentationSkill.Presentation.Offer? = nil) -> Decide.TurnPlan? {
        guard let (skill, walk) = packWalkWithoutIsland, let layer = offer ?? firstLayer(skill) else { return nil }
        if layer.walks {
            var made = whiteboardWalk(skill, code: true)
            // The code goes beside the example already drawn and walks over it, not as a second drawing.
            let drawing = board.latestDrawing.flatMap { isWhiteboard($0) ? $0 : nil }
            if let drawing {
                made.pieces = made.pieces.map { piece in
                    guard case let .whiteboard(request) = piece.content else { return piece }
                    var changed = piece
                    changed.drawing = .edit(drawing)
                    changed.content = .whiteboard(request: request
                        + "\n\nWrite the code beside the example already drawn on the whiteboard, and walk the code"
                        + " over that same example. Do not draw the example again.")
                    return changed
                }
            }
            // One sentence from the record's takeaway, no counts: the voice speaks before the code exists.
            let takeaway = walk.record?.takeaway.map { " The example's takeaway, to say in your own words: " + $0 }
                ?? " Say what the code does, as the picture showed it."
            // The voice says what the code does to the example, never that it is missing or unwritten.
            made.voiceTask = "Presentation skill \(skill.tag). The code for this example is being put beside it on"
                + " the whiteboard now and walked line by line over the same values. This is short code written for"
                + " the example, not a file of any project. Your whole reply is one sentence: what this code does to"
                + " the example's values." + takeaway + " Say no number of passes, loops or lines, describe no line,"
                + " and name no variant of the method. Never say there is no code, no file or nothing to show, and"
                + " never speak about what is or is not written or drawn."
            made.planNotes.append("[canvas island-plan] pack layer skill=\(skill.tag) layer=\(layer.id)"
                                  + " place=whiteboard action=walk-code drawing="
                                  + (drawing.map { "edit:" + $0.traceName } ?? "new"))
            return made
        }
        guard let section = layer.section else { return nil }
        var made = island(amend: nil)
        guard made.pieces.contains(where: { if case .island = $0.content { true } else { false } }) else { return nil }
        made.authorSkill = PresentationSkill.normalisedID(skill.id)
        // The companion holds the layer and the rest of the first pass, never the whiteboard's picture.
        made.authorSections = [section] + skill.presentation.firstPass.filter { $0 != skill.walkAnchor && $0 != section }
        let words = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
        made.pieces = made.pieces.map { piece in
            guard case .island = piece.content else { return piece }
            var changed = piece
            changed.content = .island(request: walk.subject
                + "\nThe example of this idea is already drawn and walked on the whiteboard. Do not draw it again,"
                + " and write no section for it. Write the section #\(section) as the recipe writes it, over that"
                + " same example: " + layer.says
                + (walk.record == nil ? "" : " Take every value, state and result from the facts of the example"
                    + " given with the recipe; copy them, never recompute them.")
                + (words.isEmpty || words == walk.subject ? "" : "\nThe person asked: " + words))
            return changed
        }
        // One pass, docked beside the whiteboard; the whiteboard keeps the camera.
        made.authorCompanionOf = board.latestDrawing.flatMap { isWhiteboard($0) ? $0.surface : nil }
            ?? board.places.first { $0.kind == .whiteboardElement }?.address.surface
        made.authorExampleRecord = walk.record
        made.voiceTask = Self.companionVoiceTask(skill: skill, layer: layer, record: walk.record,
                                                 spent: board.exampleSpent)
        made.planNotes.append("[canvas island-plan] pack layer skill=\(skill.tag) layer=\(layer.id)"
                              + " section=\(section) place=companion-island"
                              + " beside=\(made.authorCompanionOf ?? "none") record=\(walk.record == nil ? "no" : "yes")")
        return made
    }

    /// Three or four sentences from the record's reason and naive state, pointing at the deciding items; without a record, the layer's own words.
    static func companionVoiceTask(skill: PresentationSkill, layer: PresentationSkill.Presentation.Offer,
                                   record: ExampleRecord?, spent: Set<String> = []) -> String {
        let lead = "Presentation skill \(skill.tag). The next layer is being written now on an island beside the"
            + " whiteboard: " + layer.says + " Speak now; do not wait for the island and do not describe it."
        // A fact already said is named as said.
        if let voice = LayerContract.contract(layer.id)?.voice, !voice.isEmpty, let record {
            var facts = [record.factsBlock]
            for fact in ["reason", "property", "naive", "cost", "fails"] where spent.contains(fact) {
                facts.append("Already said, do not repeat: the example's \(fact == "fails" ? "failure case" : fact).")
            }
            // The walk's outro already said the takeaway.
            if spent.contains("takeaway"), let takeaway = record.takeaway {
                facts.append("Already said by the walk, do not repeat or paraphrase: \"\(takeaway)\"")
            }
            if spent.contains("reason"), let reason = record.reason {
                facts.append("Already said by the walk, do not repeat or paraphrase: \"\(reason)\"")
            }
            if let readout = record.readout { facts.append("The value each item keeps: \(readout).") }
            if !record.terms.isEmpty {
                facts.append("Terms, defined the first time you use one: "
                             + record.terms.map { "\($0.term) = \($0.plain)" }.joined(separator: "; ") + ".")
            }
            Trace.line("companion voice layer=\(layer.id) from=contract spent=\(spent.sorted().joined(separator: ","))")
            return lead + " " + voice + " Three or four sentences, each adding something the walk did not say. Name a"
                + " step only by its title.\n" + facts.joined(separator: "\n")
        }
        guard let record, let reason = record.reason else {
            return lead + " Give it in three or four sentences, pointing back at the example on the whiteboard,"
                + " with its values and steps as its walk showed them. Name a step only by its title."
        }
        var facts = [spent.contains("reason") ? "Already said, do not repeat: \"" + reason + "\"" : "The example's reason: " + reason]
        if spent.contains("takeaway"), let takeaway = record.takeaway {
            facts.append("Already said by the walk, do not repeat or paraphrase: \"\(takeaway)\"")
        }
        if let decisive = record.decisive, let title = record.title(ofStep: decisive.step) {
            facts.append("The deciding step is \"\(title)\", about \(record.labelList(decisive.items)): "
                         + decisive.property)
            let naive = record.places.compactMap { place -> String? in
                guard let held = decisive.naiveState[place.id] else { return nil }
                return "\(place.label): \(record.labelList(held))"
            }.joined(separator: "; ")
            if !naive.isEmpty { facts.append("Without that property, after \"\(title)\" the places would hold: \(naive).") }
            let cues = decisive.items.map { "⟨hl:\($0)⟩ for \(record.label($0))" }.joined(separator: ", ")
            facts.append("Point at the deciding items on the whiteboard as you name them: " + cues + ".")
        }
        if let cost = record.cost { facts.append("Cost, from this example's size: " + cost) }
        if let fails = record.failsWhen { facts.append("When it fails: " + fails) }
        if record.decisive?.kind != .tie, record.primitives == nil {
            facts.append("This example has no tie: do not speak of ties, or of items that share or have the same value.")
        }
        return lead + " Say three or four sentences, in your own words, from these facts only, each adding something"
            + " the walk did not say: the property on the deciding step, what the naive way would give there, then"
            + " the cost or when it fails. Do not restate the walk, and do not stop after two sentences. Name a step"
            + " only by its title. Never claim a relation between items that these facts do not give."
            + "\n" + facts.joined(separator: "\n")
    }

    /// A non-walk turn about the whiteboard's pack picture gets the next layer on the companion island; a new idea opens its own picture.
    func continuePackWalk(_ skill: PresentationSkill) -> Decide.TurnPlan? {
        guard let (held, walk) = packWalkWithoutIsland,
              PresentationSkill.normalisedID(held.id) == PresentationSkill.normalisedID(skill.id),
              continuesHeldSubject, walk.record != nil,
              (answers?.wantsWalk ?? 0) < t.wantsWalkCut else { return nil }
        // A question about the example is answered on that picture; a named layer was handled by `heldPackFollowUp`.
        let drawing = walk.focus ?? board.latestDrawing
        var made = plan(.answer, pieces: [voice(about: drawing)], budget: .full,
                        actions: drawing.map { [.show($0)] } ?? [])
        made.authorSkill = PresentationSkill.normalisedID(skill.id)
        made.packWalk = walk
        made.voiceTask = "Answer the newest question using the existing example and its facts."
            + " Do not restart its walk or describe a different example. Point at the relevant parts as you explain."
        made.planNotes.append(subjectContinuityNote)
        made.planNotes.append("[canvas island-plan] pack question answered on existing picture skill=\(skill.tag)")
        return made
    }

    // MARK: Follow-ups on the held pack subject

    /// A question about the current example keeps its record and picture, never a new example. Only the literal walk judgment requests playback.
    func answerHeldExampleQuestion() -> Decide.TurnPlan? {
        guard turn.source != .click, turn.anchors.isEmpty, !onlyAcknowledges, !wantsNewIsland,
              choice(answers?.turnKind) == .respond, continuesHeldSubject,
              (answers?.wantsWalk ?? 0) < t.wantsWalkCut,
              let walk = board.packWalk, let record = walk.record,
              let skill = PresentationSkillRegistry.shared.skill(walk.skill),
              skillPick == PresentationSkill.normalisedID(skill.id),
              let drawing = walk.focus ?? board.latestDrawing else { return nil }
        if let control = choice(answers?.controlKind), control != .none { return nil }
        // An explicitly asked drawing keeps its own owner.
        if visualScore.band != .none, choice(answers?.namedPlace) != .island { return nil }
        if let held = board.skillIsland {
            guard PresentationSkill.normalisedID(held.skill) == PresentationSkill.normalisedID(walk.skill)
            else { return nil }
            if let subject = held.subject {
                guard subject == walk.subject else { return nil }
            } else {
                // Older companion snapshots have no subject identity: require an explicit reference to the picture.
                guard [jevTarget, thingOnBoard].contains(where: { $0?.surface == drawing.surface }) else { return nil }
            }
        }
        let allowed = Set([drawing.surface, board.skillIsland?.surface].compactMap { $0 })
        if [jevTarget, thingOnBoard].compactMap({ $0 }).contains(where: { !allowed.contains($0.surface) }) {
            return nil
        }
        let layers = answers?.probabilities[JevAnswers.Key.packLayer.rawValue] ?? [:]
        let top = layers.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }
        if let top, top.key != JevAnswers.noneKey, top.key != JevAnswers.packAnswerNowKey,
           top.value >= t.packFollowUpCut,
           skill.presentation.offers.first(where: { $0.id == top.key })?.action != "walk" {
            // A confident theory/code layer keeps its own contract.
            return nil
        }
        var made = plan(.answer, pieces: [voice(about: drawing)], budget: .full, actions: [.show(drawing)])
        made.authorSkill = PresentationSkill.normalisedID(skill.id)
        made.packWalk = walk
        made.voiceTask = "Answer the newest question directly in two to four short sentences using the existing"
            + " example and its recorded states. Give the requested state or order first, then explain only the"
            + " relevant move. The full trace stays on the picture; do not narrate every recorded step again."
            + " Point at its relevant parts. Do not create another example, restart its walk, add an introductory"
            + " acknowledgement, or end with an unrelated offer."
            + " A step's cause explains its starting conditions, not the state after the step."
            + " When referring to the result after all steps, use this recorded result exactly: "
            + (record.stateLines.last ?? "No final state is recorded.")
            + " Answer the requested state or order directly. Add no unrequested counts, free-space claims or status."
        made.planNotes.append(subjectContinuityNote)
        made.planNotes.append("[canvas island-plan] existing example question skill=\(skill.tag)"
                              + " layer=\(top?.key ?? "none") p_layer=\(top?.value ?? 0)"
                              + " layer_cut=\(t.packFollowUpCut) wants_walk=\(answers?.wantsWalk ?? 0)"
                              + " walk_cut=\(t.wantsWalkCut) outcome=answer-current-record")
        return made
    }

    /// The pack of the board's skill island, else the pack whose picture the whiteboard owns. Only packs with `layers`.
    struct HeldPack {
        var skill: PresentationSkill
        /// What Jev is told: the pack and its subject.
        var described: String
        var layers: [JevAnswers.Option]
    }

    /// The one owner of "can this offer run on this board?": an offer that needs a source runs only while the board holds one of that kind.
    static func runs(_ offer: PresentationSkill.Presentation.Offer, on board: Decide.BoardState) -> Bool {
        guard let kind = offer.source else { return true }
        return board.source.map { ($0.isCode ? "code" : "document") == kind } ?? false
    }

    static func heldPack(_ board: Decide.BoardState) -> HeldPack? {
        let registry = PresentationSkillRegistry.shared
        guard let id = board.skillIsland?.skill ?? board.packWalk?.skill, let skill = registry.skill(id),
              !skill.isGeneral, !skill.presentation.layers.isEmpty else { return nil }
        let subject = board.skillIsland?.subject ?? board.packWalk?.subject
            ?? (skill.subjects.contains(PresentationSkill.documentSubject) ? board.documentInPlay : nil)
        let presentation = skill.presentation
        let layers = presentation.offers
            .filter { (presentation.layers.contains($0.id) || $0.action == "walk") && runs($0, on: board) }
            .map { JevAnswers.Option(key: $0.id, label: $0.says) }
        guard !layers.isEmpty else { return nil }
        let name = PresentationSkill.normalisedID(skill.id)
        let described = "the \(name) skill's answer about "
            + (subject.map { "\"\($0.prefix(160))\"" } ?? "the subject on the board")
            + (board.skillIsland != nil ? ", on its island" : ", drawn on the whiteboard")
        return HeldPack(skill: skill, described: described, layers: layers)
    }

    /// While a pack's subject is held, a turn Jev keeps in that pack and that names one of its ways
    /// in is answered by the pack. Runs before the ranked work-start decision.
    func heldPackFollowUp(allowsControl: Bool = false) -> Decide.TurnPlan? {
        guard turn.source != .click, turn.anchors.isEmpty, let held = Self.heldPack(board) else { return nil }
        let kind = choice(answers?.turnKind)
        // An unsure control kind ("Go deeper." at continue 0.46) is a way into the pack; a sure one stays with the control rules.
        let controlKind = choice(answers?.controlKind)
        let unsureControl = kind == .control && (allowsControl || controlKind == nil || controlKind == JevAnswers.ControlKind.none)
        if let kind, kind != .respond, kind != .show, kind != .doWork, !unsureControl { return nil }
        guard (answers?.taskAction?.value ?? .new) == .new else { return nil }
        let id = PresentationSkill.normalisedID(held.skill.id)
        let skillProbabilities = answers?.probabilities[JevAnswers.Key.skill.rawValue] ?? [:]
        let skillP = skillProbabilities.first { PresentationSkill.normalisedID($0.key) == id }?.value
            ?? (answers?.skill.map { PresentationSkill.normalisedID($0.value) == id ? $0.confidence : 0 })
        let layerProbabilities = answers?.probabilities[JevAnswers.Key.packLayer.rawValue] ?? [:]
        let top = layerProbabilities.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }
        func f(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "unanswered" }
        let listed = layerProbabilities.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map { "\($0.key)=\(f($0.value))" }.joined(separator: " ")
        var note = "[canvas island-plan] pack follow-up skill=\(held.skill.tag) p_skill=\(f(skillP))"
            + " pack_layer: \(listed.isEmpty ? "unanswered" : listed)" + " cut=\(f(t.packFollowUpCut))"
            + " turn_kind=\(kind?.rawValue ?? "unanswered")"
            + " control_kind=\(answers?.controlKind.map { "\($0.value.rawValue)@" + f($0.confidence) } ?? "unanswered")"
        guard let skillP, skillP >= t.packFollowUpCut, let top, top.key != JevAnswers.noneKey,
              top.key != JevAnswers.packAnswerNowKey, top.value >= t.packFollowUpCut else { return nil }
        let made = top.key == "next" ? nextLayerPlan() : wayDeeper(top.key, pr: nil)
        guard var made else { return nil }
        note += " choice=\(top.key) action=in-pack instead_of=\(kind == .doWork ? "dispatch" : "default")"
        made.planNotes.append(note)
        return made
    }

    // MARK: Depth while a pack is held

    enum PackDepth {
        /// A way into the pack (a layer, its walk, or the next layer).
        case go(Decide.TurnPlan)
        /// Answer now, with no deeper layer and no walk.
        case answer
        /// Within the margin or under the floor: the person is asked.
        case ask(Decide.TurnPlan)
        /// About something else, or unanswered: `which_action` decides.
        case pass
    }

    /// Hidden from `which_action` while a pack is held: `pack_layer` decides depth (one owner, J4).
    static let packOwnedActions: Set<String> = ["pack_next_layer", "walk", "whiteboard_walk", "skill_island"]

    /// `pack_layer` alone decides continue against `answer_now`, by level probability. `none` on
    /// top passes to `which_action`; under the choice floor or within `whichActionMargin`, ask.
    func packDepth() -> (depth: PackDepth, line: String)? {
        guard turn.source != .click, let held = Self.heldPack(board) else { return nil }
        let shares = answers?.probabilities[JevAnswers.Key.packLayer.rawValue] ?? [:]
        func f(_ value: Double) -> String { String(format: "%.2f", value) }
        let listed = shares.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map { "\($0.key)=\(f($0.value))" }.joined(separator: ",")
        var line = "[canvas rank] layer=pack_depth skill=\(held.skill.tag)"
            + " pack_layer=\(listed.isEmpty ? "unanswered" : listed)"
        guard !shares.isEmpty else { return (.pass, line + " outcome=pass:unanswered") }
        let answerP = shares[JevAnswers.packAnswerNowKey] ?? 0
        let noneP = shares[JevAnswers.noneKey] ?? 0
        let ways = shares.filter { $0.key != JevAnswers.packAnswerNowKey && $0.key != JevAnswers.noneKey }
        let continueP = Swift.min(ways.values.reduce(0, +), 1)
        let floor = t.choiceConfidenceFloor
        let margin = t.whichActionMargin
        line += " continue=\(f(continueP)) answer=\(f(answerP)) none=\(f(noneP)) floor=\(f(floor)) margin=\(f(margin))"
        if noneP >= Swift.max(continueP, answerP) { return (.pass, line + " outcome=pass:none") }
        let goes = continueP >= answerP
        let (high, low) = goes ? (continueP, answerP) : (answerP, continueP)
        if high < floor || high - low < margin {
            let asked = askToChoose("pack_next_layer", Decide.ActionCatalogue.handBack)
            return (.ask(asked), line + " outcome=answer:\(high < floor ? "floor" : "margin")")
        }
        guard goes else { return (.answer, line + " outcome=answer") }
        guard let way = ways.max(by: { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value })?.key else {
            return (.pass, line + " outcome=pass:no_way")
        }
        if way == "next" {
            guard let made = nextLayerPlan() else { return (.answer, line + " way=next outcome=answer:no_layer") }
            return (.go(made), line + " way=next outcome=continue")
        }
        if let made = wayDeeper(way, pr: nil) {
            return (.go(made), line + " way=\(way) outcome=continue")
        }
        // A walk with no plan goes where `packWalksOnWhiteboard` says; else ask in one line.
        if way == "walk" {
            if let made = packWhiteboardWalkPlan() {
                return (.go(made), line + " way=walk outcome=continue:whiteboard_walk")
            }
            if let made = buildShow("walk") { return (.go(made), line + " way=walk outcome=continue:island_walk") }
        }
        let first = way == "walk" ? "walk" : "pack_next_layer"
        return (.ask(askToChoose(first, Decide.ActionCatalogue.handBack)), line + " way=\(way) outcome=answer:no_plan")
    }
}
