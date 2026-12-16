import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import CanvasAssembly
@testable import Compose
@testable import Decide
@testable import Stage
@testable import TestSupport

/// A question while a walk is paused, or just ended with its last frame on screen, is answered by the voice
/// on that frame: the voice is given the frame's parts and marks what it talks about, the island rings those
/// parts, and a paused walk goes on from the same frame after the answer.
@Suite("C4: answer on the same picture, through the voice path")
@MainActor
struct AnswerOnFrameSystemTests {

    // MARK: - Edges

    /// Every message the coordinator sends to an island page, in order.
    @MainActor final class SentLog {
        var sent: [(island: String, message: IslandOutbound)] = []
        func messages(on island: String) -> [IslandOutbound] { sent.filter { $0.island == island }.map(\.message) }
    }

    /// The voice half of the narrator: records captions, plays frames when the test says, and holds
    /// `waitForSpeechPause` until the reply played.
    @MainActor final class FakeLoopVoice: LoopNarrationVoice {
        var announced: [[String]] = []
        private var onFrame: (@Sendable (Int) -> Void)?
        private var onFinished: (@Sendable () -> Void)?
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var replyDone = false

        func announceIslandFrames(_ captions: [String], owner: String, onFrame: @escaping @Sendable (Int) -> Void,
                                  onFinished: @escaping @Sendable () -> Void) async {
            announced.append(captions)
            self.onFrame = onFrame
            self.onFinished = onFinished
        }
        func speakIslandLine(_ spoken: String) async {}
        func cancelAnnouncements(owner: String) async {}
        func walkStopped() async {}
        func waitForSpeechPause(owner: String) async {
            if replyDone { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        /// The caption of frame `index` starts.
        func play(_ index: Int) { onFrame?(index) }
        /// The narration ran out.
        func finish() { onFinished?() }
        /// The reply has played and the person is quiet.
        func replyPlayed() {
            replyDone = true
            let due = waiters
            waiters = []
            due.forEach { $0.resume() }
        }
        /// A new reply holds the floor again.
        func replyStarted() { replyDone = false }
    }

    /// Says every utterance in full at once.
    actor RecordingSpeaker: Speaker {
        private(set) var said: [String] = []
        func say(_ utterance: Utterance, as kind: SpeechKind) async -> Heard {
            said.append(utterance.text)
            return Heard(playbacks: [UtterancePlayback(
                tag: UtteranceTag(id: 0, owner: utterance.owner, text: utterance.text), outcome: .complete)])
        }
    }

    // MARK: - Fixture: a breadth-first search over A–E, six frames

    static let bfs = """
        root = Stack([lp])
        lp = Loop("Breadth-first search", [flow], [f1, f2, f3, f4, f5, f6], 0, "")
        flow = Flow([na, nb, nc, nd, ne], [eab, eac, ebd, ece])
        na = FlowNode("A", "A")
        nb = FlowNode("B", "B")
        nc = FlowNode("C", "C")
        nd = FlowNode("D", "D")
        ne = FlowNode("E", "E")
        eab = FlowEdge("A", "B", "")
        eac = FlowEdge("A", "C", "")
        ebd = FlowEdge("B", "D", "")
        ece = FlowEdge("C", "E", "")
        f1 = Frame("Start at A.", ["A"], [], "queue: A · visited: none")
        f2 = Frame("Visit A, and queue B and C.", ["A", "B", "C"], ["A>B", "A>C"], "queue: B, C · visited: A")
        f3 = Frame("Visit B, and queue D.", ["B", "D"], ["B>D"], "queue: C, D · visited: A, B")
        f4 = Frame("Visit C, and queue E.", ["C", "E"], ["C>E"], "queue: D, E · visited: A, B, C")
        f5 = Frame("Visit D.", ["D"], [], "queue: E · visited: A, B, C, D")
        f6 = Frame("Visit E. The queue is empty.", ["E"], [], "queue: empty · visited: A, B, C, D, E")
        """

    static var captions: [String] {
        LoopIsland.frameCaptionsWithReadouts(ofLoop: "lp", in: bfs) ?? []
    }

    struct Rig {
        let boardID: UUID
        let island: String
        let registry: CanvasCoordinatorRegistry
        let coordinator: BoardCanvasCoordinator
        let narrator: LoopNarrator
        let voice: FakeLoopVoice
        let log: SentLog
        let walks: WalkStore
        let player: WalkPlayer
        let speaker: RecordingSpeaker
        let pipeline: ScriptedPipeline
        let sender: ToolMarkupTests.TextsSender
    }

    /// A board with the BFS island (written with the learn pack, which resumes after an answer), its
    /// narrator, and the voice node over the real board state and staging.
    static func rig(replies: [String], answers: [JevAnswers?]) async -> Rig {
        LearnFirstPassTests.loadPacks()
        let boardID = UUID()
        let island = "bfs\(UUID().uuidString.prefix(6).lowercased())"
        let log = SentLog()
        let coordinator = BoardCanvasCoordinator(
            boardID: boardID, sessionID: "s", events: [], appendEvent: { _ in }, narrationSink: { _ in },
            sendToPage: { id, message in log.sent.append((id, message)) })
        let registry = CanvasCoordinatorRegistry()
        registry.register(coordinator, for: boardID)
        _ = coordinator.mintIsland(id: island, type: "openui", title: "BFS",
                                   document: IslandDocument(text: bfs, source: .authored(jobID: UUID(), model: "m")),
                                   parentIslandID: nil)
        coordinator.host(for: island).handle(inbound: .unknown(type: "ready", raw: Data()))
        coordinator.islandHost.handle(inbound: .unknown(type: "ready", raw: Data()))
        PresentationSkillRegistry.shared.rememberIsland(island, skill: "learn")

        let voice = FakeLoopVoice()
        let narrator = LoopNarrator(registry: registry)
        narrator.voice = voice
        let walks = WalkStore()
        let speaker = RecordingSpeaker()
        let player = WalkPlayer(store: walks, speaker: speaker, charactersPerSecond: nil)
        let staging = AppPlanStaging(
            boardID: boardID, registry: registry, walks: walks, player: player,
            skillTurnStaged: { plan in
                await MainActor.run {
                    // As AppModel wires it.
                    narrator.answerStaged(boardID: boardID, plan: plan) { root in
                        _ = await player.resume(root: root)
                    }
                }
            })
        let sender = ToolMarkupTests.TextsSender(replies.map { ToolMarkupTests.textStream([$0]) })
        let router = DecideWiringTests.JevRouter(answers)
        let scope = ConversationScope.board(id: boardID, sessionID: "s")
        let provider = AppBoardStateProvider(boardID: boardID, registry: registry, walks: walks,
                                             sources: AppBoardSnapshotSources())
        let llm = VoiceTurnNode(
            sender: sender, credential: LLMProcessorTests.credential(),
            context: { TurnProgramWiringTests.turnContext() },
            router: router, conversationScope: scope, dispatchSheetScope: { nil },
            boardState: provider, staging: staging, typed: false, trace: { _ in })
        let cues = CueProcessor(resetCues: RegistryCueFiring.makeReset(registry: registry, boardID: boardID))
        let pipeline = await ScriptedPipeline.make([llm, cues, PassThroughProcessor()],
                                                   names: ["llm", "cue", "tail"])
        return Rig(boardID: boardID, island: island, registry: registry, coordinator: coordinator,
                   narrator: narrator, voice: voice, log: log, walks: walks, player: player, speaker: speaker,
                   pipeline: pipeline, sender: sender)
    }

    /// One spoken turn: its frames at the tail.
    static func turn(_ words: String, _ rig: Rig) async -> [any Frame] {
        let before = await rig.pipeline.frames(at: 2).count
        let ended = await rig.pipeline.types(at: 2).filter { $0 == "LLMResponseEndFrame" }.count
        await rig.pipeline.push(LLMRequestFrame(messages: [ConversationMessage(role: .user, text: words)],
                                                userUtterance: words))
        _ = await Self.poll(8) {
            await rig.pipeline.types(at: 2).filter { $0 == "LLMResponseEndFrame" }.count > ended
        }
        await rig.pipeline.settle()
        let frames = Array(await rig.pipeline.frames(at: 2).dropFirst(before))
        await settleMain()
        for cue in frames.compactMap({ $0 as? CueFrame }) {
            guard case let .show(address) = cue.kind else { continue }
            RegistryCueFiring.fire(address, registry: rig.registry, boardID: rig.boardID, activeBoardID: rig.boardID)
        }
        return frames
    }

    /// `waitUntil` on the main actor: polls `condition` until it holds.
    static func poll(_ seconds: TimeInterval, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// Lets main-actor tasks queued by the code under test run.
    static func settleMain() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(30))
        for _ in 0..<20 { await Task.yield() }
    }

