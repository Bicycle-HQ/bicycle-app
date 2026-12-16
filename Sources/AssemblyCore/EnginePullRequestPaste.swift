import Foundation
import Base
import RuntimeCore
import Compose
import Stage

// The web's paste branch for a pull request the host supplied (`CoreEvent.pullRequest`), in the
// order of the Mac's `AppModel.updatePastedItem` PR branch.

extension BicycleEngine {
    /// A PR the board already holds is not pasted again: the same head does nothing; a new head
    /// refreshes the material and the plan, with no new card and no opening.
    func pullRequest(boardID: UUID, pr: SuppliedPullRequest) async {
        // A board another device holds refuses the paste; a board not open is opened.
        guard mayChange(boardID) else { return }
        await ensureBoard(boardID)
        openBoard(boardID)
        // 2. The PR is kept for the change-map builder.
        let ref = PullRequestRef(supplied: pr)
        let earlier = suppliedPullRequests.pullRequest(for: ref)
        let moved = suppliedPullRequests.store(pr)
        let material = PullRequestMaterialStore.shared
        Trace.line("engine: pullRequest board=\(boardID.uuidString.prefix(8)) \(ref.shortName) "
                   + "files=\(pr.files) +\(pr.additions) -\(pr.deletions) diff_chars=\(pr.diff.count) "
                   + "truncated=\(pr.truncated) omitted=\(pr.omitted.count) \(moved ? "new_head" : "same_head")")
        if let held = material.entry(board: boardID), held.pr.suppliedKey == ref.suppliedKey {
            guard moved else {
                Trace.line("engine: pullRequest \(ref.shortName) already on the board, same head: nothing to do")
                return
            }
            refreshPullRequest(ref, pr: pr, boardID: boardID, card: held.cardIsland)
            // One short line says the new commits are in.
            let known = Set(earlier?.commits.map(\.sha) ?? [])
            let added = pr.commits.filter { !known.contains($0.sha) }.count
            eventHost.eventSink.receive(.pullRequestUpdated(ref, commits: added))
            return
        }
        // The `pasted-text` card. A board reopened after a reload shows the PR's card but holds
        // none of its text, so the card already there is taken back, with no second card and no new
        // opening.
        let restored = existingPullRequestCard(url: pr.url, boardID: boardID)
        let item = PastedItem(kind: .link, text: pr.url, pullRequestNumber: pr.number, id: restored ?? UUID())
        pastes.add(item, board: boardID, reading: false)
        if restored == nil {
            let title = pr.title.isEmpty ? ref.shortName : pr.title
            let card = PasteCard.document(item: item, url: pr.url, text: String(pr.body.prefix(PasteCard.excerpt)),
                                          title: title, state: pr.truncated ? "partial" : "read",
                                          characters: pr.diff.count)
            surfaces.coordinator(for: boardID)?.mintIsland(id: item.islandID,
                                                           type: NativeIslandCatalog.pastedText.type,
                                                           title: item.chipLabel, document: card,
                                                           parentIslandID: nil, cause: "paste")
        }
        Trace.line("paste: board=\(boardID.uuidString.prefix(8)) kind=link island=\(item.islandID)"
                   + " chars=\(pr.url.count) reading=false pr=\(ref.shortName) supplied=true"
                   + (restored == nil ? "" : " card=restored"))
        // The board's pastes, so `AppBoardState.pullRequest` and `BoardContextProvider` see the PR.
        surfaces.registry.updatePastedItem(item, for: boardID)
        // A pasted pull request replaces a local change in play.
        let skills = PresentationSkillRegistry.shared
        skills.setLocalChange(nil, board: boardID)
        // Jev picks the skill per turn.
        let prSkill = skills.skill(forSubject: PresentationSkill.pullRequestSubject)
        // Stage A now, kept, placed only when asked.
        staging.changeMaps?.prepareOnPaste(ref, boardID: boardID, card: item.islandID)
        // One background call fills the plan.
        startPastePlan(ref, boardID: boardID, cardIsland: item.islandID)
        // The person may speak first; if not, the voice offers to dive into the PR. A card taken
        // back was offered when first pasted.
        if restored == nil { pasteOpener.pasted(ref, board: boardID) }
        // The voice is told the code-change goals on this board from the paste on.
        if skills.boardContext(boardID) == nil, let prSkill {
            skills.setBoardContext(prSkill, plan: nil, board: boardID)
        }
        skills.setSubject(PresentationSkill.subjectKey(pullRequest: ref.shortName), board: boardID)
        // The PR's text, from what the host supplied.
        readSuppliedContent(ref, islandID: item.islandID)
        // The source record goes into `SourceRecordStore` from the plan once stage A's diff is in.
    }

