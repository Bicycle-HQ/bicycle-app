import Base
import Runtime
import KnowledgeBase
import Stage
import Work
import Foundation

// A past chat replayed through the typed-turn pipeline; the differences are named in `ChatReplayBoards`.

struct ReplayRecord: Sendable, Equatable, Codable {
    struct Step: Sendable, Equatable, Codable {
        let index: Int
        let person: String
        let narration: String
        var turnID: UUID?
        var intent: String?
        var actions: [String] = []
        var islandIDs: [String] = []
        var walkRoot: String?
        var videoIslandID: String?
        var voiceText: String?
        var milliseconds = 0
        var failure: String?
    }

    let boardID: UUID
    let sessionID: String
    var steps: [Step] = []
}

@MainActor
final class ChatReplay {
    enum Progress: Sendable {
        case stepStarted(index: Int, of: Int)
        case stepFinished(ReplayRecord.Step)
    }

    static let stepTimeout: TimeInterval = 45
    static let settleWindow: TimeInterval = 1.5
    static let poll: UInt64 = 250_000_000

    /// Kept until the board's own screen registers its canvas.
    private static var offscreen: [UUID: BoardCanvasCoordinator] = [:]

    private let model: AppModel

    init(model: AppModel) {
        self.model = model
    }

    // MARK: - Phases 0 to 2

    static func collect(agent: HarnessID) async -> [ChatDigest] { await ChatDigests.collect(agent: agent) }
    static func rate(_ digests: [ChatDigest]) async -> [RatedChat] { await ChatReplayRating.rate(digests) }
    static func pick(_ rated: [RatedChat]) -> RatedChat? { ChatReplayRating.pick(rated) }
    static func writeScriptBrief(for digest: ChatDigest, moment: ReplayMoment? = nil) throws -> String {
        try ChatReplayScript.writeScriptBrief(for: digest, moment: moment)
    }
    static func parseScript(_ report: String, board: Board? = nil) async -> ReplayScript? {
        await ChatReplayScript.parseScript(report, board: board)
    }

    // MARK: - Phase 4

    /// The board need not be on screen and is not selected; nothing is spoken.
    func replay(script: ReplayScript, onBoard boardID: UUID,
                onProgress: (@MainActor (Progress) -> Void)? = nil) async -> ReplayRecord {
        let feed = ReplayStepFeed()
        feed.total = script.steps.count
        script.steps.forEach(feed.append)
        feed.finish()
        return await replay(feed: feed, onBoard: boardID, onProgress: onProgress)
    }

    /// Step n is drawn as soon as it is in the feed, while the agent still writes n+1.
    func replay(feed: ReplayStepFeed, onBoard boardID: UUID,
                onProgress: (@MainActor (Progress) -> Void)? = nil) async -> ReplayRecord {
        let manager = model.manager
        guard let board = manager.boards.first(where: { $0.id == boardID }),
              let session = manager.session(for: board) else {
            Trace.line("chat replay not started board=\(boardID.uuidString.prefix(8)) reason=no-session")
            await feed.waitUntilFinished()
            return ReplayRecord(boardID: boardID, sessionID: "",
                                steps: feed.steps.enumerated().map { index, step in
                                    var failed = ReplayRecord.Step(index: index + 1, person: step.person,
                                                                   narration: step.narration)
                                    failed.failure = "The board has no session."
                                    return failed
                                })
        }
        var record = ReplayRecord(boardID: boardID, sessionID: session.sessionID)
        let replay = ChatReplayBoards.shared
        replay.begin(boardID)
        defer { replay.end(boardID) }
        ensureCanvas(for: board)
        model.voice.discardTypedTurns(sessionID: board.sessionID)
        let scope = manager.conversationScope(for: session)
        Trace.line("chat replay started board=\(boardID.uuidString.prefix(8)) steps=\(feed.expectedCount)"
                   + " finished=\(feed.finished)")

        currentBoard = boardID
        var offset = 0
        while let step = await feed.step(at: offset) {
            let index = offset + 1
            offset += 1
            onProgress?(.stepStarted(index: index, of: feed.expectedCount))
            // The author is told what earlier steps showed, so this step adds only what is new.
            replay.setShownBefore(record.steps.compactMap(shownSummary), for: boardID)
            // An island authored outside any turn joins the last drawn step's group.
            let previous = record.steps.last { !$0.islandIDs.isEmpty }?.islandIDs.first
            let result = await run(step, index: index, board: board, session: session, scope: scope,
                                   previousIsland: previous)
            record.steps.append(result)
            Trace.line("chat replay step n=\(index) op=\(result.turnID.map { $0.uuidString.lowercased() } ?? "none")"
                       + " intent=\(result.intent.map(Self.shortName) ?? "none")"
                       + " islands=\(result.islandIDs.count) walk=\(result.walkRoot ?? "none")"
                       + " video=\(result.videoIslandID ?? "none") ms=\(result.milliseconds)"
                       + (result.failure.map { " failure=\($0)" } ?? "")
                       + (Self.noIslandReason(result).map { " no_island=\"\($0)\"" } ?? ""))
            onProgress?(.stepFinished(result))
        }
        return record
    }

