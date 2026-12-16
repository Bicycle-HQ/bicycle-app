import Base
import Foundation

// Whoever has the facts fills the plan: a pasted pull request starts one background model call that fills
// the code-change contract from the PR text, the stage A diff and its ranking. Kept per board and PR
// (`PullRequestMaterialStore`); a later research run fills a deeper plan into the same island.
// Each host injects the model call, where the PR's source record is held, and the overview island written ahead.

public enum PastePlanRunner {
    /// The longest the plan call waits for its material: the stage A diff
    /// and the PR text.
    public static let materialWait: TimeInterval = 30

    /// - Parameters:
    ///   - makeCall: the plan's model call; `nil` when no route has a credential.
    ///   - holdRecord: the board holds the PR's source record (and how long building it took, in ms).
    ///   - prepareOverview: a usable plan and the PR's prose, before the plan is marked done.
    @MainActor
    public static func start(_ pr: PullRequestRef, boardID: UUID, cardIsland: String,
                             makeCall: @escaping @Sendable () async -> PastePlanFiller.ModelCall?,
                             holdRecord: @escaping @MainActor @Sendable (SourceRecord, Int) -> Void,
                             prepareOverview: @escaping @MainActor @Sendable (PresentationPlan, String) -> Void) {
        let store = PullRequestMaterialStore.shared
        let registry = PresentationSkillRegistry.shared
        guard let skill = registry.skill(forSubject: PresentationSkill.pullRequestSubject) else {
            Trace.line("presentation-skills: paste plan skipped pr=\(pr.shortName) reason=no skill for a pull request")
            return
        }
        guard store.startPlan(pr: pr, board: boardID) else {
            Trace.line("presentation-skills: paste plan reused pr=\(pr.shortName)")
            return
        }
        Trace.line("presentation-skills: paste plan started pr=\(pr.shortName) board=\(boardID.uuidString.prefix(8))")
        store.setCardIsland(cardIsland, pr: pr, board: boardID)
        let started = Date()
        let materialWait = Self.materialWait
        // The plan fields without which the plan is not used, from the
        // skill's contract: the island is then written from the diff.
        let coreFields = Set(skill.presentation.quickCoreFields)
        Task.detached(priority: .utility) {
            func ms() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
            // The material: stage A's diff, and the host's PR text.
            let deadline = Date().addingTimeInterval(materialWait)
            var entry = store.entry(board: boardID)
            var content = PastedContentStore.shared.content(islandID: cardIsland)
            while Date() < deadline {
                entry = store.entry(board: boardID)
                content = PastedContentStore.shared.content(islandID: cardIsland)
                let hasDiff = entry?.pr == pr && entry?.diff.isEmpty == false
                if hasDiff, content != .reading { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            store.noteOverview(pr: pr, board: boardID, fetchedMs: ms())
            Trace.line("paste overview: fetched pr=\(pr.shortName) ms=\(ms())"
                       + " diff=\(entry?.pr == pr && entry?.diff.isEmpty == false) text=\(content != .reading)")
            guard let entry, entry.pr == pr, !entry.diff.isEmpty else {
                store.finishPlan(nil, pr: pr, board: boardID)
                Trace.line("presentation-skills: paste plan pr=\(pr.shortName) ok=false missing=all ms=\(ms())"
                           + " reason=no diff")
                return
            }
            // The PR's source record: a unit per file and per hunk, and what its body and CI say was verified.
            let recordStarted = Date()
            let record = Self.pullRequestRecord(pr, diff: entry.diff, content: content)
            await holdRecord(record, Int(Date().timeIntervalSince(recordStarted) * 1000))
            var prose = ""
            if case let .read(title, text, _)? = content { prose = title + "\n" + text }
            // The author's own cut of the diff, for an island written
            // without the plan.
            let authorPick = DiffPick.pick(diff: entry.diff, cards: entry.cards, prose: prose,
                                           budget: AuthorInstructions.materialLimit)
            store.setPickedDiff(authorPick.text, pr: pr, board: boardID)
            let pick = DiffPick.pick(diff: entry.diff, cards: entry.cards, prose: prose,
                                     budget: PastePlanFiller.diffBudget)
            Trace.line(pick.traceLine)
            guard let call = await makeCall() else {
                store.finishPlan(nil, pr: pr, board: boardID)
                Trace.line("presentation-skills: paste plan pr=\(pr.shortName) ok=false missing=all ms=\(ms())"
                           + " reason=no route")
                return
            }
            let material = PastePlanFiller.Material(pr: pr, prose: prose, pick: pick, cards: entry.cards)
            let outcome = await PastePlanFiller(call: call).fill(skill: skill, material: material)
            Trace.line(outcome.traceLine(pr: pr))
            store.noteOverview(pr: pr, board: boardID, planMs: outcome.ms)
            // A plan without its core is not used: the island is written
            // from the diff instead.
            var usable = outcome.plan.flatMap { plan in
                coreFields.isDisjoint(with: plan.missing) ? plan : nil
            }
            // The plan names each hunk by its ref; the author gets the hunk text from the diff.
            if let plan = usable {
                let filled = plan.resolvingHunks(diff: entry.diff)
                usable = filled.plan
                Trace.line("presentation-skills: paste plan hunks pr=\(pr.shortName) resolved=\(filled.resolved)/\(filled.refs)")
            }
            if outcome.plan != nil, usable == nil {
                Trace.line("presentation-skills: paste plan not used pr=\(pr.shortName) reason=core fields missing")
            }
            // The overview starts before the plan is marked done, so an
            // island that waited for the plan finds it being written.
            if let usable { await prepareOverview(usable, prose) }
            store.finishPlan(usable, pr: pr, board: boardID)
            guard let usable else { return }
            await MainActor.run {
                // The voice gets the plan's gist on this board, unless a
                // research run already gave a plan.
                let context = registry.boardContext(boardID)
                guard context?.plan == nil else { return }
                registry.setBoardContext(skill, plan: usable, board: boardID)
                if let island = context?.islandID { registry.rememberIsland(island, skill: skill.id, board: boardID) }
            }
        }
    }

    /// A pull request's record from its diff, its description and its CI
    /// checks. Called off the main actor once the paste's material is in.
    public static func pullRequestRecord(_ pr: PullRequestRef, diff: String, content: PastedContent?) -> SourceRecord {
        var title = pr.shortName
        var body: String?
        if case let .read(read, text, _)? = content {
            title = read.isEmpty ? pr.shortName : read
            body = text
        }
        let revision = PresentationSkillRegistry.DeepSubject.revision(ofDiff: diff)
        var data = SourceStructure.diff(id: "pr:\(pr.shortName)@\(revision)", ref: pr.url, title: title, diff: diff,
                                        body: body, checks: SourceRecordStore.shared.checks(pr: pr.shortName))
        // Round 4 (item 3): the failed checks by name, so a verdict names
        // them and says whether they relate to the change.
        let failed = SourceRecordStore.shared.failedChecks(pr: pr.shortName)
        if !failed.isEmpty, let index = data.units.firstIndex(where: { $0.id == "not-verified-ci" }) {
            let named = " Failed: " + failed.joined(separator: ", ") + "."
            data.units[index].caption = (data.units[index].caption ?? data.units[index].title) + named
        }
        return SourceRecord(data)
    }
}
