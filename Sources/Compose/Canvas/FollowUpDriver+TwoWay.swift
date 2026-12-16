import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import VoiceTurn

// "Answer now, go deeper": a quick island first; the deep run's field blocks rewrite only their sections, and its whole plan rewrites the island at the end.

extension FollowUpDriver {

    nonisolated static var generalSkill: PresentationSkill { PresentationSkillRegistry.shared.general() }

    /// The pack that opened the plan, else `general`.
    static func planSkill(_ plan: GeneralPlan?) -> PresentationSkill {
        guard let plan, !plan.isGeneral, let skill = PresentationSkillRegistry.shared.skill(plan.skillID) else {
            return generalSkill
        }
        return skill
    }

    /// The turn's skill when its deep run fills its own island (`deep_target: same-island`), else `nil`.
    nonisolated static func sameIslandSkill(_ presentation: JevAnswers.Presentation?) -> PresentationSkill? {
        guard let pick = presentation?.skill, pick.confidence >= PresentationSkill.confidenceFloor,
              let skill = PresentationSkillRegistry.shared.skill(pick.value), skill.fillsSameIsland,
              !skill.sectionAnchors.isEmpty,
              // The agent run pack opens only through its own loop.
              !skill.presentsLoop else { return nil }
        return skill
    }

    /// The one opener of a two-way plan. The turn opens it before its run starts, so the run is born filling
    /// this island; the island opens it again with the reply's gist. `nil` when the general recipe has no sections.
    @discardableResult
    nonisolated static func openTwoWayPlan(subject: String, boardID: UUID, question: String, gist: String,
                                           amends: Bool, presentation: JevAnswers.Presentation?)
        -> (plan: GeneralPlan, reused: Bool)? {
        let store = GeneralPlanStore.shared
        let mode: GeneralPlan.Mode = amends ? .amend : .island
        let opened: (plan: GeneralPlan, reused: Bool)
        if let pack = sameIslandSkill(presentation) {
            opened = store.open(subject: subject, board: boardID, skill: pack, mode: mode)
        } else {
            guard Set(GeneralPlanStore.anchors).isSubset(of: generalSkill.sectionAnchors) else { return nil }
            opened = store.open(subject: subject, board: boardID, question: question, gist: gist, mode: mode)
        }
        if amends { store.bind(subject: subject, island: subject) }
        return opened
    }

    /// The plan a deep run's rewrite reads: the general plan of its subject,
    /// else the board's skill plan.
    func deepPlan(_ deep: DeepRun) -> PresentationPlan? {
        if let subject = deep.twoWay {
            return GeneralPlanStore.shared.presentationPlan(subject: subject, skill: deep.skill)
        }
        return PresentationSkillRegistry.shared.boardContext(deep.boardID)?.plan
    }

    // MARK: The quick island

    /// `nil` leaves the turn to the usual voice-turn island.
    func presentTwoWayIsland(subject: String, boardID: UUID, question: String, reply: String,
                             context: VoiceTurnContext, topic: String?, placement: Decide.Placement?,
                             islandID: String?, presentation: JevAnswers.Presentation?,
                             rewritesOnlySections: Bool = false,
                             onShown shown: @escaping @MainActor (AuthoringCoordinator.Job) -> Void)
        -> AuthoringCoordinator.Job? {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let gist = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let amends: Bool = if case .amend? = placement { true } else { false }
        // An amend's writer may answer alone, with no voice outline.
        guard !question.isEmpty, !gist.isEmpty || amends, let coordinator = registry.surface(for: boardID) else {
            return nil
        }
        if let pack = Self.sameIslandSkill(presentation) {
            return presentPackIsland(skill: pack, subject: subject, boardID: boardID, question: question, gist: gist,
                                     context: context, topic: topic, placement: placement, islandID: islandID,
                                     presentation: presentation, onShown: shown)
        }
        let skill = Self.generalSkill
        let amended: String? = if case let .amend(address)? = placement { address.surface } else { nil }
        guard let opened = Self.openTwoWayPlan(subject: amended ?? subject, boardID: boardID, question: question,
                                               gist: gist, amends: amended != nil, presentation: presentation) else {
            trace("general plan not opened subject=\(subject) reason=general recipe has no sections")
            return nil
        }
        let store = GeneralPlanStore.shared
        var instructions = AuthorInstructions(presentation: presentation)
        instructions.recipeSkill = skill
        if let island = amended {
            // The turn record says the island is a quick island whose sections this answer rewrites.
            guard rewritesOnlySections,
                  let document = coordinator.document[island]?.island?.document, document.status != .streaming else {
                trace("general plan opened subject=\(island) island=\(island) mode=\(opened.plan.mode.rawValue)")
                return nil
            }
            instructions.plan = PresentationPlan(skill: skill, json: opened.plan.json)
            instructions.sections = ["answer", "checking"]
            instructions.rewritesOnlySections = true
            let job = authoring.author(
                boardID: boardID,
                source: .amend(existingDocument: document.text, question: question, anchorBlockID: nil,
                               material: .voiceTurn(outline: gist, context: context)),
                title: coordinator.document[island]?.label ?? question, parentIslandID: nil, anchor: nil,
                into: island, topic: topic, instructions: instructions, onFirstContent: shown)
            if job != nil {
                trace("general plan opened subject=\(opened.plan.subject) island=\(island) mode=island reused=yes")
            }
            return job
        }
        instructions.plan = PresentationPlan(skill: skill, json: opened.plan.json)
        let job = authoring.author(
            boardID: boardID,
            source: .voiceTurn(question: question, outline: gist, context: context),
            title: question, parentIslandID: nil, anchor: nil, mintAs: islandID,
            topic: topic, instructions: instructions, onFirstContent: shown)
        guard let job else {
            trace("general plan not opened subject=\(subject) reason=no authoring job")
            return nil
        }
        store.bind(subject: subject, island: job.islandID)
        trace("general plan opened subject=\(subject) island=\(job.islandID) mode=island")
        return job
    }

