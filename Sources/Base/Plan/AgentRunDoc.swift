import Foundation

// An agent run's brief doc is the agent brief (`TaskBrief`), shown beside the card and sent as it stands.
// A section the person edited is theirs (`BrainstormDoc.merge`).

public enum AgentRunDoc {

    public static func title(_ run: AgentRunSession) -> String {
        "Brief: " + run.request.split(whereSeparator: \.isWhitespace).prefix(8).joined(separator: " ")
    }

    /// The card's form is the one owner of the answers: a settled question is an answer, an open one is listed as open
    /// with Bicycle's suggestion. The person's own words come first; the pack's job line is last.
    public static func brief(_ run: AgentRunSession, board: TaskBrief.Board, said: String = "",
                             folder: String?) -> TaskBrief {
        let settled = run.questions.filter { $0.answer != nil && $0.answeredBy != "picked" }
        let asking = run.openQuestions
        let open = run.questions.filter { $0.answeredBy == "picked" || (asking.contains($0) && !$0.beforeStart) }
            .map { "\($0.ask) Suggested: \($0.recommended)" } + (run.design?.openForks ?? [])
        let turns = [run.openedOn, run.workTaskID].compactMap { $0 }
        return TaskBrief(turn: TurnInput(words: [run.request, said],
                                         attachments: turns.flatMap(TurnRecords.attachments(for:))),
                         reading: run.goalSaidBack.isEmpty ? run.design?.goal : run.goalSaidBack,
                         job: job(folder: folder),
                         answers: settled.map { "\($0.ask) \($0.answer ?? "") (\($0.howSettled))" },
                         open: open,
                         board: board)
    }

    /// The agent-run pack's job line (`job-line.md`); a brainstorm hand-off is an agent run, so it has this line too.
    public static func job(folder: String?) -> String? {
        PresentationSkillRegistry.shared.skill(forSubject: PresentationSkill.workRequestSubject)?.presentation
            .prompt("job_line", filling: ["folder": folder ?? "the board's project folder"])
    }

    /// The doc as the person sees it, with the words, answers and open questions taken again at Send. The board
    /// conversation is taken again where the brief is sent (`TaskBrief.retakingConversation`).
    public static func sending(_ run: AgentRunSession, said: String) -> String {
        let fresh = brief(run, board: TaskBrief.Board(), said: said, folder: nil)
        guard !run.briefMarkdown.isEmpty else { return fresh.text }
        let retaken: Set = [TaskBrief.wordsHeading, TaskBrief.answersHeading, TaskBrief.openHeading]
        let kept = BrainstormDoc.parse(run.briefMarkdown).filter { !retaken.contains($0.heading) }
        let sections = TaskBrief.ordered(fresh.sections.filter { retaken.contains($0.heading) } + kept)
        return BrainstormDoc.merge(fresh: sections, current: run.briefMarkdown, written: run.docWritten,
                                   person: run.personSections).markdown
    }

    public static func merged(_ run: AgentRunSession, board: TaskBrief.Board, folder: String?, current: String?)
        -> (markdown: String, written: [String: String], person: [String: String]) {
        BrainstormDoc.merge(fresh: brief(run, board: board, folder: folder).sections, current: current,
                            written: run.docWritten, person: run.personSections)
    }
}

extension AgentRunSession {

    /// Called before a turn reads the run, so a send has the person's edits. Returns the sections they own.
    @discardableResult
    public mutating func takeDocEdits(_ markdown: String) -> Int {
        personSections = BrainstormDoc.merge(fresh: BrainstormDoc.parse(briefMarkdown), current: markdown,
                                             written: docWritten, person: personSections).person
        briefMarkdown = markdown
        return personSections.count
    }

    public mutating func wroteDoc(_ id: String?, markdown: String, written: [String: String], person: [String: String]) {
        docID = id
        briefMarkdown = markdown
        docWritten = written
        personSections = person
    }
}
