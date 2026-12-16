import Foundation
import Synchronization
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Compose
@testable import Stage
@testable import Work
@testable import CanvasAssembly
@testable import TestSupport

// VOI-232 (Task 16b): AppModel's `islandAction` order, its loop narration
// (speaker button, scrub, speech cut, document change), its Evidence opening
// and its guess journaling moved to `IslandActionRouter` (CanvasAssembly),
// `LoopNarrator`, `EvidenceOpener` and `IslandGuessRecorder` (Stage). These
// pin what the app did before the move.

@MainActor
private final class FakeNarrationVoice: LoopNarrationVoice {
    var calls: [String] = []
    var lines: [String] = []
    func announceIslandFrames(_ captions: [String], owner: String, onFrame: @escaping @Sendable (Int) -> Void,
                              onFinished: @escaping @Sendable () -> Void) async {
        calls.append("frames:\(owner):\(captions.joined(separator: "|"))")
    }
    func speakIslandLine(_ spoken: String) async {
        calls.append("line")
        lines.append(spoken)
    }
    func cancelAnnouncements(owner: String) async { calls.append("cancel:\(owner)") }
    func waitForSpeechPause(owner: String) async {}
}

@MainActor
private final class FakeEvidenceHost: EvidenceOpenerHost {
    var codeOpenTarget = CodeOpenTarget.macApp
    var opened: [URL] = []
    func openExternally(_ url: URL) { opened.append(url) }
    func px0URL(for path: String, lines: ClosedRange<Int>?, cwd: String, boardID: UUID) async -> URL? { nil }
    func openInSidePanel(boardID: UUID, path: String, lines: ClosedRange<Int>?) async -> Bool { false }
}

@MainActor
private final class SilentConsentVoice: ConsentVoice {
    var permissions: PermissionBroker?
    var consents: ConsentCoordinator?
    var runForPermissionToken: ((String) -> WorkRun?)?
    func silencePermissionQuestion(_ requestID: String) {}
    func speakPermissionQuestion(_ text: String, owner: String?) async {}
    func speakNotice(_ text: String, urgency: Urgency, lane: TurnLane,
                     scope: ConversationScope?, owner: String?) async {}
    func armConsentQuestion(_ consent: ConsentCoordinator.Consent, typedScope: ConversationScope?) async -> Bool {
        false
    }
    func withdrawConsentQuestion(_ id: String) {}
    func announceAgentQuestion(_ question: AgentQuestion, boardID: UUID) {}
}

private final class MemorySignalStore: SignalEventStore {
    private let rows = Mutex<[JournalEvent]>([])
    var count: Int { rows.withLock { $0.count } }
    @discardableResult
    func append(_ event: JournalEvent) throws -> JournalEvent {
        rows.withLock { $0.append(event) }
        return event
    }
    func events(boardID: UUID) throws -> [JournalEvent] { rows.withLock { $0.filter { $0.boardID == boardID } } }
    func signals(anchorKind: String, repoPath: String, limit: Int) throws -> [JournalEvent] { [] }
}

private func loopPress(_ statementID: String, captions: [String]) -> IslandAction {
    let json = try! JSONSerialization.data(withJSONObject: ["statementId": statementID, "captions": captions])
    return IslandAction(actionType: IslandAction.speakLineType, paramsJSON: String(decoding: json, as: UTF8.self),
                        message: "")
}

private func scrub(_ statementID: String) -> IslandAction {
    IslandAction(actionType: IslandAction.holdLoopType, paramsJSON: #"{"statementId":"\#(statementID)"}"#, message: "")
}

@MainActor
private struct Board {
    let boardID = UUID()
    let registry = CanvasCoordinatorRegistry()
    let coordinator: BoardCanvasCoordinator

    init() {
        coordinator = BoardCanvasCoordinator(
            boardID: boardID, sessionID: "sess-1", events: [],
            appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in })
        registry.register(coordinator, for: boardID)
    }

    func mint(_ id: String, text: String, spoken: String = "") {
        var document = IslandDocument(text: text, status: .complete, source: .authored(jobID: UUID(), model: "m"))
        document.spoken = spoken
        _ = coordinator.mintIsland(id: id, type: "openui", title: id, document: document, parentIslandID: nil)
    }
}