    /// Written with the pack's recipe from its quick sources, every field shown as checking.
    func presentPackIsland(skill: PresentationSkill, subject: String, boardID: UUID, question: String, gist: String,
                           context: VoiceTurnContext, topic: String?, placement: Decide.Placement?,
                           islandID: String?, presentation: JevAnswers.Presentation?,
                           onShown shown: @escaping @MainActor (AuthoringCoordinator.Job) -> Void)
        -> AuthoringCoordinator.Job? {
        let store = GeneralPlanStore.shared
        if case let .amend(address)? = placement {
            let island = address.surface
            Self.openTwoWayPlan(subject: island, boardID: boardID, question: question, gist: gist, amends: true,
                                presentation: presentation)
            trace("pack plan opened skill=\(skill.tag) subject=\(island) island=\(island) mode=amend")
            return nil
        }
        guard let opened = Self.openTwoWayPlan(subject: subject, boardID: boardID, question: question, gist: gist,
                                               amends: false, presentation: presentation) else { return nil }
        var instructions = AuthorInstructions(presentation: presentation)
        instructions.recipeSkill = skill
        instructions.fieldStatus = store.statusLine(subject: opened.plan.subject)
        // Once the first pass lands, the view moves to `lands_on`; a question answered in the opening turn becomes an `ask-*` section.
        let askAfterLand: (@MainActor (AuthoringCoordinator.Job) -> Void)? = { [weak self] job in
            self?.addOpeningAsk(job: job, question: question, gist: gist, context: context, skill: skill)
        }
        var landed: (@MainActor (AuthoringCoordinator.Job, Bool) -> Void)?
        if let anchor = skill.presentation.landsOn {
            let reveal = revealSection
            let surfaces = registry
            let tag = skill.tag
            let log = trace
            landed = { (job: AuthoringCoordinator.Job, ok: Bool) in
                let landedSurface = surfaces.surface(for: job.boardID)
                let landedIsland = landedSurface?.document[job.islandID]?.island
                let text: String = landedIsland?.document?.text ?? ""
                let needle = "Part(\"\(anchor)\""
                let has = ok && text.contains(needle)
                // The opening walk owns the view; it moves to `lands_on` when the walk ends.
                let walkOwnsView = has && FollowUpDriver.openingWalkOwnsView(skill, text: text)
                if has, !walkOwnsView { reveal?(job.boardID, job.islandID, anchor) }
                // The island is checked against its source; a header naming people the source does not list gets one repair.
                if ok, let record = SourceRecordStore.shared.record(board: job.boardID),
                   let surface = surfaces.surface(for: job.boardID) {
                    let check = record.islandCheck(text)
                    let bad = record.badLocators(text)
                    var repair = 0
                    if let fixed = check.repairedHeader {
                        surface.updateDocument(islandID: job.islandID, journal: true, title: nil) { document in
                            let lines: [String] = document.text
                                .split(separator: "\n", omittingEmptySubsequences: false)
                                .map { (line: Substring) -> String in
                                    let text = String(line)
                                    return OpenUILang.statementID(of: text) == "header" ? fixed : text
                                }
                            document.text = lines.joined(separator: "\n")
                        }
                        repair = 1
                    }
                    if let fixed = record.headerYearRepair(surface.document[job.islandID]?.island?.document?.text ?? text) {
                        surface.updateDocument(islandID: job.islandID, journal: true, title: nil) { document in
                            document.text = SourceRecord.replacingHeader(in: document.text, with: fixed.header)
                        }
                        log("source island header year repaired island=\(job.islandID) was=\(fixed.was)"
                            + " now=\(fixed.now) basis=\(fixed.basis)")
                    }
                    let headerState: String = check.header == nil ? "ok" : "mismatch"
                    var checkLine = "source island check id=\(job.islandID) bad_locators=\(bad.count)"
                    checkLine += " generic_captions=\(check.generic.count)"
                    checkLine += " header=\(headerState) repair=\(repair)"
                    if let reason = check.header { checkLine += " reason=\"\(reason)\"" }
                    log(checkLine)
                    // Flags are only logged; no model call only checks or repairs (latency).
                    let flags = record.landingFlags(text)
                    log("source island flags id=\(job.islandID) \(flags.line) count=\(flags.count) repair=off")
                }
                let okText: String = ok ? "yes" : "no"
                let revealedText: String = walkOwnsView ? "after_walk" : has ? anchor : "none"
                log("pack island landed skill=\(tag) island=\(job.islandID) ok=\(okText) revealed=\(revealedText)")
                if ok { askAfterLand?(job) }
            }
        }
        let job = authoring.author(
            boardID: boardID,
            source: .voiceTurn(question: question, outline: gist,
                               context: quickContext(skill: skill, boardID: boardID, context: context)),
            title: question, parentIslandID: nil, anchor: nil, mintAs: islandID,
            topic: topic, instructions: instructions, onFirstContent: shown, onFinished: landed)
        guard let job else {
            trace("pack plan not opened skill=\(skill.tag) subject=\(subject) reason=no authoring job")
            return nil
        }
        store.bind(subject: subject, island: job.islandID)
        // The quick island is the board's skill island, so its walk, sections and offers follow.
        let skills = PresentationSkillRegistry.shared
        skills.rememberRecipeIsland(job.islandID, skill: skill.id, board: boardID)
        if skills.boardContext(boardID)?.plan == nil { skills.setBoardContext(skill, plan: nil, board: boardID) }
        skills.rememberIsland(job.islandID, skill: skill.id, board: boardID)
        trace("pack plan opened skill=\(skill.tag) subject=\(subject) island=\(job.islandID) mode=island"
              + " reused=\(opened.reused ? "yes" : "no")")
        return job
    }

