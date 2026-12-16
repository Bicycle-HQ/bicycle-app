#if DEBUG
// Demo boards carry paths on the owner's Mac: debug builds only.
import Base
import KnowledgeBase
import Perceive
import Foundation

/// The file:line references are real; the false-interrupt and miss rates are placeholders and say so.
extension DemoSeed {

    // MARK: - The spec

    static var ambient: DemoBoardSpec? {
        DemoBoardSpec(key: "ambient", owned: [Ambient.end], build: Ambient.build)
    }

    enum Ambient {
        static let end = DemoBoardIdentity(
            boardID: UUID(uuidString: "D5EED004-0000-4000-8000-000000000001")!,
            sessionID: UUID(uuidString: "D5EED004-0000-4000-8000-0000000000A1")!,
            name: "Demo 4 · Explain our system, then make it ambient")
        static let boardDirectory = "/Users/marmikpandya/canvas-mac"

        enum IDs {
            static let changesRun = UUID(uuidString: "D5EED004-0000-4000-8000-00000000B001")!
            static let systemJob = UUID(uuidString: "D5EED004-0000-4000-8000-00000000C001")!
            static let ambientJob = UUID(uuidString: "D5EED004-0000-4000-8000-00000000C002")!
            static let sketchIsland = "island-\(UUID(uuidString: "D5EED004-0000-4000-8000-00000000D001")!.uuidString.lowercased())"
        }

        static func build(now: Date) throws -> [SeedBoard] {
            let content = AmbientContent()
            let t0 = now.addingTimeInterval(-20 * 60)
            let runs = content.runs(t0: t0)
            let systemIslandID = "answer-\(IDs.systemJob.uuidString.lowercased())"
            let ambientIslandID = "answer-\(IDs.ambientJob.uuidString.lowercased())"

            var board = SeedBoard(
                identity: end, cwd: boardDirectory, agent: .claude, createdAt: t0.addingTimeInterval(-30),
                orientation: content.orientation,
                memory: content.contextEntries(at: t0)
                    + content.endEntries(runs: runs, systemIslandID: systemIslandID, ambientIslandID: ambientIslandID))
            board.events = turns(AmbientContent.beats, from: t0)

            let systemAt = t0.addingTimeInterval(0 + 2.6)
            board.events.append((systemAt, .canvasObjectCreated(payload(
                authoredIsland(jobID: IDs.systemJob, label: AmbientContent.systemTitle, text: content.systemIsland,
                               spoken: AmbientContent.beats[0].canvas,
                               frame: BoardRect(x: 40, y: 40, width: 960, height: 620))))))
            let sketchAt = t0.addingTimeInterval(14)
            board.events.append((sketchAt, .canvasObjectCreated(payload(content.sketchIsland(id: IDs.sketchIsland)))))
            let ambientAt = t0.addingTimeInterval(40 + 2.8)
            board.events.append((ambientAt, .canvasObjectCreated(payload(
                authoredIsland(jobID: IDs.ambientJob, label: AmbientContent.ambientTitle, text: content.ambientIsland,
                               spoken: AmbientContent.beats[3].canvas,
                               frame: BoardRect(x: 1040, y: 560, width: 600, height: 820))))))
            for run in runs {
                let built = DemoSeed.build(run: run, boardID: end.boardID, sessionID: end.sessionID, cwd: boardDirectory)
                board.events += built.events
                board.activity += built.activity
            }
            board.events.append((t0.addingTimeInterval(120), .conversationEnded(by: .user)))
            board.conversationSummary = content.conversationSummary
            return [board]
        }
    }

    struct AmbientContent {

        // MARK: - The real code behind the diagram

        static let gateRef = "Sources/CanvasCore/Processors/LLMProcessor.swift:921 (actor ResponseReleaseGate; opened at :190)"
        static let fallbackRef = "Sources/CanvasCore/Processors/VoiceTurnRouter.swift:101 (safeFallback: shouldRespond true, reason \"router unavailable\")"
        static let jevRef = "Sources/CanvasMac/VoiceAdapters.swift:2338 (turnQuestions; request_intelligible at :2361)"

        static let systemTitle = "How Canvas works"
        static let sketchTitle = "Sketch: what if it worked like this?"
        static let ambientTitle = "Making it ambient"
        static let changesTitle = "Ambient mode: the changes"

