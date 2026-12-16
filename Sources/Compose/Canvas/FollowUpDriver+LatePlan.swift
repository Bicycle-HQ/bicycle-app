import Base
import Foundation
import RuntimeCore

// A paste plan that lands after its island was written without one fills that island's picture sections in place.

extension FollowUpDriver {
    static let latePlanIslandWait: TimeInterval = 120

    /// `walk` gives whether the walk started. Returns false when no island takes the plan.
    @discardableResult
    public func fillIslandFromLatePlan(boardID: UUID, plan: PresentationPlan, prose: String, pr: String,
                                       walk: (@MainActor (_ islandID: String) -> String)? = nil) -> Bool {
        let skills = PresentationSkillRegistry.shared
        guard let context = skills.boardContext(boardID), context.plan == nil,
              PresentationSkill.normalisedID(context.skill.id) == PresentationSkill.normalisedID(plan.skill.id),
              let island = context.islandID else { return false }
        let blocks = prose.isEmpty ? "" : "Subject text:\n" + PastedContent.clipped(prose, to: 12_000)
        fillFromLatePlan(boardID: boardID, islandID: island, plan: plan, context: VoiceTurnContext(blocks: blocks),
                         pr: pr, started: Date(), walk: walk)
        return true
    }

    private func fillFromLatePlan(boardID: UUID, islandID: String, plan: PresentationPlan, context: VoiceTurnContext,
                                  pr: String, started: Date, walk: (@MainActor (String) -> String)?) {
        let skills = PresentationSkillRegistry.shared
        func ms() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
        guard let coordinator = registry.surface(for: boardID),
              let document = coordinator.document[islandID]?.island?.document else {
            trace("late plan: island not filled pr=\(pr) island=\(islandID) sections=none walk_started=no"
                  + " reason=island not on the board ms=\(ms())")
            return
        }
        if document.status == .streaming || skills.isWriting(islandID) {
            guard Date().timeIntervalSince(started) < Self.latePlanIslandWait else {
                trace("late plan: island not filled pr=\(pr) island=\(islandID) sections=none walk_started=no"
                      + " reason=island still being written ms=\(ms())")
                return
            }
            Task { @MainActor [weak self] in
                try? await sleepWithoutStalling(for: .seconds(1))
                self?.fillFromLatePlan(boardID: boardID, islandID: islandID, plan: plan, context: context, pr: pr,
                                       started: started, walk: walk)
            }
            return
        }
        let sections = Self.latePlanSections(plan.skill, in: document.text)
        guard !sections.isEmpty else {
            trace("late plan: island not filled pr=\(pr) island=\(islandID) sections=none walk_started=no"
                  + " reason=the island has its figures ms=\(ms())")
            return
        }
        var instructions = AuthorInstructions()
        instructions.recipeSkill = plan.skill
        instructions.plan = plan
        instructions.sections = sections
        instructions.rewritesOnlySections = true
        instructions.changeMapIsland = Self.changeMapIsland(PullRequestMaterialStore.shared.entry(board: boardID),
                                                            on: coordinator)
        let named = sections.map { "#" + $0 }.joined(separator: ", ")
        let list = sections.joined(separator: ",")
        let job = authoring.author(
            boardID: boardID,
            source: .amend(existingDocument: document.text, question: "Rewrite the sections \(named) from the plan.",
                           anchorBlockID: nil, material: .voiceTurn(outline: plan.voiceGist, context: context)),
            title: coordinator.document[islandID]?.label ?? plan.skill.id,
            parentIslandID: nil, anchor: nil, into: islandID, instructions: instructions,
            onFinished: { [trace] job, ok in
                skills.setWriting(job.islandID, false)
                let walked = ok ? (walk?(job.islandID) ?? "no reason=no walker") : "no reason=sections not written"
                trace("late plan: island filled pr=\(pr) island=\(job.islandID) sections=\(list) ok=\(ok)"
                      + " walk_started=\(walked) ms=\(ms())")
            })
        guard let job else {
            trace("late plan: island not filled pr=\(pr) island=\(islandID) sections=\(list) walk_started=no"
                  + " reason=no authoring job ms=\(ms())")
            return
        }
        // A walk waiting for its Loop keeps waiting while this job writes it.
        skills.setWriting(job.islandID, true)
        trace("late plan: island filling pr=\(pr) island=\(islandID) sections=\(list) ms=\(ms())")
    }

    /// A walk section needs a `Loop`; another needs a `Loop`, `Variants`, `Flow` or `Sequence`. Missing sections are not added.
    static func latePlanSections(_ skill: PresentationSkill, in document: String) -> [String] {
        let picture = Set([skill.sceneAnchor, skill.walkAnchor, skill.presentation.openingWalk].compactMap { $0 })
        let walks = Set([skill.walkAnchor, skill.presentation.openingWalk].compactMap { $0 })
        var loops: Set<String> = []
        var figures: Set<String> = []
        for raw in document.split(separator: "\n") {
            let line = String(raw)
            guard let id = OpenUILang.statementID(of: line) else { continue }
            let isLoop = line.contains("= Loop(")
            let isFigure = isLoop || ["= Variants(", "= Flow(", "= Sequence("].contains { line.contains($0) }
            guard isFigure, let anchor = section(holding: id, in: document) else { continue }
            figures.insert(anchor)
            if isLoop { loops.insert(anchor) }
        }
        return skill.sectionAnchors.filter { anchor in
            guard picture.contains(anchor), document.contains("Part(\"\(anchor)\"") else { return false }
            return walks.contains(anchor) ? !loops.contains(anchor) : !figures.contains(anchor)
        }
    }
}
