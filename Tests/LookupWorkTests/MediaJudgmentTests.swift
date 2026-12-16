import Testing
@testable import Base
@testable import Compose
@testable import VoiceTurn

@Suite("Media judgment")
struct MediaJudgmentTests {
    @Test("honours an evidence-bound reporting intent for video")
    func authoredIntentGetsVideo() {
        let answer = LookupAnswer(
            spoken: "A request moves through the queue before the worker sees it.",
            detail: "This explains how a user request reaches a worker.",
            units: [
                .init(kind: .sequence, title: "The request journey", body: "The queue holds the request before a worker takes it.",
                      evidence: ["Sources/Queue.swift:40-58"], shape: .elapsed),
            ],
            media: .init(kind: .video, reason: "The supplied sequence benefits from a short visual walkthrough.",
                         title: "The request journey", summary: "One request moves from the queue to a worker.",
                         narration: "A request waits in the queue, then a worker takes it.",
                         targetUnitTitles: ["The request journey"])
        )
        let judgment = LocalMediaJudge.judge(brief: "Explain this system to a beginner from the user perspective", answer: answer)
        #expect(judgment.decision == .intuitionVideo)
        #expect(judgment.video?.targetUnitTitles == ["The request journey"])
        #expect(judgment.video?.evidence == ["Sources/Queue.swift:40-58"])
    }

    @Test("honours an authored loop decision without inferring it from the topic")
    func parameterizedMechanismStaysInteractive() {
        let answer = LookupAnswer(
            spoken: "The scheduler takes each stage in order.", detail: "Explain how the scheduler works.",
            units: [.init(kind: .loop, title: "Each stage", body: "A step lights up as it runs.", shape: .parameter)],
            media: .init(kind: .loop, reason: "The existing controls let the reader inspect each stage.")
        )
        let judgment = LocalMediaJudge.judge(brief: "Explain how the scheduler works", answer: answer)
        #expect(judgment.decision == .islandLoop)
        #expect(judgment.video == nil)
    }

    @Test("does not choose a medium from a familiar topic when the report asks for none")
    func absentIntentKeepsTextAndTablesAvailable() {
        let answer = LookupAnswer(
            spoken: "Three tasks remain.", detail: "A compact table answers the question.",
            units: [.init(kind: .table, title: "Today", columns: ["Task"], rows: [["Ship"]])]
        )
        let judgment = LocalMediaJudge.judge(brief: "Explain the customer journey", answer: answer)
        #expect(judgment.decision == .noVideo)
        #expect(judgment.video == nil)
        #expect(judgment.reason.contains("No grounded report section"))
    }

    @Test("an unsupported video request falls back honestly when it lacks grounded targets")
    func ungroundedVideoFallsBack() {
        let answer = LookupAnswer(
            spoken: "s", detail: "d", units: [.init(kind: .claim, title: "A claim")],
            media: .init(kind: .video, reason: "A video might help.", summary: "The essential claim.",
                         targetUnitTitles: ["A claim"])
        )
        let judgment = LocalMediaJudge.judge(brief: "b", answer: answer)
        #expect(judgment.decision == .noVideo)
        #expect(judgment.reason.contains("lacks grounded targets"))
    }

    @Test("a video patch retains the authored text and has a transcript")
    func videoPatchIsLocalToItsSlot() {
        let brief = VideoBrief(title: "The request journey", summary: "One request, end to end.",
                               narration: "First it joins the queue.", evidence: ["Queue.swift:40"],
                               targetUnitTitles: ["The request journey"])
        let text = IslandVideoBlock.applying(.ready(brief, .init(source: "canvas-media://request.mp4",
                                                                  transcript: brief.narration)),
                                             to: "root = Card([p])\np = Prose(\"The precise explanation remains.\")")
        #expect(text.contains("p = Prose(\"The precise explanation remains.\")"))
        #expect(text.contains("root = Card([p, intuitionVideo])"))
        #expect(text.contains("canvas-media://request.mp4"))
        #expect(text.contains("First it joins the queue."))
    }

    // MARK: - Source

