import Foundation
import Synchronization
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Compose
@testable import Stage
@testable import TestSupport

// VOI-232 fix round: the voice-turn presenter's rules moved from
// CanvasAssembly to Compose (`VoiceTurnPresentation`). The board scope is
// passed in; the outcome handler is a fake.

@MainActor
private final class Outcomes: VoiceTurnIslandOutcomes {
    var held: [String: PendingVisual] = [:]
    func holdVisual(_ visual: PendingVisual, islandID: String) { held[islandID] = visual }
    func releaseVisual(islandID: String) { held.removeValue(forKey: islandID) }
}

private final class Requests: Sendable {
    private let box = Mutex<[String]>([])
    var all: [String] { box.withLock { $0 } }
    func append(_ text: String) { box.withLock { $0.append(text) } }
}

private struct NoDrawing: WhiteboardDrawing {
    func draw(_ request: PresentationRequest) async -> UUID? { nil }
}

private struct NoFocus: SketchFocusing {
    func focusSketch(boardID: UUID) async {}
}

@MainActor
private struct Fixture {
    let boardID = UUID()
    let registry = CanvasCoordinatorRegistry()
    let coordinator: BoardCanvasCoordinator
    let authoring: AuthoringCoordinator
    let outcomes = Outcomes()
    let presentation: VoiceTurnPresentation
    /// Every request the author's runner was handed, printed.
    let requests = Requests()

    init() {
        coordinator = BoardCanvasCoordinator(
            boardID: boardID, sessionID: "main-1", events: [],
            appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in })
        registry.register(coordinator, for: boardID)
        let requests = self.requests
        authoring = AuthoringCoordinator(
            registry: registry,
            credential: { VoiceCredential(kind: .chatGPTSubscription, token: "") },
            systemPrompt: "SYSTEM", model: { "claude-sonnet-5" }, enabled: { true },
            runner: { request, _, _, _ in
                requests.append(String(describing: request))
                try? await Task.sleep(for: .seconds(5))
                return .failure(.http(status: 500, body: ""))
            })
        let followUps = FollowUpDriver(registry: registry, authoring: authoring,
                                       workingIslands: WorkingIslandDriver(registry: registry))
        presentation = VoiceTurnPresentation(
            followUps: followUps, authoring: authoring, outcomes: outcomes,
            boardContext: BoardContextProvider(registry: registry), whiteboard: NoDrawing(), sketchFocus: NoFocus())
    }

    var scope: ConversationScope { .board(id: boardID, sessionID: "main-1") }
}

@MainActor
@Suite("VoiceTurnPresentation — where a voice turn's answer lands")
struct VoiceTurnPresentationTests {

    @Test("a withdrawn visual starts no island job")
    func withdrawn() async throws {
        let f = Fixture()
        let scope = f.scope
        let visual = PendingVisual()
        visual.withdraw()
        f.presentation.presentIsland(
            sessionID: "main-1", scope: { scope },
            request: PresentationRequest(place: .island, question: "q", spokenGist: "g", visual: visual), turns: [])
        try await Task.sleep(for: .milliseconds(300))
        #expect(f.authoring.jobs.isEmpty)
    }

    @Test("the island is written from the whole reply, else the gist, and from the turns when the request has none")
    func replyAndConversation() async {
        let f = Fixture()
        let scope = f.scope
        f.presentation.presentIsland(
            sessionID: "main-1", scope: { scope },
            request: PresentationRequest(place: .island, question: "why cold?", spokenGist: "GIST-MARK",
                                         spokenReply: "REPLY-MARK"),
            turns: [ConversationMessage(role: .user, text: "TURN-MARK")])
        #expect(await waitUntil(3) { @MainActor in !f.requests.all.isEmpty })
        let sent = f.requests.all.joined()
        #expect(sent.contains("REPLY-MARK"))
        #expect(!sent.contains("GIST-MARK"))
        #expect(sent.contains("TURN-MARK"))
    }

    @Test("a visual still pending is held until the island shows; one already settled is not")
    func pendingVisual() async {
        let f = Fixture()
        let scope = f.scope
        let settled = PendingVisual()
        settled.resolve(Address(surface: "elsewhere"))
        f.presentation.presentIsland(
            sessionID: "main-1", scope: { scope },
            request: PresentationRequest(place: .island, question: "a", spokenGist: "g", visual: settled), turns: [])
        #expect(await waitUntil(3) { @MainActor in f.authoring.jobs.count == 1 })
        #expect(f.outcomes.held.isEmpty)

        let pending = PendingVisual()
        f.presentation.presentIsland(
            sessionID: "main-1", scope: { scope },
            request: PresentationRequest(place: .island, question: "b", spokenGist: "g", visual: pending), turns: [])
        #expect(await waitUntil(3) { @MainActor in f.authoring.jobs.count == 2 })
        #expect(f.outcomes.held.values.first === pending)
    }

    @Test("nothing drawn: the request goes on a new island on the conversation's board")
    func whiteboardFallback() async {
        var request = PresentationRequest(place: .whiteboardCollaborate, question: "draw the flow",
                                          spokenGist: "Here is the flow.")
        request.placement = .amend(Address(surface: "i-1"))
        let island = VoiceTurnPresentation.islandFallback(for: request)
        #expect(island.placement == .newIsland)
        #expect(island.question == request.question && island.place == request.place)

        let f = Fixture()
        let scope = f.scope
        f.presentation.presentWhiteboard(scope: { scope }, request: request, turns: [])
        #expect(await waitUntil(3) { @MainActor in f.authoring.jobs.count == 1 })
        #expect(f.authoring.jobs.first?.boardID == f.boardID)
    }
}