    /// Adds the document's method figure to the material. Returns `image`, `caption` or `none` for the trace.
    @discardableResult
    func sourceFigure(into context: inout VoiceTurnContext, boardID: UUID) -> String {
        guard let document = DocumentSourceStore.shared.document(board: boardID),
              let figure = document.methodFigure, let url = figure.islandURL else {
            let pending = DocumentSourceStore.shared.figuresPending(board: boardID)
            trace("source figure for the opening island none reason=\(pending ? "still extracting" : "none extracted")"
                  + " fallback=drawn")
            return "none"
        }
        let image = quickSourceFigure?(boardID)
        if let image { context.images.append(image) }
        let caption = figure.caption.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "|", with: "/")
        let place = figure.location.isEmpty ? "" : ", \(figure.location)"
        let line = "Images (the source's own figure, saved by Bicycle; use only this URL):\n"
            + "- url: \(url) | shows: \(caption.isEmpty ? figure.label : caption) | source: \(figure.label) of the source\(place)"
            + (image == nil ? "\nYou did not see this figure; you have only its caption." : "")
        context.blocks += (context.blocks.isEmpty ? "" : "\n\n") + line
        trace("source figure for the opening island figure=\"\(figure.label)\" reason=\(document.methodFigureReason)"
              + " of=\(document.figures?.count ?? 0) image=\(image == nil ? "caption_only" : "attached") url=yes")
        return image == nil ? "caption" : "image"
    }

    /// A landed opening section with a Loop owns the view until its walk ends.
    static func openingWalkOwnsView(_ skill: PresentationSkill, text: String) -> Bool {
        guard let anchor = skill.presentation.openingWalk, text.contains("Part(\"\(anchor)\"") else { return false }
        return text.contains("= Loop(")
    }

    /// The most text one quick source adds.
    static let quickSourceLimit = 6_000

    /// Writes the opening turn's question onto the landed island as `ask-<n>`, from the same passages. A whole-source request adds none.
    func addOpeningAsk(job: AuthoringCoordinator.Job, question: String, gist: String, context: VoiceTurnContext,
                       skill: PresentationSkill) {
        guard let record = SourceRecordStore.shared.record(board: job.boardID),
              let coordinator = registry.surface(for: job.boardID),
              let document = coordinator.document[job.islandID]?.island?.document else { return }
        guard !SourceRecord.asksForOverview(question) else {
            trace("source opening ask not added island=\(job.islandID) reason=overview request")
            return
        }
        let hits = record.hits(question, limit: 6)
        guard !hits.isEmpty else {
            trace("source opening ask not added island=\(job.islandID) reason=no passages")
            return
        }
        let numbers = document.text.components(separatedBy: "Part(\"ask-").dropFirst()
            .compactMap { Int($0.prefix { $0.isNumber }) }
        let section = "ask-\((numbers.max() ?? 0) + 1)"
        // The spoken reply is the fallback; a missing source-writer result never starts another answer generation.
        let shared = SourceAnswerStore.shared.answer(question: question, recordID: record.id)
        guard let written = shared ?? Self.sourceOpeningAnswer(spoken: gist, hits: hits) else {
            trace("source opening ask not added island=\(job.islandID) reason=no completed answer")
            return
        }
        _ = coordinator.updateDocument(islandID: job.islandID, journal: true, title: nil) { document in
            document.text = written.inserting(section: section, into: document.text)
        }
        trace("source answer section written island=\(job.islandID) section=\(section)"
              + " checks=\(written.checks.rawValue) labels=\(written.labels.count)"
              + " path=opening_after_land owner=\(shared == nil ? "voice_reply" : "source_writer") same_text=yes")
    }

    /// Empty speech leaves the section absent; code never manufactures an answer.
    static func sourceOpeningAnswer(spoken: String, hits: [SourceRecord.Hit]) -> SourceAnswerText? {
        guard !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var seen: Set<String> = []
        let labels = hits.map(\.unit.label).filter { !$0.isEmpty && seen.insert($0).inserted }
        let title = hits.first?.unit.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return SourceAnswerText(title: title.isEmpty ? "From the source" : title, answer: spoken,
                                steps: [], missing: nil, labels: labels, checks: .off,
                                model: "voice-reply", ms: 0, failures: [])
    }

    func quickContext(skill: PresentationSkill, boardID: UUID, context: VoiceTurnContext) -> VoiceTurnContext {
        let sources = skill.presentation.quickSources.isEmpty ? ["board"] : skill.presentation.quickSources
        // Ungathered sources keep the turn's board context, so the quick answer is not empty while the document is read.
        let ungathered = sources.contains { ["source", "rulings"].contains($0) }
        var made = sources.contains("board") || ungathered ? context : VoiceTurnContext()
        var read: [String] = []
        for source in sources {
            switch source {
            case "board":
                read.append("board")
            case "none":
                break
            case "kb", "git", "source", "graph", "docs":
                guard let text = quickSourceText?(source, boardID)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else {
                    trace("pack quick source empty skill=\(skill.tag) source=\(source)")
                    continue
                }
                // The held source is already bounded by its lane budget.
                let limit = source == "source" ? Int.max : Self.quickSourceLimit
                let cut = text.count > limit ? String(text.prefix(limit)) + "\n…" : text
                made.blocks += (made.blocks.isEmpty ? "" : "\n\n") + cut
                read.append("\(source):\(cut.count)")
                // The method figure rides with the text for an author that sees images; its address and caption for every author.
                if source == "source" {
                    let figure = sourceFigure(into: &made, boardID: boardID)
                    if figure != "none" { read.append("figure:\(figure)") }
                }
            default:
                trace("pack quick source not gathered skill=\(skill.tag) source=\(source) reason=no gatherer yet")
            }
        }
        trace("pack quick sources skill=\(skill.tag) read=\(read.isEmpty ? "none" : read.joined(separator: ","))")
        return made
    }

    // MARK: The agent writes fields

    /// Each complete field block is merged and its section rewritten in place, out of view.
    func twoWayRunText(_ run: WorkRun, text: String, subject: String, boardID: UUID) {
        mergeDeepFields(key: run.id, startedAt: run.startedAt, text: text, subject: subject, boardID: boardID)
    }

    /// Merges each complete field block into the plan of `subject`, tells its milestone, and rewrites its sections. Returns the fields merged.
    @discardableResult
    func mergeDeepFields(key: UUID, startedAt: Date, text: String, subject: String, boardID: UUID) -> [String] {
        let store = GeneralPlanStore.shared
        var mergedNow: [String] = []
        if deepRuns[key] == nil {
            guard text.contains(Self.planFieldOpen), let plan = store.plan(subject: subject) else { return [] }
            store.claim(subject: subject, run: key)
            deepRuns[key] = DeepRun(boardID: boardID, islandID: plan.islandID ?? "", skill: Self.planSkill(plan),
                                    startedAt: startedAt, twoWay: subject)
            trace("general deep run fields watched run=\(key.uuidString.lowercased().prefix(8))"
                  + " subject=\(subject) island=\(plan.islandID ?? "none") mode=\(plan.mode.rawValue)")
        }
        guard var deep = deepRuns[key] else { return [] }
        let plan = store.plan(subject: subject)
        if deep.islandID.isEmpty, let island = plan?.islandID { deep.islandID = island }
        let parsed = Self.planFieldBlocks(in: deep.buffer + text)
        deep.buffer = parsed.rest
        let ms = Int(Date().timeIntervalSince(deep.startedAt) * 1000)
        let rewrites = plan?.mode == .island
        let known = plan?.fields ?? GeneralPlanStore.fields
        for field in parsed.fields {
            guard known.contains(field.name),
                  let parsedValue = try? JSONSerialization.jsonObject(with: Data(field.json.utf8), options: [.fragmentsAllowed])
            else {
                trace("general field skipped name=\(field.name) ms=\(ms) reason="
                      + (known.contains(field.name) ? "not json" : "not in the plan contract"))
                continue
            }
            // Claims with no location are dropped; none left is no merge and no milestone.
            guard let value = GeneralPlanStore.shown(field: field.name, value: parsedValue,
                                                     skillID: plan?.skillID ?? deep.skill.id) else { continue }
            guard let merged = store.mergeDeep(subject: subject, field: field.name, value: value) else { continue }
            if !deep.merged.contains(field.name) { deep.merged.append(field.name) }
            mergedNow.append(field.name)
            tellMilestone(field: field.name, value: value, subject: merged.subject, skill: deep.skill, boardID: boardID)
            // The sketch field is drawn on the sketch; its island section is a pointer the author does not rewrite.
            if drawSketchField(field.name, value: value, skill: deep.skill, boardID: boardID) {
                trace("sketch field drawn name=\(field.name) ms=\(ms) skill=\(deep.skill.tag)")
                continue
            }
            let sections = rewrites ? deep.skill.sections(forField: field.name) : []
            for section in sections where !deep.pending.contains(section) { deep.pending.append(section) }
            trace("general field merged name=\(field.name) ms=\(ms) sections=\(sections.joined(separator: ","))"
                  + " island=\(deep.islandID.isEmpty ? "none" : deep.islandID)")
        }
        deepRuns[key] = deep
        guard rewrites, !deep.islandID.isEmpty,
              registry.surface(for: boardID)?.document[deep.islandID] != nil else { return mergedNow }
        rewriteDeepSections(key)
        return mergedNow
    }

    // MARK: The sketch field (architecture pack)

    /// `true` when `field` was the skill's sketch field. With `walkPlanJSON`, the drawn map also gets its walk.
    @discardableResult
    func drawSketchField(_ field: String, value: Any, skill: PresentationSkill, boardID: UUID,
                         walkPlanJSON: String? = nil) -> Bool {
        guard field == skill.sketchField else { return false }
        guard let map = value as? [String: Any] else { return true }
        let ops = SketchFieldDrawer.operations(systemMap: map, replacing: sketchDrawn[boardID] ?? [])
        sketchDrawn[boardID] = Set(SketchFieldDrawer.ids(systemMap: map))
        var walk: [SketchFieldDrawer.WalkStep] = []
        // A plan with no walk shows the picture without one.
        if let walkPlanJSON {
            walk = SketchFieldDrawer.walkSteps(systemMap: map, planWalk: Self.planValue("walk", json: walkPlanJSON))
            trace("deep fill sketch walk board=\(boardID.uuidString.prefix(8)) steps=\(walk.count)"
                  + " source=\(walk.isEmpty ? "none" : "plan_walk")")
        }
        drawSketch?(boardID, ops, walk)
        return true
    }

    static func planValue(_ field: String, json: String) -> Any? {
        ((try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any])?[field]
    }

    // MARK: Milestones

    /// The most characters of a field's value the voice is given.
    static let milestoneValueLimit = 600

    /// A milestone field is told to the voice once per subject; every other field is silent.
    func tellMilestone(field: String, value: Any, subject: String, skill: PresentationSkill, boardID: UUID) {
        guard let goal = skill.presentation.milestones[field] else { return }
        guard toldMilestones.insert(subject + "|" + field).inserted else {
            trace("milestone not told again skill=\(skill.tag) field=\(field) subject=\(subject)")
            return
        }
        var found: String
        if let text = value as? String {
            found = text
        } else if JSONSerialization.isValidJSONObject(value),
                  let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
            found = String(decoding: data, as: UTF8.self)
        } else {
            found = "\(value)"
        }
        found = found.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !found.isEmpty else { return }
        if found.count > Self.milestoneValueLimit { found = String(found.prefix(Self.milestoneValueLimit)) + "…" }
        let context = "The background agent is still working and has just written the plan field `\(field)`.\n"
            + "What to tell the person about it: \(goal)\n"
            + "What the agent wrote: \(found)\n"
            + "Say it in one or two short sentences of your own. Say only what the agent wrote. Do not read it out "
            + "word for word. Do not ask a question."
        trace("milestone landed skill=\(skill.tag) field=\(field) subject=\(subject) chars=\(found.count)")
        announceMilestone?(boardID, context)
    }

    // MARK: The agent's whole plan

    /// `nil` when the run has no general plan or island; `.some(nil)` when handled with nothing written.
    func twoWayRunAnswered(_ run: WorkRun, answer: LookupAnswer, subject: String) -> AuthoringCoordinator.Job?? {
        let store = GeneralPlanStore.shared
        guard case let .board(boardID, _) = run.scope, let held = store.plan(subject: subject) else { return nil }
        let merged = answer.plan.map { store.mergeFinal(subject: subject, json: $0) } ?? []
        // Architecture pack: the final plan's sketch field redraws the map.
        if let field = Self.planSkill(held).sketchField, merged.contains(field),
           let value = store.plan(subject: subject).flatMap({ Self.planValue(field, json: $0.json) }) {
            _ = drawSketchField(field, value: value, skill: Self.planSkill(held), boardID: boardID)
        }
        let unknown = store.markUnchecked(subject: subject, as: .unknown)
        trace("general final plan merged subject=\(subject) fields=\(merged.isEmpty ? "none" : merged.joined(separator: ","))"
              + " unknown=\(unknown.count) missing=\(answer.planMissing.joined(separator: ","))")
        guard let island = held.islandID, let coordinator = registry.surface(for: boardID),
              let document = coordinator.document[island]?.island?.document else {
            trace("general final plan has no island subject=\(subject); it lands as a lookup answer")
            return nil
        }
        switch held.mode {
        case .amend:
            // The agent's answer amends the island the quick answer went on.
            guard run.result.amends == nil else { return nil }
            var moved = run
            moved.result.amends = Address(surface: island)
            moved.presentation?.twoWay = nil
            trace("general final plan amends island=\(island) mode=amend")
            return .some(lookupAnswered(moved, answer: answer))
        case .island:
            // The rewrite waits while a walk plays a Loop on this island.
            if let loopSection = playingLoopSection(boardID: boardID, islandID: island) {
                trace("final plan waits for the walk island=\(island) section=\(loopSection)")
                // Through `lookupAnswered`, so an in-flight rewrite or a vanished island is handled.
                Task { @MainActor [weak self] in
                    try? await sleepWithoutStalling(for: .seconds(2))
                    _ = self?.lookupAnswered(run, answer: answer)
                }
                return .some(nil)
            }
            guard authoredRuns.insert(run.id).inserted else { return .some(nil) }
            let skill = Self.planSkill(held)
            // A layer the person has not asked for is not written at the end of the run either.
            let anchors = skill.isGeneral ? GeneralPlanStore.anchors : skill.sectionAnchors.filter { anchor in
                !skill.onRequestSections.contains(anchor) || document.text.contains("Part(\"\(anchor)\"")
            }
            var instructions = AuthorInstructions(presentation: run.presentation)
            instructions.recipeSkill = skill
            instructions.plan = store.presentationPlan(subject: subject, skill: skill)
            instructions.sections = anchors
            instructions.rewritesOnlySections = true
            instructions.replacesSections = true
            instructions.fieldStatus = store.statusLine(subject: subject)
            let named = anchors.map { "#" + $0 }.joined(separator: ", ")
            // Questions asked while the run wrote this island get a section each in the same rewrite.
            let asked = skill.isGeneral ? [] : PresentationSkillRegistry.shared.takeDeepQuestions(board: boardID, run: run.id)
            var request = "Rewrite the sections \(named) from the agent's plan and report."
            if !asked.isEmpty {
                // Each question was answered from the board when asked; the run adds to that answer.
                request += " Each question below was answered from the board when the person asked it, on this"
                    + " island. For each one, add what the plan and the report add to the section or part of this"
                    + " island that already answers it, with a figure when the answer is structure or a flow. Add"
                    + " a section after them only for a question no section or part answers. Say what the report"
                    + " does not cover. The questions: "
                    + asked.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: " ")
                trace("general final plan adds asked sections island=\(island) count=\(asked.count)")
            }
            let started = Date()
            PresentationSkillRegistry.shared.setWriting(island, true)
            let job = authoring.author(
                boardID: boardID,
                source: .amend(existingDocument: document.text,
                               question: request,
                               anchorBlockID: nil,
                               material: .lookup(detail: answer.detail, facts: answer.facts, terms: answer.terms,
                                                 units: answer.units, mode: answer.mode.rawValue,
                                                 promise: answer.promise, usualAnswer: answer.usualAnswer,
                                                 followUps: answer.followUps)),
                title: coordinator.document[island]?.label ?? skill.id,
                parentIslandID: nil, anchor: nil, into: island, instructions: instructions,
                onFinished: { [weak self] job, ok in
                    PresentationSkillRegistry.shared.setWriting(job.islandID, false)
                    guard let self else { return }
                    self.trace("general final plan landed island=\(job.islandID) ok=\(ok)"
                               + " ms=\(Int(Date().timeIntervalSince(started) * 1000))")
                    self.closeWorkingCard(run, board: boardID, landedOn: job.islandID, ok: ok)
                })
            if job == nil { PresentationSkillRegistry.shared.setWriting(island, false) }
            trace("general final plan rewrites island=\(island) sections=\(anchors.joined(separator: ","))"
                  + " job=\(job == nil ? "none" : "started")")
            return .some(job)
        }
    }

    // MARK: Failure

    /// The merged fields stay; open questions are marked "not checked". Returns what the voice says was not checked.
    func twoWayRunFailed(_ run: WorkRun, reason: String, subject: String, boardID: UUID) -> [String]? {
        let store = GeneralPlanStore.shared
        guard let held = store.plan(subject: subject) else { return nil }
        let unchecked = store.markUnchecked(subject: subject)
        let kept = deepRuns[run.id]?.merged ?? []
        trace("general deep run failed reason=\(reason.prefix(80)) unchecked=\(unchecked.count)"
              + " kept=\(kept.isEmpty ? "none" : kept.joined(separator: ",")) subject=\(subject)")
        let skill = Self.planSkill(held)
        let fieldNames = unchecked.map { $0.replacingOccurrences(of: "_", with: " ") }
        let spoken = held.isGeneral
            ? (unchecked.isEmpty ? [] : [unchecked.count == 1 ? "open question" : "\(unchecked.count) open questions"])
            : fieldNames
        guard held.mode == .island, let island = held.islandID,
              registry.surface(for: boardID)?.document[island] != nil else { return spoken }
        var deep = deepRuns[run.id] ?? DeepRun(boardID: boardID, islandID: island, skill: skill,
                                               startedAt: run.startedAt, twoWay: subject)
        deep.islandID = island
        deep.finalLanding = nil
        let lead = run.stoppedAtLimit ? "The deeper check timed out before it finished."
            : "The deeper check stopped before it finished."
        if held.isGeneral {
            deep.failureLine = unchecked.isEmpty ? lead
                : lead + " Not checked: "
                    + (unchecked.count == 1 ? "1 open question." : "\(unchecked.count) open questions.")
            if !unchecked.isEmpty, !deep.pending.contains("checking") { deep.pending.append("checking") }
        } else {
            deep.failureLine = unchecked.isEmpty ? lead
                : lead + " Not checked: " + fieldNames.joined(separator: ", ") + "."
            for field in unchecked {
                for section in skill.sections(forField: field) where !deep.pending.contains(section) {
                    deep.pending.append(section)
                }
            }
        }
        deepRuns[run.id] = deep
        rewriteDeepSections(run.id)
        return spoken
    }
}