        static let changes: [(change: String, place: String, why: String)] = [
            ("Keep the mic open between turns", "continuous capture", "Ambient needs audio nobody addressed to Canvas"),
            ("Standing instruction", "new StandingInstruction", "What Jev checks each span against"),
            ("Silent fallback in ambient mode", "VoiceTurnRouter · safeFallback", "A Jev failure must stay quiet, not speak"),
            ("Threshold on Jev's confidence", "LLMProcessor · ResponseReleaseGate", "A yes/no is too blunt to interrupt a person"),
            ("Canvas interrupts the speaker", "new ambient policy + TTS barge-in", "Today only the person can interrupt"),
        ]

        static let phases: [(name: String, what: String)] = [
            ("Phase 1", "Open mic and silent fallback. Canvas listens, never speaks unasked."),
            ("Phase 2", "Standing instruction and threshold. Jev flags, a card shows what it would have said."),
            ("Phase 3", "Interruptions, with a cool-down."),
        ]

        // MARK: - The threshold placeholders

        /// Placeholder curves until measured on recorded pitches.
        static func falseInterrupts(_ t: Double) -> Double { 6 * pow(1 - t, 2) * 10 }
        static func missed(_ t: Double) -> Double { pow((t - 0.5) / 0.5, 2) * 100 }
        static let startThreshold = 0.85

        // MARK: - Orientation (the working memory's disk)

        var orientation: String {
            """
            # What this board is
            A demo board about Canvas's own voice pipeline, in the Canvas repository (\(Ambient.boardDirectory)). The person asked Canvas to explain the system, sketched a proposal (an always-on mic feeding Jev, and Jev able to interrupt), asked whether Jev could make Canvas ambient so it interrupts and explains when they say something wrong while pitching, and had Claude write the change list against the real code.

            # What is real, what is a placeholder
            - The pipeline diagram and the file:line references come from the code graph and the source: \(Self.gateRef); \(Self.fallbackRef); \(Self.jevRef).
            - The false-interrupt and missed-mistake rates behind the threshold slider are PLACEHOLDER curves until measured on recorded pitches. Never present them as measurements.
            - The change list is a proposal in three phases. Nothing is built; nothing interrupts anyone until phase three.

            # Introducing the board to someone new
            Say in two or three sentences what the board is: the path from the person's voice to a spoken reply and to islands, a sketched ambient lane, what exists and what is missing, and a five-change plan in three phases. Then offer what they can ask, for example: "walk me through the pipeline", "what does Jev decide today", "what happens if Jev fails", "what does the interruption sound like", or "which change ships first". Answer from the entries below; they hold every fact on the board.
            """
        }

        // MARK: - Working memory entries

        func contextEntries(at date: Date) -> [WorkingMemory.CacheEntry] {
            [
                .init(id: "demo-04-01-pipeline", text: pipelineEntry,
                      source: "code graph · 9 symbols resolved (ASRProcessor, LLMProcessor, VoiceTurnRouter, ResponseReleaseGate, …)", writtenAt: date),
                .init(id: "demo-04-02-jev", text: jevEntry,
                      source: "\(Self.fallbackRef); \(Self.jevRef)", writtenAt: date),
                .init(id: "demo-04-03-sketch", text: sketchEntry,
                      source: "the person's sketch, read as an Excalidraw scene", writtenAt: date.addingTimeInterval(14)),
                .init(id: "demo-04-04-ambient", text: ambientEntry,
                      source: "answered from the board and the code graph · threshold rates are placeholders", writtenAt: date.addingTimeInterval(43)),
            ]
        }

        var pipelineEntry: String {
            """
            # HOW CANVAS WORKS (from the code graph; file:line references are real)
            Voice lane, left to right: Mic → ASR (Nemotron) → Smart Turn (end of turn) → Voice model (streams the reply) → Release gate (speak or drop) → TTS (Nari).
            Jev runs in parallel with the voice model on each turn and decides whether Canvas should respond; the release gate in LLMProcessor (\(Self.gateRef)) holds the streamed reply until Jev's decision and drops it when the answer is no.
            Work lane: when Jev says background work is needed, Dispatch sends the brief to Codex or Claude in the background; the Author writes the result onto the board as an island.
            Proposed ambient lane (dashed, from the sketch): Open mic (always listening) → Standing instruction ("interrupt if I'm wrong") → Jev, with a new "interrupt" edge from Jev down into the voice lane.
            """
        }

        var jevEntry: String {
            """
            # JEV TODAY (the turn router)
            - routeTurn runs beside the voice model on every turn (VoiceAdapters.swift, System One). Its question set is \(Self.jevRef): turn_type, should_respond, context_coverage, request_intelligible, background_session_required, continues_running_task.
            - should_respond is true or false today, with a confidence Canvas does not use as a threshold.
            - If Jev fails or is unavailable, the router uses safeFallback (\(Self.fallbackRef)): shouldRespond is TRUE, so a Jev failure makes Canvas speak. In ambient mode that fallback must be silent.
            - The release gate (\(Self.gateRef)) is what can drop a reply once it has started streaming.
            """
        }

