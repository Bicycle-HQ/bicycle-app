import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Compose
@testable import Stage

// VOI-241, hand run v12: late rewrites, invented follow-ups and near-copy
// islands. Fake runners only; no live provider call.

@MainActor
private final class Sent {
    private(set) var documents: [(id: String, text: String, streaming: Bool)] = []
    /// Journal rows, printed: one journaled island write is one row.
    private(set) var journaled: [String] = []
    func journal(_ event: JournalEvent) { journaled.append(String(describing: event)) }
    func append(_ id: String, _ message: IslandOutbound) {
        if case let .setDocument(text, streaming) = message {
            documents.append((id: id, text: text, streaming: streaming))
        }
    }
}

private final class Traces: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
    var collected: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}

@MainActor
private final class Calls {
    private(set) var requests: [AuthoringRunner.Request] = []
    @discardableResult
    func append(_ request: AuthoringRunner.Request) -> Int {
        requests.append(request)
        return requests.count
    }
}

@MainActor
private final class Ticking {
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    func next() -> Date { now = now.addingTimeInterval(1); return now }
}

private final class StillClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

@MainActor
private func board(_ boardID: UUID) -> (BoardCanvasCoordinator, CanvasCoordinatorRegistry, Sent) {
    let sent = Sent()
    let coordinator = BoardCanvasCoordinator(
        boardID: boardID, sessionID: "sess-1", events: [], appendEvent: { sent.journal($0) },
        narrationSink: { _ in }, sendToPage: { id, message in sent.append(id, message) },
        clock: StillClock())
    let registry = CanvasCoordinatorRegistry()
    registry.register(coordinator, for: boardID)
    return (coordinator, registry, sent)
}

private let credential = VoiceCredential(kind: .chatGPTSubscription, token: "")
private let lookup = AuthoringRunner.Request.Source.lookup(brief: "b", detail: "d", facts: "[]", terms: [])
private let claudeRoute = ModelFallbackRoute(
    route: "claudeAccount", credential: VoiceCredential(kind: .claudeOAuth, token: "t"),
    model: ModelCatalog.ID.claudeSonnet5, authorize: nil)

@Suite("IslandRepair")
struct IslandRepairTests {

    // MARK: - Fix in code before any model call

    @Test("an unshown statement is put into root in code and no repair call is made")
    @MainActor
    func unshownFixedInCode() async {
        let boardID = UUID()
        let (coordinator, registry, _) = board(boardID)
        let calls = Calls()
        let traces = Traces()
        let first = "root = Card([h, asked])\nh = CardHeader(\"A\", \"B\")\nstray = Prose(\"unused\")\n"
            + "asked = TextContent(\"q\", \"small-heavy\")"
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "S",
            model: { "saral-fast" }, enabled: { true },
            resolveRepair: { _ in .route(claudeRoute) },
            runner: { request, _, _, _ in
                await MainActor.run { _ = calls.append(request) }
                return .success(.init(text: first, spoken: "x", stopReason: "stop"))
            })
        subject.trace = { traces.append($0) }
        let job = subject.author(boardID: boardID, source: lookup, title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)