// MARK: - A pack's video offer

extension FollowUpDriver {

    /// The island's explainer video, from its own prose. Returns whether a render started.
    @discardableResult
    public func startIslandVideo(boardID: UUID, islandID: String) -> Bool {
        guard let document = registry.surface(for: boardID)?.document[islandID]?.island?.document else {
            trace("island video not started island=\(islandID) reason=no island")
            return false
        }
        guard let job = authoring.jobs.last(where: { $0.boardID == boardID && $0.islandID == islandID }) else {
            trace("island video not started island=\(islandID) reason=no authoring job")
            return false
        }
        let texts = Self.proseTexts(document.text)
        guard let first = texts.first else {
            trace("island video not started island=\(islandID) reason=no prose")
            return false
        }
        let title = registry.surface(for: boardID)?.document[islandID]?.label ?? "Explainer"
        let narration = String(texts.joined(separator: "\n\n").prefix(Self.islandVideoNarrationLimit))
        let brief = VideoBrief(title: title, summary: document.spoken ?? first, narration: narration,
                               evidence: [], targetUnitTitles: [title])
        let started = authoring.attachVideo(jobID: job.id, brief: brief)
        trace("island video island=\(islandID) job=\(job.id.uuidString.lowercased().prefix(8))"
              + " narration_chars=\(narration.count) started=\(started ? "yes" : "no")")
        return started
    }

