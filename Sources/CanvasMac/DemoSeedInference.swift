#if DEBUG
// Demo boards carry paths on the owner's Mac: debug builds only.
import Base
import KnowledgeBase
import Foundation

/// Every claim is grounded in the board directory's `evidence.json`; the talks do not explain decode vs prefill in memory-vs-compute terms, so the board does not either.
extension DemoSeed {

    // MARK: - The spec

    static var inference: DemoBoardSpec? {
        DemoBoardSpec(key: "inference", owned: [Inference.end],
                      ownedFiles: videoJob(Inference.IDs.videoJob).map { [$0.directory] } ?? [],
                      build: Inference.build)
    }

    enum Inference {
        static let end = DemoBoardIdentity(
            boardID: UUID(uuidString: "D5EED002-0000-4000-8000-000000000002")!,
            sessionID: UUID(uuidString: "D5EED002-0000-4000-8000-0000000000A2")!,
            name: "Demo 2 · Inference engineering from two talks")
        static let boardDirectory = "/Users/marmikpandya/canvas-demo-videos/inference-engineering"
        static let videoFile = "inference-engineering.mp4"

        enum IDs {
            static let talksRun = UUID(uuidString: "D5EED002-0000-4000-8000-00000000B001")!
            static let videoRun = UUID(uuidString: "D5EED002-0000-4000-8000-00000000B002")!
            static let conceptJob = UUID(uuidString: "D5EED002-0000-4000-8000-00000000C001")!
            static let decodeJob = UUID(uuidString: "D5EED002-0000-4000-8000-00000000C002")!
            static let addedJob = UUID(uuidString: "D5EED002-0000-4000-8000-00000000C003")!
            static let videoJob = UUID(uuidString: "D5EED002-0000-4000-8000-00000000C004")!
        }

        static func build(now: Date) throws -> [SeedBoard] {
            let directory = URL(fileURLWithPath: boardDirectory, isDirectory: true)
            let evidence = try Evidence.load(from: directory.appendingPathComponent("evidence.json"))
            let chapters = try JSONDecoder().decode([Chapter].self,
                                                    from: Data(contentsOf: directory.appendingPathComponent("chapters.json")))
            let narration = try String(contentsOf: directory.appendingPathComponent("narration.txt"), encoding: .utf8)
            let mp4 = directory.appendingPathComponent(videoFile)
            guard FileManager.default.fileExists(atPath: mp4.path) else {
                throw BuildError.missing(mp4.path)
            }
            let video = videoJob(IDs.videoJob)
            let content = Content(evidence: evidence, chapters: chapters, narration: narration,
                                  videoSrc: video?.src ?? "")
            let t0 = now.addingTimeInterval(-20 * 60)

            let runs = content.runs(t0: t0)
            let conceptID = "answer-\(IDs.conceptJob.uuidString.lowercased())"
            let addedID = "answer-\(IDs.addedJob.uuidString.lowercased())"

            var board = SeedBoard(
                identity: end, cwd: boardDirectory, createdAt: t0.addingTimeInterval(-30),
                orientation: content.orientation,
                memory: content.contextEntries(at: t0) + content.endEntries(runs: runs, conceptID: conceptID, addedID: addedID))
            board.events = turns(Content.beats, from: t0)
            for run in runs {
                let built = DemoSeed.build(run: run, boardID: end.boardID, sessionID: end.sessionID, cwd: boardDirectory)
                board.events += built.events
                board.activity += built.activity
            }
            let conceptAt = t0.addingTimeInterval(36 + 2.1)
            board.events.append((conceptAt, .canvasObjectCreated(payload(content.conceptIsland(id: conceptID, at: conceptAt, tailored: false, amendments: [])))))
            let tailoredAt = t0.addingTimeInterval(60 + 1.9)
            board.events.append((tailoredAt, .canvasObjectUpdated(payload(content.conceptIsland(id: conceptID, at: tailoredAt, tailored: true, amendments: [])))))
            board.events.append((tailoredAt.addingTimeInterval(0.3), .canvasObjectCreated(payload(content.addedIsland(id: addedID, at: tailoredAt)))))
            let decodeAt = t0.addingTimeInterval(84 + 0.65)
            let amendment = IslandDocument.Amendment(
                jobID: IDs.decodeJob.uuidString.lowercased(), question: Content.decodeQuestion,
                anchorBlockID: "n_dec", revision: 3, at: decodeAt, closedByAgent: true)
            board.events.append((decodeAt, .canvasObjectUpdated(payload(content.conceptIsland(id: conceptID, at: decodeAt, tailored: true, amendments: [amendment])))))
            board.events.append((t0.addingTimeInterval(150), .conversationEnded(by: .user)))
            board.conversationSummary = content.conversationSummary
            if let video {
                board.files = [(source: mp4, destination: video.directory.appendingPathComponent("video.mp4"))]
            }
            return [board]
        }