    /// The narrator walks the Loop up to frame `index` (0-based).
    static func walk(_ rig: Rig, to index: Int) async {
        rig.narrator.narrate(boardID: rig.boardID, islandID: rig.island, statementID: "lp", captions: captions)
        _ = await Self.poll(3) { await MainActor.run { !rig.voice.announced.isEmpty } }
        for frame in 0...index { rig.voice.play(frame) }
        _ = await Self.poll(3) { await MainActor.run {
            rig.log.messages(on: rig.island).contains(.setFrame(statementID: "lp", index: index))
        } }
    }

    static func respond(size: Double = 2) -> JevAnswers {
        DecideWiringTests.answers(.respond, size: size)
    }

    static func prompt(_ rig: Rig) -> String {
        rig.sender.requests.last.map(LearnFirstPassTests.sentText) ?? ""
    }

    /// The C4 messages on the island, in order.
    static func frameMessages(_ messages: [IslandOutbound]) -> [IslandOutbound] {
        messages.filter {
            switch $0 {
            case .markFrame, .clearFrameMarks, .setFrame, .setDocument: true
            default: false
            }
        }
    }

    // MARK: - The paused island walk

    @Test("BFS Loop paused at frame 3: the question marks C then D with a label, the reply ends, marks clear, the walk resumes at frame 3")
    func pausedLoopAnswerMarksThenResumes() async throws {
        let reply = "⟨hl:n4⟩C went into the queue before D. ⟨hl:n2|queued after C⟩D waits behind it."
        let rig = await Self.rig(replies: [reply], answers: [Self.respond()])
        await Self.walk(rig, to: 2)
        rig.narrator.speechCut(.bargeIn)
        await Self.settleMain()
        let start = rig.log.messages(on: rig.island).count

        let frames = await Self.turn("why is C visited before D?", rig)
        await Self.settleMain()

        let plan = try #require(DecideWiringTests.plans(frames).last)
        #expect(plan.answersOnFrame?.statement == "lp", "\(plan.traceLine) \(plan.planNotes)")
        #expect(plan.answersOnFrame?.frame == 2)
        #expect(!plan.answersOnIsland, "no amend, no new island: \(plan.traceLine)")
        let prompt = Self.prompt(rig)
        #expect(prompt.contains("paused on frame 3 of 6"), "\(prompt.suffix(1500))")
        #expect(prompt.contains("Caption: Visit B, and queue D."))
        #expect(prompt.contains("Readout: queue: C, D · visited: A, B"))
        #expect(prompt.contains("n4: node \"C\""))
        #expect(prompt.contains("n2: node \"D\" (lit this frame)"))
        #expect(prompt.contains(CueTable.labelRule))
        let spoken = DecideWiringTests.spoken(frames)
        #expect(!spoken.contains("queued after C") && !spoken.contains("⟨"), "markers are not spoken: \(spoken)")

        // The reply has played: the walk goes on from frame 3.
        rig.voice.replyPlayed()
        _ = await Self.poll(3) { await MainActor.run { rig.voice.announced.count >= 2 } }
        rig.voice.play(2)
        await Self.settleMain()

        let after = Self.frameMessages(Array(rig.log.messages(on: rig.island).dropFirst(start)))
        let expected: [IslandOutbound] = [
            .markFrame(FrameMark(statementID: "lp", frame: 2, nodes: ["C"], lifetime: .untilResume, adds: false)),
            .markFrame(FrameMark(statementID: "lp", frame: 2, nodes: ["D"], label: "queued after C",
                                 lifetime: .untilResume, adds: true)),
            .clearFrameMarks(statementID: "lp"),
            .setFrame(statementID: "lp", index: 2),
        ]
        #expect(after == expected, "\(after)")
        let resumed = try #require(rig.voice.announced.last)
        #expect(resumed.prefix(2).allSatisfy { $0.isEmpty }, "frames 1–2 are not said again: \(resumed)")
        #expect(resumed.dropFirst(2) == Self.captions.dropFirst(2), "captions from frame 3 on")
    }