        var sketchEntry: String {
            """
            # THE SKETCH (the person's drawing, read as an Excalidraw scene: 3 boxes, 2 arrows, 4 labels, 1 sticky note)
            Boxes: "always listening" → "Jev" → "voice model". Arrow labels: the first arrow is unlabeled; the second is "interrupt?". Sticky note: "if I say something wrong while pitching, cut in and explain".
            Canvas matched the sketch labels to diagram nodes ("Jev" → Jev, "voice model" → Voice model) and amended How Canvas works with a dashed PROPOSED · AMBIENT frame holding two new nodes, Open mic and Standing instruction, and an "interrupt" edge from Jev.
            """
        }

        var ambientEntry: String {
            let t = Self.startThreshold
            return """
            # MAKING IT AMBIENT (what exists, what is missing; threshold rates are PLACEHOLDERS)
            Exists: Jev runs beside the voice model, and the release gate can drop a reply.
            Missing, four things: an open mic between turns; a standing instruction Jev checks every span against; a silent fallback (today a Jev failure speaks, because safeFallback has shouldRespond true); a threshold on Jev's confidence instead of a yes/no.
            The hard part is being wrong in front of an audience. The island has a threshold slider, "interrupt when Jev is at least this sure", 0.50 to 0.99, starting at \(String(format: "%.2f", t)).
            At \(String(format: "%.2f", t)) the placeholder curves give about \(String(format: "%.1f", Self.falseInterrupts(t))) false interrupts per 10-minute pitch and about \(Int(Self.missed(t).rounded()))% of real mistakes missed; cool-down 60 s between interrupts. These are placeholder curves until measured on recorded pitches, not measurements.
            How the placeholders move: false interrupts fall as the threshold rises (6 × (1 − t)² × 10 per 10 minutes); misses rise with it (((t − 0.5) / 0.5)² as a share).
            """
        }

        // MARK: - The conversation

        static let beats: [Beat] = [
            Beat(at: 0, you: "Explain our system to me.",
                 canvas: "Here's the path from your voice to an island. Open any box for the real code.", firstAudio: 0.44),
            Beat(at: 14, you: "What if it worked like this?",
                 canvas: "An always-on mic feeding Jev, and Jev able to interrupt. I've drawn it as a proposed lane.", firstAudio: 0.6),
            Beat(at: 18, you: "",
                 canvas: "The dashed lane is your idea on the real diagram.", firstAudio: 0.3),
            Beat(at: 40, you: "Can we use Jev to make it ambient? If I'm pitching and I say something wrong, it should interrupt and explain.",
                 canvas: "Half of it exists. The hard part is being wrong in front of an audience. Try the threshold.", firstAudio: 0.45),
            Beat(at: 70, you: "Create an island breaking down the implementation. The changes.",
                 canvas: "Having Claude write the change list against the code.", firstAudio: 0.61),
            Beat(at: 112, you: "",
                 canvas: "Three phases. Nothing interrupts until phase three.", firstAudio: 0.9),
        ]

        var conversationSummary: String {
            """
            The owner asked Canvas to explain the system; Canvas resolved nine symbols through the code graph and drew How Canvas works: Mic → ASR → Smart Turn → Voice model → Release gate → TTS, with Jev in parallel deciding whether to respond, and a work lane through Dispatch, Codex/Claude and the Author to islands. They sketched an always-on mic feeding Jev with Jev able to interrupt, and Canvas amended the diagram with a dashed PROPOSED · AMBIENT lane (Open mic, Standing instruction, an interrupt edge). Asked whether Jev could make Canvas ambient and interrupt when they say something wrong while pitching, Canvas drew Making it ambient: Jev and the release gate exist; an open mic, a standing instruction, a silent fallback (safeFallback speaks today) and a confidence threshold are missing; a threshold slider with placeholder false-interrupt and miss rates. Finally a Claude agent (Opus, high reasoning) wrote Ambient mode: the changes: five changes in three phases, the silent fallback the smallest and first; nothing interrupts until phase three.
            """
        }

        // MARK: - The background run