        enum BuildError: Error, CustomStringConvertible {
            case missing(String)
            var description: String {
                switch self {
                case let .missing(path): "no file at \(path)"
                }
            }
        }
    }

}

// MARK: - The board directory's files, and what the board says from them

extension DemoSeed.Inference {

    struct Evidence: Decodable {
        struct Source: Decodable {
            let title: String
            let url: String
            let transcript: String
        }
        struct Claim: Decodable {
            let scene: String
            let claim: String
            let source: String
            let t: String
            let quote: String
        }
        let sources: [String: Source]
        let claims: [Claim]

        static func load(from url: URL) throws -> Evidence {
            try JSONDecoder().decode(Evidence.self, from: Data(contentsOf: url))
        }
    }

    struct Chapter: Decodable {
        let title: String
        let startS: Double
        let endS: Double
        let sourceTalk: String
        let sourceTimestamp: String

        enum CodingKeys: String, CodingKey {
            case title
            case startS = "start_s"
            case endS = "end_s"
            case sourceTalk = "source_talk"
            case sourceTimestamp = "source_timestamp"
        }
    }

    struct Content {
        let evidence: Evidence
        let chapters: [Chapter]
        let narration: String
        let videoSrc: String

        init(evidence: Evidence, chapters: [Chapter], narration: String, videoSrc: String) {
            self.evidence = evidence
            self.chapters = chapters
            self.narration = narration
            self.videoSrc = videoSrc
        }

        // MARK: - Figures