    @Test("an agent's own media intent is recorded as the agent's decision")
    func agentIntentHasAgentSource() {
        let answer = LookupAnswer(
            spoken: "s", detail: "d", units: [.init(kind: .claim, title: "A claim")],
            media: .init(kind: .none, reason: "Text is enough.")
        )
        #expect(LocalMediaJudge.judge(brief: "b", answer: answer).source == .agent)
    }

    @Test("a judgment made without any intent is recorded as local")
    func absentIntentHasLocalSource() {
        let answer = LookupAnswer(spoken: "s", detail: "d", units: Self.reportUnits)
        let judgment = LocalMediaJudge.judge(brief: "b", answer: answer)
        #expect(judgment.source == .local)
        #expect(judgment.decision == .intuitionVideo)
    }

    // MARK: - Candidates (VOI-194)

    /// Two sections a video could be made of, and one of each shape the
    /// guard must keep out.
    static let reportUnits: [LookupUnit] = [
        .init(kind: .claim, title: "The short answer", body: "Requests wait in a queue.",
              evidence: ["Sources/Queue.swift:10"]),
        .init(kind: .table, title: "Limits", evidence: ["Sources/Limits.swift:4"],
              columns: ["Name"], rows: [["max"]]),
        .init(kind: .sequence, title: "The request journey", body: "The queue holds the request.",
              evidence: ["Sources/Worker.swift:9", "Sources/Queue.swift:40", "Sources/Worker.swift:9"],
              shape: .elapsed, summary: "A worker takes it next."),
        .init(kind: .structure, title: "No evidence", body: "Unsupported.", shape: .stages),
        .init(kind: .structure, title: "  ", body: "Untitled.", evidence: ["a.swift:1"], shape: .stages),
        .init(kind: .structure, title: "No text", evidence: ["a.swift:1"], shape: .stages),
        .init(kind: .loop, title: "Each stage", body: "A step lights up.", evidence: ["a.swift:1"]),
        .init(kind: .structure, title: "A dial", body: "Turn it.", evidence: ["a.swift:1"], shape: .parameter),
    ]

    @Test("candidate sections pass the same guard the local scorer uses, keyed in report order")
    func candidatesShareTheLocalGuard() {
        let candidates = JevMediaDecision.candidates(in: Self.reportUnits)
        #expect(candidates.map(\.unit.title) == ["The short answer", "The request journey"])
        #expect(candidates.map(\.key) == ["unit_0", "unit_1"])

        // Parity: whatever the local scorer would pick is one of these, and
        // the brief it builds for it is the candidate's own brief.
        let local = LocalMediaJudge.judge(brief: "b", answer: .init(spoken: "s", detail: "d", units: Self.reportUnits))
        let picked = candidates.first { $0.unit.title == local.video?.title }
        #expect(picked != nil)
        #expect(picked?.brief == local.video)
    }