        func runs(t0: Date) -> [Run] {
            typealias Step = Run.Step
            let run = Run(
                runID: Ambient.IDs.changesRun, verb: .claude, model: claudeModel, effort: "High",
                brief: "create an island breaking down the implementation of ambient mode: the changes, against the real code",
                started: t0.addingTimeInterval(70.61), duration: 40,
                steps: [
                    Step(said: "Reading the brief and the board.", tool: "Read",
                         input: ["file_path": "\(Ambient.boardDirectory)/docs/plan-voi44-54-79-2026-09-11.md"],
                         result: "Loop is highlight + ask; anchored questions amend in place. No ambient policy exists yet.", at: 2),
                    Step(said: "Reading the release gate.", tool: "Read",
                         input: ["file_path": "\(Ambient.boardDirectory)/Sources/CanvasCore/Processors/LLMProcessor.swift", "offset": "900", "limit": "80"],
                         result: "private actor ResponseReleaseGate at :921. Holds the streamed reply until the router decides; opened at :190 with initiallyOpen: router == nil. A boolean release, no confidence.", at: 6),
                    Step(said: nil, tool: "Grep",
                         input: ["pattern": "ResponseReleaseGate", "path": "Sources/CanvasCore/Processors/LLMProcessor.swift"],
                         result: "LLMProcessor.swift:190, :700, :921", at: 9),
                    Step(said: "Reading the router's fallback.", tool: "Read",
                         input: ["file_path": "\(Ambient.boardDirectory)/Sources/CanvasCore/Processors/VoiceTurnRouter.swift", "offset": "90", "limit": "20"],
                         result: "VoiceTurnRouter.swift:101 safeFallback = VoiceTurnRoutingDecision(shouldRespond: true, requiresBackgroundWork: false, reason: \"router unavailable\"). A Jev failure speaks.", at: 13),
                    Step(said: "Reading Jev's question set.", tool: "Read",
                         input: ["file_path": "\(Ambient.boardDirectory)/Sources/CanvasMac/VoiceAdapters.swift", "offset": "2330", "limit": "80"],
                         result: "turnQuestions at :2338: turn_type (choice), should_respond (noul), context_coverage (choice), request_intelligible (noul, :2361), background_session_required, continues_running_task. Confidence is returned but not thresholded.", at: 18),
                    Step(said: nil, tool: "Grep",
                         input: ["pattern": "jevUnavailableUntil", "path": "Sources/CanvasMac/VoiceAdapters.swift"],
                         result: "VoiceAdapters.swift:2055, :2075, :2104: after a Jev failure the router is skipped for 30 s and the voice fallback is used.", at: 21),
                    Step(said: "Checking how capture ends a turn.", tool: "Read",
                         input: ["file_path": "\(Ambient.boardDirectory)/Sources/CanvasCore/Processors/ASRProcessor.swift", "offset": "1", "limit": "80"],
                         result: "Capture is per turn: audio flows only while the person addresses Canvas; Smart Turn ends it. No span reaches Jev between turns.", at: 25),
                    Step(said: "Checking whether Canvas can speak over the person.", tool: "Grep",
                         input: ["pattern": "barge|interrupt", "path": "Sources/CanvasCore/Processors"],
                         result: "Only the person interrupts: speech input stops TTS. There is no path for Canvas to start speaking while the person is talking.", at: 30),
                    Step(said: "Drafting the phases.", tool: "Bash",
                         input: ["command": "wc -l Sources/CanvasCore/Processors/VoiceTurnRouter.swift Sources/CanvasCore/Processors/LLMProcessor.swift Sources/CanvasMac/VoiceAdapters.swift"],
                         result: "The fallback change is one line in VoiceTurnRouter plus a mode check; it is the smallest and ships first.", at: 35),
                ],
                spoken: "Five changes across three phases. The silent fallback is the smallest change and should ship first; nothing interrupts until phase three.",
                detail: changesDetail,
                authored: changesIsland,
                finalLabel: Self.changesTitle,
                frame: BoardRect(x: 40, y: 700, width: 960, height: 980))
            return [run]
        }

        var changesDetail: String {
            var lines = ["# AMBIENT MODE: THE CHANGES (proposal; nothing built)"]
            for (index, c) in Self.changes.enumerated() {
                lines.append("\(index + 1). \(c.change) — \(c.place): \(c.why).")
            }
            lines.append("Phases: " + Self.phases.map { "\($0.name): \($0.what)" }.joined(separator: " "))
            lines.append("One interruption, in order: You → Open mic (pitch audio, continuous); Open mic → Jev (span + standing instruction); Jev: 0.91 ≥ 0.85 → interrupt; Jev → Voice model (interrupt: explain the mistake); Voice model → TTS (short correction); TTS → You (speaks over you, barge-in).")
            lines.append("Evidence: \(Self.gateRef); \(Self.fallbackRef); \(Self.jevRef).")
            return lines.joined(separator: "\n")
        }

        // MARK: - Working memory entries the run and the islands add

