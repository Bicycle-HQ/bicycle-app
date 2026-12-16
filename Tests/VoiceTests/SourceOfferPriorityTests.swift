import Foundation
import Testing
@testable import Base
@testable import Decide

/// A pending overview offer must not take ownership of a concrete source question.
@Suite(.serialized)
struct SourceOfferPriorityTests {
    init() {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/PresentationSkills")
        PresentationSkillRegistry.shared.loadAtLaunch(
            builtInRoot: root, home: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }

    static func board(code: Bool = true) -> Decide.BoardState {
        let unit = SourceUnit(id: "unit", kind: code ? .hunk : .section,
                              label: code ? "Sources/Widget.swift:L1–L4" : "§2",
                              title: "Keeping a stable identity", path: code ? "Sources/Widget.swift" : nil,
                              lineStart: code ? 1 : nil, lineEnd: code ? 4 : nil,
                              body: code ? "func identity() -> String { existingID }" : nil)
        let record = SourceRecord(.init(id: "fixture", kind: code ? .diff : .document,
                                        title: "Stable identity", ref: "fixture:identity", units: [unit],
                                        chunks: [.init(unit: unit.id,
                                                       text: "The stable identity is reused instead of creating another object.",
                                                       offset: 0)]))
        var board = Decide.BoardState(islandInView: "source-panel", subjectIsland: "source-panel")
        board.source = record
        board.skillIsland = .init(surface: "source-panel", skill: code ? "code-change" : "read",
                                   subject: record.data.ref, anchors: ["source-code", "questions"],
                                   drawn: ["questions"], writing: true)
        board.visualSurfaces.insert("source-panel")
        let pr = PullRequestRef(host: .github, domain: "github.com", owner: "fixture", repo: "widget",
                                 number: 42, url: "https://github.com/fixture/widget/pull/42")
        board.pendingOffer = .init(asked: "Would you like a general change map?", kind: .changeMap(pr))
        return board
    }

    static func answers(code: Bool = true) -> JevAnswers {
        var answers = DecideRulesTests.answers(kind: .respond, accepts: 0.8)
        answers.skill = .init(code ? "code-change" : "read", confidence: 0.95)
        answers.probabilities[JevAnswers.Key.skill.rawValue] = [code ? "code-change" : "read": 0.95]
        return answers
    }

    @Test("concrete questions about papers and PRs outrank an incidental overview acceptance",
          arguments: [false, true])
    func sourceQuestionWins(code: Bool) {
        let plan = DecideRulesTests.plan("Why does this keep a stable identity?", Self.answers(code: code),
                                          board: Self.board(code: code))
        #expect(plan.sourceAnswer != nil)
        #expect(plan.sourceAnswer?.question == "Why does this keep a stable identity?")
        #expect(plan.answersOffer != .accept)
        #expect(!plan.actions.contains { if case .dispatch = $0 { return true }; return false })
    }

    @Test("a concrete final question can replace a speculative offer acceptance")
    func finalReconsidersOffer() {
        var previous = DecideRulesTests.plan("yes", Self.answers(), board: Self.board(), moment: .pause)
        previous.answersOffer = .accept
        let plan = DecideRulesTests.plan("Why does this keep a stable identity?", Self.answers(),
                                          board: Self.board(), previous: previous)
        #expect(plan.sourceAnswer != nil)
        #expect(plan.answersOffer != .accept)
    }

    @Test("a named context block and a refine judgment do not turn a source question into navigation or work",
          arguments: [false, true])
    func contextAndTaskJudgmentsDoNotOwnAnswers(code: Bool) {
        var board = Self.board(code: code)
        board.pendingOffer = nil
        board.skillIsland?.anchors.append("risk")
        board.skillIsland?.drawn.append("risk")
        board.parts = [.init(key: "risk-list", address: Address(surface: "source-panel", part: "risk"),
                             label: "Risk context", kind: .block)]
        var answers = Self.answers(code: code)
        answers.namesPart = 0.95
        answers.whichPart = .init("risk-list", confidence: 0.95)
        answers.taskAction = .init(.refine, confidence: 0.95)
        answers.wantsWalk = 0.07
        answers.probabilities[JevAnswers.Key.packLayer.rawValue] = ["next": 0.76, "none": 0.24]
        let plan = DecideRulesTests.plan("What could break, and what was actually checked?", answers, board: board)
        #expect(plan.sourceAnswer?.island == "source-panel")
        #expect(!plan.actions.contains { if case .dispatch = $0 { return true }; return false })
    }

    @Test("a typed code request uses the held diff before generic local-file retrieval",
          arguments: [[], ["/fixture/Unrelated.swift"]])
    func heldCodeOwnsTheFileFallback(retrieved: [String]) {
        var board = Self.board()
        board.pendingOffer = nil
        board.subjectCode = .init(retrieved: retrieved)
        var answers = Self.answers()
        answers.answerSource = .init(.context, confidence: 0.95)
        answers.taskAction = .init(.refine, confidence: 0.4)
        let plan = DecideRulesTests.plan("Show the code path that reuses the identity.", answers, board: board)
        #expect(plan.showsSourceUnit?.unit == "unit")
        #expect(plan.voiceTask?.contains("func identity() -> String { existingID }") == true)
        #expect(!plan.actions.contains { if case .dispatch = $0 { return true }; return false })
        board.codeLook = .file("/fixture/Named.swift")
        let explicit = DecideRulesTests.plan("Open Named.swift.", answers, board: board)
        #expect(explicit.showsSourceUnit == nil)
        #expect(explicit.actions.contains(.show(Address.file("/fixture/Named.swift"))))
        board.codeLook = nil
        answers.controlKind = .init(.stop, confidence: 0.99)
        let stopped = DecideRulesTests.plan("Stop showing the code.", answers, board: board)
        #expect(stopped.showsSourceUnit == nil)
        #expect(!stopped.actions.contains { if case .dispatch = $0 { return true }; return false })
    }

    @Test("implementation retrieval is not crowded out by repeated evaluation fixtures")
    func implementationPrecedesEvaluationData() throws {
        var board = Self.board()
        board.pendingOffer = nil
        board.subjectCode = .init()
        var data = try #require(board.source).data
        var fixtures: [SourceUnit] = []
        for index in 0..<20 {
            let unit = SourceUnit(id: "eval-\(index)", kind: .hunk,
                                  label: "assets/evals/case\(index).json:L1–L100", title: "Stable identity",
                                  path: "assets/evals/case\(index).json", lang: "json", body: "{}")
            fixtures.append(unit)
            data.units.append(unit)
            data.chunks.append(.init(unit: unit.id, text: String(repeating: "stable identity reused code path ", count: 20), offset: 0))
        }
        let record = SourceRecord(data)
        board.source = record
        var answers = Self.answers()
        answers.answerSource = .init(.context, confidence: 0.95)
        let question = "Show the code path that reuses the stable identity."
        let made = DecideRulesTests.plan(question, answers, board: board)
        #expect(made.showsSourceUnit?.unit == "unit")
        let rules = Decide.TurnRules(turn: .init(id: UUID(), text: question), answers: answers, board: board,
                                     t: .shipped, channels: .shipped, source: .final, version: 1, previous: nil)
        let explicit = rules.sourceUnitPlan(record, held: try #require(board.skillIsland), locators: [fixtures[0]])
        #expect(explicit?.showsSourceUnit?.unit == "eval-0")
        #expect(!DiffPick.isTest("Sources/Evaluator.swift"))
    }

    @Test("a plain yes still accepts the walkthrough")
    func yesStillAccepts() {
        let plan = DecideRulesTests.plan("yes", Self.answers(), board: Self.board())
        #expect(plan.sourceAnswer == nil)
        #expect(plan.answersOffer == .accept)
    }

    @Test("an initial overview offer is not consumed by an unattached source-only answer")
    func initialOverviewStillOpensItsMaterial() {
        var board = Self.board()
        board.skillIsland = nil
        let plan = DecideRulesTests.plan("Help me understand this PR.", Self.answers(), board: board)
        #expect(plan.sourceAnswer == nil)
        #expect(plan.answersOffer == .accept)
        #expect(plan.actions.contains { if case .changeMap = $0 { return true }; return false })
    }

    @Test("a source-code section selects a real hunk, including while the panel streams")
    func namedCodeSection() {
        var board = Self.board()
        board.parts = [.init(key: "code-part", address: Address(surface: "source-panel", part: "source-code"),
                             label: "Source code", kind: .block)]
        var answers = Self.answers()
        answers.namesPart = 0.9
        answers.whichPart = .init("code-part", confidence: 0.9)
        let plan = DecideRulesTests.plan("Show the branch that reuses the identity.", answers, board: board)
        #expect(plan.showsSourceUnit?.unit == "unit")
        #expect(plan.showsSourceUnit?.island == "source-panel")
        #expect(plan.answersOffer != .accept)
    }

    @Test("an explicit agent request and another skill do not become source answers")
    func otherWorkStaysOut() {
        let request = DecideRulesTests.plan("Send an agent to change the identity function.", Self.answers(),
                                             board: Self.board())
        #expect(request.sourceAnswer == nil)
        #expect(request.showsSourceUnit == nil)
        var other = Self.answers()
        other.skill = .init("learn", confidence: 0.95)
        other.probabilities[JevAnswers.Key.skill.rawValue] = ["learn": 0.95]
        let unrelated = DecideRulesTests.plan("Explain how a semaphore works.", other, board: Self.board())
        #expect(unrelated.sourceAnswer == nil)
        #expect(unrelated.showsSourceUnit == nil)
    }

    @Test("a sure stop never becomes a source question")
    func stopStaysControl() {
        var answers = Self.answers()
        answers.controlKind = .init(.stop, confidence: 1)
        let plan = DecideRulesTests.plan("Stop.", answers, board: Self.board())
        #expect(plan.sourceAnswer == nil)
        #expect(plan.showsSourceUnit == nil)
        #expect(plan.answersOffer != .accept)
    }
}
