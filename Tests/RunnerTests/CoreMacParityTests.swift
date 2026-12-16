import Foundation
import Testing
import Base
import RuntimeCore
import KnowledgeBase
import Decide
import PerceiveCore
import Compose
import Stage
import Work
import AssemblyCore

// Parity so far compared `CoreAssembler` native against wasm, never against the Mac app's own pipeline.
extension CoreParityTests {
    actor NeverAsked: ConfirmationClassifying {
        func classify(brief: String, reply: String) async throws -> ConfirmationDecision { .cancel }
    }

    struct NoDispatch: VoiceDispatching {
        func dispatch(_ confirmed: ConfirmedBrief) async throws {
            Issue.record("a typed question about an idea dispatched work: \(confirmed.brief)")
        }
    }

    @MainActor
    final class Presented {
        var requests: [PresentationRequest] = []
    }

    /// Decide's decision, without what differs per run (ids, context text).
    struct Decision: Equatable {
        let place: PresentationRequest.Place
        let question: String
        let spokenReply: String
        let placement: String?
        let anchorIslandID: String?

        init(_ request: PresentationRequest) {
            place = request.place
            question = request.question
            spokenReply = request.spokenReply
            placement = request.placement?.traceName
            anchorIslandID = request.anchorIslandID
        }
    }

    /// The answer island as it landed: type, title, document text, status.
    static func landedIsland(_ received: [CoreCommand]) -> (type: String, title: String, text: String)? {
        var type = "", title = "", text: String?
        for command in received {
            switch command {
            case let .board(.mintIsland(_, islandID, mintedType, mintedTitle, _, _, _, _))
                where islandID.hasPrefix("answer-"):
                type = mintedType
                title = mintedTitle
            case let .board(.updateDocument(_, islandID, newTitle, document))
                where islandID.hasPrefix("answer-") && document.status == .complete:
                text = document.text
                if let newTitle { title = newTitle }
            default:
                break
            }
        }
        return text.map { (type, title, $0) }
    }

    static func islandLanded(_ received: [CoreCommand]) -> Bool {
        received.contains { command in
            if case let .board(.updateDocument(_, islandID, _, document)) = command {
                return islandID.hasPrefix("answer-") && document.status == .complete
            }
            return false
        }
    }

