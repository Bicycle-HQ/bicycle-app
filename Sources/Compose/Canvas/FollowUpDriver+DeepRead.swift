import Base
import Foundation

// A Read deep run's result: each filled field becomes its own section before `#questions`, written by code;
// only `#how-it-works` gets one small model call (template on failure). The working card closes when the sections land.
// When the board is free the view moves and the voice says one line; when busy, a notice waits.

extension FollowUpDriver {
    static let deepReadLine = "Everything from the deep read is on this island."
    static let deepReadNotice = "Everything I found in the deep read is on this island. You can go through it."
    /// How many times a section waits for an island that is being written.
    static let deepReadWaits = 30

    /// Moves the view to `island`, unless the person already looks at it.
    func goToIsland(_ boardID: UUID, _ island: String, from: String) {
        let inView = registry.surface(for: boardID)?.islandInViewID == island
        if !inView { focusIsland(boardID, island) }
        trace("deep read go to island board=\(boardID.uuidString.prefix(8)) island=\(island) from=\(from)"
              + " camera=\(inView ? "skipped (in view)" : "moved")")
    }

    static func planObject(_ plan: PresentationPlan) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(plan.json.utf8))) as? [String: Any] ?? [:]
    }

    static func deepReadTitle(_ anchor: String, skill: PresentationSkill) -> String {
        skill.presentation.sectionLabels[anchor] ?? DeepReadSections.fallbackTitles[anchor]
            ?? PlanFieldBlocks.humanized(anchor).capitalized
    }

    /// A1: the Read deep run's plan as sections. `wait` counts waits for an island being written.
    func fillReadIsland(subject: PresentationSkillRegistry.DeepSubject, plan: PresentationPlan,
                        island: String?, run: WorkRun, wait: Int = 0) {
        let runTag = run.id.uuidString.lowercased().prefix(8)
        let board = subject.board
        guard let island else {
            trace("deep read sections skipped run=\(runTag) reason=no live skill island on board=\(board.uuidString.prefix(8))")
            return
        }
        guard let surface = registry.surface(for: board), let document = surface.document[island]?.island?.document else {
            trace("deep read sections skipped run=\(runTag) island=\(island) reason=island has no document")
            return
        }
        if document.status == .streaming || PresentationSkillRegistry.shared.isWriting(island) {
            guard wait < Self.deepReadWaits else {
                trace("deep read sections gave up run=\(runTag) island=\(island) reason=island still being written")
                return
            }
            trace("deep read sections wait run=\(runTag) island=\(island) reason=island is being written wait=\(wait + 1)")
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.fillReadIsland(subject: subject, plan: plan, island: island, run: run, wait: wait + 1)
            }
            return
        }
        let object = Self.planObject(plan)
        guard !object.isEmpty else {
            trace("deep read sections skipped run=\(runTag) island=\(island) reason=plan is not a JSON object")
            return
        }
        let skill = plan.skill
        var text = document.text
        var inserted: [String] = []
        var kept: [String] = []
        let gist = deepReadGist(object, board: board, text: &text)
        for anchor in DeepReadSections.order where anchor != "how-it-works" {
            let fields = (DeepReadSections.fields[anchor] ?? []).filter { object[$0].map(Self.hasContent) ?? false }
            guard !fields.isEmpty else { continue }
            if text.contains("Part(\"\(anchor)\"") {
                kept.append(anchor)
                trace("deep read section kept run=\(runTag) island=\(island) section=\(anchor) reason=already on the island")
                continue
            }
            guard let section = DeepReadSections.section(anchor, plan: object, title: Self.deepReadTitle(anchor, skill: skill)),
                  let placed = DeepReadSections.placing(section, into: text) else {
                trace("deep read section not inserted run=\(runTag) island=\(island) section=\(anchor)"
                      + " fields=\(fields.joined(separator: ",")) reason=no material or an id clash not repaired")
                continue
            }
            traceRepair(placed.repair, run: run, section: anchor, by: "template", stage: "insert")
            text = placed.text
            inserted.append(anchor)
            trace("deep read section inserted run=\(runTag) island=\(island) section=\(anchor)"
                  + " fields=\(fields.joined(separator: ",")) chars=\(section.chars) by=template")
        }
        if text != document.text {
            surface.updateDocument(islandID: island, journal: true, title: nil) { $0.text = text }
        }
        let wantsPicture = ["big_idea", "how_it_works"].contains { object[$0].map(Self.hasContent) ?? false }
        let hasPicture = text.contains("Part(\"how-it-works\"")
        let picture = !wantsPicture ? "none" : hasPicture ? "kept" : "writing"
        trace("deep read sections summary run=\(runTag) island=\(island) inserted=\(inserted.isEmpty ? "none" : inserted.joined(separator: ","))"
              + " kept=\(kept.isEmpty ? "none" : kept.joined(separator: ",")) how_it_works=\(picture) gist=\(gist)"
              + " questions=unchanged chars_before=\(document.text.count) chars_after=\(text.count)")
        if picture == "writing" {
            writeHowItWorks(subject: subject, plan: plan, island: island, run: run, attempt: 1)
        } else {
            deepReadLanded(run, board: board, island: island)
        }
    }

    /// The gist line changes only when the deep run's gist differs. Returns what happened, for the trace.
    func deepReadGist(_ object: [String: Any], board: UUID, text: inout String) -> String {
        func plain(_ plan: [String: Any]?) -> String {
            DeepReadSections.text((plan?["newcomer_gist"] as? [String: Any])?["plain"])
        }
        let new = plain(object)
        guard !new.isEmpty else { return "no-deep-gist" }
        guard let quick = PresentationSkillRegistry.shared.boardContext(board)?.plan?.json,
              let quickObject = (try? JSONSerialization.jsonObject(with: Data(quick.utf8))) as? [String: Any] else {
            return "kept (no quick plan)"
        }
        let old = plain(quickObject)
        guard old != new else { return "same" }
        guard let next = DeepReadSections.replacingGist(old, with: new, in: text) else { return "kept (old line not found)" }
        text = next
        return "updated"
    }

    /// Retried like `deepFillAttempts` with a growing pause; the template writes it when every attempt fails.
    func writeHowItWorks(subject: PresentationSkillRegistry.DeepSubject, plan: PresentationPlan,
                         island: String, run: WorkRun, attempt: Int) {
        let runTag = run.id.uuidString.lowercased().prefix(8)
        let object = Self.planObject(plan)
        let board = subject.board
        let title = Self.deepReadTitle("how-it-works", skill: plan.skill)
        guard let call = SourceAnswerWriterHook.shared.current else {
            trace("deep read how-it-works call skipped run=\(runTag) reason=no stronger route; template")
            placeTemplateHowItWorks(plan: plan, board: board, island: island, run: run)
            return
        }
        let how = object["how_it_works"].flatMap { value -> String? in
            guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])
            else { return nil }
            return String(decoding: data, as: UTF8.self)
        } ?? "{}"
        let figure = DocumentSourceStore.shared.document(board: board)?.methodFigure.map { figure -> String in
            let place = figure.location.isEmpty ? "" : ", " + figure.location
            return figure.label + place + ": " + figure.caption.replacingOccurrences(of: "\n", with: " ")
        }
        let system = DeepReadSections.howItWorksSystem(recipe: DeepReadSections.howItWorksRecipe(plan.skill.islandRecipe))
        let message = DeepReadSections.howItWorksMessage(title: title, bigIdea: DeepReadSections.text(object["big_idea"]),
                                                         howItWorks: how, figure: figure)
        trace("deep read how-it-works call start run=\(runTag) island=\(island) attempt=\(attempt)"
              + " system_chars=\(system.count) message_chars=\(message.count) prompt_chars=\(system.count + message.count)"
              + " figure=\(figure == nil ? "none" : "caption")")
        let started = Date()
        Task { @MainActor [weak self] in
            let reply = try? await call(system, message)
            guard let self else { return }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            let parsed = reply.map { DeepReadSections.howItWorksSection(fromReply: $0.text) }
            if let section = parsed?.section {
                self.trace("deep read how-it-works call done run=\(runTag) attempt=\(attempt) model=\(reply?.model ?? "none")"
                           + " ms=\(ms) reply_chars=\(reply?.text.count ?? 0) ok=true")
                if let repair = parsed?.repair {
                    self.traceRepair(repair, run: run, section: section.anchor, by: "model", stage: "reply")
                }
                self.placeSection(section, board: board, island: island, run: run, by: "model")
                return
            }
            let problem = reply == nil ? "call failed" : parsed?.problem ?? "unknown"
            self.trace("deep read how-it-works call done run=\(runTag) attempt=\(attempt) ms=\(ms) ok=false problem=\(problem)")
            guard attempt < Self.deepFillAttempts else {
                self.trace("deep read how-it-works call gave up run=\(runTag) attempts=\(attempt); template")
                self.placeTemplateHowItWorks(plan: plan, board: board, island: island, run: run)
                return
            }
            let pause = Double(attempt) * 3
            self.trace("deep read how-it-works call retry run=\(runTag) next_attempt=\(attempt + 1) in_s=\(Int(pause))")
            try? await Task.sleep(for: .seconds(pause))
            self.writeHowItWorks(subject: subject, plan: plan, island: island, run: run, attempt: attempt + 1)
        }
    }

    /// One trace line when the local repair changed a section's ids (`stage`: `reply` or `insert`).
    func traceRepair(_ repair: DeepReadSections.Repair, run: WorkRun, section: String, by: String, stage: String) {
        guard !repair.isEmpty else { return }
        trace("deep read reply repaired run=\(run.id.uuidString.lowercased().prefix(8)) section=\(section)"
              + " by=\(by) stage=\(stage) renamed=\(repair.renamedText) dropped=\(repair.droppedText)")
    }

    func placeTemplateHowItWorks(plan: PresentationPlan, board: UUID, island: String, run: WorkRun) {
        guard let section = DeepReadSections.section("how-it-works", plan: Self.planObject(plan),
                                                     title: Self.deepReadTitle("how-it-works", skill: plan.skill)) else {
            trace("deep read section not inserted run=\(run.id.uuidString.lowercased().prefix(8)) island=\(island)"
                  + " section=how-it-works reason=no material")
            deepReadLanded(run, board: board, island: island)
            return
        }
        placeSection(section, board: board, island: island, run: run, by: "template")
    }

    /// Inserts `section` into the island as it stands, waiting while the island is being written, then tells the person.
    func placeSection(_ section: DeepReadSections.Section, board: UUID, island: String, run: WorkRun, by: String,
                      wait: Int = 0) {
        let runTag = run.id.uuidString.lowercased().prefix(8)
        guard let surface = registry.surface(for: board), let document = surface.document[island]?.island?.document else {
            trace("deep read section not inserted run=\(runTag) island=\(island) section=\(section.anchor) reason=island gone")
            return
        }
        if document.status == .streaming || PresentationSkillRegistry.shared.isWriting(island), wait < Self.deepReadWaits {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.placeSection(section, board: board, island: island, run: run, by: by, wait: wait + 1)
            }
            return
        }
        if let placed = DeepReadSections.placing(section, into: document.text) {
            traceRepair(placed.repair, run: run, section: section.anchor, by: by, stage: "insert")
            surface.updateDocument(islandID: island, journal: true, title: nil) { $0.text = placed.text }
            trace("deep read section inserted run=\(runTag) island=\(island) section=\(section.anchor)"
                  + " fields=big_idea,how_it_works chars=\(section.chars) by=\(by)")
        } else {
            trace("deep read section not inserted run=\(runTag) island=\(island) section=\(section.anchor)"
                  + " by=\(by) reason=already on the island or an id clash not repaired")
        }
        deepReadLanded(run, board: board, island: island)
    }

    /// A2 and A4: close the working card, and tell the person once when the board is free.
    func deepReadLanded(_ run: WorkRun, board: UUID, island: String) {
        closeWorkingCard(run, board: board, landedOn: island, ok: true)
        guard deepReadTold.insert(island).inserted else {
            trace("deep read arrival skipped board=\(board.uuidString.prefix(8)) island=\(island) reason=already told")
            return
        }
        let inputs = boardBusy.check(board, reason: "deep read landed island=\(island)")
        if !inputs.busy {
            goToIsland(board, island, from: "deep read landed")
            sayLine?(board, Self.deepReadLine)
            trace("deep read arrival told board=\(board.uuidString.prefix(8)) island=\(island) how=voice"
                  + " line_hook=\(sayLine == nil ? "none" : "set")")
            return
        }
        trace("deep read arrival held board=\(board.uuidString.prefix(8)) island=\(island) reason=board busy")
        boardBusy.whenFree(board, key: "deep-read-" + island, reason: "deep read notice island=\(island)") { [weak self] in
            guard let self else { return }
            self.postIslandNotice?(board, Self.deepReadNotice) { [weak self] in
                self?.goToIsland(board, island, from: "notice")
            }
            self.trace("deep read arrival told board=\(board.uuidString.prefix(8)) island=\(island) how=notice"
                       + " notice_hook=\(self.postIslandNotice == nil ? "none" : "set")")
        }
    }
}
