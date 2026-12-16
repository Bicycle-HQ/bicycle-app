import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Decide

/// "One Jev schema": Bicycle Jev, the person's own endpoint and the voice-model fallback are all asked the
/// questions `JevAnswers` defines, and every answer is read through `JevAnswers`, which `Decide.plan` reads.
@Suite("One Jev schema")
struct JevOneSchemaTests {

    static let offer = VoicePendingOffer(offer: "Shall I send an agent to look?", brief: "look at the cache code")

    static func input(_ utterance: String = "what does the cache do", offer: VoicePendingOffer? = nil,
                      running: String? = nil, reply: String? = nil, afterRecall: Bool = false,
                      asksBoardMemory: Bool = false) -> VoiceTurnRoutingInput {
        VoiceTurnRoutingInput(utterance: utterance, messages: [], availableContext: "",
                              runningBackgroundTasks: running, pendingOffer: offer, reply: reply,
                              afterRecall: afterRecall, asksBoardMemory: asksBoardMemory)
    }

    static func keys(_ questions: [String: Any]) -> Set<String> { Set(questions.keys) }

    // MARK: - Every moment asks the JevAnswers question set

    @Test("the turn call asks JevAnswers' final set, with accepts_pending_offer only while an offer is held")
    func turnCallAsksTheOneSet() {
        let plain = Self.keys(VoiceTurnAnswers.questions(.final, for: Self.input()))
        #expect(plain == Self.keys(JevAnswers.questions(for: VoiceTurnAnswers.questionContext(for: Self.input()))))
        #expect(plain.contains("turn_kind"))
        #expect(plain.contains("needs_work"))
        #expect(plain.contains("request_intelligible"))
        #expect(!plain.contains("accepts_pending_offer"))
        let offered = Self.keys(VoiceTurnAnswers.questions(.final, for: Self.input(offer: Self.offer)))
        #expect(offered.subtracting(plain).contains("accepts_pending_offer"))
        for legacy in ["turn_type", "should_respond", "background_session_required", "continues_running_task",
                       "stops_running_task"] {
            #expect(!plain.contains(legacy), "\(legacy) is a legacy key")
            #expect(!offered.contains(legacy), "\(legacy) is a legacy key")
        }
    }

    @Test("the pass after a recall asks explicit work and coverage in the post-recall wording")
    func recallPassQuestions() throws {
        let plain = VoiceTurnAnswers.questions(.final, for: Self.input())
        let recall = VoiceTurnAnswers.questions(.final, for: Self.input(afterRecall: true))
        #expect(plain["explicit_background_action"] == nil)
        #expect(recall["explicit_background_action"] != nil)
        let wording = { (q: [String: Any]) in (q["context_coverage"] as? [String: Any])?["instructions"] as? String }
        #expect(try #require(wording(recall)).hasPrefix("After recall"))
        #expect(wording(plain) != wording(recall))
    }

    // Needs_board_memory is in the final set, so the pause call asks it whatever asksBoardMemory says.
    @Test("the pause call drops request_intelligible and always asks needs_board_memory")
    func pauseCallAsksThePauseSet() {
        let pause = Self.keys(VoiceTurnAnswers.questions(.pause, for: Self.input()))
        #expect(!pause.contains("request_intelligible"))
        #expect(pause.contains("needs_board_memory"))
        #expect(pause.contains("turn_kind"))
        let withMemory = Self.keys(VoiceTurnAnswers.questions(.pause, for: Self.input(asksBoardMemory: true)))
        #expect(withMemory == pause)
    }

