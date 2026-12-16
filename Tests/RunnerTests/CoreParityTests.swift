import Foundation
import Testing
import Base
import RuntimeCore
import AssemblyCore

/// The same input gives the same `CoreCommand` stream on every host. The test runs on the Mac and, symlinked
/// into PortableTests, under wasmtime (`scripts/test-wasm.sh`), against the same file.
@Suite("Core parity: a typed question through CoreAssembler")
@MainActor
struct CoreParityTests {
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/core-parity")

    static let boardID = UUID(uuidString: "6B1F0C2A-3D4E-4F50-8A61-72B3C4D5E6F7")!
    static let question = "What is a heap?"
    static let reply = "A heap is a tree where every parent is smaller than its children, so the smallest item is always on top."

    /// The turn router's answers (Phase 3c) for an ordinary question the voice answers alone: understood, no
    /// work, one fact, no picture.
    nonisolated static let voiceAloneRoute = #"{"turn_kind":{"choice":"respond","confidence":0.9},"needs_work":{"noul":0.0},"#
        + #""request_intelligible":{"noul":1.0},"purpose":{"choice":"get_one_fact","confidence":0.9},"#
        + #""needs_images":{"noul":0.0}}"#
    /// The turn router's answers for a question that wants a picture: an idea to understand, images needed, a
    /// large explanation.
    nonisolated static let islandRoute = #"{"turn_kind":{"choice":"respond","confidence":0.9},"needs_work":{"noul":0.0},"#
        + #""request_intelligible":{"noul":1.0},"purpose":{"choice":"understand_concept","confidence":0.9},"#
        + #""needs_images":{"noul":0.95},"explanation_need":{"score":3.0,"confidence":0.9}}"#