        var ben: Evidence.Source? { evidence.sources["BEN"] }
        var ls: Evidence.Source? { evidence.sources["LS"] }
        func claims(_ scene: String) -> [Evidence.Claim] { evidence.claims.filter { $0.scene == scene } }
        func talk(_ key: String) -> String { key == "BEN" ? "Talk A" : "Talk B" }
        func cite(_ claim: Evidence.Claim) -> String { "\(talk(claim.source)) \(claim.t)" }
        var videoLength: String { DemoSeed.clock(chapters.last?.endS ?? 0) }
        func stamp(_ seconds: Double) -> String { DemoSeed.clock(seconds) }
        var narrationText: String {
            narration.replacingOccurrences(of: "\n\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        static let steps: [(id: String, name: String, detail: String, scene: String)] = [
            ("tok", "Tokenise", "text becomes tokens; priced and measured per token", "tokenise"),
            ("pre", "Prefill", "the whole input in one set of GPUs; creates the KV cache; first token", "prefill"),
            ("dec", "Decode + KV cache", "one token per forward pass; memory is the bottleneck at scale", "decode"),
            ("bat", "Batching", "batch size trades throughput against latency", "batching"),
            ("smp", "Sampling", "each token chosen from the distribution over the logits", "sampling"),
        ]

        // MARK: - Orientation (the working memory's disk)

        /// Must stay under `WorkingMemory.maxVoiceDiskCharacters`.
        var orientation: String {
            """
            # What this board is
            A demo board that breaks down inference engineering from two talks: Talk A, "\(ben?.title ?? "Inference Engineering")" (Ben Dicken), and Talk B, "\(ls?.title ?? "Next 100x in AI")" (Philip Kiely and Ali Taha, Latent Space). Every claim on the board is quoted from one of the talks with a timestamp (entry demo-02-claims). A \(videoLength) video with \(chapters.count) chapters was made from the same claims.

            # What the talks say, and what they do not
            The talks say: text becomes tokens and APIs charge per token; prefill runs the whole input on one set of GPUs, creates the KV cache and gives the first token; decode runs on a separate set of GPUs and generates one token per forward pass; the KV cache is how a request remembers where it is; at scale memory is the bottleneck and moving KV cache between nodes slows decode, so new hardware leans into VRAM bandwidth; batch size is a throughput-versus-latency dial, so there are two tokens-per-second numbers; each token is sampled from the logits and temperature zero is not deterministic. Levers: quantization, speculative decoding, KV cache reuse and cache-aware routing.
            The talks do not say that prefill is compute-bound, or that decode is memory-bound because it reads the whole KV cache. Do not say either. If asked why decode is the slow part, answer with what the talks say: one token per forward pass, memory as the bottleneck at scale, VRAM bandwidth, and the batch-size trade.

            # What is real, what is a placeholder
            - The two talks, their claims and timestamps: real, from the transcripts in the board directory.
            - The video and its chapters: real, in the board directory (inference-engineering.mp4, chapters.json).
            - "What you added" (a PDF and notes the owner dropped): a labelled placeholder; nothing was attached in the demo.
            - The batch-size figures in the Decode answer: from Talk B's 30–40 versus 300–400 tokens per second example, not measured here.

            # Introducing the board to someone new
            Say in two or three sentences what the board is: two talks on inference engineering, a five-step breakdown of where the time goes, and a short video with a chapter per step. Then offer what they can ask, for example: "what do the two talks agree on", "why is decode the slow step", "what does speculative decoding change", or "play the batching chapter". Answer from the entries below; they hold every claim on the board.
            """
        }

        // MARK: - Working memory entries

        func contextEntries(at date: Date) -> [WorkingMemory.CacheEntry] {
            [
                .init(id: "demo-01-talks", text: talksEntry,
                      source: "two talks · transcripts in the board directory", writtenAt: date),
                .init(id: "demo-02-claims", text: claimsEntry,
                      source: "evidence.json · claims quoted with timestamps", writtenAt: date),
                .init(id: "demo-03-explainer", text: explainerEntry,
                      source: "the five-step explainer, from the claims", writtenAt: date),
                .init(id: "demo-04-what-you-added", text: addedEntry,
                      source: "what you added · placeholder", writtenAt: date),
                .init(id: "demo-05-video", text: videoEntry,
                      source: "chapters.json and narration.txt in the board directory", writtenAt: date),
            ]
        }

        var talksEntry: String {
            """
            # THE TWO TALKS (transcripts in \(DemoSeed.Inference.boardDirectory))
            - Talk A: "\(ben?.title ?? "")" · Ben Dicken · \(ben?.url ?? "") · transcript \(ben?.transcript ?? "").
            - Talk B: "\(ls?.title ?? "")" · Philip Kiely and Ali Taha, Latent Space · \(ls?.url ?? "") · transcript \(ls?.transcript ?? "").
            Where they agree: decode is one token per forward pass and the KV cache carries the request's state (A 33:12, B 5:34); memory is what binds at scale (A 28:50 on VRAM bandwidth, B 1:37:19 on memory as the bottleneck); holding the KV cache lets a later request skip part of prefill (A 33:38, B 3:04).
            Where they differ in emphasis: Talk A talks hardware and weights (4-bit trillion-parameter model is 500 GB, VRAM bandwidth); Talk B talks serving (disaggregated prefill and decode, batch size versus latency, two tokens-per-second numbers, speculative decoding, stacking 2x gains to 8x).
            """
        }

        var claimsEntry: String {
            var lines = ["# CLAIMS FROM THE TALKS, WITH TIMESTAMPS (Talk A = Ben Dicken, Talk B = Latent Space)"]
            for step in Self.steps + [("lev", "Levers", "", "levers")] {
                lines.append("## \(step.name)")
                for claim in claims(step.scene) {
                    lines.append("- \(claim.claim) (\(cite(claim)): \"\(claim.quote)\")")
                }
            }
            return lines.joined(separator: "\n")
        }

        var explainerEntry: String {
            var lines = ["# THE FIVE-STEP EXPLAINER (island \"\(Self.conceptTitle)\")"]
            for (index, step) in Self.steps.enumerated() {
                lines.append("\(index + 1). \(step.name): \(step.detail).")
            }
            lines.append("Under Decode, the owner asked why it is the slow part and not prefill. The answer given, from the talks only: decode makes one token per forward pass (B 5:34); at scale memory is the bottleneck and KV cache transfers between nodes slow decode (B 1:37:19); that is why new inference hardware leans hard into VRAM bandwidth (A 28:50); batch size is set for throughput versus latency (B 6:33), so pushing one user from 30–40 to 300–400 tokens per second means a reasonably small batch tuned for latency (B 37:07). The talks do not explain it as memory-bound versus compute-bound; the board does not claim that.")
            lines.append("The batch slider under Decode is illustrative: the shape follows Talk B's trade (whole-GPU tokens per second up, per-user tokens per second down as the batch grows); the numbers are not measured.")
            return lines.joined(separator: "\n")
        }

        var addedEntry: String {
            """
            # WHAT YOU ADDED (PLACEHOLDER)
            In the scripted demo the owner drops a PDF (the PagedAttention paper) and pastes notes at beat 3, and says they are a backend engineer who knows caching. In this seed nothing is attached: the island "\(Self.addedTitle)" is a labelled placeholder. Do not quote the paper or the notes; say they are placeholders. What was used from the owner's line: skip cache basics (hit rates, eviction, why recomputing is expensive) and explain the KV cache as a cache of work already done.
            """
        }

        var videoEntry: String {
            var lines = ["# THE VIDEO (\(DemoSeed.Inference.videoFile), \(videoLength), \(chapters.count) chapters; island \"\(Self.videoTitle)\")"]
            for (index, chapter) in chapters.enumerated() {
                lines.append("\(index + 1). \(chapter.title): \(stamp(chapter.startS))–\(stamp(chapter.endS)) · \(chapter.sourceTimestamp).")
            }
            lines.append("Narration: \(narrationText)")
            return lines.joined(separator: "\n")
        }

        // MARK: - The conversation

        static let decodeQuestion = "Why is this the slow part, and not prefill?"

        static let beats: [Beat] = [
            Beat(at: 0, you: "Here are two talks on inference engineering. Watch them for me.",
                 canvas: "Reading both talks now.", firstAudio: 0.43),
            Beat(at: 36, you: "Break down inference engineering for me.",
                 canvas: "Five steps. Most of the time goes in the middle one, decode.", firstAudio: 0.46),
            Beat(at: 60, you: "Here's the PagedAttention paper and my notes. I'm a backend engineer, I know caching well. Use this.",
                 canvas: "Got it. Since you know caching, I'll skip that and explain the KV cache as a cache.", firstAudio: 0.44),
            Beat(at: 84, you: decodeQuestion,
                 canvas: "Because it makes one token per forward pass, and at scale memory is the bottleneck. Try the batch slider.", firstAudio: 0.47),
            Beat(at: 100, you: "Make me a short video explaining it.",
                 canvas: "Making a two-minute video with a chapter for each step.", firstAudio: 0.45),
            Beat(at: 146, you: "",
                 canvas: "The video is ready. Chapter three is the decode part.", firstAudio: 0.9),
        ]

        var conversationSummary: String {
            """
            The owner pasted two talks on inference engineering and asked Canvas to watch them; a Codex agent (gpt-5.6-terra) read both transcripts and the Two talks island lists their claims with timestamps. They then asked for a breakdown, and Canvas drew Inference, step by step: five steps (tokenise, prefill, decode with the KV cache, batching, sampling), each line a claim from the talks. At beat 3 they dropped the PagedAttention paper and notes and said they know caching, so the same island was amended in place to skip cache basics and explain the KV cache as a cache of work already done; What you added is a placeholder in this seed. They highlighted Decode and asked why it is the slow part and not prefill; the anchored answer says what the talks say (one token per forward pass, memory as the bottleneck at scale, VRAM bandwidth, the batch-size trade) with an illustrative batch slider. Finally they asked for a short video; a Claude agent (Sonnet) made a \(videoLength) video with \(chapters.count) chapters, and the Video island plays it with the chapter list.
            """
        }

        // MARK: - The two background runs

        typealias Run = DemoSeed.Run
        typealias Beat = DemoSeed.Beat

        func runs(t0: Date) -> [Run] {
            typealias Step = Run.Step
            let benTranscript = ben?.transcript ?? "transcript-ben-dicken-N_Nqlt8Z8kg.txt"
            let lsTranscript = ls?.transcript ?? "transcript-latent-space-7PSXtru6mmY.txt"
            let claimCount = evidence.claims.count
            let talksRun = Run(
                runID: IDs.talksRun, verb: .codex, model: DemoSeed.codexModel, effort: "Model default",
                brief: "read both talks and extract their claims with timestamps",
                started: t0.addingTimeInterval(0.61), duration: 35,
                steps: [
                    Step(said: "Reading the first talk's transcript.",
                         tool: "Read", input: ["file_path": "\(DemoSeed.Inference.boardDirectory)/\(benTranscript)"],
                         result: "Talk A: \(ben?.title ?? ""). Transcript read.", at: 3),
                    Step(said: "Reading the second talk's transcript.",
                         tool: "Read", input: ["file_path": "\(DemoSeed.Inference.boardDirectory)/\(lsTranscript)"],
                         result: "Talk B: \(ls?.title ?? ""). Transcript read.", at: 8),
                    Step(said: "Pulling the claims about tokens, prefill, decode and the KV cache.",
                         tool: "Bash", input: ["command": "grep -n -i 'kv cache\\|forward pass\\|prefill\\|tokens per second' \(benTranscript) \(lsTranscript)"],
                         result: claims("decode").map { "\(cite($0)): \"\($0.quote)\"" }.joined(separator: "\n"), at: 14),
                    Step(said: "Pulling the claims about batching and sampling.",
                         tool: "Bash", input: ["command": "grep -n -i 'batch\\|throughput\\|latency\\|temperature\\|logit' \(lsTranscript)"],
                         result: (claims("batching") + claims("sampling")).map { "\(cite($0)): \"\($0.quote)\"" }.joined(separator: "\n"), at: 20),
                    Step(said: "Pulling the levers each talk names.",
                         tool: "Bash", input: ["command": "grep -n -i 'quantiz\\|speculative\\|8x\\|cach' \(benTranscript) \(lsTranscript)"],
                         result: claims("levers").map { "\(cite($0)): \"\($0.quote)\"" }.joined(separator: "\n"), at: 26),
                    Step(said: "Writing the claim list with timestamps.",
                         tool: "Write", input: ["file_path": "\(DemoSeed.Inference.boardDirectory)/evidence.json"],
                         result: "\(claimCount) claims across six scenes, each with source, timestamp and quote.", at: 31),
                ],
                spoken: "Both talks are read. \(claimCount) claims with timestamps; they agree that decode is one token per forward pass and that memory is what binds at scale.",
                detail: claimsEntry,
                authored: talksIsland,
                finalLabel: Self.talksTitle,
                frame: BoardRect(x: 40, y: 170, width: 560, height: 760))

            let videoSteps: [Step] = [
                Step(said: "Reading the explainer and the claim list.",
                     tool: "Read", input: ["file_path": "\(DemoSeed.Inference.boardDirectory)/evidence.json"],
                     result: "\(claimCount) claims with timestamps.", at: 2),
                Step(said: "Writing one scene per step.",
                     tool: "Write", input: ["file_path": "\(DemoSeed.Inference.boardDirectory)/storyboard.md"],
                     result: chapters.map(\.title).joined(separator: " · "), at: 8),
                Step(said: "Writing the narration from the claims only.",
                     tool: "Write", input: ["file_path": "\(DemoSeed.Inference.boardDirectory)/narration.txt"],
                     result: String(narrationText.prefix(200)) + "…", at: 15),
                Step(said: "Recording the narration.",
                     tool: "Bash", input: ["command": "python3 build_compositions.py --narrate narration.txt --out audio.mp3"],
                     result: "audio.mp3 written; word timestamps in word-timestamps.json.", at: 22),
                Step(said: "Rendering the scenes.",
                     tool: "Bash", input: ["command": "python3 build_compositions.py --render --out \(DemoSeed.Inference.videoFile)"],
                     result: "\(DemoSeed.Inference.videoFile) rendered, \(videoLength).", at: 34),
                Step(said: "Writing the chapters.",
                     tool: "Write", input: ["file_path": "\(DemoSeed.Inference.boardDirectory)/chapters.json"],
                     result: chapters.map { "\($0.title) \(stamp($0.startS))–\(stamp($0.endS))" }.joined(separator: " · "), at: 41),
            ]
            let videoRun = Run(
                runID: IDs.videoRun, verb: .claude, model: DemoSeed.claudeModel, effort: "Medium",
                brief: "make a short video explaining inference, one chapter per step, citing the talks",
                started: t0.addingTimeInterval(100.61), duration: 45,
                steps: videoSteps,
                spoken: "The video is ready. \(chapters.count) chapters, \(videoLength); chapter three is the decode part.",
                detail: videoEntry,
                authored: videoIsland,
                finalLabel: Self.videoTitle,
                frame: BoardRect(x: 1420, y: 170, width: 620, height: 760))
            return [talksRun, videoRun]
        }

        // MARK: - Working memory entries for the finished board

        func endEntries(runs: [Run], conceptID: String, addedID: String) -> [WorkingMemory.CacheEntry] {
            var entries: [WorkingMemory.CacheEntry] = []
            for run in runs {
                let steps = run.steps.count
                let text = """
                # BACKGROUND RUN: \(run.harness) · \(run.model) · \(run.effort) reasoning, \(steps) tool calls, \(DemoSeed.clock(run.duration))
                ## Requested outcome
                \(run.brief)
                ## Answer
                \(run.spoken)
                ## What it did
                \(run.steps.map { "- \(stepLabel($0))" }.joined(separator: "\n"))
                ## Result
                Written onto the board as the island "\(run.finalLabel)" (\(run.islandID)).
                """
                entries.append(.init(id: DispatchMemoryEntry.id(runID: run.runID), text: text,
                                     source: DispatchMemoryEntry.source, writtenAt: run.ended))
            }
            let conceptAt = runs[0].ended.addingTimeInterval(3)
            let islands: [(String, String, Date)] = [
                (runs[0].islandID, runs[0].finalLabel, runs[0].ended),
                (conceptID, Self.conceptTitle, conceptAt),
                (addedID, Self.addedTitle, conceptAt.addingTimeInterval(24)),
                (runs[1].islandID, runs[1].finalLabel, runs[1].ended),
            ]
            let what: [String: String] = [
                runs[0].islandID: "The two talks with their links, the main claims of each with timestamps, where they agree and where they differ. Claims in entry demo-02-claims.",
                conceptID: "A flow of five steps (tokenise, prefill, decode + KV cache, batching, sampling), a tailored callout, a KV cache term, and under Decode the anchored answer to \"\(Self.decodeQuestion)\" with an illustrative batch slider. Details in entry demo-03-explainer.",
                addedID: "A labelled placeholder for the PDF and notes from beat 3, and the line about skipping cache basics. Entry demo-04-what-you-added.",
                runs[1].islandID: "The \(videoLength) video with its transcript, and the \(chapters.count) chapters with their times and the talk timestamps behind each. Entry demo-05-video.",
            ]
            for (id, title, at) in islands {
                entries.append(.init(id: PainterMemoryEntry.id(islandID: id),
                                     text: "On the board: \(title)\n\(what[id] ?? "")",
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

        static let talksTitle = "Two talks on inference"
        static let conceptTitle = "Inference, step by step"
        static let addedTitle = "What you added"
        static let videoTitle = "Inference in two minutes"

        var talksIsland: String {
            var lines: [(String, String)] = [
                ("root", "Card([header, talks, claimsH, claims, agreeH, agree, differH, differ, evidence, followUps])"),
                ("header", "CardHeader(\(s(Self.talksTitle)), \(s("What each one claims, with timestamps.")))"),
                ("talks", "ListBlock([ta, tb])"),
                ("ta", "TaggedItem(\(s("Talk A")), \(s("\(ben?.title ?? "") · Ben Dicken")), \(s("accent")))"),
                ("tb", "TaggedItem(\(s("Talk B")), \(s("\(ls?.title ?? "") · Philip Kiely, Ali Taha · Latent Space")), \(s("accent")))"),
                ("claimsH", "TextContent(\(s("Main claims")), \(s("small-heavy")))"),
            ]
            let main: [(String, Evidence.Claim?)] = [
                ("Tokens", claims("tokenise").first),
                ("Prefill", claims("prefill").first),
                ("Decode", claims("decode").first { $0.claim.contains("one token") }),
                ("KV cache", claims("decode").first { $0.source == "BEN" && $0.claim.contains("remembers") }),
                ("Memory", claims("decode").first { $0.claim.contains("bottleneck") }),
                ("Batching", claims("batching").first),
                ("Sampling", claims("sampling").last),
            ]
            var ids: [String] = []
            for (index, item) in main.enumerated() {
                guard let claim = item.1 else { continue }
                let id = "c\(index + 1)"
                ids.append(id)
                lines.append((id, "TaggedItem(\(s(item.0)), \(s("\(claim.claim) (\(cite(claim)))")))"))
            }
            lines.append(("claims", "ListBlock(\(OpenUILang.list(ids)))"))
            lines.append(("agreeH", "TextContent(\(s("Where they agree")), \(s("small-heavy")))"))
            lines.append(("agree", "ListBlock([g1, g2, g3])"))
            lines.append(("g1", "TaggedItem(\(s("Decode")), \(s("One token per forward pass, and the KV cache carries where the request is (A 33:12, B 5:34).")), \(s("good")))"))
            lines.append(("g2", "TaggedItem(\(s("Memory")), \(s("What binds at scale: memory is the bottleneck (B 1:37:19), and VRAM bandwidth is critical (A 28:50).")), \(s("good")))"))
            lines.append(("g3", "TaggedItem(\(s("Reuse")), \(s("Holding the KV cache lets a later request skip part of prefill (A 33:38, B 3:04).")), \(s("good")))"))
            lines.append(("differH", "TextContent(\(s("Where they differ in emphasis")), \(s("small-heavy")))"))
            lines.append(("differ", "ListBlock([d1, d2])"))
            lines.append(("d1", "TaggedItem(\(s("Talk A")), \(s("Hardware and weights: a trillion-parameter model at 4 bits is 500 GB (17:04); VRAM bandwidth (28:50).")))"))
            lines.append(("d2", "TaggedItem(\(s("Talk B")), \(s("Serving: disaggregated prefill and decode (3:41), batch size versus latency (6:33), two tokens-per-second numbers (35:49), speculative decoding (5:41), three 2x gains stack to 8x (36:42).")))"))
            lines.append(("evidence", "Evidence(\(strings([ben?.url ?? "", ls?.url ?? ""].filter { !$0.isEmpty })))"))
            lines.append(("followUps", "FollowUpBlock([f1, f2])"))
            lines.append(("f1", "FollowUpItem(\(s("Break down inference engineering for me")))"))
            lines.append(("f2", "FollowUpItem(\(s("What do they say about speculative decoding?")))"))
            return doc(lines)
        }

        func conceptIsland(id: String, at: Date, tailored: Bool, amendments: [IslandDocument.Amendment]) -> CanvasObject {
            var lines: [(String, String)] = []
            var children = ["header", "flow"]
            if tailored { children.append("tailored") }
            children.append("kv")
            if !amendments.isEmpty { children += ["askH", "why", "batch", "batchNote"] }
            children += ["evidence", "followUps"]
            lines.append(("root", "Card(\(OpenUILang.list(children)))"))
            lines.append(("header", "CardHeader(\(s(Self.conceptTitle)), \(s("Where the time goes when a model answers, in the talks' own words." + (tailored ? " Tailored to what you told me." : ""))))"))
            var nodes: [String] = []
            for step in Self.steps {
                let node = "n_\(step.id)"
                nodes.append(node)
                let tone = step.id == "dec" ? "accent" : "neutral"
                lines.append((node, "FlowNode(\(s(step.id)), \(s(step.name)), \(s(step.detail)), \(s(tone)))"))
            }
            var edges: [String] = []
            let carries = ["tokens", "KV cache, first token", "one token per pass", "batched tokens"]
            for index in 0..<(Self.steps.count - 1) {
                let edge = "e\(index + 1)"
                edges.append(edge)
                lines.append((edge, "FlowEdge(\(s(Self.steps[index].id)), \(s(Self.steps[index + 1].id)), \(s(carries[index])))"))
            }
            lines.append(("flow", "Flow(\(OpenUILang.list(nodes)), \(OpenUILang.list(edges)), \(s("Tokens in, tokens out")))"))
            if tailored {
                lines.append(("tailored", "Callout(\(s("good")), \(s("Using what you gave me")), \(s("Skipped what you already know (cache hit rates, eviction, why recomputing is expensive). The paper and your notes are placeholders in this demo; nothing from them is quoted.")))"))
            }
            lines.append(("kvTerm", "Term(\(s("KV cache")), \(s("The keys and values the model already computed for every earlier token, kept so it does not recompute them. It is how a request remembers where it is (A 33:12), and it grows with every token.")))"))
            let kvText = tailored
                ? "Prefill runs the whole input on one set of GPUs, creates the KV cache and gives the first token (B 3:44). Decode then makes one token per forward pass (B 5:34), often on a separate set of GPUs (B 3:41). Think of the KV cache as a per-request cache of work already done: a later request can hold on to it and skip part of prefill (A 33:38)."
                : "Prefill runs the whole input on one set of GPUs, creates the KV cache and gives the first token (B 3:44). Decode then makes one token per forward pass (B 5:34), often on a separate set of GPUs (B 3:41), and the KV cache is how it remembers where it is (A 33:12)."
            lines.append(("kv", "Prose(\(s(kvText)), [kvTerm])"))
            if !amendments.isEmpty {
                lines.append(("askH", "TextContent(\(s("Under Decode · you asked: \(Self.decodeQuestion)")), \(s("small-heavy")))"))
                lines.append(("why", "Prose(\(s("What the talks say: decode generates one token at a time, one forward pass each (B 5:34). At scale more and more memory is the bottleneck, and moving KV cache between nodes slows decode (B 1:37:19); that is why new inference hardware leans hard into VRAM bandwidth (A 28:50). Batch size is set for throughput versus latency (B 6:33), so there are two tokens-per-second numbers: the total out of the GPU and the speed one user sees (B 35:49). To take one user from 30–40 to 300–400 tokens per second you run a reasonably small batch tuned for latency (B 37:07).")), [])"))
                lines.append(("in_batch", "WorldInput(\(s("batch")), \(s("Batch size (requests per step)")), 1, 128, 1, 32, \(s("requests")))"))
                lines.append(("out_gpu", "WorldReadout(\(s("gpu")), \(s("Whole GPU")), \(s("tok/s")))"))
                lines.append(("out_user", "WorldReadout(\(s("user")), \(s("One user")), \(s("tok/s")))"))
                lines.append(("out_ms", "WorldReadout(\(s("ms")), \(s("Time between tokens for one user")), \(s("ms")))"))
                let fn = "const b = i.batch; const gpu = 40 * b / (1 + b / 48); const user = gpu / b; return { gpu, user, ms: 1000 / user };"
                lines.append(("batch", "World(\(s("Batch size: throughput versus latency")), [in_batch], [out_gpu, out_user, out_ms], \(s(fn)), [], \(s("prefill time, parallelism strategy, model size, and the hardware's actual bandwidth")), \(s("illustrative")), \(strings(["Talk B 6:33 (batch size for throughput versus latency)", "Talk B 35:49 (two tokens-per-second numbers)", "Talk B 37:07 (30–40 versus 300–400 tok/s)"])), \(strings(["The whole-GPU rate rises with batch size and flattens; the per-user rate is the whole-GPU rate divided by the batch.", "The curve's shape follows Talk B's trade; its numbers are not measured."])), \(s("A small batch gives one user more tokens per second; a large batch gives the GPU more total tokens per second.")))"))
                lines.append(("batchNote", "Callout(\(s("info")), \(s("Illustrative curve")), \(s("The shape follows the trade Talk B describes; the numbers are not measured. The talks do not explain decode as memory-bound versus compute-bound, so this island does not either.")))"))
            }
            lines.append(("evidence", "Evidence(\(strings(["Talk A 33:12, 28:50, 33:38", "Talk B 3:44, 3:41, 5:34, 1:37:19, 6:33, 35:49, 37:07"])))"))
            lines.append(("followUps", "FollowUpBlock([f1, f2, f3])"))
            lines.append(("f1", "FollowUpItem(\(s("What does speculative decoding change here?")))"))
            lines.append(("f2", "FollowUpItem(\(s("Why does a longer prompt cost more before the answer starts?")))"))
            lines.append(("f3", "FollowUpItem(\(s("Make me a short video explaining it")))"))

            let spoken = amendments.isEmpty
                ? (tailored ? "Got it. Since you know caching, I'll skip that and explain the KV cache as a cache."
                            : "Five steps. Most of the time goes in the middle one, decode.")
                : "Because it makes one token per forward pass, and at scale memory is the bottleneck. Try the batch slider."
            let revision = 1 + (tailored ? 1 : 0) + amendments.count
            return CanvasObject(
                id: id, kind: .island, frame: BoardRect(x: 640, y: 170, width: 740, height: 980),
                label: Self.conceptTitle, revision: revision, author: .model,
                island: .init(minimized: false, islandType: "openui",
                              document: IslandDocument(
                                text: doc(lines), revision: revision, status: .complete,
                                source: .authored(jobID: DemoSeed.Inference.IDs.conceptJob, model: DemoSeed.authorModel),
                                spoken: spoken, amendments: amendments)))
        }

        func addedIsland(id: String, at: Date) -> CanvasObject {
            let lines: [(String, String)] = [
                ("root", "Card([header, placeholder, items, newH, new, skipH, skip])"),
                ("header", "CardHeader(\(s(Self.addedTitle)), \(s("Taken in at beat 3 and used across the board.")))"),
                ("placeholder", "Callout(\(s("warning")), \(s("Placeholder")), \(s("In this demo no PDF or notes are attached. The rows below show what the board would hold once they are; nothing from them is quoted anywhere.")))"),
                ("items", "ListBlock([i1, i2, i3])"),
                ("i1", "TaggedItem(\(s("PDF")), \(s("PagedAttention paper · placeholder, not attached")), \(s("accent")))"),
                ("i2", "TaggedItem(\(s("Notes")), \(s("Your notes · placeholder, not attached")), \(s("warning")))"),
                ("i3", "TaggedItem(\(s("You")), \(s("Backend engineer, knows caching · used to skip cache basics")), \(s("good")))"),
                ("newH", "TextContent(\(s("New to you")), \(s("small-heavy")))"),
                ("new", "ListBlock([n1, n2, n3])"),
                ("n1", "TaggedItem(\(s("1")), \(s("One token per forward pass, and why memory binds at scale (B 5:34, B 1:37:19)")))"),
                ("n2", "TaggedItem(\(s("2")), \(s("Batch size as a throughput-versus-latency dial (B 6:33)")))"),
                ("n3", "TaggedItem(\(s("3")), \(s("Speculative decoding (B 5:41)")))"),
                ("skipH", "TextContent(\(s("Skipped because you know it")), \(s("small-heavy")))"),
                ("skip", "Prose(\(s("Cache hit rates, eviction, why recomputing is expensive.")), [])"),
            ]
            _ = id
            return DemoSeed.authoredIsland(
                jobID: DemoSeed.Inference.IDs.addedJob, label: Self.addedTitle, text: doc(lines), spoken: nil,
                frame: BoardRect(x: 40, y: 970, width: 560, height: 520))
        }

        var videoIsland: String {
            var lines: [(String, String)] = [
                ("root", "Card([player, chaptersH, chapters, note, evidence, followUps])"),
                ("player", "Video(\(s(Self.videoTitle)), \(s("\(videoLength), one chapter per step. Every line of narration is a claim from the talks.")), \(s(videoSrc.isEmpty ? "failed" : "ready")), \(s(videoSrc)), \(s(narrationText)), \(strings(["Talk A (Ben Dicken)", "Talk B (Latent Space)", "evidence.json"])))"),
                ("chaptersH", "TextContent(\(s("Chapters")), \(s("small-heavy")))"),
            ]
            var ids: [String] = []
            for (index, chapter) in chapters.enumerated() {
                let id = "ch\(index + 1)"
                ids.append(id)
                let tone = chapter.title.hasPrefix("Decode") ? "accent" : "neutral"
                lines.append((id, "TaggedItem(\(s(stamp(chapter.startS))), \(s("\(chapter.title) · to \(stamp(chapter.endS)) · \(chapter.sourceTimestamp)")), \(s(tone)))"))
            }
            lines.append(("chapters", "ListBlock(\(OpenUILang.list(ids)))"))
            lines.append(("note", "Callout(\(s("info")), \(s("Chapters and steps")), \(s("Chapters one to five match the five steps of the explainer; the sixth covers the levers the talks name. Chapter three is the decode part.")))"))
            lines.append(("evidence", "Evidence(\(strings(["chapters.json", "narration.txt", "evidence.json"])))"))
            lines.append(("followUps", "FollowUpBlock([f1, f2])"))
            lines.append(("f1", "FollowUpItem(\(s("Play the decode chapter")))"))
            lines.append(("f2", "FollowUpItem(\(s("What are the levers in chapter six?")))"))
            return doc(lines)
        }
    }
}
#endif
