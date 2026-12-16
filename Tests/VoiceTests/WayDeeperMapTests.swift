import Foundation
import Testing
@testable import Base
@testable import Decide

// Picking the map from the ways-deeper offer shows it; it is walked only when the person asks to be walked
// (Jev's `wants_walk` at its cut), as the skill's map binding already does.

private let turnID = UUID(uuidString: "89ACCFD1-0000-0000-0000-000000000000")!
private let pr = PullRequestRef(host: .github, domain: "github.com", owner: "marmikcfc", repo: "geui",
                                number: 192, url: "https://github.com/marmikcfc/geui/pull/192")
private let skillIsland = "answer-0ac4c1a9"
private let mapIsland = "changemap-d16d9853"

private func board(mapOnBoard: SurfaceID? = nil) -> Decide.BoardState {
    var board = Decide.BoardState.empty
    board.pullRequest = .init(ref: pr, source: .paste, mapOnBoard: mapOnBoard)
    board.skillIsland = .init(surface: skillIsland, skill: "code-change", subject: pr.shortName)
    board.pendingOffer = Decide.Offer(
        asked: "After the walk, would you like to go through the changes one by one, or see the map of what changed?",
        kind: .waysDeeper(island: skillIsland,
                          options: [.init(key: "changes", label: "the changes"), .init(key: "map", label: "the map")],
                          pr: pr))
    return board
}

private func plan(_ text: String, pick: String, wantsWalk: Double? = nil,
                  board: Decide.BoardState) -> Decide.TurnPlan {
    var answers = JevAnswers(turnKind: .init(.answerToOffer, confidence: 0.96))
    answers.offerChoice = .init(pick, confidence: 0.9)
    answers.acceptsPendingOffer = 0.98
    answers.wantsWalk = wantsWalk
    let turn = Decide.Turn(id: turnID, text: text, by: .localPerson, source: .speech, anchors: [],
                           at: Date(timeIntervalSince1970: 1))
    return Decide.plan(.turn(turn, answers, moment: .final, previous: nil), board, .shipped, channels: .shipped)
}

@Suite("Ways deeper: the map")
struct WayDeeperMapTests {

    init() { PresentationSkillRegistry.shared.loadAtLaunch() }

    @Test("picking the map builds it without a walk")
    func mapBuildsWithoutWalk() {
        let p = plan("A map of what changed.", pick: "map", board: board())
        #expect(p.actions == [.changeMap(.build(pr, walk: false))])
    }

    @Test("picking the map when it is on the board shows it, no walk")
    func mapOnBoardIsShown() {
        let p = plan("A map of what changed.", pick: "map", board: board(mapOnBoard: mapIsland))
        #expect(p.actions == [.show(Address(surface: mapIsland))])
    }

    @Test("asking to be walked through the map still walks it")
    func walkWordsWalk() {
        let p = plan("Walk me through the map.", pick: "map", wantsWalk: 0.95, board: board())
        #expect(p.actions == [.changeMap(.build(pr, walk: true))])
    }

    @Test("Jev's wants_walk at its cut walks the map on the board")
    func wantsWalkWalks() {
        let p = plan("The map.", pick: "map", wantsWalk: 0.95, board: board(mapOnBoard: mapIsland))
        #expect(p.actions == [.changeMap(.walk(mapIsland))])
    }
}