        #expect(calls.requests.count == 1, "no model repair for an unshown statement")
        let text = coordinator.document[job!.islandID]?.island?.document?.text ?? ""
        #expect(text.hasPrefix("root = Card([h, stray, asked])"), "\(text)")
        #expect(traces.collected.contains { $0.hasPrefix("authoring unshown fixed in code job=") },
                "\(traces.collected)")
    }

    /// An undefined name still goes to the repair model, and that pass is
    /// never streamed over the island the person is already reading.
    @Test("a repair for an undefined name lands in one update, with nothing streamed over the island")
    @MainActor
    func repairLandsWhole() async {
        let boardID = UUID()
        let (coordinator, registry, sent) = board(boardID)
        let calls = Calls()
        let traces = Traces()
        let ticking = Ticking()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "S",
            model: { "saral-fast" }, enabled: { true },
            resolveRepair: { _ in .route(claudeRoute) },
            runner: { request, _, _, onChunk in
                let pass = await MainActor.run { calls.append(request) }
                let text = pass == 1
                    ? "root = Card([h, ghost])\nh = CardHeader(\"A\", \"B\")"
                    : "root = Card([h2])\nh2 = CardHeader(\"REPAIRED\", \"B\")"
                onChunk(String(text.prefix(20)))
                await Task.yield(); await Task.yield()
                onChunk(String(text.dropFirst(20)))
                await Task.yield(); await Task.yield()
                return .success(.init(text: text, spoken: "x", stopReason: "stop"))
            },
            // Every chunk is a full push interval after the last, so any
            // chunk the coordinator lets through reaches the page at once.
            clock: { ticking.next() })
        subject.trace = { traces.append($0) }
        let job = subject.author(boardID: boardID, source: lookup, title: "T", parentIslandID: nil, anchor: nil)
        coordinator.host(for: job!.islandID).handle(inbound: .unknown(type: "ready", raw: Data()))
        await subject.wait(for: job!.id)

        #expect(calls.requests.map(\.model) == ["saral-fast", ModelCatalog.ID.claudeSonnet5])
        #expect(sent.documents.contains { $0.id == job!.islandID && $0.text.contains("root = Card([h") },
                "the first pass streamed onto the island")
        let streamedRepair = sent.documents.filter {
            $0.id == job!.islandID && $0.text.contains("REPAIRED") && $0.streaming
        }
        #expect(streamedRepair.isEmpty, "nothing of the repair streams: \(streamedRepair.map(\.text))")
        #expect(sent.journaled.filter { $0.contains("REPAIRED") }.count == 1, "one journaled update")
        #expect(coordinator.document[job!.islandID]?.island?.document?.text.contains("REPAIRED") == true)
    }

    @Test("repair Off makes no second call, even for an undefined name")
    @MainActor
    func repairOff() async {
        let boardID = UUID()
        let (coordinator, registry, _) = board(boardID)
        let calls = Calls()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "S",
            model: { "saral-fast" }, enabled: { true },
            resolveRepair: { _ in .off },
            runner: { request, _, _, _ in
                await MainActor.run { _ = calls.append(request) }
                return .success(.init(text: "root = Card([h, ghost])\nh = CardHeader(\"A\", \"B\")",
                                      spoken: "x", stopReason: "stop"))
            })
        let job = subject.author(boardID: boardID, source: lookup, title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)
        #expect(calls.requests.count == 1)
        withExtendedLifetime(coordinator) {}
    }

    // MARK: - The setting picks the route

    @Test("the Island repair setting picks the route, and the default follows the board's harness")
    func settingPicksTheRoute() {
        func plan(_ mode: IslandRepairMode, _ harness: HarnessID, claude: Bool = true, chatGPT: Bool = true)
            -> IslandRepairPlan {
            IslandRepairPlan.resolve(
                IslandRepairSetting(mode: mode, claudeModel: ModelCatalog.ID.claudeOpus5,
                                    chatGPTModel: ModelCatalog.ID.gpt54Mini),
                harness: harness, claudeConnected: claude, chatGPTConnected: chatGPT)
        }
        #expect(plan(.off, .claude) == .off)
        #expect(plan(.authorModel, .claude) == .authorModel)
        #expect(plan(.claude, .codex) == .claude(model: ModelCatalog.ID.claudeOpus5))
        #expect(plan(.chatGPT, .claude) == .chatGPT(model: ModelCatalog.ID.gpt54Mini))
        #expect(plan(.claude, .claude, claude: false) == .authorModel, "no account, the author's model")
        // Default: the board's harness decides.
        #expect(plan(.boardHarness, .claude) == .claude(model: ModelCatalog.Role.islandRepairClaude))
        #expect(plan(.boardHarness, .codex) == .chatGPT(model: ModelCatalog.Role.islandRepairChatGPT))
        #expect(plan(.boardHarness, .opencode) == .claude(model: ModelCatalog.Role.islandRepairClaude))
        #expect(plan(.boardHarness, .pi, claude: false) == .chatGPT(model: ModelCatalog.Role.islandRepairChatGPT))
        #expect(plan(.boardHarness, .pi, claude: false, chatGPT: false) == .authorModel)
        #expect(plan(.boardHarness, .codex, chatGPT: false) == .authorModel)

        // Stored rows: absent is the default, and a round trip keeps the choice.
        #expect(IslandRepairSetting(rows: [:]).mode == .boardHarness)
        let stored = IslandRepairSetting(mode: .chatGPT, claudeModel: ModelCatalog.ID.claudeHaiku45,
                                         chatGPTModel: ModelCatalog.ID.gpt56Terra)
        #expect(IslandRepairSetting(rows: stored.rows) == stored)
    }

    // MARK: - Follow-ups come from their own call

    @Test("a FollowUpBlock the author writes is stripped before the island lands")
    @MainActor
    func authorFollowUpsStripped() async {
        let boardID = UUID()
        let (coordinator, registry, _) = board(boardID)
        let text = "root = Card([h, followUps])\nh = CardHeader(\"A\", \"B\")\n"
            + "followUps = FollowUpBlock([fu1])\nfu1 = FollowUpItem(\"Show me just the score math\")"
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "S",
            model: { "saral-fast" }, enabled: { true },
            runner: { _, _, _, _ in .success(.init(text: text, spoken: "x", stopReason: "stop")) })
        let job = subject.author(boardID: boardID, source: lookup, title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)
        #expect(coordinator.document[job!.islandID]?.island?.document?.text
                == "root = Card([h])\nh = CardHeader(\"A\", \"B\")")
    }

    @Test("the follow-up call's questions are added as one FollowUpBlock in one update")
    @MainActor
    func followUpsAppended() async throws {
        let boardID = UUID()
        let (coordinator, registry, sent) = board(boardID)
        let asked = Calls()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "S",
            model: { "saral-fast" }, enabled: { true },
            resolveRepair: { _ in .route(claudeRoute) },
            runner: { _, _, _, _ in
                .success(.init(text: "root = Card([h])\nh = CardHeader(\"A\", \"B\")", spoken: "x", stopReason: "stop"))
            },
            followUpRunner: { request, _, _, _ in
                await MainActor.run { _ = asked.append(request) }
                return .success(.init(
                    text: #"{"questions": ["Walk me through the score math", "Why does the gate wait 8 s?"]}"#,
                    spoken: "", stopReason: "stop"))
            })
        let job = subject.author(boardID: boardID,
                                 source: .lookup(brief: "how does the gate decide?", detail: "d", facts: "[]",
                                                 terms: [], followUps: ["What does the agent hint?"]),
                                 title: "T", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)
        await subject.waitForFollowUps(jobID: job!.id)

        let request = try #require(asked.requests.first)
        #expect(request.model == ModelCatalog.ID.claudeSonnet5, "same model setting as repair")
        let prompt = AuthoringRunner.userPrompt(for: request)
        #expect(prompt.contains("how does the gate decide?"))
        #expect(prompt.contains("root = Card([h])"))
        #expect(prompt.contains("What does the agent hint?"), "agent follow-ups go as hints")
        #expect(request.systemPrompt.contains("List up to 3 deep-dive questions"))

        let text = coordinator.document[job!.islandID]?.island?.document?.text ?? ""
        #expect(text.hasPrefix("root = Card([h, followUps])"), "\(text)")
        #expect(text.contains(#"FollowUpItem("Walk me through the score math")"#))
        #expect(text.contains(#"FollowUpItem("Why does the gate wait 8 s?")"#))
        #expect(sent.journaled.filter { $0.contains("FollowUpBlock") }.count == 1, "one update")
    }

    @Test("a follow-up call that returns none adds no block, and Off makes no call")
    @MainActor
    func noFollowUps() async {
        for route in [AuthoringCoordinator.RepairRoute.authorModel, .off] {
            let boardID = UUID()
            let (coordinator, registry, _) = board(boardID)
            let asked = Calls()
            let subject = AuthoringCoordinator(
                registry: registry, credential: { credential }, systemPrompt: "S",
                model: { "saral-fast" }, enabled: { true },
                resolveRepair: { _ in route },
                runner: { _, _, _, _ in
                    .success(.init(text: "root = Card([h])\nh = CardHeader(\"A\", \"B\")", spoken: "x",
                                   stopReason: "stop"))
                },
                followUpRunner: { request, _, _, _ in
                    await MainActor.run { _ = asked.append(request) }
                    return .success(.init(text: #"{"questions": []}"#, spoken: "", stopReason: "stop"))
                })
            let job = subject.author(boardID: boardID, source: lookup, title: "T", parentIslandID: nil, anchor: nil)
            await subject.wait(for: job!.id)
            await subject.waitForFollowUps(jobID: job!.id)
            #expect(!(coordinator.document[job!.islandID]?.island?.document?.text ?? "").contains("FollowUp"))
            if case .off = route {
                #expect(asked.requests.isEmpty, "Off asks for no follow-ups")
            } else {
                #expect(asked.requests.first?.model == "saral-fast", "the author's model")
            }
        }
    }

    // MARK: - The prompt

    @Test("the author is told to write no follow-ups, and the OpenUI examples no longer teach them")
    func promptTeachesNoFollowUps() {
        let openUI = """
            Example 1 — Table with follow-ups:

            root = Card([title, tbl, followUps])
            title = TextContent("Top Languages", "large-heavy")
            followUps = FollowUpBlock([fu1, fu2])
            fu1 = FollowUpItem("Tell me more about Python")
            fu2 = FollowUpItem("Show me a JavaScript comparison")
            - Use FollowUpBlock at the END of a Card to suggest what the user can do or ask next.
            """
        let prompt = AuthoringRunner.systemPrompt(openUIPrompt: openUI)
        #expect(!prompt.contains("Tell me more about Python"))
        #expect(!prompt.contains("Use FollowUpBlock at the END"))
        #expect(prompt.contains("root = Card([title, tbl])"))
        #expect(!AuthoringRunner.houseRules.contains("Write one `FollowUpItem("))
        #expect(AuthoringRunner.houseRules.contains("Write no `FollowUpBlock` and no `FollowUpItem`"))
        // The agent's follow-ups no longer reach the author.
        let user = AuthoringRunner.userPrompt(for: .init(
            jobID: "j", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: [],
                                        followUps: ["What else calls it?"]),
            systemPrompt: "S", model: "m"))
        #expect(!user.contains("What else calls it?"))
    }

    @Test("a voice turn's outline loses the voice's closing question")
    func outlineLosesClosingQuestion() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j",
            source: .voiceTurn(question: "how does smart turn work?",
                               outline: "Smart turn scores each pause. Above 0.5 it ends the turn. "
                                   + "Want me to go deeper into the score math?",
                               context: VoiceTurnContext(conversation: [], blocks: "")),
            systemPrompt: "S", model: "m"))
        #expect(prompt.contains("Above 0.5 it ends the turn."))
        #expect(!prompt.contains("Want me to go deeper"))
        #expect(AuthoringRunner.droppingClosingQuestion("Is it fast?") == "Is it fast?",
                "a reply that is only a question is kept")
    }

    // MARK: - No near-copy islands

    @Test("a follow-up click that repeats the parent is not minted")
    @MainActor
    func nearCopyNotMinted() async {
        let boardID = UUID()
        let (coordinator, registry, _) = board(boardID)
        let parent = "root = Card([h, a, b, c, d])\nh = CardHeader(\"A\", \"B\")\na = Prose(\"one\")\n"
            + "b = Prose(\"two\")\nc = Prose(\"three\")\nd = Prose(\"four\")"
        let traces = Traces()
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "S",
            model: { "saral-fast" }, enabled: { true },
            runner: { _, _, _, _ in
                .success(.init(text: parent + "\ne = Prose(\"five\")", spoken: "x", stopReason: "stop"))
            })
        subject.trace = { traces.append($0) }
        let before = Set(coordinator.document.objects.keys)
        let job = subject.author(boardID: boardID,
                                 source: .followUp(question: "more?", parentDocument: parent, anchorText: nil),
                                 title: "more?", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)
        #expect(Set(coordinator.document.objects.keys) == before, "the board is as it was")
        #expect(traces.collected.contains { $0.hasPrefix("authoring near copy not minted") }, "\(traces.collected)")
    }

    // MARK: - VOI-245: a withdrawn voice-turn island

    @Test("a voice-turn island withdrawn while its author runs: the job stops and the island comes off")
    @MainActor
    func withdrawnWhileAuthoring() async {
        let boardID = UUID()
        let (coordinator, registry, _) = board(boardID)
        let subject = AuthoringCoordinator(
            registry: registry, credential: { credential }, systemPrompt: "S",
            model: { "saral-fast" }, enabled: { true },
            runner: { _, _, _, _ in
                try? await Task.sleep(for: .seconds(30))
                return .success(.init(text: "root = Card([h])\nh = CardHeader(\"A\", \"B\")", spoken: "x",
                                      stopReason: "stop"))
            })
        let before = Set(coordinator.document.objects.keys)
        let job = subject.author(boardID: boardID,
                                 source: .voiceTurn(question: "overview?", outline: "o",
                                                    context: VoiceTurnContext(conversation: [], blocks: "")),
                                 title: "overview?", parentIslandID: nil, anchor: nil)
        #expect(coordinator.document.objects[job!.islandID] != nil, "minted at start")
        #expect(subject.withdraw(jobID: job!.id))
        await subject.wait(for: job!.id)
        #expect(Set(coordinator.document.objects.keys) == before, "the board is as it was")
        #expect(subject.jobs.first { $0.id == job!.id }?.state == .failed("withdrawn"))
        #expect(!subject.withdraw(jobID: job!.id), "once only")
    }
}
