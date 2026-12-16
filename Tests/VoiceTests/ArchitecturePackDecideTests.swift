import Foundation
import Testing
@testable import Base
@testable import Decide
@testable import Work

@Suite(.serialized)
struct ArchitecturePackDecideTests {

    static let key = "codebase:/tmp/repo"

    init() {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/PresentationSkills", isDirectory: true)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("no-home-\(UUID().uuidString)")
        PresentationSkillRegistry.shared.loadAtLaunch(builtInRoot: root, home: home)
    }

    static func board(codebase: String? = key, island: Decide.BoardState.SkillIsland? = nil,
                      document: String? = nil) -> Decide.BoardState {
        var state = Decide.BoardState()
        state.codebaseInPlay = codebase
        state.documentInPlay = document
        if let island {
            state.skillIsland = island
            state.visualSurfaces.insert(island.surface)
        }
        return state
    }

    static func answers(skill: String = "architecture", wantsWalk: Double? = nil) -> JevAnswers {
        var answers = JevAnswers(requestIntelligible: 0.95, turnKind: .init(.respond, confidence: 0.9), needsWork: 0.1,
                                 thingOnBoard: .init(JevAnswers.noneKey, confidence: 0.7),
                                 answerSize: .init(score: 3, confidence: 0.8),
                                 contextCoverage: .init(.partial, confidence: 0.7), wantsWalk: wantsWalk,
                                 explanationNeed: .init(score: 2, confidence: 0.8))
        answers.skill = .init(skill, confidence: 0.8)
        return answers
    }

    static func plan(_ text: String, _ answers: JevAnswers, _ board: Decide.BoardState,
                     source: Decide.TurnSource = .speech) -> Decide.TurnPlan {
        let turn = Decide.Turn(id: UUID(), text: text, by: .localPerson, source: source, anchors: [],
                               at: Date(timeIntervalSince1970: 1))
        return Decide.plan(.turn(turn, answers, moment: .final, previous: nil), board, .shipped, channels: .shipped)
    }

    static func rules(_ text: String, _ answers: JevAnswers, _ board: Decide.BoardState,
                      source: Decide.TurnSource = .speech) -> Decide.TurnRules {
        let turn = Decide.Turn(id: UUID(), text: text, by: .localPerson, source: source, anchors: [],
                               at: Date(timeIntervalSince1970: 1))
        return Decide.TurnRules(turn: turn, answers: answers, board: board, t: .shipped, channels: .shipped,
                                source: .final, version: 1, previous: nil)
    }

    static func hasIsland(_ plan: Decide.TurnPlan) -> Bool {
        plan.pieces.contains { if case .island = $0.content { true } else { false } }
    }

    static func heldIsland(subject: String) -> Decide.BoardState.SkillIsland {
        .init(surface: "answer-arch", skill: "architecture", subject: subject,
              anchors: ["map", "walk", "inventory", "start-here"], drawn: ["map", "inventory", "start-here"],
              walkAnchor: "walk")
    }

    @Test("the architecture pack opens on Jev's pick, at the quick depth")
    func architectureOpensOnSkillPick() {
        let made = Self.plan("give me an architecture overview", Self.answers(), Self.board())
        #expect(Self.hasIsland(made))
        #expect(made.authorSkill == "architecture")
        #expect(made.authorDepth == "quick")
        #expect(made.skillSection == nil)
        #expect(made.planNotes.contains { $0.contains("codebase pack") })
    }

    @Test("a walk ask opens the full depth and walks the walk section")
    func architectureFullDepthWalks() {
        let made = Self.plan("walk me through how a voice turn flows", Self.answers(wantsWalk: 0.95), Self.board())
        #expect(made.authorDepth == "full")
        #expect(made.skillSection?.anchor == "walk")
        #expect(made.skillSection?.walksLoop == true)
    }

    @Test("a document in play with read picked stays read")
    func documentStillWinsWithDocInPlay() {
        let made = Self.plan("explain this paper", Self.answers(skill: "read"), Self.board(document: "/tmp/p.pdf"))
        #expect(made.authorSkill == "read")
        #expect(!made.planNotes.contains { $0.contains("codebase pack") })
    }

    @Test("with no codebase in play the architecture pack does not open")
    func noCodebaseNoArchitecture() {
        #expect(Self.rules("give me an architecture overview", Self.answers(), Self.board(codebase: nil))
            .codebasePackPlan() == nil)
    }

    @Test("a follow-up on the architecture island continues it")
    func followUpContinuesSameIsland() {
        let board = Self.board(island: Self.heldIsland(subject: Self.key))
        let made = Self.plan("tell me about the Decide layer", Self.answers(), board)
        #expect(!made.planNotes.contains { $0.contains("codebase pack") })
        #expect(made.pieces.allSatisfy { piece in
            guard case .island = piece.content else { return true }
            return piece.target?.surface == "answer-arch"
        })
    }

    @Test("an island about another repo opens a new island")
    func differentRepoOpensNewIsland() {
        let board = Self.board(island: Self.heldIsland(subject: "codebase:/tmp/other"))
        let made = Self.plan("give me an architecture overview", Self.answers(), board)
        #expect(made.planNotes.contains { $0.contains("codebase pack") })
    }

    @Test("a bare reply and a click do not open the pack")
    func bareReplyAndClickIgnored() {
        #expect(Self.rules("ok", Self.answers(), Self.board()).codebasePackPlan() == nil)
        #expect(Self.rules("give me an architecture overview", Self.answers(), Self.board(), source: .click)
            .codebasePackPlan() == nil)
    }

    @Test("the idea pack path ignores the codebase subject")
    func ideaPackIgnoresCodebaseSubject() {
        #expect(Self.rules("give me an architecture overview", Self.answers(), Self.board()).ideaPackPlan() == nil)
    }

    @Test("the deep run is sent by the deeper check, and its brief names the codebase")
    func deepRunDispatchedWithBriefLine() throws {
        let made = Self.plan("give me an architecture overview", Self.answers(), Self.board())
        #expect(made.planNotes.contains { $0.contains("deeper=always") })
        let skill = try #require(PresentationSkillRegistry.shared.skill("architecture"))
        var brief = PresentationSkillBrief(skill: skill, methods: [])
        let source = CodebaseSource(root: "/tmp/repo", branch: "main", head: "abc1234", hasEntire: true)
        brief.codebase = source.briefLine
        #expect(brief.briefBlock.contains("Codebase repo at /tmp/repo, branch main @ abc1234. Code graph: entire."))
    }
}
