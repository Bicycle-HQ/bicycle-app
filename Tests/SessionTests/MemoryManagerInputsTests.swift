import Foundation
import Testing
@testable import Base
@testable import Work

/// `MemoryManagerInputs` (VOI-148): what the manager is given, section by
/// section, each under its own character cap.
struct MemoryManagerInputsTests {

    static let boardID = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!

    static func lookup(_ id: String, detail: String = "It reads the file.") -> BackgroundJobResult {
        BackgroundJobResult(
            boardID: boardID, jobID: id, brief: "how does it work?", sessionID: "s1", repoPath: "/repo",
            finishedAt: Date(timeIntervalSince1970: 1_000),
            content: .lookup(LookupAnswer(
                spoken: "It reads the file.", detail: detail,
                terms: [LookupTerm(term: "runway", explanation: "six frames")]))
        )
    }

    static func inputs(currentMemory: String = "# PROJECT\nD\n",
                       jobs: [BackgroundJobResult] = [lookup("j1")],
                       conversation: String = "Person: hi",
                       agentHistory: String = "assistant: read A.swift",
                       board: String = "Card: Runway",
                       project: String = "README: a voice app") -> MemoryManagerInputs {
        MemoryManagerInputs(currentMemory: currentMemory, jobs: jobs, conversation: conversation,
                            agentHistory: agentHistory, board: board, project: project)
    }

    private func sectionBody(_ inputs: MemoryManagerInputs, _ title: String) -> String? {
        inputs.sections().first { $0.title == title }?.body
    }

    @Test("every non-empty section is present, in a fixed order")
    func sectionOrder() {
        let titles = Self.inputs().sections().map(\.title)
        #expect(titles == [
            MemoryManagerInputs.Title.currentMemory, MemoryManagerInputs.Title.jobs,
            MemoryManagerInputs.Title.conversation, MemoryManagerInputs.Title.agentHistory,
            MemoryManagerInputs.Title.board, MemoryManagerInputs.Title.project,
        ])
    }

    @Test("empty sections are omitted, whitespace-only counts as empty")
    func emptyOmitted() {
        let inputs = Self.inputs(currentMemory: "", conversation: "  \n", agentHistory: "", board: "", project: "")
        #expect(inputs.sections().map(\.title) == [MemoryManagerInputs.Title.jobs])
        #expect(!inputs.render().contains(MemoryManagerInputs.Title.conversation))
    }

    @Test("the conversation keeps its newest 30,000 characters")
    func conversationCap() throws {
        let text = "OLDEST\n" + String(repeating: "a line of talk\n", count: 4_000) + "NEWEST"
        let body = try #require(sectionBody(Self.inputs(conversation: text), MemoryManagerInputs.Title.conversation))
        #expect(body.count <= MemoryManagerInputs.Cap.conversation)
        #expect(body.hasSuffix("NEWEST"))
        #expect(!body.contains("OLDEST"))
    }

    @Test("the agent's session history keeps its newest 60,000 characters")
    func historyCap() throws {
        let text = "OLDEST\n" + String(repeating: "assistant: step\n", count: 8_000) + "NEWEST"
        let body = try #require(sectionBody(Self.inputs(agentHistory: text), MemoryManagerInputs.Title.agentHistory))
        #expect(body.count <= MemoryManagerInputs.Cap.agentHistory)
        #expect(body.hasSuffix("NEWEST"))
        #expect(!body.contains("OLDEST"))
    }

    @Test("the board is capped at 10,000 and the project at 15,000 characters")
    func boardAndProjectCaps() throws {
        let long = "FIRST\n" + String(repeating: "x", count: 50_000)
        let inputs = Self.inputs(board: long, project: long)
        let board = try #require(sectionBody(inputs, MemoryManagerInputs.Title.board))
        let project = try #require(sectionBody(inputs, MemoryManagerInputs.Title.project))
        #expect(board.count <= MemoryManagerInputs.Cap.board)
        #expect(project.count <= MemoryManagerInputs.Cap.project)
        #expect(board.hasPrefix("FIRST"))
        #expect(project.hasPrefix("FIRST"))
    }

    @Test("the jobs are capped at 40,000 characters together, and every job keeps its start")
    func jobsCap() throws {
        let long = String(repeating: "detail ", count: 20_000)
        let jobs = [Self.lookup("job-one", detail: long), Self.lookup("job-two", detail: long),
                    Self.lookup("job-three", detail: long)]
        let body = try #require(sectionBody(Self.inputs(jobs: jobs), MemoryManagerInputs.Title.jobs))
        #expect(body.count <= MemoryManagerInputs.Cap.jobs)
        #expect(body.contains("job-one"))
        #expect(body.contains("job-two"))
        #expect(body.contains("job-three"))
    }

    @Test("a lookup job renders its question, spoken answer, detail and terms")
    func lookupText() {
        let text = MemoryManagerInputs.jobText(Self.lookup("j1"))
        #expect(text.contains("j1"))
        #expect(text.contains("how does it work?"))
        #expect(text.contains("It reads the file."))
        #expect(text.contains("runway: six frames"))
    }

    @Test("a dispatch job renders the digest's fields")
    func dispatchText() {
        let digest = Digest(summary: "Added the cap.", changes: ["A.swift"], verification: "tests pass",
                            nextSteps: ["wire it"], blockers: [], completionStatus: .completed,
                            verificationStatus: .verifiedByEvidence, evidence: ["12 tests passed"])
        let job = BackgroundJobResult(boardID: Self.boardID, jobID: "d1", brief: "add the cap", sessionID: "s1",
                                      repoPath: nil, finishedAt: Date(timeIntervalSince1970: 0),
                                      content: .dispatch(digest, nil))
        let text = MemoryManagerInputs.jobText(job)
        for part in ["d1", "add the cap", "Added the cap.", "A.swift", "tests pass", "wire it", "12 tests passed",
                     "completed"] {
            #expect(text.contains(part), "missing \(part)")
        }
    }

    @Test("the conversation renders the summary first, then turns by speaker")
    func conversationText() {
        let text = MemoryManagerInputs.conversationText(
            summary: "They discussed speech.",
            turns: [ConversationMessage(role: .user, text: "what is the runway?"),
                    ConversationMessage(role: .assistant, text: "Six frames.")])
        let summary = text.range(of: "They discussed speech.")
        let turn = text.range(of: "what is the runway?")
        #expect(summary != nil && turn != nil)
        if let summary, let turn { #expect(summary.lowerBound < turn.lowerBound) }
        #expect(text.contains("Person: what is the runway?"))
        #expect(text.contains("Voice agent: Six frames."))
        #expect(MemoryManagerInputs.conversationText(summary: nil, turns: []) == "")
    }

    @Test("rendering is byte-stable for equal inputs")
    func byteStable() {
        let a = Self.inputs().render()
        let b = Self.inputs().render()
        #expect(a == b)
        #expect(!a.isEmpty)
        #expect(a.contains("# \(MemoryManagerInputs.Title.jobs)"))
    }
}