@MainActor
@Suite("IslandActionRouter, LoopNarrator, EvidenceOpener, IslandGuessRecorder")
struct IslandActionRouterTests {

    // MARK: - LoopNarrator

    @Test("a loop's speaker button narrates its captions, and a scrub on that loop holds it")
    func speakerThenScrub() async {
        let board = Board()
        let voice = FakeNarrationVoice()
        let narrator = LoopNarrator(registry: board.registry)
        narrator.voice = voice

        #expect(narrator.islandAction(boardID: board.boardID, islandID: "i-1",
                                      action: loopPress("loop", captions: ["one", "two"])))
        #expect(await waitUntil(3) { @MainActor in narrator.narratingLoop != nil })
        #expect(narrator.narratingLoop?.islandID == "i-1")
        #expect(voice.calls == ["frames:i-1:one|two"])

        // A scrub on another loop is handled and leaves this one playing.
        #expect(narrator.islandAction(boardID: board.boardID, islandID: "i-2", action: scrub("loop")))
        #expect(narrator.narratingLoop != nil)

        #expect(narrator.islandAction(boardID: board.boardID, islandID: "i-1", action: scrub("loop")))
        #expect(await waitUntil(3) { @MainActor in narrator.narratingLoop == nil })
        #expect(voice.calls == ["frames:i-1:one|two", "cancel:i-1"])
    }

    @Test("an island's speaker button with no captions says its held line; other actions are not the narrator's")
    func speakerWithoutCaptions() async {
        let board = Board()
        board.mint("i-1", text: "root = Card([])", spoken: "It loads the model first.")
        let voice = FakeNarrationVoice()
        let narrator = LoopNarrator(registry: board.registry)
        narrator.voice = voice

        #expect(narrator.islandAction(
            boardID: board.boardID, islandID: "i-1",
            action: IslandAction(actionType: IslandAction.speakLineType, paramsJSON: "{}", message: "")))
        #expect(await waitUntil(3) { @MainActor in voice.lines == ["It loads the model first."] })
        #expect(!narrator.islandAction(boardID: board.boardID, islandID: "i-1",
                                       action: IslandAction(actionType: "why", paramsJSON: "{}", message: "")))
    }

    @Test("a barge-in holds the narrating loop and is remembered for the walk cursor")
    func speechCutHolds() async {
        let board = Board()
        let voice = FakeNarrationVoice()
        let narrator = LoopNarrator(registry: board.registry)
        narrator.voice = voice
        _ = narrator.islandAction(boardID: board.boardID, islandID: "i-1",
                                  action: loopPress("loop", captions: ["one"]))
        #expect(await waitUntil(3) { @MainActor in narrator.narratingLoop != nil })

        narrator.speechCut(.bargeIn)

        #expect(narrator.lastBargeInAt != nil)
        #expect(await waitUntil(3) { @MainActor in narrator.narratingLoop == nil })
        #expect(voice.calls.last == "cancel:i-1")
    }

    @Test("an amended document holds the loop narrating it")
    func documentChangeHolds() async {
        let board = Board()
        board.mint("i-1", text: "first = Card([])")
        let voice = FakeNarrationVoice()
        let narrator = LoopNarrator(registry: board.registry)
        narrator.voice = voice
        _ = narrator.islandAction(boardID: board.boardID, islandID: "i-1",
                                  action: loopPress("loop", captions: ["one"]))
        #expect(await waitUntil(3) { @MainActor in narrator.narratingLoop != nil })

        narrator.narratedDocumentDidChange(boardID: board.boardID)
        #expect(narrator.narratingLoop != nil, "the same document does not hold it")

        _ = board.coordinator.removeIsland(islandID: "i-1")
        narrator.narratedDocumentDidChange(boardID: board.boardID)
        #expect(await waitUntil(3) { @MainActor in narrator.narratingLoop == nil })
    }

    // MARK: - EvidenceOpener

    @Test("an Evidence file opens with the Mac's opener when citations are not put on the board")
    func evidenceFileOpensExternally() throws {
        let board = Board()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("evidence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("main.swift")
        try "print(1)".write(to: file, atomically: true, encoding: .utf8)
        let host = FakeEvidenceHost()
        let opener = EvidenceOpener(registry: board.registry)
        opener.host = host

        let handled = opener.islandAction(
            boardID: board.boardID,
            action: IslandAction(actionType: EvidenceLink.actionType, paramsJSON: #"{"path":"main.swift:3"}"#, message: ""),
            cwd: dir.path)

        #expect(handled)
        #expect(host.opened.map { $0.resolvingSymlinksInPath().path } == [file.resolvingSymlinksInPath().path])
        #expect(!opener.islandAction(boardID: board.boardID,
                                     action: IslandAction(actionType: "why", paramsJSON: "{}", message: ""),
                                     cwd: dir.path))
    }

    @Test("an Evidence web page on a board with no canvas opens with the Mac's opener")
    func evidenceWebWithoutCanvas() {
        let host = FakeEvidenceHost()
        let opener = EvidenceOpener(registry: CanvasCoordinatorRegistry())
        opener.host = host

        _ = opener.islandAction(
            boardID: UUID(),
            action: IslandAction(actionType: EvidenceLink.actionType,
                                 paramsJSON: #"{"path":"https://example.com/notes"}"#, message: ""),
            cwd: "/repo")

        #expect(host.opened == [URL(string: "https://example.com/notes")!])
    }

    // MARK: - IslandGuessRecorder

    @Test("a guess on a Reveal is journaled with the Reveal's question; an unreadable one is not")
    func guessJournaled() throws {
        let board = Board()
        board.mint("i-1", text: #"ask = Reveal("How many test positive?", cs, "1 in 6", "Because.", [g])"#)
        let store = MemorySignalStore()
        let recorder = IslandGuessRecorder(registry: board.registry, signals: SignalLedger(store: store))

        recorder.recordGuess(boardID: board.boardID, islandID: "i-1",
                             action: IslandAction(actionType: IslandAction.guessType, paramsJSON: "nope", message: ""))
        #expect(store.count == 0)

        recorder.recordGuess(
            boardID: board.boardID, islandID: "i-1",
            action: IslandAction(actionType: IslandAction.guessType,
                                 paramsJSON: #"{"statementId":"ask","choice":"1 in 2","correct":false}"#, message: ""))
        let prior = try SignalLedger(store: store).latestGuess(boardID: board.boardID)
        #expect(prior?.question == "How many test positive?")
        #expect(prior?.choice == "1 in 2")
    }

    // MARK: - IslandActionRouter

    @Test("the router sends an Evidence click to the opener and a speaker press to the narrator, never to a turn")
    func routerOrder() async throws {
        let board = Board()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manager = SessionManager(boardStore: BoardStore(directory: dir),
                                     lookups: LookupCoordinator(runner: { _, _, _, _, _, _ in .failure(.cancelled) }))
        let authoring = AuthoringCoordinator(
            registry: board.registry,
            credential: { VoiceCredential(kind: .chatGPTSubscription, token: "") },
            systemPrompt: "SYSTEM", model: { "claude-sonnet-5" }, enabled: { true },
            runner: { _, _, _, _ in .failure(.http(status: 500, body: "")) })
        let islands = WorkingIslandDriver(registry: board.registry)
        let voice = FakeNarrationVoice()
        let narrator = LoopNarrator(registry: board.registry)
        narrator.voice = voice
        let evidenceHost = FakeEvidenceHost()
        let evidence = EvidenceOpener(registry: CanvasCoordinatorRegistry())
        evidence.host = evidenceHost
        let router = IslandActionRouter(
            manager: manager, consents: ConsentWiring(manager: manager, consents: ConsentCoordinator(), voice: SilentConsentVoice()),
            evidence: evidence, narrator: narrator,
            guesses: IslandGuessRecorder(registry: board.registry, signals: nil),
            followUps: FollowUpDriver(registry: board.registry, authoring: authoring, workingIslands: islands))

        router.islandAction(boardID: board.boardID, islandID: "i-1",
                            action: IslandAction(actionType: EvidenceLink.actionType,
                                                 paramsJSON: #"{"path":"https://example.com/a"}"#, message: ""))
        router.islandAction(boardID: board.boardID, islandID: "i-1", action: loopPress("loop", captions: ["one"]))

        #expect(evidenceHost.opened == [URL(string: "https://example.com/a")!])
        #expect(await waitUntil(3) { @MainActor in voice.calls == ["frames:i-1:one"] })
    }
}