    /// The most narration text an island video brief carries.
    static let islandVideoNarrationLimit = 6_000

    static func proseTexts(_ text: String) -> [String] {
        text.split(separator: "\n").compactMap { raw -> String? in
            let line = String(raw)
            guard let equals = line.firstIndex(of: "=") else { return nil }
            let rhs = line[line.index(after: equals)...].drop { $0.isWhitespace }
            guard ["Prose(", "TextContent("].contains(where: { rhs.hasPrefix($0) }),
                  let open = rhs.firstIndex(of: "\"") else { return nil }
            var out = ""
            var escaped = false
            for character in rhs[rhs.index(after: open)...] {
                if escaped { out.append(character == "n" ? "\n" : character); escaped = false; continue }
                if character == "\\" { escaped = true; continue }
                if character == "\"" { break }
                out.append(character)
            }
            let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }
}

// MARK: Landing repair

extension FollowUpDriver {
    /// Replaces only the flagged statements, on the stronger route, from the source's material.
    static func repairLanding(record: SourceRecord, flags: SourceRecord.LandingFlags, islandID: String,
                              boardID: UUID, surfaces: any BoardSurfaces, log: @escaping @Sendable (String) -> Void) {
        guard let call = SourceAnswerWriterHook.shared.current,
              let document = surfaces.surface(for: boardID)?.document[islandID]?.island?.document?.text else {
            log("source island repair skipped id=\(islandID) reason=no stronger route or island")
            return
        }
        let flagged = Set(flags.abstractOnly + flags.limitsContradicted + flags.captionMismatch)
        let codeLines = flags.identifiers.isEmpty ? [] : document.split(separator: "\n").map(String.init)
            .filter { $0.contains("CodeBlock(") }
        let lines = document.split(separator: "\n").map(String.init).filter { line in
            OpenUILang.statementID(of: line).map(flagged.contains) ?? false
        } + codeLines
        let system = "You repair statements of an island written in openui-lang from a source. Fix only the problems"
            + " listed, using only the MATERIAL. Return each statement you change on one line, in the same form"
            + " `id = Component(...)` with the same id and the same component. Return nothing else."
        let message = "PROBLEMS:\n- " + flags.problems.joined(separator: "\n- ") + "\n\nSTATEMENTS:\n"
            + lines.joined(separator: "\n") + "\n\nMATERIAL:\n" + record.material(for: nil, lane: .author).text
        let started = Date()
        Task { @MainActor in
            guard let reply = try? await call(system, message) else {
                log("source island repair failed id=\(islandID) reason=call failed")
                return
            }
            guard let surface = surfaces.surface(for: boardID),
                  let now = surface.document[islandID]?.island?.document?.text else { return }
            let merged = SourceRecord.mergeRepair(reply.text, into: now)
            if !merged.replaced.isEmpty {
                surface.updateDocument(islandID: islandID, journal: true, title: nil) { $0.text = merged.text }
            }
            let after = record.landingFlags(merged.text)
            log("source island flags after repair id=\(islandID) model=\(reply.model) replaced=\(merged.replaced.count)"
                + " ms=\(Int(Date().timeIntervalSince(started) * 1000)) \(after.line) count=\(after.count)")
        }
    }
}
