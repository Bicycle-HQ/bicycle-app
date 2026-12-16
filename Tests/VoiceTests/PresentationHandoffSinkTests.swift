import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Compose
@testable import Work

// `DispatchSink` hands a `PresentationRequestFrame` to the side that builds it: an island request to the
// island presenter, a whiteboard request to the whiteboard presenter.

@Suite("presentation hand-off through the sink")
struct PresentationHandoffSinkTests {

    private final class NoDispatcher: VoiceDispatching, @unchecked Sendable {
        func dispatch(_ confirmed: ConfirmedBrief) async throws {}
        func cancelBackgroundTask(named target: String) async throws {}
    }

    private actor Calls {
        var island: [(PresentationRequest, [ConversationMessage])] = []
        var whiteboard: [PresentationRequest] = []
        func island(_ request: PresentationRequest, _ turns: [ConversationMessage]) {
            island.append((request, turns))
        }
        func whiteboard(_ request: PresentationRequest) { whiteboard.append(request) }
    }

    private func sink(_ calls: Calls, history: ConversationHistoryStore? = nil,
                      island: Bool = true, whiteboard: Bool = true) -> DispatchSink {
        let toIsland: DispatchSink.Presenter = { request, turns in await calls.island(request, turns) }
        let toWhiteboard: DispatchSink.Presenter = { request, _ in await calls.whiteboard(request) }
        return DispatchSink(
            dispatcher: NoDispatcher(), history: history,
            islandPresenter: island ? toIsland : nil,
            whiteboardPresenter: whiteboard ? toWhiteboard : nil,
            trace: { _ in })
    }

    private let noPush = Push { _, _ in }

    @Test("an island request goes to the island presenter with the conversation")
    func islandRequestReachesTheIslandPresenter() async {
        let calls = Calls()
        let history = ConversationHistoryStore()
        _ = await history.appendUser("what are the retry rules?")
        let request = PresentationRequest(place: .island, question: "what are the retry rules?",
                                          spokenGist: "Three retries, then it fails.")
        let disposition = await sink(calls, history: history)
            .process(PresentationRequestFrame(request), push: noPush)

        #expect(disposition == .consumed)
        let island = await calls.island
        #expect(island.count == 1)
        #expect(island.first?.0 == request)
        #expect(island.first?.1.last?.text == "what are the retry rules?")
        #expect(await calls.whiteboard.isEmpty)
    }

    @Test("named and collaborate whiteboard requests go to the whiteboard presenter",
          arguments: [PresentationRequest.Place.whiteboardNamed, .whiteboardCollaborate])
    func whiteboardRequestReachesTheWhiteboardPresenter(place: PresentationRequest.Place) async {
        let calls = Calls()
        let request = PresentationRequest(place: place, question: "sketch the login flow",
                                          spokenGist: "Login, then the token check.")
        let disposition = await sink(calls).process(PresentationRequestFrame(request), push: noPush)

        #expect(disposition == .consumed)
        #expect(await calls.whiteboard == [request])
        #expect(await calls.island.isEmpty)
    }

    @Test("a request with no presenter set is dropped, not passed on")
    func unsetPresenterDropsTheRequest() async {
        let calls = Calls()
        let sink = sink(calls, island: false, whiteboard: false)
        let island = await sink.process(PresentationRequestFrame(PresentationRequest(
            place: .island, question: "q", spokenGist: "g")), push: noPush)
        let board = await sink.process(PresentationRequestFrame(PresentationRequest(
            place: .whiteboardNamed, question: "q", spokenGist: "g")), push: noPush)

        #expect(island == .consumed)
        #expect(board == .consumed)
        #expect(await calls.island.isEmpty)
        #expect(await calls.whiteboard.isEmpty)
    }
}