    private func shownSummary(_ step: ReplayRecord.Step) -> String? {
        guard step.failure == nil, !step.islandIDs.isEmpty else { return nil }
        let titles = step.islandIDs.compactMap { id in islandTitle(id) }.filter { !$0.isEmpty }
        let shown = titles.isEmpty ? "" : " Shown: " + titles.joined(separator: "; ") + "."
        let gist = step.voiceText.map { " Said: " + String($0.prefix(240)) } ?? ""
        return "Step \(step.index), \"\(step.person.prefix(120))\".\(shown)\(gist)"
    }

    private var currentBoard: UUID?

    private func islandTitle(_ id: String) -> String? {
        guard let boardID = currentBoard else { return nil }
        return model.canvasRegistry.contextMirror(for: boardID)?.snapshot().objects.first { $0.id == id }?.label
    }

    private func run(_ step: ReplayScript.Step, index: Int, board: Board, session: AgentSession,
                     scope: ConversationScope, previousIsland: String? = nil) async -> ReplayRecord.Step {
        let replay = ChatReplayBoards.shared
        let boardID = board.id
        var result = ReplayRecord.Step(index: index, person: step.person, narration: step.narration)
        let began = Date()
        _ = replay.takeStep(board: boardID)
        replay.setRecordedAnswer(step.replayAnswer, for: boardID)
        let before = Set(islands(on: boardID).map(\.id))

        let sent = await model.voice.sendTypedTurn(step.person, session: session, repoPath: session.cwd, source: .typed)
        var stages = SettleStages()
        if !sent {
            result.failure = model.voice.typedTurnFailure(for: scope) ?? "The turn was not taken."
        } else {
            result.failure = await settle(boardID: boardID, began: began, stages: &stages)
        }

        // A replay step always shows something: the recorded answer goes through the look-up answer path.
        var fallbackIsland: String?
        if sent, result.failure == nil, islands(on: boardID).allSatisfy({ before.contains($0.id) }),
           replay.peekStep(board: boardID).walks.isEmpty,
           let job = model.followUps.presentStructuredAnswer(boardID: boardID, question: step.person,
                                                             detail: step.replayAnswer) {
            fallbackIsland = job.islandID
            Trace.line("chat replay step n=\(index) no island from the plan: recorded answer authored "
                       + "island=\(job.islandID)")
            // Authored outside any turn, so no task reserved its place; it joins the earlier steps' group.
            if let previousIsland, let coordinator = model.canvasRegistry.coordinator(for: boardID) {
                coordinator.joinTask(of: previousIsland, island: job.islandID, cause: "replay_fallback")
            }
            let fallbackBegan = Date()
            var fallbackStages = SettleStages()
            result.failure = await settle(boardID: boardID, began: fallbackBegan, stages: &fallbackStages,
                                          needsReply: false)
            stages.fallbackMs = Int(Date().timeIntervalSince(fallbackBegan) * 1000)
        }

        let notes = replay.takeStep(board: boardID)
        let plan = notes.plans.last { $0.turnID != nil } ?? notes.plans.last
        result.turnID = plan?.turnID
        result.intent = plan?.intent
        result.actions = plan?.actions ?? []
        result.walkRoot = notes.walks.last
        var added = islands(on: boardID).filter { !before.contains($0.id) }
        // An island naming a PR, issue or file the recorded reply does not name is re-authored once from the reply alone.
        if sent, result.failure == nil {
            let source = [step.person, step.recordedAnswer, step.report ?? ""].joined(separator: "\n")
            let invented = Array(Set(added.flatMap { Self.inventedIDs(in: $0.island?.document?.text ?? "",
                                                                      source: source) })).sorted()
            if !invented.isEmpty {
                Trace.line("chat replay step invented ids=\(invented.joined(separator: ",")) n=\(index)"
                           + " islands=\(added.map(\.id).joined(separator: ","))")
                let coordinator = model.canvasRegistry.coordinator(for: boardID)
                for object in added { _ = coordinator?.removeIsland(islandID: object.id) }
                fallbackIsland = nil
                if let job = model.followUps.presentStructuredAnswer(boardID: boardID, question: step.person,
                                                                    detail: step.recordedAnswer) {
                    fallbackIsland = job.islandID
                    if let previousIsland { coordinator?.joinTask(of: previousIsland, island: job.islandID,
                                                                  cause: "replay_reauthor") }
                    let again = Date()
                    var againStages = SettleStages()
                    result.failure = await settle(boardID: boardID, began: again, stages: &againStages,
                                                  needsReply: false)
                    added = islands(on: boardID).filter { !before.contains($0.id) }
                    let still = Array(Set(added.flatMap {
                        Self.inventedIDs(in: $0.island?.document?.text ?? "", source: source)
                    })).sorted()
                    Trace.line("chat replay step re-authored from the reply n=\(index) island=\(job.islandID)"
                               + " ms=\(Int(Date().timeIntervalSince(again) * 1000))"
                               + " still_invented=\(still.isEmpty ? "-" : still.joined(separator: ","))")
                } else {
                    added = islands(on: boardID).filter { !before.contains($0.id) }
                    Trace.line("chat replay step re-author not started n=\(index): the step keeps no island")
                }
            }
        }
        result.islandIDs = added.map(\.id)
        if let fallbackIsland, !result.islandIDs.contains(fallbackIsland) { result.islandIDs.append(fallbackIsland) }
        result.videoIslandID = added.first { $0.island?.document?.text.contains("Video(") == true }?.id
        if notes.replies > 0 { result.voiceText = lastReply(scope: scope) }
        result.milliseconds = Int(Date().timeIntervalSince(began) * 1000)
        Trace.line("chat replay step stages n=\(index) plan_ms=\(stages.planMs.map(String.init) ?? "none") "
                   + "answered_ms=\(stages.answeredMs.map(String.init) ?? "none") answered_by=\(stages.answeredBy) "
                   + "idle_ms=\(stages.idleMs.map(String.init) ?? "none") waited_on=\(stages.waitedOn) "
                   + "fallback_ms=\(stages.fallbackMs.map(String.init) ?? "none")")
        return result
    }