        func endEntries(runs: [Run], systemIslandID: String, ambientIslandID: String) -> [WorkingMemory.CacheEntry] {
            var entries: [WorkingMemory.CacheEntry] = []
            for run in runs {
                let text = """
                # BACKGROUND RUN: \(run.harness) · \(run.model) · \(run.effort) reasoning, \(run.steps.count) tool calls, \(clock(run.duration))
                ## Requested outcome
                \(run.brief)
                ## Answer
                \(run.spoken)
                ## What it did
                \(run.steps.map { "- \(stepLabel($0))" }.joined(separator: "\n"))
                ## Result
                \(changesDetail)
                Written onto the board as the island "\(run.finalLabel)" (\(run.islandID)).
                """
                entries.append(.init(id: DispatchMemoryEntry.id(runID: run.runID), text: text,
                                     source: DispatchMemoryEntry.source, writtenAt: run.ended))
            }
            let t0 = runs[0].started.addingTimeInterval(-70.61)
            let islands: [(String, String, String, Date)] = [
                (systemIslandID, Self.systemTitle,
                 "A flow of the voice lane (Mic, ASR, Smart Turn, Voice model, Release gate, TTS) with Jev in parallel, the work lane (Dispatch, Codex / Claude, Author, Islands), and the dashed PROPOSED · AMBIENT lane from the sketch (Open mic, Standing instruction, interrupt edge). Jev opened: routeTurn → should_respond → safeFallback. Details in entries demo-04-01-pipeline and demo-04-02-jev.",
                 t0.addingTimeInterval(2.6)),
                (Ambient.IDs.sketchIsland, Self.sketchTitle,
                 "The person's Excalidraw sketch: always listening → Jev → voice model, an \"interrupt?\" arrow, a sticky note. Details in entry demo-04-03-sketch.",
                 t0.addingTimeInterval(14)),
                (ambientIslandID, Self.ambientTitle,
                 "Exists/missing rows, and a threshold microworld: one slider (interrupt when Jev is at least this sure, 0.50 to 0.99, start 0.85) with readouts for false interrupts per 10-minute pitch, mistakes missed and a 60 s cool-down. The rates are placeholder curves. Details in entry demo-04-04-ambient.",
                 t0.addingTimeInterval(42.8)),
                (runs[0].islandID, Self.changesTitle,
                 "A table of five changes (change, where, why), a sequence diagram of one interruption (You, Open mic, Jev, Voice model, TTS), and three phase rows. Details in the run entry above.",
                 runs[0].ended),
            ]
            for (id, title, what, at) in islands {
                entries.append(.init(id: PainterMemoryEntry.id(islandID: id),
                                     text: "On the board: \(title)\n\(what)",
                                     source: PainterMemoryEntry.source, writtenAt: at))
            }
            return entries
        }

        func stepLabel(_ step: Run.Step) -> String {
            let input = step.input.values.compactMap { $0 as? String }.first ?? ""
            let result = step.result.count > 160 ? String(step.result.prefix(160)) + "…" : step.result
            return "\(step.tool)\(input.isEmpty ? "" : " (\(input.prefix(80)))"): \(result)"
        }

        // MARK: - Islands (openui-lang, as the author writes them)

        func s(_ text: String) -> String { DemoUI.s(text) }
        func strings(_ items: [String]) -> String { DemoUI.strings(items) }
        func doc(_ lines: [(String, String)]) -> String { DemoUI.doc(lines) }