    @Test("a candidate's brief carries its title, its first text, all its text, and sorted unique evidence")
    func candidateBrief() {
        let journey = JevMediaDecision.candidates(in: Self.reportUnits)[1]
        #expect(journey.brief == VideoBrief(
            title: "The request journey", summary: "The queue holds the request.",
            narration: "The queue holds the request.\n\nA worker takes it next.",
            evidence: ["Sources/Queue.swift:40", "Sources/Worker.swift:9"],
            targetUnitTitles: ["The request journey"]))
    }

    @Test("the Jev request names every candidate in its state and its section question")
    func requestShape() throws {
        let long = String(repeating: "x", count: 400)
        let units: [LookupUnit] = [
            .init(kind: .sequence, title: "Journey", body: long, evidence: ["a.swift:1"], shape: .elapsed),
            .init(kind: .claim, title: "Answer", body: "Short.", evidence: ["b.swift:2"]),
        ]
        let request = JevMediaRequest(brief: "How does it work?", agentSummary: "It queues.",
                                      candidates: JevMediaDecision.candidates(in: units))
        let state = request.state
        #expect(state["task"] as? String == "How does it work?")
        #expect(state["agent_summary"] as? String == "It queues.")
        let sections = try #require(state["sections"] as? [[String: String]])
        #expect(sections.count == 2)
        #expect(sections[0]["key"] == "unit_0")
        #expect(sections[0]["title"] == "Journey")
        #expect(sections[0]["kind"] == "sequence")
        #expect(sections[0]["shape"] == "elapsed")
        #expect(sections[0]["summary"]?.count == 300)
        #expect(sections[1]["shape"] == "none")

        let questions = request.questions
        let helps = try #require(questions["video_helps"] as? [String: Any])
        #expect(helps["type"] as? String == "noul")
        #expect((helps["criteria"] as? [String: String])?.keys.sorted() == ["false", "true"])
        let section = try #require(questions["video_section"] as? [String: Any])
        #expect(section["type"] as? String == "choice")
        let criteria = try #require(section["criteria"] as? [String: String])
        #expect(criteria.keys.sorted() == ["unit_0", "unit_1"])
        #expect(criteria["unit_1"] == "Answer — claim/none — Short.")
    }

    // MARK: - Jev's decision (VOI-194)

    static let fallback = MediaJudgment(
        decision: .intuitionVideo, scores: .init(timeOrMagnitude: 2, perspective: 1, eli5: 0, interaction: 0),
        reason: "local", video: VideoBrief(title: "Local", summary: "s", narration: "n", evidence: ["e"],
                                            targetUnitTitles: ["Local"]),
        source: .local)

    @Test("Jev saying a video does not help means no video, and the decision is Jev's")
    func jevDeclines() {
        let judgment = JevMediaDecision.decision(
            from: JevMediaAnswers(videoHelps: 0.2, section: "unit_1", sectionConfidence: 0.9),
            candidates: JevMediaDecision.candidates(in: Self.reportUnits), fallback: Self.fallback)
        #expect(judgment.decision == .noVideo)
        #expect(judgment.video == nil)
        #expect(judgment.source == .jev)
    }

    @Test("Jev picking a known section with confidence gets that section's video")
    func jevPicksASection() {
        let candidates = JevMediaDecision.candidates(in: Self.reportUnits)
        let judgment = JevMediaDecision.decision(
            from: JevMediaAnswers(videoHelps: 0.5, section: "unit_0", sectionConfidence: 0.6),
            candidates: candidates, fallback: Self.fallback)
        #expect(judgment.decision == .intuitionVideo)
        #expect(judgment.source == .jev)
        #expect(judgment.video == candidates[0].brief)
        #expect(judgment.video?.evidence == ["Sources/Queue.swift:10"])
        #expect(judgment.video?.narration == "Requests wait in a queue.")
    }

    @Test("an uncertain, unknown, malformed or missing Jev answer falls back to the local judgment",
          arguments: [
            JevMediaAnswers(videoHelps: 0.9, section: "unit_1", sectionConfidence: 0.59),
            JevMediaAnswers(videoHelps: 0.9, section: "unit_7", sectionConfidence: 0.9),
            JevMediaAnswers(videoHelps: 0.9, section: nil, sectionConfidence: nil),
            JevMediaAnswers(videoHelps: nil, section: "unit_1", sectionConfidence: 0.9),
            JevMediaAnswers(json: ["video_helps": "yes", "video_section": ["choice": 3]]),
            nil,
          ] as [JevMediaAnswers?])
    func jevFallsBack(_ answers: JevMediaAnswers?) {
        let judgment = JevMediaDecision.decision(
            from: answers, candidates: JevMediaDecision.candidates(in: Self.reportUnits), fallback: Self.fallback)
        #expect(judgment == Self.fallback)
        #expect(judgment.source == .local)
    }

    @Test("Jev's answers are read from the endpoint's answers object")
    func answersParse() {
        let answers = JevMediaAnswers(json: [
            "video_helps": ["noul": 0.75],
            "video_section": ["choice": "unit_1", "confidence": 0.8],
        ])
        #expect(answers == JevMediaAnswers(videoHelps: 0.75, section: "unit_1", sectionConfidence: 0.8))
    }
}