    // MARK: - The walk that just ended

    @Test("a walk that just ended: the question marks its last frame, nothing resumes, the next reply clears the marks")
    func endedLoopAnswerMarksUntilNextReply() async throws {
        let reply = "⟨hl:r1⟩The queue is empty, so the search stops."
        let rig = await Self.rig(replies: [reply, "Sure."], answers: [Self.respond(), Self.respond()])
        _ = rig.coordinator.canvas.show(Address(surface: rig.island))
        await Self.walk(rig, to: 5)
        rig.voice.finish()
        await Self.settleMain()
        let start = rig.log.messages(on: rig.island).count

        let frames = await Self.turn("why does it stop there?", rig)
        await Self.settleMain()
        let plan = try #require(DecideWiringTests.plans(frames).last)
        #expect(plan.answersOnFrame?.ended == true, "\(plan.traceLine) \(plan.planNotes)")
        #expect(Self.prompt(rig).contains("Its last frame, 6 of 6, is on screen."))
        rig.voice.replyPlayed()
        await Self.settleMain()

        _ = await Self.turn("and what about depth-first search?", rig)
        await Self.settleMain()

        let after = Self.frameMessages(Array(rig.log.messages(on: rig.island).dropFirst(start)))
        let expected: [IslandOutbound] = [
            .markFrame(FrameMark(statementID: "lp", frame: 5, readouts: ["queue"], lifetime: .untilNextReply)),
            .clearFrameMarks(statementID: nil),
        ]
        #expect(Array(after.prefix(2)) == expected, "\(after)")
        #expect(!after.contains { if case .setFrame = $0 { true } else { false } }, "nothing resumes: \(after)")
        #expect(rig.voice.announced.count == 1)
    }

