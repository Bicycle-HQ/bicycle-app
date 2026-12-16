import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import CanvasAssembly
@testable import Compose
@testable import Decide
@testable import TestSupport

/// Learn plan v2: every Learn answer opens on a small drawn example and a walk over it, whatever Jev's
/// `explanation_need`; the generic flowchart offer does not ride on a pack island; the pack's own voice
/// prompts speak; "go deeper" adds the next layer of the pack's ordered list.
@Suite("Learn first pass: drawing and walk, pack offers, ordered layers")
struct LearnFirstPassTests {

    /// Loads the built-in packs, with no personal layer.
    static func loadPacks() {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("learn-first-pass-\(UUID().uuidString)", isDirectory: true)
        PresentationSkillRegistry.shared.loadAtLaunch(home: home)
    }

    static var learn: PresentationSkill? { PresentationSkillRegistry.shared.skill("learn") }

    /// Jev's answers to "help me understand TCP": a respond turn about an idea, the learn pack picked, a
    /// process-shaped answer, and an `explanation_need` under 3 with no wish for a walk.
    static func learnAnswers(need: Double = 2.1, wantsWalk: Double = 0.05) -> JevAnswers {
        var answers = JevAnswers(requestIntelligible: 0.95, turnKind: .init(.respond, confidence: 0.9),
                                 needsWork: 0.05, answerSize: .init(score: 3, confidence: 0.8),
                                 answerShape: .init(.process, confidence: 0.9),
                                 contextCoverage: .init(.complete, confidence: 0.9), wantsWalk: wantsWalk,
                                 purpose: .init(.understandConcept, confidence: 0.9),
                                 explanationNeed: .init(score: need, confidence: 0.6))
        answers.skill = .init("learn", confidence: 0.95)
        return answers
    }

    /// Every string in a request body, joined: the voice prompt as sent.
    static func sentText(_ request: URLRequest) -> String {
        func strings(_ value: Any) -> [String] {
            if let text = value as? String { return [text] }
            if let list = value as? [Any] { return list.flatMap(strings) }
            if let object = value as? [String: Any] { return object.values.flatMap(strings) }
            return []
        }
        guard let data = request.httpBody, let object = try? JSONSerialization.jsonObject(with: data) else { return "" }
        return strings(object).joined(separator: "\n")
    }

    // MARK: - The first turn

