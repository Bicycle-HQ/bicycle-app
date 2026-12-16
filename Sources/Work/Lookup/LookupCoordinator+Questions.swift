import Base
import Foundation

// A background agent's question goes to the person on the run's island; the answer goes back into the same
// session: as the tool call's answer while the run waits, else by resuming the task's recorded session.

extension AgentQuestion {
    /// `nil` when the request is not a readable `AskUserQuestion`.
    init?(request: PermissionRequest, runID: UUID, islandID: String?) {
        guard request.toolName == Self.toolName,
              let raw = request.input.storage["questions"] as? [[String: Any]] else { return nil }
        let items: [Item] = raw.compactMap { entry in
            guard let question = entry["question"] as? String, !question.isEmpty else { return nil }
            let options = (entry["options"] as? [[String: Any]] ?? []).compactMap { option -> Option? in
                guard let label = option["label"] as? String, !label.isEmpty else { return nil }
                return Option(label: label, description: option["description"] as? String)
            }
            return Item(question: question, header: entry["header"] as? String ?? "", options: options,
                        multiSelect: entry["multiSelect"] as? Bool ?? false)
        }
        guard !items.isEmpty else { return nil }
        self.init(id: request.requestID, runID: runID, islandID: islandID, items: items)
    }
}

extension LookupCoordinator {

    /// The run waits this long for the person; then it is told to stop, and the question stays open for later.
    /// Below `AgentConversation.handlerBackstopSeconds`, so the waiting tool call always gets this answer.
    public static let questionLiveWindow: TimeInterval = 120

    static let heldQuestionReason = "The person has not answered yet. Do not guess and do not ask again: end this "
        + "turn now with one short line saying you are waiting for their answer. Their answer will come as your "
        + "next message in this session."

    /// The run's permission handler, with its questions routed here instead of to the allow/deny broker.
    func handler(for run: WorkRun) -> AgentConversation.PermissionHandler? {
        let base = permissionHandler?(run)
        let runID = run.id
        return { [weak self] request in
            if request.toolName == AgentQuestion.toolName {
                return await self?.ask(request, runID: runID)
                    ?? .deny(reason: AgentConversation.noHandlerReason)
            }
            return await base?(request) ?? .deny(reason: AgentConversation.noHandlerReason)
        }
    }

    /// Opens the question and waits for the person, at most `questionLiveWindow`.
    func ask(_ request: PermissionRequest, runID: UUID) async -> PermissionDecision {
        guard let run = runs.first(where: { $0.id == runID }),
              let question = AgentQuestion(request: request, runID: runID, islandID: run.workIslandID) else {
            return .deny(reason: "Bicycle could not read the question. Ask it in your final answer instead.")
        }
        questions.append(question)
        record { try ledger?.recordAsked(run.scope, question: question) }
        trace?("question asked id=\(question.id) run=\(runID.uuidString.lowercased().prefix(8))"
               + " items=\(question.items.count) island=\(question.islandID ?? "none")")
        onQuestionAsked?(question, run, false)
        let window = Self.questionLiveWindow
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000))
            self?.releaseWaiter(question.id, reason: Self.heldQuestionReason, note: "held past the live window")
        }
        return await withCheckedContinuation { continuation in
            guard questions.contains(where: { $0.id == question.id }) else {
                continuation.resume(returning: .deny(reason: Self.heldQuestionReason))
                return
            }
            questionWaiters[question.id] = continuation
        }
    }

    /// The one door for every surface: island chip, typed field, voice. `item` names the question text; nil answers
    /// the first item still open. Returns whether the question was open.
    @discardableResult
    public func answerQuestion(_ questionID: String, item: String? = nil, with words: String,
                               via route: String) -> Bool {
        let answer = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty, let index = questions.firstIndex(where: { $0.id == questionID }),
              let target = item.flatMap({ text in questions[index].items.first { $0.question == text } })
                ?? questions[index].nextItem else {
            trace?("question answer ignored id=\(questionID) via=\(route) — not open")
            return false
        }
        questions[index].answers[target.question] = answer
        trace?("question answered id=\(questionID) via=\(route) item=\(target.header.isEmpty ? target.question.prefix(40) : target.header.prefix(40))")
        guard questions[index].isAnswered else {
            onQuestionChanged?(questions[index], true)
            return true
        }
        let question = questions.remove(at: index)
        close(question)
        if let waiter = questionWaiters.removeValue(forKey: question.id) {
            waiter.resume(returning: .answered(question.answers))
        } else if let run = runs.first(where: { $0.id == question.runID }) {
            // The run stopped waiting: the answer resumes the task's recorded session.
            let message = question.answerMessage
            if send(.refine(message, by: WorkTask.canvas), to: run.taskID) == .noOpenTask {
                _ = continueTask(run.taskID, with: message, sameIsland: true)
            }
        }
        return true
    }

    /// The open questions on a board, loaded from the journal once per launch, and shown again.
    public func reshowQuestions(boardID: UUID) {
        if !questionBoardsLoaded.contains(boardID) {
            questionBoardsLoaded.insert(boardID)
            let stored = (try? ledger?.openQuestions(boardID: boardID)) ?? []
            for question in stored where !questions.contains(where: { $0.id == question.id }) {
                questions.append(question)
            }
        }
        for question in questions {
            guard let run = runs.first(where: { $0.id == question.runID }), run.scope.boardID == boardID
            else { continue }
            onQuestionAsked?(question, run, true)
        }
    }

    public func openQuestions(boardID: UUID) -> [AgentQuestion] {
        questions.filter { question in runs.first { $0.id == question.runID }?.scope.boardID == boardID }
    }

    /// A finished run stops waiting; a cancelled one takes its questions with it.
    func runClosed(_ runID: UUID, cancelled: Bool) {
        for question in questions where question.runID == runID {
            releaseWaiter(question.id, reason: "the run ended", note: "run closed")
        }
        if cancelled { dropQuestions { $0.id == runID } }
    }

    func dropQuestions(of matching: (WorkRun) -> Bool) {
        let dropped = questions.filter { question in runs.first { $0.id == question.runID }.map(matching) ?? false }
        guard !dropped.isEmpty else { return }
        questions.removeAll { question in dropped.contains { $0.id == question.id } }
        for question in dropped {
            releaseWaiter(question.id, reason: "the task was cancelled", note: "dropped")
            close(question)
        }
    }

    private func close(_ question: AgentQuestion) {
        if let scope = runs.first(where: { $0.id == question.runID })?.scope {
            record { try ledger?.recordQuestionAnswered(scope, question: question) }
        }
        onQuestionChanged?(question, false)
    }

    private func releaseWaiter(_ questionID: String, reason: String, note: String) {
        guard let waiter = questionWaiters.removeValue(forKey: questionID) else { return }
        trace?("question released id=\(questionID) — \(note); it stays open")
        waiter.resume(returning: .deny(reason: reason))
    }
}