        var systemIsland: String {
            var lines: [(String, String)] = [
                ("root", "Card([header, chain, proposed, jevH, jev, jevNote, evidence, followUps])"),
                ("header", "CardHeader(\(s(Self.systemTitle)), \(s("From your voice to a spoken reply, and to islands when work goes to an agent. The dashed lane is your sketch on the real diagram.")))"),
            ]
            let nodes: [(id: String, label: String, detail: String, tone: String)] = [
                ("mic", "Mic", "", "neutral"),
                ("asr", "ASR", "Nemotron", "neutral"),
                ("turn", "Smart Turn", "end of turn", "neutral"),
                ("vm", "Voice model", "streams reply", "neutral"),
                ("gate", "Release gate", "speak or drop · LLMProcessor.swift:921", "neutral"),
                ("tts", "TTS", "Nari", "neutral"),
                ("jev", "Jev", "should respond? · in parallel", "accent"),
                ("disp", "Dispatch", "", "neutral"),
                ("agents", "Codex / Claude", "background", "neutral"),
                ("author", "Author", "writes islands", "neutral"),
                ("isl", "Islands", "", "neutral"),
                ("openmic", "Open mic", "PROPOSED · always listening", "warning"),
                ("standing", "Standing instruction", "PROPOSED · \"interrupt if I'm wrong\"", "warning"),
            ]
            var nodeIDs: [String] = []
            for node in nodes {
                let id = "n_\(node.id)"
                nodeIDs.append(id)
                lines.append((id, "FlowNode(\(s(node.id)), \(s(node.label)), \(s(node.detail)), \(s(node.tone)))"))
            }
            let edges: [(from: String, to: String, what: String)] = [
                ("mic", "asr", "audio"), ("asr", "turn", "words"), ("turn", "vm", "the turn"),
                ("vm", "gate", "streamed reply"), ("gate", "tts", "released reply"),
                ("turn", "jev", "the turn, in parallel"), ("jev", "gate", "decides"),
                ("jev", "disp", "background work"), ("disp", "agents", "the brief"),
                ("agents", "author", "the result"), ("author", "isl", "an island"),
                ("openmic", "standing", "PROPOSED · every span"), ("standing", "jev", "PROPOSED · check this span"),
                ("jev", "vm", "PROPOSED · interrupt"),
            ]
            var edgeIDs: [String] = []
            for (index, edge) in edges.enumerated() {
                let id = "e\(index + 1)"
                edgeIDs.append(id)
                lines.append((id, "FlowEdge(\(s(edge.from)), \(s(edge.to)), \(s(edge.what)))"))
            }
            lines.append(("chain", "Flow(\(OpenUILang.list(nodeIDs)), \(OpenUILang.list(edgeIDs)), \(s("Voice to reply, and to islands")))"))
            lines.append(("proposed", "Callout(\(s("warning")), \(s("Proposed · ambient")), \(s("The two warning-toned boxes and the three PROPOSED edges are your sketch: an open mic feeding Jev through a standing instruction, and Jev able to interrupt the voice model. Nothing here is built.")))"))
            lines.append(("jevH", "TextContent(\(s("Opened: Jev")), \(s("small-heavy")))"))
            lines.append(("j1", "FlowNode(\(s("route")), \(s("routeTurn")), \(s("runs beside the voice model")), \(s("neutral")))"))
            lines.append(("j2", "FlowNode(\(s("respond")), \(s("should_respond")), \(s("true or false today")), \(s("neutral")))"))
            lines.append(("j3", "FlowNode(\(s("fallback")), \(s("safeFallback")), \(s("shouldRespond: true · VoiceTurnRouter.swift:101")), \(s("warning")))"))
            lines.append(("je1", "FlowEdge(\(s("route")), \(s("respond")), \(s("the question set")))"))
            lines.append(("je2", "FlowEdge(\(s("respond")), \(s("fallback")), \(s("if Jev fails")))"))
            lines.append(("jev", "Flow([j1, j2, j3], [je1, je2], \(s("Jev, opened")))"))
            lines.append(("jevNote", "Prose(\(s("Jev's question set (VoiceAdapters.swift:2338) asks turn_type, should_respond, context_coverage, request_intelligible, background_session_required and continues_running_task. If Jev fails, safeFallback answers shouldRespond: true, so today a Jev failure speaks.")), [])"))
            lines.append(("evidence", "Evidence(\(strings([Self.gateRef, Self.fallbackRef, Self.jevRef])))"))
            lines.append(("followUps", "FollowUpBlock([f1, f2, f3])"))
            lines.append(("f1", "FollowUpItem(\(s("What does the release gate drop, and when?")))"))
            lines.append(("f2", "FollowUpItem(\(s("What happens if Jev is down?")))"))
            lines.append(("f3", "FollowUpItem(\(s("Which lane does a look-up take?")))"))
            return doc(lines)
        }

        func sketchIsland(id: String) -> CanvasObject {
            func rect(_ id: String, _ x: Int, _ y: Int, _ w: Int, _ h: Int, fill: String = "transparent") -> String {
                ##"{"id":"\##(id)","type":"rectangle","x":\##(x),"y":\##(y),"width":\##(w),"height":\##(h),"strokeColor":"#1971c2","backgroundColor":"\##(fill)","fillStyle":"solid","strokeWidth":2,"roughness":1,"opacity":100,"angle":0,"seed":1,"version":1,"versionNonce":1,"isDeleted":false,"groupIds":[],"boundElements":[],"link":null,"locked":false}"##
            }
            func text(_ id: String, _ x: Int, _ y: Int, _ label: String, size: Int = 20) -> String {
                let escaped = label.replacingOccurrences(of: "\"", with: "\\\"")
                return ##"{"id":"\##(id)","type":"text","x":\##(x),"y":\##(y),"width":\##(label.count * size / 2),"height":\##(size + 5),"strokeColor":"#1971c2","backgroundColor":"transparent","fillStyle":"solid","strokeWidth":1,"roughness":1,"opacity":100,"angle":0,"seed":1,"version":1,"versionNonce":1,"isDeleted":false,"groupIds":[],"boundElements":[],"link":null,"locked":false,"text":"\##(escaped)","originalText":"\##(escaped)","fontSize":\##(size),"fontFamily":1,"textAlign":"left","verticalAlign":"top","baseline":\##(size),"lineHeight":1.25,"containerId":null}"##
            }
            func arrow(_ id: String, _ x: Int, _ y: Int, _ dx: Int, _ dy: Int) -> String {
                ##"{"id":"\##(id)","type":"arrow","x":\##(x),"y":\##(y),"width":\##(abs(dx)),"height":\##(abs(dy)),"strokeColor":"#1971c2","backgroundColor":"transparent","fillStyle":"solid","strokeWidth":2,"roughness":1,"opacity":100,"angle":0,"seed":1,"version":1,"versionNonce":1,"isDeleted":false,"groupIds":[],"boundElements":[],"link":null,"locked":false,"points":[[0,0],[\##(dx),\##(dy)]],"lastCommittedPoint":null,"startBinding":null,"endBinding":null,"startArrowhead":null,"endArrowhead":"arrow"}"##
            }
            let elements = [
                rect("sk-box-mic", 60, 150, 146, 78),
                text("sk-t-mic", 78, 176, "always listening"),
                arrow("sk-a1", 206, 188, 156, -18),
                rect("sk-box-jev", 364, 130, 122, 68),
                text("sk-t-jev", 402, 152, "Jev"),
                arrow("sk-a2", 426, 202, 14, 116),
                text("sk-t-int", 452, 250, "interrupt?"),
                rect("sk-box-vm", 360, 330, 164, 60),
                text("sk-t-vm", 378, 348, "voice model"),
                rect("sk-note", 560, 300, 150, 120, fill: "#fff3bf"),
                text("sk-t-note", 570, 310, "if I say something wrong while pitching, cut in and explain", size: 14),
            ]
            return CanvasObject(
                id: id, kind: .island, frame: BoardRect(x: 1040, y: 40, width: 720, height: 480),
                label: Self.sketchTitle, revision: 1, author: .user,
                island: .init(minimized: false, islandType: "excalidraw",
                              scene: IslandScene(elementsJSON: "[" + elements.joined(separator: ",") + "]")))
        }

        var ambientIsland: String {
            let t = Self.startThreshold
            let fn = "const t = i.thr; "
                + "return { falseInterrupts: 6 * Math.pow(1 - t, 2) * 10, missed: Math.pow((t - 0.5) / 0.5, 2) * 100, cooldown: 60 };"
            let assumptions = [
                "False interrupts per 10-minute pitch: 6 × (1 − t)² × 10. Placeholder curve.",
                "Share of real mistakes missed: ((t − 0.5) / 0.5)². Placeholder curve.",
                "Cool-down between interrupts: 60 s.",
            ]
            let summary = String(format: "At a threshold of %.2f the placeholder curves give about %.1f false interrupts per 10-minute pitch and about %d%% of real mistakes missed. Raise the threshold and the false interrupts fall while the misses rise.",
                                 t, Self.falseInterrupts(t), Int(Self.missed(t).rounded()))
            return doc([
                ("root", "Card([header, statusH, status, wrongH, world, placeholder, evidence, followUps])"),
                ("header", "CardHeader(\(s(Self.ambientTitle)), \(s("What already exists, what is missing, and the cost of being wrong in front of an audience.")))"),
                ("statusH", "TextContent(\(s("What exists, what is missing")), \(s("small-heavy")))"),
                ("status", "ListBlock([x1, m1, m2, m3, m4])"),
                ("x1", "TaggedItem(\(s("Exists")), \(s("Jev runs beside the voice model and the release gate can drop a reply (LLMProcessor.swift:921).")), \(s("good")))"),
                ("m1", "TaggedItem(\(s("Missing")), \(s("An open mic between turns.")), \(s("warning")))"),
                ("m2", "TaggedItem(\(s("Missing")), \(s("A standing instruction Jev checks every span against.")), \(s("warning")))"),
                ("m3", "TaggedItem(\(s("Missing")), \(s("A silent fallback: today a Jev failure speaks (VoiceTurnRouter.swift:101, safeFallback has shouldRespond true).")), \(s("warning")))"),
                ("m4", "TaggedItem(\(s("Missing")), \(s("A threshold on Jev's confidence, not a yes/no.")), \(s("warning")))"),
                ("wrongH", "TextContent(\(s("What if Jev is wrong?")), \(s("small-heavy")))"),
                ("in_thr", "WorldInput(\(s("thr")), \(s("Interrupt when Jev is at least this sure")), 0.5, 0.99, 0.01, \(String(format: "%.2f", t)), \(s("")))"),
                ("out_fi", "WorldReadout(\(s("falseInterrupts")), \(s("False interrupts (placeholder)")), \(s("per 10-minute pitch")))"),
                ("out_miss", "WorldReadout(\(s("missed")), \(s("Mistakes missed (placeholder)")), \(s("% of real ones")))"),
                ("out_cd", "WorldReadout(\(s("cooldown")), \(s("Cool-down")), \(s("s between interrupts")))"),
                ("sweep", "WorldChart(\(s("thr")), \(strings(["falseInterrupts", "missed"])))"),
                ("world", "World(\(s("The threshold")), [in_thr], [out_fi, out_miss, out_cd], \(s(fn)), [], \(s("how the interruption sounds, whether it waits for a pause, and any measured rates")), \(s("placeholder")), \(strings(["How Canvas works island", Self.gateRef, Self.fallbackRef])), \(strings(assumptions)), \(s(summary)), sweep)"),
                ("placeholder", "Callout(\(s("warning")), \(s("Placeholder curves")), \(s("The false-interrupt and miss rates are placeholder curves until measured on recorded pitches. They show the shape of the trade-off, not its numbers.")))"),
                ("evidence", "Evidence(\(strings(["How Canvas works island", Self.gateRef, Self.fallbackRef])))"),
                ("followUps", "FollowUpBlock([f1, f2, f3])"),
                ("f1", "FollowUpItem(\(s("What does the interruption sound like?")))"),
                ("f2", "FollowUpItem(\(s("Can it wait for a pause instead of cutting me off?")))"),
                ("f3", "FollowUpItem(\(s("How do we test this without a live pitch?")))"),
            ])
        }

        var changesIsland: String {
            var lines: [(String, String)] = [
                ("root", "Card([header, table, oneH, seq, phasesH, phases, evidence, followUps])"),
                ("header", "CardHeader(\(s(Self.changesTitle)), \(s("Five changes in three phases. Nothing interrupts anyone until phase three.")))"),
                ("table", "Table([c_change, c_where, c_why])"),
                ("c_change", "Col(\(s("Change")), \(strings(Self.changes.map(\.change))))"),
                ("c_where", "Col(\(s("Where")), \(strings(Self.changes.map(\.place))))"),
                ("c_why", "Col(\(s("Why")), \(strings(Self.changes.map(\.why))))"),
                ("oneH", "TextContent(\(s("One interruption")), \(s("small-heavy")))"),
                ("lanes", strings(["You", "Open mic", "Jev", "Voice model", "TTS"])),
                ("s1", "SequenceMessage(\(s("You")), \(s("Open mic")), \(s("pitch audio, continuous")), \(s("")))"),
                ("s2", "SequenceMessage(\(s("Open mic")), \(s("Jev")), \(s("span + standing instruction")), \(s("")))"),
                ("s3", "SequenceMessage(\(s("Jev")), \(s("Jev")), \(s("0.91 ≥ 0.85 → interrupt")), \(s("")))"),
                ("s4", "SequenceMessage(\(s("Jev")), \(s("Voice model")), \(s("interrupt: explain the mistake")), \(s("")))"),
                ("s5", "SequenceMessage(\(s("Voice model")), \(s("TTS")), \(s("short correction")), \(s("")))"),
                ("s6", "SequenceMessage(\(s("TTS")), \(s("You")), \(s("speaks over you (barge-in)")), \(s("")))"),
                ("seq", "Sequence(lanes, [s1, s2, s3, s4, s5, s6])"),
                ("phasesH", "TextContent(\(s("Phases")), \(s("small-heavy")))"),
                ("phases", "ListBlock([p1, p2, p3])"),
            ]
            for (index, phase) in Self.phases.enumerated() {
                lines.append(("p\(index + 1)", "TaggedItem(\(s(phase.name)), \(s(phase.what)), \(s("accent")))"))
            }
            lines.append(("evidence", "Evidence(\(strings([Self.gateRef, Self.fallbackRef, Self.jevRef, "Sources/CanvasCore/Processors/ASRProcessor.swift"])))"))
            lines.append(("followUps", "FollowUpBlock([f1, f2])"))
            lines.append(("f1", "FollowUpItem(\(s("Which change ships first?")))"))
            lines.append(("f2", "FollowUpItem(\(s("How long is the cool-down, and why?")))"))
            return doc(lines)
        }
    }
}
#endif