    /// A PR whose head moved: the new diff, stage A and the plan again. The caller sends the "N new
    /// commits" event.
    private func refreshPullRequest(_ ref: PullRequestRef, pr: SuppliedPullRequest, boardID: UUID, card: String?) {
        let material = PullRequestMaterialStore.shared
        material.setDiff(pr.diff, pr: ref, board: boardID)
        material.restartPlan(pr: ref, board: boardID)
        Trace.line("engine: pullRequest \(ref.shortName) new head on the board: stage A and the plan again")
        staging.changeMaps?.prepareAgain(ref, boardID: boardID, card: card)
        guard let card else { return }
        startPastePlan(ref, boardID: boardID, cardIsland: card)
        readSuppliedContent(ref, islandID: card)
    }

    /// The paste id of this PR's `pasted-text` card when the board already shows one, else nil.
    private func existingPullRequestCard(url: String, boardID: UUID) -> UUID? {
        let prefix = "preview-paste-"
        let objects = surfaces.registry.contextMirror(for: boardID)?.snapshot().objects ?? []
        for object in objects where object.id.hasPrefix(prefix) {
            guard let island = object.island, island.islandType == NativeIslandCatalog.pastedText.type,
                  PasteCard.fields(island.document)["url"] as? String == url else { continue }
            return UUID(uuidString: String(object.id.dropFirst(prefix.count)))
        }
        return nil
    }

    /// The card's content is the PR's text, as `WebChangeMapBuilder` writes it.
    private func readSuppliedContent(_ ref: PullRequestRef, islandID: String) {
        let store = PastedContentStore.shared
        store.expect(.host, islandID: islandID)
        let builder = WebChangeMapBuilder(supplied: suppliedPullRequests)
        Task.detached(priority: .utility) {
            let content = await builder.pullRequestContent(ref)
            store.finish(.host, islandID: islandID, content)
        }
    }

    /// The shared paste-plan runner on the web, with the model call over `capabilities.models` and
    /// the record kept per board.
    private func startPastePlan(_ ref: PullRequestRef, boardID: UUID, cardIsland: String) {
        let store = PullRequestMaterialStore.shared
        let settingsBox = settingsBox
        let call = Self.pastePlanCall(models: capabilities.models, route: {
            let settings = settingsBox.current
            return (settings.credential, settings.model)
        })
        let prepareOverview: @MainActor @Sendable (PresentationPlan, String) -> Void = { [weak self] plan, prose in
            let started = self?.followUps?.prepareCodeChangeOverview(boardID: boardID, plan: plan, prose: prose) { ms, kept in
                if kept { store.noteOverview(pr: ref, board: boardID, islandMs: ms) }
                Trace.line("paste overview: island written ahead pr=\(ref.shortName) ms=\(ms) kept=\(kept)")
            } ?? false
            if !started { Trace.line("paste overview: island not written ahead pr=\(ref.shortName)") }
            // The plan fills an island already written; the asked walk starts once its Loops are
            // there.
            if !started {
                self?.followUps?.fillIslandFromLatePlan(boardID: boardID, plan: plan, prose: prose, pr: ref.shortName) {
                    [weak self] island in
                    self?.loopNarrator.walkAfterLateMaterial(boardID: boardID, island: island) ?? "no reason=no narrator"
                }
            }
        }
        let holdRecord: @MainActor @Sendable (SourceRecord, Int) -> Void = { record, ms in
            // `AppModel.holdSourceRecord`, less the board index the web lacks.
            SourceRecordStore.shared.set(record, board: boardID)
            Trace.line("source record built id=\(record.id) kind=\(record.data.kind.rawValue) \(record.countsLine)"
                       + " authors=\(record.data.authors.count) ms=\(ms) board=\(boardID.uuidString.prefix(8))")
        }
        PastePlanRunner.start(ref, boardID: boardID, cardIsland: cardIsland, makeCall: { call },
                              holdRecord: holdRecord, prepareOverview: prepareOverview)
    }

    /// `LivePastePlanCall` over `capabilities.models`: same output limit, temperature 0, and a cut
    /// reply thrown as `CutOff` so the filler retries briefer. Traced `purpose=paste_plan`.
    nonisolated static func pastePlanCall(models: any ModelCalling,
                                          route: @escaping @Sendable () -> (credential: VoiceCredential, model: String))
        -> PastePlanFiller.ModelCall {
        { instructions, message in
            let (credential, model) = route()
            let request = try VoiceRequest.buildClassifierRequest(
                credential: credential, model: model, instructions: instructions, message: message,
                maxTokens: PastePlanFiller.maxOutputTokens, temperature: 0, purpose: "paste_plan")
            let result = await ModelTrace.$purpose.withValue("paste_plan") {
                await models.call(ModelCall(request: request, wireFormat: credential.wireFormat, authorize: nil))
            }
            switch result {
            case let .success(reply):
                if PastePlanFiller.CutOff.isCutOff(reply.stopReason) {
                    throw PastePlanFiller.CutOff(reason: reply.stopReason ?? "length", partial: reply.text)
                }
                return reply.text
            case let .failure(failure):
                Trace.line("presentation-skills: paste plan call failed \(failure)")
                throw failure
            }
        }
    }
}
