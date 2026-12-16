import Foundation
import Testing
@testable import Base
@testable import Runtime

/// The B2/C contract defaults stage nothing and see an empty board.
@Suite("Plan staging defaults")
struct PlanStagingDefaultsTests {

    @Test("NoPlanStaging stages nothing")
    func noPlanStagingReturnsNothing() async {
        let ran = await NoPlanStaging().stage(DecideTypesTests.samplePlan)
        #expect(ran.isEmpty)
    }

    @Test("EmptyBoardStateProvider supplies an empty board")
    func emptyBoardStateProviderIsEmpty() async {
        let board = await EmptyBoardStateProvider().boardState()
        #expect(board == Decide.BoardState())
        #expect(board.places.isEmpty)
        #expect(board.openTasks.isEmpty)
        #expect(board.islandInView == nil)
    }

    @Test("a presentation request has no placement unless one is given")
    func presentationRequestPlacementDefaultsToNil() {
        let request = PresentationRequest(place: .island, question: "q", spokenGist: "g")
        #expect(request.placement == nil)
    }
}