    /// Answers the turn router's fallback call (its system prompt is the router's) with `route`, every other
    /// call with the canned reply, and keeps what it was asked.
    final class CannedModels: ModelCalling, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [ModelCall] = []
        let reply: String
        let route: String
        /// Answers for the router's later calls, in order (the last repeats); empty: every call gets `route`.
        var laterRoutes: [String] = []
        private var routed = 0
        init(reply: String, route: String = CoreParityTests.voiceAloneRoute) {
            self.reply = reply
            self.route = route
        }
        var calls: [ModelCall] { lock.withLock { _calls } }
        /// The calls that were not the router's (nor Phase 7's board namer's).
        var replyCalls: [ModelCall] { calls.filter { !Self.isRouterCall($0) && !Self.isNamerCall($0) } }
        static func isNamerCall(_ call: ModelCall) -> Bool {
            String(decoding: call.request.body ?? Data(), as: UTF8.self).contains("You name conversations")
        }
        var routerCalls: [ModelCall] { calls.filter(Self.isRouterCall) }
        static func isRouterCall(_ call: ModelCall) -> Bool {
            String(decoding: call.request.body ?? Data(), as: UTF8.self).contains("silent turn router")
        }
        func call(_ call: ModelCall) async -> Result<ModelReply, ModelCallFailure> {
            lock.withLock { _calls.append(call) }
            guard Self.isRouterCall(call) else { return .success(ModelReply(text: reply, stopReason: "stop")) }
            let answer: String = lock.withLock {
                routed += 1
                guard routed > 1, !laterRoutes.isEmpty else { return route }
                return laterRoutes[min(routed - 2, laterRoutes.count - 1)]
            }
            return .success(ModelReply(text: answer, stopReason: "stop"))
        }
    }

    /// No network: a text turn on the web v1 wiring makes no raw HTTP call.
    struct NoNetwork: HTTPClient {
        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            Issue.record("unexpected HTTP call to \(request.url)")
            return HTTPResponse(status: 599)
        }
    }

    /// Answers the island author's call with a canned OpenUI document, and the whiteboard's collaboration
    /// model with a canned drawing and its steps, as chat-completions streams.
    final class AuthorHTTP: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [HTTPRequest] = []
        var requests: [HTTPRequest] { lock.withLock { _requests } }
        /// The collaboration model's calls.
        var whiteboardRequests: [HTTPRequest] { requests.filter(Self.isWhiteboard) }
        static let document = "root = Card([h])\nh = CardHeader(\"Heaps\", \"The smallest item is on top\")\nSPOKEN: Here it is."
        /// A follow-up's document (the amendment the click asked for).
        static let followUp = "w = TextContent(\"Each parent is smaller than its children, so the smallest rises to the top.\")\nSPOKEN: Because of the rule."
        static let walk = #"""
        {"ops":[
          {"op":"create_node","id":"n5","label":"5"},
          {"op":"create_node","id":"n2","label":"2"},
          {"op":"create_node","id":"n4","label":"4"},
          {"op":"connect","from":"n5","to":"n2"},
          {"op":"connect","from":"n2","to":"n4"},
          {"op":"create_node","id":"todo","label":"Unsorted","kind":"container"},
          {"op":"create_node","id":"sorted","label":"Sorted","kind":"container"},
          {"op":"add_token","id":"t5","for":"n5","into":"todo"},
          {"op":"add_token","id":"t2","for":"n2","into":"todo"},
          {"op":"add_token","id":"t4","for":"n4","into":"todo"}
        ],
        "steps":[
          {"say":"⟨hl:n2⟩ is the smallest.","ops":[{"op":"restyle","id":"n2","style":"current"}]},
          {"say":"⟨hl:n2⟩ moves into ⟨hl:sorted⟩.","ops":[{"op":"move_token","id":"t2","into":"sorted"},{"op":"restyle","id":"n2","style":"visited"}]},
          {"say":"Then ⟨hl:n4⟩ follows it.","ops":[{"op":"move_token","id":"t4","into":"sorted"},{"op":"restyle","id":"n4","style":"visited"}]}
        ]}
        """#
        static func isWhiteboard(_ request: HTTPRequest) -> Bool {
            String(decoding: request.body ?? Data(), as: UTF8.self).contains("You draw on the Bicycle whiteboard")
        }
        var authorCalls = 0
        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            let text: String = lock.withLock {
                _requests.append(request)
                if Self.isWhiteboard(request) { return Self.walk }
                authorCalls += 1
                return authorCalls == 1 ? Self.document : Self.followUp
            }
            let lines = ModelCallingVoiceStreaming.lines(ModelReply(text: text, stopReason: "stop"),
                                                         wireFormat: .openAIChatCompletions)
            return HTTPResponse(status: 200, headers: ["Content-Type": "text/event-stream"],
                                body: Data(lines.joined(separator: "\n").utf8))
        }
    }

    /// The turn router's answers for a picture the person wants on an island: `named_place` island.
    nonisolated static let islandOnlyRoute = #"{"turn_kind":{"choice":"respond","confidence":0.9},"needs_work":{"noul":0.0},"#
        + #""request_intelligible":{"noul":1.0},"purpose":{"choice":"understand_concept","confidence":0.9},"#
        + #""needs_images":{"noul":0.95},"explanation_need":{"score":3.0,"confidence":0.9},"#
        + #""named_place":{"choice":"island","confidence":0.9}}"#

    /// The turn router's answers for a process to understand: shaped as a process, which Decide draws on the
    /// whiteboard and walks.
    nonisolated static let whiteboardRoute = #"{"turn_kind":{"choice":"respond","confidence":0.9},"needs_work":{"noul":0.0},"#
        + #""request_intelligible":{"noul":1.0},"purpose":{"choice":"understand_concept","confidence":0.9},"#
        + #""needs_images":{"noul":0.95},"answer_shape":{"choice":"process","confidence":0.9}}"#

    static func useTemporarySupport() {
        #if !os(WASI)
        if SupportDirectories.supportOverride == nil {
            SupportDirectories.supportOverride = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("core-parity-\(UUID().uuidString)", isDirectory: true)
        }
        #endif
    }

    static func capabilities(models: CannedModels, http: any HTTPClient = NoNetwork()) -> CapabilitySet {
        #if !os(WASI)
        // `CANVAS_TRACE=1` shows the engine's trace lines on stderr.
        if ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1" { Trace.install(StderrTracer()) }
        #endif
        return CapabilitySet(models: models, http: http, blobs: MemoryBlobStore(), sessions: NoSessions())
    }

    /// The engine's commands until `done` says the last one ends the exchange, or until `seconds` pass. The
    /// wait ticks every millisecond rather than sleeping once: under wasmtime the cooperative executor ran
    /// the turn's main-actor work only when a timer woke it, so a single ten-second sleep held the turn until
    /// it fired.
    static func collect(_ engine: BicycleEngine, seconds: Double = 90,
                        answer: @escaping @MainActor (CoreCommand) async -> Void = { _ in },
                        done: @escaping @MainActor ([CoreCommand]) -> Bool) async -> [CoreCommand] {
        final class Box: @unchecked Sendable { var finished = false }
        let box = Box()
        let collector = Task { @MainActor () -> [CoreCommand] in
            var received: [CoreCommand] = []
            for await command in engine.commands {
                received.append(command)
                await answer(command)
                if done(received) { break }
            }
            box.finished = true
            return received
        }
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !box.finished, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        collector.cancel()
        return await collector.value
    }

    /// The reply is committed and the turn is over.
    static func turnOver(_ received: [CoreCommand]) -> Bool {
        guard case .turnState(.off)? = received.last else { return false }
        return received.contains { if case .caption = $0 { true } else { false } }
    }

    static func jsonLines(_ commands: [CoreCommand]) throws -> String {
        let encoder = CoreProtocol.makeEncoder()
        return try commands.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
            .joined(separator: "\n") + "\n"
    }

    @Test("a typed question on a fresh board: the reply comes from capabilities.models and goes out as the golden commands")
    func typedQuestion() async throws {
        let models = CannedModels(reply: Self.reply)
        let engine = CoreAssembler.make(capabilities: Self.capabilities(models: models))
        await engine.handle(.start(StartConfig()))
        await engine.handle(.userText(text: Self.question, boardID: Self.boardID))
        let received = await Self.collect(engine, done: Self.turnOver)
        await engine.finish()

        // The default turn router asked the voice model once (no System One route), and the voice reply was
        // one model call; both on the Fast Mode wire.
        #expect(models.routerCalls.count == 1)
        #expect(models.replyCalls.count == 1)
        #expect(models.calls.allSatisfy { $0.wireFormat == .openAIChatCompletions })
        let routed = models.routerCalls.first.map { String(decoding: $0.request.body ?? Data(), as: UTF8.self) } ?? ""
        #expect(routed.contains("What is a heap"), "the router's state carries the typed question")
        let body = models.replyCalls.first.map { String(decoding: $0.request.body ?? Data(), as: UTF8.self) } ?? ""
        #expect(body.contains(Self.question), "the request carries the typed question")

        // The conversation was written: the question, then the reply.
        let scope = ConversationScope.board(id: Self.boardID, sessionID: BicycleEngine.sessionID(for: Self.boardID))
        #expect(engine.ledger.rows.map(\.speaker) == [.user, .canvas])
        #expect(engine.ledger.rows.first?.scope == scope)
        // As the silent speaker "played" it: the chunks it heard, joined.
        #expect(engine.ledger.rows.last?.text.trimmingCharacters(in: .whitespaces) == Self.reply)

        let actual = try Self.jsonLines(received)
        let golden = Self.fixtures.appendingPathComponent("typed-question.jsonl")
        #if !os(WASI)
        if ProcessInfo.processInfo.environment["CORE_PARITY_RECORD"] == "1" {
            try FileManager.default.createDirectory(at: Self.fixtures, withIntermediateDirectories: true)
            try actual.write(to: golden, atomically: true, encoding: .utf8)
        }
        #endif
        let expected = try String(contentsOf: golden, encoding: .utf8)
        #expect(actual == expected)
    }

    /// The router's answers for a change request: work, specified, needed.
    nonisolated static let workRoute = #"{"turn_kind":{"choice":"do_work","confidence":0.9},"needs_work":{"noul":0.95},"#
        + #""task_specified":{"noul":0.9},"task_action":{"choice":"new","confidence":0.9},"#
        + #""request_intelligible":{"noul":1.0},"explicit_background_action":{"noul":0.9}}"#

    @Test("web v1 (no agents, no sources): a request for work gets a plain spoken answer, no dispatch, no agent run",
          arguments: ["Fix the login bug in my repo.", "Have an agent rename every test file."])
    func workAnsweredOnTheWeb(_ request: String) async throws {
        let models = CannedModels(reply: Self.reply, route: Self.workRoute)
        let capabilities = Self.capabilities(models: models)
        #expect(capabilities.flags.hasAgents == false && capabilities.flags.hasSources == false)
        let engine = CoreAssembler.make(capabilities: capabilities)
        await engine.handle(.start(StartConfig()))
        await engine.handle(.userText(text: request, boardID: Self.boardID))
        let received = await Self.collect(engine, done: Self.turnOver)
        await engine.finish()
        #expect(Self.turnOver(received), "the turn was answered")
        #expect(models.replyCalls.count == 1, "the voice model answered")
        let body = models.replyCalls.first.map { String(decoding: $0.request.body ?? Data(), as: UTF8.self) } ?? ""
        #expect(body.contains(request))
        #expect(body.contains("No agents run here"), "the voice is told it cannot dispatch")
        #expect(body.contains("never offer to look in them"), "nor look in the person's repositories")
        #expect(engine.ledger.rows.map(\.speaker) == [.user, .canvas])
    }

    @Test("with speakTypedReplies on, the reply is spoken through the host: speak, then the caption once it ended")
    func spokenTypedReply() async throws {
        let models = CannedModels(reply: Self.reply)
        let engine = CoreAssembler.make(capabilities: Self.capabilities(models: models))
        await engine.handle(.start(StartConfig(settings: CoreSettings(["speakTypedReplies": true]))))
        await engine.handle(.userText(text: Self.question, boardID: Self.boardID))
        let received = await Self.collect(engine, answer: { command in
            // The host plays each utterance at once.
            guard case let .speak(id, _, _, _, _) = command else { return }
            await engine.handle(.speechStarted(id: id))
            await engine.handle(.speechEnded(id: id, heard: Heard(playbacks: [])))
        }, done: Self.turnOver)
        await engine.finish()

        let spoken = received.compactMap { command -> String? in
            if case let .speak(_, text, kind, owner, _) = command, kind == "reply", owner == "reply" { return text }
            return nil
        }
        #expect(!spoken.isEmpty, "the reply was spoken")
        #expect(spoken.joined(separator: " ").contains("smallest item"))
        let speakIndex = received.firstIndex { if case .speak = $0 { true } else { false } }
        let captionIndex = received.firstIndex { if case .caption = $0 { true } else { false } }
        #expect(speakIndex != nil && captionIndex != nil && speakIndex! < captionIndex!)
    }

    @Test("a plan's island piece is authored over capabilities.http and goes out as a board mint, then its document")
    func islandPiece() async throws {
        #if !os(WASI)
        // The author writes a log per job under the support directory; keep a run that has no override
        // (PortableTests on the Mac) out of ~.
        if SupportDirectories.supportOverride == nil {
            SupportDirectories.supportOverride = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("core-parity-\(UUID().uuidString)", isDirectory: true)
        }
        #endif
        let http = AuthorHTTP()
        let engine = CoreAssembler.make(capabilities: Self.capabilities(models: CannedModels(reply: Self.reply),
                                                                        http: http))
        let sessionID = engine.openBoard(Self.boardID)
        engine.voiceTurns.presentIsland(
            sessionID: sessionID,
            request: PresentationRequest(place: .island, question: Self.question, spokenGist: Self.reply,
                                         spokenReply: Self.reply, placement: .newIsland),
            turns: [ConversationMessage(role: .user, text: Self.question)])
        let received = await Self.collect(engine) { received in
            guard case let .board(.updateDocument(_, islandID, _, document))? = received.last else { return false }
            return islandID.hasPrefix("answer-") && document.status == .complete
        }
        await engine.finish()

        #expect(http.requests.count >= 1, "the author called over capabilities.http")
        let minted = received.compactMap { command -> String? in
            if case let .board(.mintIsland(boardID, islandID, _, _, _, _, _, _)) = command, boardID == Self.boardID,
               islandID.hasPrefix("answer-") { return islandID }
            return nil
        }
        #expect(minted.count == 1, "one answer island minted")
        let landed = received.contains { command in
            if case let .board(.updateDocument(_, islandID, _, document)) = command, islandID == minted.first {
                return document.text.contains("CardHeader") && document.status == .complete
            }
            return false
        }
        #expect(landed, "the authored document reached the island")
    }

    @Test("a typed question the router says wants a picture: the real turn mints an island and fills it")
    func routedIsland() async throws {
        #if !os(WASI)
        if SupportDirectories.supportOverride == nil {
            SupportDirectories.supportOverride = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("core-parity-\(UUID().uuidString)", isDirectory: true)
        }
        #endif
        let models = CannedModels(reply: Self.reply, route: Self.islandOnlyRoute)
        let http = AuthorHTTP()
        let engine = CoreAssembler.make(capabilities: Self.capabilities(models: models, http: http))
        await engine.handle(.start(StartConfig()))
        await engine.handle(.userText(text: "How does a heap work?", boardID: Self.boardID))
        let received = await Self.collect(engine) { received in
            let filled = received.contains { command in
                if case let .board(.updateDocument(_, islandID, _, document)) = command {
                    return islandID.hasPrefix("answer-") && document.status == .complete
                }
                return false
            }
            return filled && received.contains { if case .turnState(.off) = $0 { true } else { false } }
        }
        await engine.finish()

        #expect(models.routerCalls.count == 1, "the router was asked once")
        #expect(models.replyCalls.count >= 1, "the voice answered")
        #expect(http.requests.count >= 1, "the author wrote over capabilities.http")
        // The board opens (its activity island), then the turn thinks.
        let thinking = received.firstIndex { if case .turnState(.thinking) = $0 { true } else { false } }
        #expect(thinking != nil, "the turn went thinking")
        let minted = received.compactMap { command -> String? in
            if case let .board(.mintIsland(boardID, islandID, _, _, _, _, _, _)) = command, boardID == Self.boardID,
               islandID.hasPrefix("answer-") { return islandID }
            return nil
        }
        #expect(minted.count == 1, "one answer island minted")
        let landed = received.contains { command in
            if case let .board(.updateDocument(_, islandID, _, document)) = command, islandID == minted.first {
                return document.text.contains("CardHeader") && document.status == .complete
            }
            return false
        }
        #expect(landed, "the authored document reached the island")
        #expect(received.contains { if case .caption = $0 { true } else { false } }, "the reply was captioned")
    }

    // MARK: - Phase 4: the board's other inputs

    /// The answer island a routed question mints, filled.
    static func answerIsland(_ received: [CoreCommand]) -> String? {
        received.compactMap { command -> String? in
            if case let .board(.updateDocument(_, islandID, _, document)) = command, islandID.hasPrefix("answer-"),
               document.status == .complete { return islandID }
            return nil
        }.first
    }

    @Test("a click on an island that becomes a turn is a typed turn from that island, and its answer adds to it")
    func islandActionAmends() async throws {
        Self.useTemporarySupport()
        let models = CannedModels(reply: Self.reply, route: Self.islandOnlyRoute)
        models.laterRoutes = [Self.islandOnlyRoute]
        let http = AuthorHTTP()
        let engine = CoreAssembler.make(capabilities: Self.capabilities(models: models, http: http))
        await engine.handle(.start(StartConfig()))
        await engine.handle(.userText(text: "How does a heap work?", boardID: Self.boardID))
        let first = await Self.collect(engine) { received in
            Self.answerIsland(received) != nil && received.contains { if case .turnState(.off) = $0 { true } else { false } }
        }
        let island = try #require(Self.answerIsland(first), "the first turn filled an answer island")

        // A why button on the header block, as the Mac page posts it.
        await engine.handle(.islandAction(islandID: island, action: [
            "actionType": "continue_conversation", "params": "{}", "message": "why:h",
        ]))
        let second = await Self.collect(engine) { received in
            let amended = received.contains { command in
                if case let .board(.updateDocument(_, islandID, _, document)) = command, islandID == island {
                    return document.status == .complete && !document.amendments.isEmpty
                }
                return false
            }
            return amended && received.contains { if case .turnState(.off) = $0 { true } else { false } }
        }
        await engine.finish()

        #expect(models.routerCalls.count == 2, "the click was a turn the router decided")
        let minted = second.compactMap { command -> String? in
            if case let .board(.mintIsland(_, islandID, _, _, _, _, _, _)) = command, islandID.hasPrefix("answer-") {
                return islandID
            }
            return nil
        }
        #expect(minted.isEmpty, "no new answer island: the follow-up adds to the island in view")
        let amended = second.contains { command in
            if case let .board(.updateDocument(_, islandID, _, document)) = command, islandID == island {
                return !document.amendments.isEmpty
            }
            return false
        }
        #expect(amended, "the answer island was amended")
    }

    @Test("the person's gestures are answered with the island's authoritative state")
    func boardGestures() async throws {
        Self.useTemporarySupport()
        let http = AuthorHTTP()
        let engine = CoreAssembler.make(capabilities: Self.capabilities(models: CannedModels(reply: Self.reply),
                                                                        http: http))
        let sessionID = engine.openBoard(Self.boardID)
        engine.voiceTurns.presentIsland(
            sessionID: sessionID,
            request: PresentationRequest(place: .island, question: Self.question, spokenGist: Self.reply,
                                         spokenReply: Self.reply, placement: .newIsland),
            turns: [ConversationMessage(role: .user, text: Self.question)])
        let minted = await Self.collect(engine) { received in Self.answerIsland(received) != nil }
        let island = try #require(Self.answerIsland(minted))
        // The mint carries the frame the core placed the island at.
        let mintFrame = minted.compactMap { command -> CoreRect? in
            if case let .board(.mintIsland(_, islandID, _, _, _, _, _, frame)) = command, islandID == island { return frame }
            return nil
        }.first
        #expect(mintFrame != nil, "mintIsland carries the island's frame")

        await engine.handle(.boardEvent(BoardEventDTO(kind: .minimize, boardID: Self.boardID, islandIDs: [island],
                                                      minimized: true)))
        await engine.handle(.boardEvent(BoardEventDTO(kind: .move, boardID: Self.boardID, islandIDs: [island],
                                                      frame: CoreRect(x: 900, y: 40, width: 520, height: 380))))
        await engine.handle(.boardEvent(BoardEventDTO(kind: .resize, boardID: Self.boardID, islandIDs: [island],
                                                      frame: CoreRect(x: 900, y: 40, width: 100, height: 100))))
        await engine.handle(.boardEvent(BoardEventDTO(kind: .close, boardID: Self.boardID,
                                                      islandIDs: ["island-main"])))
        await engine.handle(.boardEvent(BoardEventDTO(kind: .close, boardID: Self.boardID, islandIDs: [island])))
        let answered = await Self.collect(engine, seconds: 30) { received in
            received.contains { if case .board(.removeIsland) = $0 { true } else { false } }
        }
        await engine.finish()

        let board = answered.compactMap { command -> BoardCommand? in
            if case let .board(board) = command { return board }
            return nil
        }
        #expect(board.contains(.setMinimized(boardID: Self.boardID, islandID: island, minimized: true)),
                "minimize is answered by setMinimized")
        let frames = board.compactMap { command -> CoreRect? in
            if case let .setFrame(_, islandID, frame) = command, islandID == island { return frame }
            return nil
        }
        #expect(frames.first.map { [$0.x, $0.y] } == [900, 40], "a move is answered by setFrame at the new place")
        #expect(frames.last.map { [$0.width, $0.height] } == [240, 160],
                "a resize below the minimum is answered with the clamped frame")
        #expect(board.contains { if case .setFrame(_, "island-main", _) = $0 { true } else { false } },
                "closing the sketch is refused: it is answered with its frame")
        #expect(board.contains(.removeIsland(boardID: Self.boardID, islandID: island)), "close removes the island")
        #expect(engine.surfaces.coordinator(for: Self.boardID)?.document[island] == nil)
    }

    @Test("a process the person asks to see on the whiteboard is drawn and walked: whiteboard commands, the steps' moves with frames")
    func whiteboardWalk() async throws {
        Self.useTemporarySupport()
        let models = CannedModels(reply: "Watch the smallest number move into the sorted box.", route: Self.whiteboardRoute)
        let http = AuthorHTTP()
        let engine = CoreAssembler.make(capabilities: Self.capabilities(models: models, http: http))
        await engine.handle(.start(StartConfig()))
        await engine.handle(.userText(text: "Show me selection sort on the whiteboard", boardID: Self.boardID))
        let received = await Self.collect(engine, seconds: 90, answer: { command in
            // The host plays each walk line at once.
            guard case let .speak(id, _, _, _, _) = command else { return }
            await engine.handle(.speechStarted(id: id))
            await engine.handle(.speechEnded(id: id, heard: Heard(playbacks: [])))
        }) { received in
            let moves = received.filter { command in
                if case let .whiteboard(board) = command { return board.operations.contains { $0.op == DrawOperation.move } }
                return false
            }
            return moves.count >= 2
        }
        // The sketch page says it is ready: what the Mac would have posted into its web view (the rendered
        // scene) flushes as islandMessage.
        await engine.handle(.islandAction(islandID: "island-main", action: ["type": "ready"]))
        let pushed = await Self.collect(engine, seconds: 30) { received in
            received.contains { command in
                if case let .board(.islandMessage(_, "island-main", .object(message))) = command {
                    return message["type"] == "updateScene"
                }
                return false
            }
        }
        await engine.finish()
        let scene = pushed.compactMap { command -> String? in
            if case let .board(.islandMessage(_, "island-main", .object(message))) = command,
               message["type"] == "updateScene", case let .string(elements)? = message["elementsJSON"] {
                return elements
            }
            return nil
        }.last
        #expect(scene?.contains("\"5\"") == true, "the sketch page gets the rendered scene with the drawing")

        let boards = received.compactMap { command -> WhiteboardCommand? in
            if case let .whiteboard(board) = command { return board }
            return nil
        }
        #expect(!http.whiteboardRequests.isEmpty, "the collaboration model drew over capabilities.http")
        let drawing = try #require(boards.first, "the drawing went out as a whiteboard command")
        #expect(drawing.boardID == Self.boardID)
        #expect(drawing.operations.contains { $0.op == DrawOperation.createNode && $0.label == "5" })
        #expect((drawing.frames?.count ?? 0) >= 3, "the drawing carries the frames the layout gave it")
        let moves = boards.filter { $0.operations.contains { $0.op == DrawOperation.move } }
        #expect(moves.count >= 2, "each step that moves an item is a whiteboard batch")
        let moved = try #require(moves.first)
        let id = try #require(moved.operations.first { $0.op == DrawOperation.move }?.id)
        #expect(moved.frames?[id] != nil, "the moved item's new frame travels with its step")
        #expect(moved.frames?[id] != drawing.frames?[id], "the item travelled from its old place to a new one")
        let walkLines = received.compactMap { command -> String? in
            if case let .speak(_, text, _, owner, _) = command, owner == "walk" { return text }
            return nil
        }
        #expect(!walkLines.isEmpty, "the walk narrates through the host")
        #expect(!received.contains { command in
            if case let .board(.mintIsland(_, islandID, _, _, _, _, _, _)) = command { return islandID.hasPrefix("answer-") }
            return false
        }, "no answer island beside the drawing")
    }

    @Test("opening another board stops the walk on the board left: cancelSpeech for its narration, no more steps")
    func walkStopsOnBoardSwitch() async throws {
        Self.useTemporarySupport()
        let models = CannedModels(reply: "Watch the smallest number move into the sorted box.", route: Self.whiteboardRoute)
        let engine = CoreAssembler.make(capabilities: Self.capabilities(models: models, http: AuthorHTTP()))
        await engine.handle(.start(StartConfig()))
        await engine.handle(.userText(text: "Show me selection sort on the whiteboard", boardID: Self.boardID))
        // The host holds the first walk line (never ends it): the walk waits on it.
        let walking = await Self.collect(engine, seconds: 90) { received in
            received.contains { if case let .speak(_, _, _, owner, _) = $0 { owner == "walk" } else { false } }
        }
        try #require(walking.contains { if case let .speak(_, _, _, owner, _) = $0 { owner == "walk" } else { false } })
        await engine.handle(.newBoard)
        let after = await Self.collect(engine, seconds: 2, answer: { command in
            // Anything said now is played out at once, so a walk that went on would show.
            guard case let .speak(id, _, _, _, _) = command else { return }
            await engine.handle(.speechStarted(id: id))
            await engine.handle(.speechEnded(id: id, heard: Heard(playbacks: [])))
        }, done: { _ in false })
        await engine.finish()
        #expect(after.contains(.cancelSpeech(owner: "walk", boardID: Self.boardID)), "the old board's narration is cut")
        let opened = after.firstIndex { if case .boardOpened = $0 { true } else { false } } ?? 0
        let lateSteps = after[opened...].filter { command in
            if case let .whiteboard(board) = command { return board.boardID == Self.boardID }
            if case let .speak(_, _, _, owner, _) = command { return owner == "walk" }
            return false
        }
        #expect(lateSteps.isEmpty, "no step of the old walk after the switch: \(lateSteps.count)")
    }

    /// Bicycle Cloud's System One as the web's `HTTPSystemOne` sees it: answers from `answers`, or a status
    /// that marks the route down.
    final class SystemOneHTTP: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [HTTPRequest] = []
        var requests: [HTTPRequest] { lock.withLock { _requests } }
        let status: Int
        init(status: Int) { self.status = status }
        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            lock.withLock { _requests.append(request) }
            let body = #"{"answers":"# + CoreParityTests.voiceAloneRoute + "}"
            return HTTPResponse(status: status, headers: ["Content-Type": "application/json"],
                                body: Data((status == 200 ? body : "down").utf8))
        }
    }

    @Test("with capabilities.jev the router asks System One first; a refusal falls back to the voice model")
    func systemOneFirst() async throws {
        for status in [200, 503] {
            let models = CannedModels(reply: Self.reply)
            let http = SystemOneHTTP(status: status)
            var capabilities = Self.capabilities(models: models)
            capabilities.jev = HTTPSystemOne(http: http)
            let engine = CoreAssembler.make(capabilities: capabilities)
            await engine.handle(.start(StartConfig()))
            await engine.handle(.userText(text: Self.question, boardID: Self.boardID))
            _ = await Self.collect(engine, done: Self.turnOver)
            await engine.finish()

            let asked = try #require(http.requests.first, "System One was asked (status \(status))")
            #expect(asked.url.absoluteString == FastMode.systemOneURL)
            #expect(asked.method == "POST")
            #expect(asked.value(forHTTPHeaderField: "Authorization") == nil, "the host adds the bearer, not the core")
            let body = try #require(asked.body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
            #expect(body["model"] as? String == "jev-latest")
            #expect(body["questions"] != nil && body["state"] != nil)
            #expect(models.routerCalls.count == (status == 200 ? 0 : 1),
                    "status \(status): the voice-model fallback answers only when System One fails")
            #expect(models.replyCalls.count == 1)
        }
    }
}