    @Test("the early call asks needs_board_memory alone, the post call coverage, answer_in_context and needs_work")
    func earlyAndPostCalls() {
        #expect(Self.keys(VoiceTurnAnswers.questions(.early, for: Self.input())) == ["needs_board_memory"])
        #expect(Self.keys(VoiceTurnAnswers.questions(.post, for: Self.input(reply: "It caches answers.")))
                == ["context_coverage", "answer_in_context", "needs_work"])
        let state = VoiceTurnAnswers.postAnswerState(Self.input(reply: "It caches answers."))
        #expect(state["voice_answer"] as? String == "It caches answers.")
    }

    @Test("the turn state carries the held offer the questions read")
    func stateCarriesPendingOffer() {
        let state = VoiceTurnAnswers.turnState(Self.input(offer: Self.offer))
        let offer = state["pending_offer"] as? [String: Any]
        #expect(offer?["canvas_asked"] as? String == Self.offer.offer)
        #expect(offer?["held_request"] as? String == Self.offer.brief)
    }

    // MARK: - Reading a reply

    @Test("a turn reply with no turn_kind or no needs_work is rejected, so the fallback answers")
    func strictTurnDecode() throws {
        let full: [String: Any] = ["turn_kind": ["choice": "respond", "confidence": 0.9],
                                   "needs_work": ["noul": 0.1]]
        #expect(try VoiceTurnAnswers.turnAnswers(full).turnKind?.value == .respond)
        #expect(throws: VoiceTurnAnswers.ParseError.self) {
            try VoiceTurnAnswers.turnAnswers(["needs_work": ["noul": 0.1]])
        }
        #expect(throws: VoiceTurnAnswers.ParseError.self) {
            try VoiceTurnAnswers.turnAnswers(["turn_kind": ["choice": "respond", "confidence": 0.9]])
        }
    }

    // MARK: - The voice-model fallback prompt

    @Test("the fallback prompt is generated from the question set it is sent with")
    func fallbackPromptFollowsQuestions() throws {
        let questions = VoiceTurnAnswers.questions(.final, for: Self.input(offer: Self.offer))
        let prompt = VoiceTurnAnswers.fallbackInstructions(for: questions)
        for (key, raw) in questions {
            #expect(prompt.contains("\"\(key)\""), "\(key) missing from the fallback prompt")
            let question = try #require(raw as? [String: Any])
            let instructions = try #require(question["instructions"] as? String)
            #expect(prompt.contains(instructions), "\(key) instructions differ in the fallback prompt")
            if let criteria = question["criteria"] as? [String: String], question["type"] as? String == "choice" {
                for option in criteria.keys { #expect(prompt.contains(option)) }
            }
        }
        for legacy in ["turn_type", "should_respond", "background_session_required", "continues_running_task"] {
            #expect(!prompt.contains(legacy), "\(legacy) is a legacy key")
        }
        // Without an offer the prompt does not ask about one.
        let plain = VoiceTurnAnswers.fallbackInstructions(for: VoiceTurnAnswers.questions(.final, for: Self.input()))
        #expect(!plain.contains("\"accepts_pending_offer\""))
    }

    @Test("a fallback reply in the prompt's shape reads through JevAnswers")
    func fallbackReplyReads() throws {
        let reply = """
            ```json
            {"turn_kind":{"choice":"do_work","confidence":0.9},"needs_work":{"noul":0.85},"task_specified":{"noul":0.8},"answer_size":{"score":1.0,"confidence":0.7}}
            ```
            """
        let answers = try VoiceTurnAnswers.turnAnswers(VoiceTurnAnswers.jsonObject(in: reply))
        #expect(answers.turnKind?.value == .doWork)
        #expect(answers.needsWork == 0.85)
        #expect(answers.answerSize?.score == 1.0)
    }

    // MARK: - Fix round: fallback examples, normalised replies, faithful decode

    /// The example object on the fallback prompt's shape line.
    static func fallbackExample(_ questions: [String: Any]) throws -> [String: Any] {
        let prompt = VoiceTurnAnswers.fallbackInstructions(for: questions)
        let line = try #require(prompt.split(separator: "\n").first { $0.hasPrefix("{") })
        return try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    @Test("the fallback's example answers are neutral, so a copied example is an ordinary answered turn")
    func fallbackExamplesAreNeutral() throws {
        var input = Self.input(offer: Self.offer, running: "Opus: the cache bug", afterRecall: true)
        input.board = Decide.BoardState(
            openTasks: [.init(id: UUID(), key: "T1", brief: "Opus: the cache bug")],
            pendingOffer: Decide.Offer(asked: Self.offer.offer, brief: Self.offer.brief))
        let example = try Self.fallbackExample(VoiceTurnAnswers.questions(.final, for: input))
        func noul(_ key: String) -> Double? { (example[key] as? [String: Any])?["noul"] as? Double }
        func choice(_ key: String) -> String? { (example[key] as? [String: Any])?["choice"] as? String }
        #expect(noul("request_intelligible") == 1.0)
        #expect(noul("task_specified") == 1.0)
        #expect(noul("needs_work") == 0.0)
        #expect(choice("turn_kind") == "respond")
        #expect(choice("named_place") == "none")
        #expect(choice("open_task") == "none")
        #expect(choice("task_action") == "new")
        #expect(choice("context_coverage") == "complete")
        // Between the two offer cuts: a copied example leaves the offer held.
        let accepts = try #require(noul("accepts_pending_offer"))
        #expect(accepts > JevThresholds.shipped.declinesPendingOffer && accepts < JevThresholds.shipped.acceptsPendingOffer)
        // A copied example reads as a turn the voice answers, with nothing sent or stopped.
        let answers = try VoiceTurnAnswers.turnAnswers(example)
        let plan = Decide.plan(.turn(Decide.Turn(id: UUID(), text: "hello"), answers, moment: .final, previous: nil),
                               .empty, .shipped, channels: .shipped)
        #expect(plan.intent == .answer)
        #expect(!plan.actions.contains { if case .dispatch = $0 { true } else { false } })
        #expect(plan.offer == nil)
    }

    @Test("a turn_kind in another case, with spaces, or in a legacy name is read, not rejected")
    func turnKindIsNormalised() throws {
        func kind(_ raw: String) throws -> JevAnswers.TurnKind? {
            try VoiceTurnAnswers.turnAnswers(["turn_kind": ["choice": raw, "confidence": 0.9],
                                              "needs_work": ["noul": 0.1]]).turnKind?.value
        }
        #expect(try kind("Respond ") == .respond)
        #expect(try kind("DO_WORK") == .doWork)
        #expect(try kind("do work") == .doWork)
        #expect(try kind("answer-to-offer") == .answerToOffer)
        #expect(try kind("question_or_request") == .respond)
        #expect(try kind("backchannel_or_noise") == .noise)
        let coverage = VoiceTurnAnswers.normalised(["context_coverage": ["choice": " Partial", "confidence": 0.7]])
        #expect(JevAnswers(answers: coverage).contextCoverage?.value == .partial)
        // Bicycle's own fallback model is told only "follow that question's requested structure"; a bare
        // value is read by its key's type.
        let bare = try VoiceTurnAnswers.turnAnswers(["turn_kind": "Show", "needs_work": 0.1,
                                                     "answer_size": 1.5, "named_place": "none"])
        #expect(bare.turnKind?.value == .show)
        #expect(bare.needsWork == 0.1)
        #expect(bare.answerSize?.score == 1.5)
        #expect(bare.namedPlace?.value == JevAnswers.NamedPlace.none)
        // A value that names no kind is still a malformed reply.
        #expect(throws: VoiceTurnAnswers.ParseError.self) { try kind("banana") }
    }

    @Test("JevAnswers decodes do_work with task_action cancel, and do_work with needs_work 0.10, as sent")
    func doWorkAnswersDecodeFaithfully() throws {
        let cancel = try VoiceTurnAnswers.turnAnswers([
            "turn_kind": ["choice": "do_work", "confidence": 0.93],
            "needs_work": ["noul": 0.49],
            "open_task": ["choice": "running", "confidence": 1.0],
            "task_action": ["choice": "cancel", "confidence": 0.98],
        ])
        #expect(cancel.turnKind == .init(.doWork, confidence: 0.93))
        #expect(cancel.needsWork == 0.49)
        #expect(cancel.openTask == .init("running", confidence: 1.0))
        #expect(cancel.taskAction == .init(.cancel, confidence: 0.98))

        let drawing = try VoiceTurnAnswers.turnAnswers([
            "turn_kind": ["choice": "do_work", "confidence": 0.97],
            "needs_work": ["noul": 0.10],
            "named_place": ["choice": "whiteboard", "confidence": 1.0],
            "answer_size": ["score": 2.8, "confidence": 0.6],
        ])
        #expect(drawing.turnKind == .init(.doWork, confidence: 0.97))
        #expect(drawing.needsWork == 0.10)
        #expect(drawing.namedPlace == .init(.whiteboard, confidence: 1.0))
        #expect(drawing.answerSize == .init(score: 2.8, confidence: 0.6))
        #expect(drawing.taskAction == nil)
    }

    @Test("test connection checks turn_kind and needs_work as the router reads them")
    func connectionCheckMatchesRouter() {
        func judge(_ answers: String) -> SystemOneConnectionCheck.Outcome {
            SystemOneConnectionCheck.judge(status: 200, data: Data(#"{"answers":"#.utf8) + Data(answers.utf8) + Data("}".utf8),
                                           milliseconds: 7)
        }
        #expect(judge(#"{"turn_kind":{"choice":"Respond","confidence":0.9},"needs_work":{"noul":0.2}}"#)
                == .success(milliseconds: 7))
        #expect(judge(#"{"turn_kind":{"choice":"banana","confidence":0.9},"needs_work":{"noul":0.2}}"#)
                == .failure("turn_kind is \"banana\", which is not one of the turn kinds."))
        #expect(judge(#"{"turn_kind":{"choice":"respond","confidence":0.9},"needs_work":{"choice":"yes","confidence":0.9}}"#)
                == .failure("needs_work has no noul score."))
    }

    // MARK: - The own endpoint's connection check

    @Test("test connection sends the one schema and requires turn_kind and needs_work")
    func connectionCheckFollowsSchema() async throws {
        #expect(SystemOneConnectionCheck.requiredAnswers == ["turn_kind", "needs_work"])
        let good = #"{"answers":{"turn_kind":{"choice":"respond","confidence":0.9},"needs_work":{"noul":0.2}}}"#
        #expect(SystemOneConnectionCheck.judge(status: 200, data: Data(good.utf8), milliseconds: 5)
                == .success(milliseconds: 5))
        let legacy = #"{"answers":{"turn_type":{"choice":"control","confidence":0.9},"should_respond":{"noul":0.9},"background_session_required":{"noul":0.2}}}"#
        #expect(SystemOneConnectionCheck.judge(status: 200, data: Data(legacy.utf8), milliseconds: 5)
                == .failure("The answers are missing turn_kind."))

        let sent = SentQuestions()
        let endpoint = JevEndpoint(url: URL(string: "https://jev.example.com/v1/systemone")!, model: "m", token: nil)
        _ = await SystemOneConnectionCheck.run(endpoint: endpoint, transport: { request in
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            sent.keys = Set((body?["questions"] as? [String: Any] ?? [:]).keys)
            return (Data(good.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                                      headerFields: nil)!)
        })
        // The check sends the turn call's own final set for its sample turn, which on a real board also lists
        // the registered document kinds and presentation skills.
        let expected = Self.keys(VoiceTurnAnswers.questions(.final, for: SystemOneConnectionCheck.sampleInput))
        #expect(sent.keys == expected)
        #expect(expected.contains("turn_kind") && expected.contains("needs_work"))
    }

    final class SentQuestions: @unchecked Sendable { var keys: Set<String> = [] }

    // MARK: - The legacy bridge (B2 deletes it)

    @Test("the dev page lists every JevAnswers question and no legacy one")
    func catalogListsTheOneSchema() {
        let listed = Set(TurnRouterQuestions.catalog.map(\.key))
        for key in JevAnswers.Key.allCases { #expect(listed.contains(key.rawValue), "\(key.rawValue) not listed") }
        for legacy in ["turn_type", "should_respond", "background_session_required", "continues_running_task",
                       "stops_running_task", "visual_persistence"] {
            #expect(!listed.contains(legacy), "\(legacy) is still listed")
        }
        // Each listed turn question carries the request's own wording.
        for (key, raw) in VoiceTurnAnswers.questions(.final, for: Self.input(offer: Self.offer)) {
            let instructions = (raw as? [String: Any])?["instructions"] as? String
            #expect(TurnRouterQuestions.catalog.contains { $0.key == key && $0.instructions == instructions },
                    "\(key) listed with other wording")
        }
    }

    // MARK: - Live check request bodies

    /// Writes the System One request body the app sends for each case in `scripts/jev-one-schema-cases.json`,
    /// for `scripts/jev-one-schema-check.py`.
    @Test("live check: write the request bodies the app sends")
    func writeLiveCheckBodies() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let casesPath = environment["JEV_ONE_SCHEMA_CASES"], let outPath = environment["JEV_ONE_SCHEMA_OUT"]
        else { return }
        let root = try #require(try JSONSerialization.jsonObject(
            with: Data(contentsOf: URL(fileURLWithPath: casesPath))) as? [String: Any])
        let context = root["context"] as? String ?? ""
        let offerObject = root["offer"] as? [String: String] ?? [:]
        let offer = VoicePendingOffer(offer: offerObject["asked"] ?? "", brief: offerObject["brief"] ?? "")
        let running = root["running"] as? String
        var bodies: [String: Any] = [:]
        var prompts: [String: String] = [:]
        for raw in root["cases"] as? [[String: Any]] ?? [] {
            let id = raw["id"] as? String ?? ""
            let history = (raw["history"] as? String).flatMap { root[$0] as? [[String: String]] } ?? []
            let messages = history.map {
                ConversationMessage(role: $0["role"] == "assistant" ? .assistant : .user, text: $0["text"] ?? "")
            }
            let utterance = raw["utterance"] as? String ?? ""
            var input = VoiceTurnRoutingInput(
                utterance: utterance, messages: messages + [ConversationMessage(role: .user, text: utterance)],
                availableContext: context,
                runningBackgroundTasks: raw["running"] as? Bool == true ? running : nil,
                pendingOffer: raw["offer"] as? Bool == true ? offer : nil)
            var state = VoiceTurnAnswers.turnState(input)
            // A case with `board`: the root `places` as the board's places (so `target` is asked over them)
            // and the root `board_state` as the state's board record, added beside the assembled context as
            // `BoardContextProvider.turnState` does.
            if raw["board"] as? Bool == true {
                let places = (root["places"] as? [[String: String]] ?? []).map { place in
                    Decide.BoardState.Place(
                        key: place["key"] ?? "", address: Address(surface: place["surface"] ?? "", part: place["part"]),
                        label: place["label"] ?? "",
                        kind: Decide.BoardState.Place.Kind(rawValue: place["kind"] ?? "") ?? .block)
                }
                input.board = Decide.BoardState(places: places)
                state = VoiceTurnAnswers.turnState(input)
                state["board"] = root["board_state"] ?? [:]
            }
            var questions = VoiceTurnAnswers.questions(.final, for: input)
            if raw["caret"] as? Bool == true {
                let board = Decide.BoardState(
                    caret: Address(surface: "email-draft", part: "p2"),
                    pendingOffer: input.pendingOffer.map { Decide.Offer(asked: $0.offer, brief: $0.brief) })
                questions = JevAnswers.questions(for: JevAnswers.QuestionContext(board: board, person: .localPerson))
            }
            bodies[id] = ["model": SystemOneRoute.bicycleModel, "state": state,
                          "questions": questions]
            prompts[id] = VoiceTurnAnswers.fallbackInstructions(for: questions)
        }
        // The voice-model fallback's prompt for the same questions, to measure its length.
        bodies["_fallback_prompts"] = prompts
        try JSONSerialization.data(withJSONObject: bodies, options: [.sortedKeys, .prettyPrinted])
            .write(to: URL(fileURLWithPath: outPath))
    }
}