    @Test("help me understand X at explanation_need 2: the learn island walks, no flowchart offer, the pack's prompts speak")
    func firstPassWalksWithPackPrompts() async throws {
        Self.loadPacks()
        let learn = try #require(Self.learn)
        let sender = DecideWiringTests.sender("Picture two computers, A and B, that want to talk.")
        let router = DecideWiringTests.JevRouter([Self.learnAnswers()])
        let rig = await DecideWiringTests.rig(sender: sender, router: router)
        let frames = await DecideWiringTests.turn("help me understand how TCP works", rig)

        let plan = try #require(DecideWiringTests.plans(frames).last)
        #expect(plan.authorSkill == "learn", "\(plan.traceLine)")
        // Depth does not gate the first pass; the walk always follows.
        #expect(plan.skillSection?.walksLoop == true, "\(plan.planNotes)")
        #expect(plan.skillSection?.anchor == learn.walkAnchor)
        // No generic "walk you through the flowchart" offer on a pack island.
        #expect(plan.offer == nil, "\(plan.offer.map(\.kind.traceName) ?? "none")")

        let prompt = Self.sentText(try #require(sender.requests.last))
        // The pack's voice prompts, not the generic lines.
        let gist = try #require(learn.presentation.prompt("voice_island_gist"))
        let follows = try #require(learn.presentation.prompt("voice_walk_follows"))
        #expect(prompt.contains(gist))
        #expect(prompt.contains(follows))
        #expect(!prompt.contains(Decide.Line.walkFlowchart))
    }

    @Test("the learn island's author is told no quick/full depth: the recipe's first pass is always written")
    func learnHasNoDepthGate() throws {
        Self.loadPacks()
        for need in [1.0, 2.1, 3.6] {
            let plan = DecideRulesTests.plan("help me understand TCP", Self.learnAnswers(need: need))
            #expect(plan.authorSkill == "learn")
            #expect(plan.authorDepth == nil, "need=\(need) depth=\(plan.authorDepth ?? "nil")")
            #expect(plan.skillSection?.walksLoop == true, "need=\(need)")
        }
    }

    @Test("the read pack keeps its depth rule: summary below explanation_need 3, full at 3 or more")
    func readPackKeepsDepthRule() throws {
        Self.loadPacks()
        var board = Decide.BoardState()
        board.documentInPlay = "paper.pdf"
        for (need, depth) in [(2.1, "summary"), (3.6, "full")] {
            var answers = Self.learnAnswers(need: need)
            answers.skill = .init("read", confidence: 0.95)
            let plan = DecideRulesTests.plan("help me understand this paper", answers, board: board)
            #expect(plan.authorSkill == "read")
            #expect(plan.authorDepth == depth, "need=\(need)")
        }
    }

    // MARK: - Ordered layers

    static let island: SurfaceID = "L1"

    static func learnBoard(drawn: [String], offer: Decide.OfferKind) throws -> Decide.BoardState {
        let learn = try #require(Self.learn)
        var board = Decide.BoardState(islandInView: island, subjectIsland: island,
                                      pendingOffer: Decide.Offer(asked: "Want the idea in words next?", kind: offer))
        board.skillIsland = .init(surface: island, skill: "learn", anchors: learn.sectionAnchors, drawn: drawn,
                                  walkAnchor: learn.walkAnchor)
        return board
    }

    static func waysDeeper() throws -> Decide.OfferKind {
        let learn = try #require(Self.learn)
        return .waysDeeper(island: island, options: learn.presentation.offers.map {
            JevAnswers.Option(key: $0.id, label: $0.says)
        }, pr: nil)
    }

    static func yes(choice: String? = nil) -> JevAnswers {
        var answers = DecideRulesTests.answers(kind: .answerToOffer, accepts: 0.92)
        answers.offerChoice = choice.map { .init($0, confidence: 0.9) }
        return answers
    }

    /// The section the plan writes into the learn island, from its request.
    static func writtenSection(_ plan: Decide.TurnPlan) -> String? {
        guard case let .amend(address) = plan.placement, address.surface == island else { return nil }
        for piece in plan.pieces {
            guard case let .island(request) = piece.content,
                  let range = request.range(of: "Add the section #") else { continue }
            return String(request[range.upperBound...].prefix { $0 != " " })
        }
        return nil
    }

    @Test("a bare yes to the walk's ways deeper adds the next layer, breadth first")
    func yesAddsNextLayer() throws {
        Self.loadPacks()
        let learn = try #require(Self.learn)
        let layers = learn.presentation.layers
        #expect(layers.count == 4, "\(layers)")
        let sections = layers.compactMap { id in learn.presentation.offers.first { $0.id == id }?.section }
        #expect(sections == ["in-words", "definition", "formal", "mistakes"])
        var drawn = ["example"]
        for section in sections {
            let board = try Self.learnBoard(drawn: drawn, offer: try Self.waysDeeper())
            let plan = DecideRulesTests.plan("yes", Self.yes(), board: board)
            #expect(Self.writtenSection(plan) == section, "drawn=\(drawn) \(plan.planNotes)")
            #expect(plan.answersOffer == .accept)
            drawn.append(section)
        }
    }

    @Test("a named way deeper jumps to its part, out of order")
    func namedLayerJumps() throws {
        Self.loadPacks()
        let board = try Self.learnBoard(drawn: ["example"], offer: try Self.waysDeeper())
        let plan = DecideRulesTests.plan("the math", Self.yes(choice: "math"), board: board)
        #expect(Self.writtenSection(plan) == "formal", "\(plan.planNotes)")
    }

    /// Board 6f50ab4f (2026-12-07): the code layer was promised as a walk on an island with no walk, five times.
    @Test("the code layer is walked only when the island holds its walk")
    func codeLayerWalksOnlyOverAWalk() throws {
        Self.loadPacks()
        var board = try Self.learnBoard(drawn: ["example"], offer: try Self.waysDeeper())
        let bare = DecideRulesTests.plan("the code", Self.yes(choice: "code"), board: board)
        #expect(Self.writtenSection(bare) == "code", "\(bare.planNotes)")
        #expect(bare.skillSection?.walksLoop != true, "\(bare.planNotes)")
        board.skillIsland?.loop = "walk"
        let walked = DecideRulesTests.plan("the code", Self.yes(choice: "code"), board: board)
        #expect(walked.skillSection?.walksLoop == true, "\(walked.planNotes)")
    }

    // MARK: - Scope: a practical follow-up on a Learn island

    /// A confident Jev pick of `general` wins over the anchored island's skill; the island's skill stays the
    /// fallback below the floor.
    @Test("a confident general pick on an island anchored to learn resolves to general")
    func confidentGeneralBeatsAnchoredLearnIsland() {
        let registry = PresentationSkillRegistry()
        registry.loadAtLaunch(home: FileManager.default.temporaryDirectory
            .appendingPathComponent("learn-scope-\(UUID().uuidString)", isDirectory: true))
        registry.rememberIsland("learn-island", skill: "learn")
        let confident = registry.resolve(jev: "general", confidence: 0.8, board: nil, anchoredIsland: "learn-island")
        #expect(confident.skill.id == PresentationSkill.generalID)
        #expect(confident.source == "jev")
        let unsure = registry.resolve(jev: "general", confidence: 0.3, board: nil, anchoredIsland: "learn-island")
        #expect(unsure.skill.id == "learn")
        #expect(unsure.source == "island")
    }
}