    /// Narrow on purpose: only PR/issue numbers and file names are checked.
    nonisolated static func inventedIDs(in island: String, source: String) -> [String] {
        func matches(_ pattern: String, _ text: String) -> [String] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
            let range = NSRange(text.startIndex..., in: text)
            return regex.matches(in: text, range: range).compactMap { match in
                (1..<match.numberOfRanges).lazy.compactMap { Range(match.range(at: $0), in: text) }.first
                    .map { String(text[$0]) }
            }
        }
        // Two digits and no closing quote, so a colour like "#333" is not read as a PR.
        let numberPattern = #"(?:#(\d{2,5})\b(?!["'])|(?:pull/|issues/|\b(?:PR|pr|Pr|pull request|Pull request|issue|Issue) ?#?)(\d{1,6})\b)"#
        let filePattern = #"\b([A-Za-z0-9_\-]+\.(?:swift|ts|tsx|js|jsx|py|go|rs|rb|java|kt|md|json|ya?ml|toml|sh|css|html))\b"#
        let sourceNumbers = Set(matches(#"(?<![\d.])(\d{1,6})(?![\d])"#, source))
        var invented: [String] = []
        for number in Set(matches(numberPattern, island)) where !sourceNumbers.contains(number) {
            invented.append("#" + number)
        }
        for file in Set(matches(filePattern, island)) where !source.contains(file) {
            invented.append(file)
        }
        return invented
    }

    struct SettleStages {
        var planMs: Int?
        var answeredMs: Int?
        var answeredBy = "none"
        var idleMs: Int?
        var waitedOn = "nothing"
        var fallbackMs: Int?
    }

    /// A dispatch turn's voice reply is empty, so a dispatch in the plan also counts as answered.
    private func settle(boardID: UUID, began: Date, stages: inout SettleStages,
                        needsReply: Bool = true) async -> String? {
        let deadline = began.addingTimeInterval(Self.stepTimeout)
        var idleSince: Date?
        func ms() -> Int { Int(Date().timeIntervalSince(began) * 1000) }
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: Self.poll)
            let notes = ChatReplayBoards.shared.peekStep(board: boardID)
            if stages.planMs == nil, !notes.plans.isEmpty { stages.planMs = ms() }
            let dispatched = notes.plans.contains { $0.actions.contains { $0.hasPrefix("dispatch") } }
            let answered = !needsReply || notes.replies > 0 || dispatched
            if answered, stages.answeredMs == nil {
                stages.answeredMs = ms()
                stages.answeredBy = !needsReply ? "none" : notes.replies > 0 ? "reply" : "dispatch"
            }
            let waiting = busyWith(boardID)
            guard answered, waiting == nil else {
                stages.waitedOn = answered ? (waiting ?? "nothing") : "reply"
                idleSince = nil
                continue
            }
            let since = idleSince ?? Date()
            idleSince = since
            if Date().timeIntervalSince(since) >= Self.settleWindow {
                stages.idleMs = ms()
                stages.waitedOn = "nothing"
                return nil
            }
        }
        let answered = !needsReply || stages.answeredMs != nil
        return answered ? "Work was still running after \(Int(Self.stepTimeout)) s (\(stages.waitedOn))."
            : "No reply within \(Int(Self.stepTimeout)) s."
    }

    private func busyWith(_ boardID: UUID) -> String? {
        if ChatReplayBoards.shared.workInFlight(board: boardID) > 0 { return "work" }
        if model.authoring.jobs.contains(where: { $0.boardID == boardID && $0.state == .running }) {
            return "authoring"
        }
        if model.manager.lookups.runs.contains(where: { $0.scope.boardID == boardID && !$0.state.isTerminal }) {
            return "lookup"
        }
        return nil
    }

    private func islands(on boardID: UUID) -> [CanvasObject] {
        model.canvasRegistry.contextMirror(for: boardID)?.snapshot().objects
            .filter { $0.kind == .island && !$0.hidden } ?? []
    }

    private func lastReply(scope: ConversationScope) -> String? {
        let turns = (try? model.voice.conversationLedger?.recentTurns(scope, count: 6)) ?? []
        return turns.last { $0.role == .assistant }?.text
    }

    /// Registered like the screen's own canvas, which replaces it when the board opens.
    private func ensureCanvas(for board: Board) {
        let registry = model.canvasRegistry
        Self.offscreen = Self.offscreen.filter { registry.coordinator(for: $0.key) === $0.value }
        guard registry.coordinator(for: board.id) == nil else { return }
        let journal = model.journal
        let events = journal.flatMap { try? $0.events(boardID: board.id) } ?? []
        let boardID = board.id
        let coordinator = BoardCanvasCoordinator(
            boardID: boardID, sessionID: board.sessionID, events: events,
            appendEvent: { event in _ = try? journal?.append(event) },
            narrationSink: { sentence in registry.appendNarration(sentence, for: boardID) },
            sendToPage: { _, _ in })
        coordinator.workingMemory = model.workingMemoryCacheWriter
        registry.register(coordinator, for: boardID)
        model.observeBoardEvents(on: boardID)
        registry.updateSummary(coordinator.summary.render(), for: boardID)
        registry.updateDrawnPlan(DrawnPlan(document: coordinator.document), for: boardID)
        coordinator.onDocumentChanged = { [weak coordinator] in
            guard let coordinator else { return }
            registry.updateSummary(coordinator.summary.render(), for: boardID)
            registry.updateDrawnPlan(DrawnPlan(document: coordinator.document), for: boardID)
        }
        Self.offscreen[boardID] = coordinator
        Trace.line("chat replay canvas built off screen board=\(boardID.uuidString.prefix(8))")
    }

    nonisolated static func noIslandReason(_ step: ReplayRecord.Step) -> String? {
        guard step.islandIDs.isEmpty, step.walkRoot == nil, step.videoIslandID == nil else { return nil }
        if let failure = step.failure { return failure }
        guard let intent = step.intent else {
            // An open question (comprehension check) can take the step's words as its answer, so no turn is planned.
            return step.person.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "the step's person line is empty"
                : "no turn plan: the words did not reach Decide (an open question may have taken them)"
        }
        let actions = step.actions.isEmpty ? "none" : step.actions.joined(separator: ",")
        return "the plan made no island intent=\(intent) actions=\(actions)"
    }

    nonisolated static func shortName(_ traceName: String) -> String {
        String(traceName.prefix { $0 != ":" })
    }
}