    // MARK: - The whiteboard walk

    @Test("a paused whiteboard walk: the answer lights the drawing's elements with a label, then the walk goes on by itself")
    func pausedWhiteboardWalkResumes() async throws {
        let reply = "⟨hl:a⟩A was visited first. ⟨hl:c|found from A⟩C came next."
        let rig = await Self.rig(replies: [reply], answers: [Self.respond()])
        let sketch = rig.coordinator.sketchIslandID
        func node(_ id: String, x: Double) -> CanvasObject {
            CanvasObject(id: id, kind: .node, frame: BoardRect(x: x, y: 0, width: 120, height: 60),
                         label: id.uppercased(), author: .model)
        }
        let edges = [("a", "b"), ("a", "c")].map { from, to in
            CanvasObject(id: "edge:\(from)->\(to)", kind: .edge, frame: .zero, author: .model,
                         edge: .init(from: from, to: to))
        }
        rig.coordinator.applyModelWriteBatch(([node("a", x: 0), node("b", x: 200), node("c", x: 400)] + edges)
            .map { CanvasWrite(op: .create($0), baseRevision: nil, author: .model) })
        let root = Address(surface: sketch)
        let steps = ["a", "b", "c"].map { Address(surface: sketch, part: $0) }
        await rig.player.register(root: root, steps: steps.enumerated().map { index, step in
            WalkStepPlayback(address: step, narration: "Step \(index + 1).", apply: { true })
        })
        await rig.walks.push(Walk(root: root, steps: steps, autoplay: true), for: .localPerson)
        await rig.walks.goto(1, root: root, for: .localPerson, by: .player)
        await rig.walks.pause(atLastFullyPlayed: 0, chunkSteps: [1], root: root, for: .localPerson, by: .player)
        let start = rig.log.messages(on: sketch).count

        let frames = await Self.turn("why does C come after B?", rig)
        await Self.settleMain()
        let plan = try #require(DecideWiringTests.plans(frames).last)
        #expect(plan.answersOnFrame?.surface == .whiteboard, "\(plan.traceLine) \(plan.planNotes)")
        #expect(Self.prompt(rig).contains("paused after step 2 of 3"))
        #expect(await rig.speaker.said.isEmpty, "the walk waits for the reply")

        rig.voice.replyPlayed()
        _ = await Self.poll(3) { await !rig.speaker.said.isEmpty }
        await Self.settleMain()

        let after = rig.log.messages(on: sketch).dropFirst(start).filter {
            switch $0 {
            case .show, .showMany, .clearShow: true
            default: false
            }
        }
        #expect(Array(after) == [
            .show(blockID: "a", emphasis: .highlight, keep: true),
            .show(blockID: "c", emphasis: .highlight, keep: true, label: "found from A"),
            .clearShow,
        ], "\(after)")
        #expect(await rig.speaker.said == ["Step 3."], "the walk goes on from the step after the paused one")
    }

    // MARK: - The marker grammar

    @Test("a labelled marker is never spoken; an over-long label drops its marker")
    func labelledMarkerParses() {
        var parser = CueParser()
        let pieces = parser.feed("C first. ⟨hl:n4|queued from A, distance 1⟩D next.") + parser.finish()
        #expect(pieces.contains(.marker(.show(key: "n4", label: "queued from A, distance 1"))))
        let text = pieces.compactMap { if case let .text(t) = $0 { t } else { nil } }.joined()
        #expect(text == "C first. D next.")

        var long = CueParser()
        let longPieces = long.feed("⟨hl:n4|" + String(repeating: "x", count: 45) + "⟩D next.") + long.finish()
        #expect(!longPieces.contains { if case .marker = $0 { true } else { false } })
        let longText = longPieces.compactMap { if case let .text(t) = $0 { t } else { nil } }.joined()
        #expect(longText == "D next.")
    }
}