    @Test("Mac parity: one typed question through the Mac's typed lane and the engine's gives the same plan and island")
    func macTypedLaneMatchesEngine() async throws {
        Self.useTemporarySupport()
        let question = "How does a heap work?"

        // The engine's lane.
        let engineModels = CannedModels(reply: Self.reply, route: Self.islandOnlyRoute)
        let engine = CoreAssembler.make(capabilities: Self.capabilities(models: engineModels, http: AuthorHTTP()))
        let enginePresented = Presented()
        engine.presentationObserver = { enginePresented.requests.append($0) }
        await engine.handle(.start(StartConfig()))
        await engine.handle(.userText(text: question, boardID: Self.boardID))
        let engineReceived = await Self.collect(engine) { received in
            Self.islandLanded(received) && received.contains { if case .turnState(.off) = $0 { true } else { false } }
        }
        await engine.finish()

        // The Mac's lane.
        let macModels = CannedModels(reply: Self.reply, route: Self.islandOnlyRoute)
        let board = CoreAssembler.make(capabilities: Self.capabilities(models: macModels, http: AuthorHTTP()))
        await board.handle(.start(StartConfig()))
        let boardID = Self.boardID
        let sessionID = board.openBoard(boardID)
        let macPresented = Presented()
        let presentIsland: DispatchSink.Presenter = { request, turns in
            await MainActor.run {
                macPresented.requests.append(request)
                board.voiceTurns.presentIsland(sessionID: sessionID, request: request, turns: turns)
            }
        }
        let presentWhiteboard: DispatchSink.Presenter = { request, turns in
            await MainActor.run {
                macPresented.requests.append(request)
                board.voiceTurns.presentWhiteboard(sessionID: sessionID, request: request, turns: turns)
            }
        }
        let route: @Sendable () -> (credential: VoiceCredential, model: String) = { (FastMode.credential, FastMode.modelID) }
        let flags = board.capabilities.flags
        let typed = TypedTurns()
        let collecting = Task { @MainActor in
            await Self.collect(board) { received in
                Self.islandLanded(received) && received.contains { if case .caption = $0 { true } else { false } }
            }
        }
        _ = try await typed.send(question, scope: .board(id: boardID, sessionID: sessionID), live: nil, source: .typed,
                                 build: { scope, gate in
            let gated = gate(board.ledger)
            let history = ConversationResume.read(ledger: gated, scope: scope).history(ledger: gated, scope: scope)
            let confirmation = ConfirmationGate(classifier: NeverAsked(), policy: .agentDecides, history: history)
            let voiceTurn = TurnChainBuilder.VoiceTurn(
                sender: ModelCallingVoiceStreaming(models: macModels, wireFormat: FastMode.credential.wireFormat),
                credential: FastMode.credential, model: FastMode.modelID,
                // Step 0b: the Mac's own prompt builder (`VoiceContext.assemble` over the fact store, with
                // the board's guide block), as `VoicePipelineFactory` reads it.
                context: {
                    (try? VoiceContext(store: FactStore()).assemble(
                        sessionID: sessionID, boardID: boardID, guide: CoreAssembler.guideBlock(boardID: boardID)))
                        ?? CoreAssembler.voiceContext(boardID: boardID, capabilities: flags)
                },
                router: CoreTurnRouter(classify: CoreTurnRouter.modelClassifier(models: macModels, route: route)),
                boardState: board.staging.boardStateProvider(for: boardID),
                staging: board.staging.planStaging(for: boardID),
                presenter: DispatchSink.directPresenter(island: presentIsland, whiteboard: presentWhiteboard,
                                                        history: history))
            let chain = await TurnChainBuilder.build(
                typed: true, history: history, scope: scope, ledger: gated, voiceTurn: voiceTurn,
                speech: TurnChainBuilder.Speech(
                    queue: VoiceChain.speakerQueue(textOnly: true, shared: nil, player: SilentUtterancePlayer())),
                confirmation: confirmation,
                host: TurnChainBuilder.HostStages(
                    dispatch: DispatchSink(dispatcher: NoDispatch(), history: history,
                                           islandPresenter: presentIsland, whiteboardPresenter: presentWhiteboard)))
            #expect(chain.names.contains("confirmation") && chain.names.contains("dispatch"))
            return TypedTurns.TextSession(pipeline: await Pipeline(processors: chain.processors), history: history,
                                          hasPendingQuestion: { await confirmation.hasPendingQuestion })
        })
        let macReceived = await collecting.value
        await typed.end(waitingForReplyUpTo: 5)
        await board.finish()

        // Decide decided the same: one island piece, the same question, reply and placement.
        #expect(enginePresented.requests.count == 1, "the engine presented one piece")
        #expect(enginePresented.requests.map(Decision.init) == macPresented.requests.map(Decision.init))
        #expect(enginePresented.requests.first?.place == .island)
        // The router was asked once on each lane, and the voice answered.
        #expect(engineModels.routerCalls.count == macModels.routerCalls.count)
        #expect(engineModels.replyCalls.count == macModels.replyCalls.count)
        // Compose wrote the same island.
        let engineIsland = try #require(Self.landedIsland(engineReceived), "the engine's island landed")
        let macIsland = try #require(Self.landedIsland(macReceived), "the Mac lane's island landed")
        #expect(engineIsland.type == macIsland.type)
        #expect(engineIsland.title == macIsland.title)
        #expect(engineIsland.text == macIsland.text)
        // And the same reply was captioned.
        let captions = { (received: [CoreCommand]) in
            received.compactMap { if case let .caption(text) = $0 { text } else { nil } }
        }
        #expect(captions(engineReceived) == captions(macReceived))
    }

    @Test("Mac host: the engine's board commands applied to a Mac board give it the engine's islands")
    func boardCommandsApplyToAMacBoard() async throws {
        Self.useTemporarySupport()
        let models = CannedModels(reply: Self.reply, route: Self.islandOnlyRoute)
        let engine = CoreAssembler.make(capabilities: Self.capabilities(models: models, http: AuthorHTTP()))
        // The Mac's board: a coordinator of its own, as the app's canvas has.
        let mac = BoardCanvasCoordinator(boardID: Self.boardID, sessionID: "mac", events: [], appendEvent: { _ in },
                                         narrationSink: { _ in }, sendToPage: { _, _ in })
        let applier = BoardCommandApplier(board: { $0 == Self.boardID ? mac : nil })
        await engine.handle(.start(StartConfig()))
        await engine.handle(.userText(text: "How does a heap work?", boardID: Self.boardID))
        _ = await Self.collect(engine, answer: { command in
            if case let .board(board) = command { applier.apply(board) }
        }) { received in
            Self.islandLanded(received) && received.contains { if case .turnState(.off) = $0 { true } else { false } }
        }
        let core = try #require(engine.surfaces.coordinator(for: Self.boardID))
        await engine.finish()
        let answer = try #require(core.document.objects.values.first { $0.id.hasPrefix("answer-") })
        let applied = try #require(mac.document[answer.id], "the answer island is on the Mac's board")
        #expect(applied.island?.islandType == answer.island?.islandType)
        #expect(applied.label == answer.label)
        #expect(applied.island?.document?.text == answer.island?.document?.text)
        #expect(applied.island?.document?.status == .complete)
        #expect(applied.frame.origin == answer.frame.origin)
    }
}