@MainActor
final class ReplayStepFeed {
    private(set) var steps: [ReplayScript.Step] = []
    var total: Int?
    private(set) var finished = false

    func append(_ step: ReplayScript.Step) {
        guard !finished else { return }
        // At most two steps are drawn.
        guard steps.count < ChatReplayScript.stepRange.upperBound else {
            Trace.line("chat replay step dropped n=\(steps.count + 1) cap=\(ChatReplayScript.stepRange.upperBound)")
            return
        }
        steps.append(step)
    }

    func finish() { finished = true }

    var expectedCount: Int { finished ? steps.count : max(total ?? 0, steps.count) }

    func step(at index: Int) async -> ReplayScript.Step? {
        while index >= steps.count, !finished {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return index < steps.count ? steps[index] : nil
    }

    func waitUntilFinished() async {
        while !finished { try? await Task.sleep(nanoseconds: 250_000_000) }
    }
}

@MainActor
final class ReplayStepsFile {
    let url: URL
    private var offset: UInt64 = 0
    private var partial = Data()
    private var task: Task<Void, Never>?

    init(url: URL) { self.url = url }

    func start(onLine: @escaping @MainActor (ChatReplayScript.StreamLine) -> Void) {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                for line in self.readNewLines() {
                    if let parsed = ChatReplayScript.streamLine(line) { onLine(parsed) } else {
                        Trace.line("chat replay steps file line not read chars=\(line.count)")
                    }
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    func readNewLines() -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.readToEnd(), !data.isEmpty
        else { return [] }
        offset += UInt64(data.count)
        partial.append(data)
        var lines: [String] = []
        while let newline = partial.firstIndex(of: 0x0A) {
            let chunk = partial[partial.startIndex..<newline]
            partial = Data(partial[partial.index(after: newline)...])
            if let line = String(data: chunk, encoding: .utf8),
               !line.trimmingCharacters(in: .whitespaces).isEmpty { lines.append(line) }
        }
        return lines
    }
}

/// Placed behind the model stage; passes every frame on unchanged.
actor ChatReplayPlanTap: FrameProcessor {
    private let boardID: UUID?

    init(boardID: UUID?) {
        self.boardID = boardID
    }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        if let planFrame = frame as? TurnPlanFrame, !planFrame.held {
            let plan = planFrame.plan
            ChatReplayBoards.shared.notePlan(
                .init(turnID: planFrame.turnID, version: plan.version, intent: plan.intent.traceName,
                      actions: plan.actions.map(\.traceName)),
                board: boardID)
        }
        return .pass
    }
}
