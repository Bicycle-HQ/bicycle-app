#if DEBUG
// Demo boards carry paths on the owner's Mac: debug builds only.
import Base
import Runtime
import KnowledgeBase
import Compose
import Stage
import Foundation

/// Figures come from `gh pr view 28` and `git diff --numstat 04c8780f d8d4a2ad` (canvas-demo-videos/pr-28/size-breakdown.tsv).
extension DemoSeed {

    // MARK: - The spec

    static var pr28: DemoBoardSpec? {
        var spec = DemoBoardSpec(key: "pr28", owned: [PR28.end], build: PR28.build)
        if let job = videoJob(PR28IDs.videoJob) {
            spec.ownedFiles = [job.directory.appendingPathComponent("video.mp4")]
        }
        return spec
    }

    enum PR28 {
        static let end = DemoBoardIdentity(
            boardID: UUID(uuidString: "D5EED003-0000-4000-8000-000000000001")!,
            sessionID: UUID(uuidString: "D5EED003-0000-4000-8000-0000000000A1")!,
            name: "Demo 3 · Reviewing PR #28")
        static let boardDirectory = "/Users/marmikpandya/canvas-mac"
        static let videoSource = "/Users/marmikpandya/canvas-demo-videos/pr-28/pr-28-explainer.mp4"

        enum SeedError: Error, CustomStringConvertible {
            case missing(String)
            case noMediaDirectory
            var description: String {
                switch self {
                case let .missing(path): "no video at \(path)"
                case .noMediaDirectory: "no Application Support directory for the video job"
                }
            }
        }

        static func build(now: Date) throws -> [SeedBoard] {
            guard FileManager.default.fileExists(atPath: videoSource) else { throw SeedError.missing(videoSource) }
            guard let job = DemoSeed.videoJob(PR28IDs.videoJob) else { throw SeedError.noMediaDirectory }
            let content = PR28Content(videoSrc: job.src)
            let t0 = now.addingTimeInterval(-15 * 60)

            let run = content.prRun(t0: t0)
            let videoIslandID = "answer-\(PR28IDs.videoJob.uuidString.lowercased())"
            let mergeIslandID = "answer-\(PR28IDs.mergeJob.uuidString.lowercased())"

            var board = SeedBoard(
                identity: end, cwd: boardDirectory, agent: .claude, createdAt: t0.addingTimeInterval(-30),
                orientation: content.orientation,
                memory: content.contextEntries(at: t0) + content.endEntries(run: run, videoIslandID: videoIslandID, mergeIslandID: mergeIslandID, t0: t0))
            board.events = turns(PR28Content.beats, from: t0)
            let built = DemoSeed.build(run: run, boardID: end.boardID, sessionID: end.sessionID, cwd: boardDirectory)
            board.events += built.events
            board.activity += built.activity

            let videoAt = t0.addingTimeInterval(PR28Content.beats[2].at - 0.3)
            board.events.append((videoAt, .canvasObjectCreated(payload(content.videoIsland(id: videoIslandID, amended: false, at: videoAt)))))
            let amendAt = t0.addingTimeInterval(PR28Content.beats[3].at + 2.1)
            board.events.append((amendAt, .canvasObjectUpdated(payload(content.videoIsland(id: videoIslandID, amended: true, at: amendAt)))))
            let mergeAt = t0.addingTimeInterval(PR28Content.beats[4].at + 2.3)
            board.events.append((mergeAt, .canvasObjectCreated(payload(content.mergeIsland(id: mergeIslandID)))))
            board.events.append((t0.addingTimeInterval(130), .conversationEnded(by: .user)))
            board.conversationSummary = content.conversationSummary
            board.files = [(source: URL(fileURLWithPath: videoSource),
                            destination: job.directory.appendingPathComponent("video.mp4"))]
            return [board]
        }
    }

    enum PR28IDs {
        static let prRun = UUID(uuidString: "D5EED003-0000-4000-8000-00000000B001")!
        static let videoJob = UUID(uuidString: "D5EED003-0000-4000-8000-00000000C001")!
        static let expandJob = UUID(uuidString: "D5EED003-0000-4000-8000-00000000C002")!
        static let mergeJob = UUID(uuidString: "D5EED003-0000-4000-8000-00000000C003")!
    }

    struct PR28Content {
        let videoSrc: String

        // MARK: - Figures (gh pr view 28; git diff --numstat 04c8780f d8d4a2ad)

        static let prURL = "https://github.com/marmikcfc/geui/pull/28"
        static let base = "04c8780f", head = "d8d4a2ad"
        static let added = 219_649, removed = 9_360, files = 824
        static let breakdown: [(name: String, files: Int, added: Int, removed: Int, code: Bool)] = [
            ("Swift source", 229, 54_252, 3_246, true),
            ("Swift tests", 243, 46_135, 5_421, true),
            ("Session transcripts", 13, 40_574, 0, false),
            ("Vendored third party (speech model)", 181, 37_549, 0, false),
            ("Docs (markdown)", 43, 14_771, 18, false),
            ("Config, resources, scripts", 45, 8_607, 491, false),
            ("Web source (island)", 33, 8_583, 3, true),
            ("Lockfile", 1, 4_887, 0, false),
            ("Web tests", 15, 3_928, 0, true),
            ("Test fixtures", 21, 363, 181, false),
        ]
        static var codeAdded: Int { breakdown.filter(\.code).reduce(0) { $0 + $1.added } }
        static var codeShare: String { String(format: "%.0f%%", Double(codeAdded) / Double(added) * 100) }
        static func n(_ value: Int) -> String {
            let f = NumberFormatter()
            f.numberStyle = .decimal
            return f.string(from: NSNumber(value: value)) ?? String(value)
        }
        static func k(_ value: Int) -> String { "\(Int((Double(value) / 1000).rounded()))k" }

        /// From canvas-demo-videos/pr-28/chapters.json; the intro (0 to 25.9 s) precedes the first.
        static let chapters: [(title: String, start: Double, end: Double, evidence: String)] = [
            ("Progressive depth (VOI-44)", 25.937, 58.781, "CanvasDrawer.swift:395-437 · CodeGraph.swift:53-57 · DrawOperation.swift:26-33"),
            ("Highlight and ask (VOI-54)", 58.781, 80.875, "BoardCanvasCoordinator.swift:1328-1339 · EvidenceBundle.swift:34,38 · web/openui-island/src/components/*.js"),
            ("Answers land in place (VOI-79)", 80.875, 102.679, "FollowUpDriver.swift:303-308, 332, 360-369 · AuthoringCoordinator.swift:1407"),
            ("Seven defects found by using it (VOI-121 to VOI-127)", 102.679, 131.344, "PR #28 description, sections VOI-121 to VOI-127"),
            ("What is left: VOI-114 and more", 131.344, 152.2, "PR #28 description, 'Not done'; docs/handrun-voi44-54-79.md"),
        ]
        static func stamp(_ seconds: Double) -> String {
            let total = Int(seconds.rounded())
            return "\(total / 60):" + String(format: "%02d", total % 60)
        }

        /// canvas-demo-videos/pr-28/narration.txt, as spoken.
        static let transcript = """
        Pull request twenty-eight brings everything on develop into main. GitHub counts two hundred nineteen thousand added lines in eight hundred twenty-four files. Take out the session transcripts, a vendored speech model, docs and a lockfile, and about a hundred and thirteen thousand remain: fifty-four thousand lines of Swift source, forty-six thousand of Swift tests, and twelve thousand in the island's web code and its tests. First, progressive depth. Canvas draws a system at ten thousand feet, then you open a box. The internals come from the repository's own code graph, through a new expand op, never from the model's memory. In CanvasDrawer, expand resolves the label to one symbol, then asks the graph for its neighbours. If no symbol matches, or several share the name, it draws nothing and says why. Collapse hides the subtree and gives back the same ids. Second, highlight and ask. Every block in an explanation carries its own id. Highlight one, and the page reports the island and the block, and that anchor reaches the voice turn. Comprehension records anchor on a document and a block, so three questions about one change are one record, not three. Third, the loop. A question asked with something highlighted amends the document it was asked on, and the answer lands after the block you pointed at. Asked with nothing selected, it mints a new island, as before. Three rounds on one change produce one document and one record. The agent can say it has nothing left to add, and you can stop at any point. Using it turned up seven defects. Three settings were written, then reset on every read. Six classifiers threw on a custom endpoint. Three routing tools became one. A spoken confirmation timed out before it finished playing, so nobody could answer it. The three speech models now load at once, and a warm start dropped from four point eight seconds to two point five. The startup panel names where each model really runs. And the model cache is checked before the network. What is left. The fourth anchor state, where Canvas asks you back, is VOI one fourteen. It is deliberately not in this pull request, and it is blocked on three rulings. The recogniser still reloads on every conversation start. And none of this has been hand-run end to end yet.
        """

        /// CanvasDrawer.swift:395-437 at d8d4a2ad, shortened.
        static let expandExcerpt = """
        // Sources/CanvasCore/Canvas/CanvasDrawer.swift:395-437 @ d8d4a2ad
        private func expand(id: String, label: String, cancellation: ProcessRunner.CancelToken?) async -> Expansion {
            switch await graph.resolve(label: label, cwd: repoPath, cancellation: cancellation) {
            case let .failure(reason):
                return Self.declined(reason, id: id, label: label)
            case .success(.none):
                return Self.refusal(
                    op: DrawOperation.expand, id: id, label: label, outcome: "none",
                    sentence: "I can't see inside \\(label): no symbol named \\(label) in the graph."
                )
            case let .success(.ambiguous(matches)):
                let files = matches.prefix(3).map { URL(fileURLWithPath: $0.file).lastPathComponent }
                return Self.refusal(
                    op: DrawOperation.expand, id: id, label: label, outcome: "ambiguous",
                    sentence: "I can't see inside \\(label): several symbols are called \\(label) "
                        + "(\\(files.joined(separator: ", "))); say which."
                )
            case let .success(.one(symbol)):
                switch await graph.neighbors(symbol: symbol.symbol, cwd: repoPath, cancellation: cancellation) {
                case let .failure(reason):
                    return Self.declined(reason, id: id, label: label)
                case let .success(nodes):
                    let children = Self.children(of: nodes, around: symbol.symbol)
                    guard !children.isEmpty else {
                        return Self.refusal(
                            op: DrawOperation.expand, id: id, label: label, outcome: "none",
                            sentence: "I can't see inside \\(label): the graph shows nothing inside it."
                        )
                    }
                    let operations = children.map {
                        DrawOperation(op: DrawOperation.createNode, id: "\\(id)/\\($0.symbol)",
                                      label: $0.symbol, parent: id)
                    }
                    return Expansion(operations: operations,
                                     sentence: "The diagram now shows the parts inside \\(label).",
                                     countedInDrawn: true, focusID: id)
                }
            }
        }
        """

        // MARK: - Orientation (the working memory's disk)

        var orientation: String {
            """
            # What this board is
            A demo board reviewing pull request #28 of marmikcfc/geui (\(Self.prURL)): the develop → main merge that finishes three milestones (VOI-44 progressive depth, VOI-54 highlight and ask, VOI-79 the loop) and fixes seven defects found by using them (VOI-121 to VOI-127). The board directory is the Canvas checkout itself, so the code graph and the files the PR touches are here.

            # What is on the board
            - Pull request #28: purpose, milestones and the real size. GitHub counts \(Self.n(Self.added)) added lines in \(Self.files) files; about \(Self.k(Self.codeAdded)) (\(Self.codeShare)) are code and tests. The rest is session transcripts, a vendored speech model, docs and a lockfile.
            - A two-and-a-half-minute video, one chapter per milestone, then the defects and what is left. Its transcript is on the island.
            - Under the video's "Progressive depth" chapter: the anchored answer to "how does this avoid making up the inside of a box", with the `expand` code from CanvasDrawer.swift.
            - Safe to merge?: what was verified, what was only built, what was never run, and two explain-it-back questions that gate the merge.

            # What is real
            Every figure comes from `gh pr view 28` and `git diff --numstat \(Self.base) \(Self.head)`. The code excerpt is the file at \(Self.head). The measurements quoted (4.8 s → 2.5 s warm start; 3.97 s and 3.24 s spent in the downloader; 26 s recogniser reload) are the PR description's own. Nothing on this board has been hand-run end to end; the PR says so.

            # Introducing the board to someone new
            Say in two or three sentences what the board is: a review of PR #28, the big develop → main merge, with the real size separated from the noise, a chapter video, and a merge check. Then offer what they can ask, for example: "what does expand do when a label matches two symbols", "where does an anchored answer land", "what was only built and not run", or "play the defects chapter". Answer from the entries below.
            """
        }

        // MARK: - Working memory entries

        func contextEntries(at date: Date) -> [WorkingMemory.CacheEntry] {
            [
                .init(id: "demo-01-pr28", text: prEntry, source: "gh pr view 28 · \(Self.prURL)", writtenAt: date),
                .init(id: "demo-02-pr28-size", text: sizeEntry,
                      source: "git diff --numstat \(Self.base) \(Self.head) · size-breakdown.tsv", writtenAt: date),
                .init(id: "demo-03-expand", text: expandEntry,
                      source: "Sources/CanvasCore/Canvas/CanvasDrawer.swift:395-437 @ \(Self.head)", writtenAt: date),
                .init(id: "demo-04-merge-check", text: mergeEntry,
                      source: "PR #28 description · Verification and Not done", writtenAt: date),
            ]
        }

        var prEntry: String {
            """
            # PULL REQUEST #28 (\(Self.prURL); open; develop → main)
            Title: VOI-44, VOI-54, VOI-79, VOI-121 through VOI-127: progressive depth, selection anchors, the loop, and the voice path that could not ask.
            ## Milestones
            - VOI-44 progressive depth: draw the system at ten thousand feet, then open a box. The internals come from the repository's code graph through a new `expand` op, never from the model's memory. `collapse` hides a subtree and gives back the same ids.
            - VOI-54 highlight and ask: every block carries its own id; both island pages report the selection; it reaches the voice turn. Comprehension records anchor on a document and a block, so three questions about one change are one record.
            - VOI-79 the loop: a question asked with something highlighted amends the document it was asked on and lands after the block pointed at; with nothing selected it mints a new island. The agent can say it has nothing left to add.
            ## Seven defects found by using it
            - VOI-121 settings: `streamingChunkSize`, `ttsPlacement`, `asrPlacement` were written then reset on every read since settings moved to SQLite.
            - VOI-122 six classifiers threw on a custom endpoint (voice credential, no chat-completions branch, five hardcoded models). Now on configured lanes.
            - VOI-123 `look_up`, `dispatch_to_session`, `hand_to_codex` became `send_to_session`; vocabulary 1,193 → 794 tokens.
            - VOI-124 the confirmation gate's 8 s clock started at compose, not playback; no spoken confirmation could be answered. Clock now starts on the played-back report.
            - VOI-125 the three speech models load concurrently: warm 4.8 s → 2.5 s (5 runs); cold ~44 s vs 46.8 s.
            - VOI-126 the startup panel names each model's real placement.
            - VOI-127 the model cache is checked before the network; two starts had spent 3.97 s and 3.24 s downloading nothing.
            ## Not in this PR
            VOI-114, the fourth anchor state where Canvas asks you back: deliberately out, blocked on three rulings. VOI-128: the recogniser reloads on every conversation start (26 s measured).
            """
        }

        var sizeEntry: String {
            var lines = ["# THE REAL SIZE OF PR #28 (git diff --numstat \(Self.base) \(Self.head))"]
            lines.append("GitHub counts +\(Self.n(Self.added)) / −\(Self.n(Self.removed)) in \(Self.files) files. Of the added lines about \(Self.k(Self.codeAdded)) (\(Self.codeShare)) are code and tests: Swift source, Swift tests, the island's web source and web tests.")
            for row in Self.breakdown {
                lines.append("- \(row.name): \(row.files) files, +\(Self.n(row.added)) / −\(Self.n(row.removed))" + (row.code ? " (code)" : ""))
            }
            lines.append("Session transcripts, the vendored speech model, docs and the lockfile are \(Self.n(Self.breakdown.filter { !$0.code }.reduce(0) { $0 + $1.added })) added lines of noise for review purposes.")
            return lines.joined(separator: "\n")
        }

        var expandEntry: String {
            """
            # HOW `expand` AVOIDS MAKING UP THE INSIDE OF A BOX (CanvasDrawer.swift:395-437 @ \(Self.head))
            `expand(id:label:)` calls `graph.resolve(label:)` before drawing anything. Three outcomes:
            - `.none`: no symbol with that name. Draws nothing; says "I can't see inside <label>: no symbol named <label> in the graph."
            - `.ambiguous(matches)`: several symbols share the name. Draws nothing; names up to three files and says "say which."
            - `.one(symbol)`: asks `graph.neighbors(symbol:)`; if the graph shows nothing inside, refuses with "the graph shows nothing inside it"; otherwise emits one `createNode` op per child under the parent id.
            A graph failure (`.failure(reason)`) is declined, not guessed. No `connect` ops between children: the neighbours result records each child's relation to the asked-about symbol only, so drawing edges among children would be guessing by another route.
            Resolution is `CodeGraph.Resolution` (one / ambiguous / none, CodeGraph.swift:53-57). `collapse` (DrawOperation.swift:26-33) takes the same ids.
            """
        }

        var mergeEntry: String {
            """
            # SAFE TO MERGE? (from the PR's own Verification and Not done sections)
            - Verified: full suite green, 2,419 tests; only the documented parallel-only flakes fail under load and all pass in isolation. Design lint and the settings guard test pass. Release build clean. VOI-122 verified against a live endpoint.
            - Built, not hand-run: progressive depth on a large repository; the anchored loop; docs/handrun-voi44-54-79.md is the script and has not been run.
            - Not run: a hand test of the voice path that could not ask (VOI-124). Permission and comprehension confirmations still use the old clock.
            - Open before real use: two agents can now write the same checkout concurrently (needs a ruling); VOI-128 recogniser reload.
            Explain-it-back before merge (config: on): 1. What does `expand` do when a label matches two symbols? (Draws nothing, names up to three files, asks which.) 2. Where does an answer to a highlighted question land? (In the same document, after the block pointed at.)
            """
        }

        // MARK: - The conversation

        static let beats: [Beat] = [
            Beat(at: 0, you: "What is this?",
                 canvas: "It's the big develop to main merge. Reading it now.", firstAudio: 0.42),
            Beat(at: 30, you: "Explain this PR to me as a video.",
                 canvas: "Making a short video, one chapter per milestone.", firstAudio: 0.45),
            Beat(at: 66, you: "",
                 canvas: "The video is ready. It starts with progressive depth.", firstAudio: 0.9),
            Beat(at: 92, you: "How does this avoid making up the inside of a box?",
                 canvas: "It looks the label up in the code graph first. If there's no match, it draws nothing and says why.", firstAudio: 0.47),
            Beat(at: 118, you: "Is it safe to merge?",
                 canvas: "Mostly verified, some parts were only built. Two questions before it goes in.", firstAudio: 0.5),
        ]

        var conversationSummary: String {
            """
            The owner clicked the PR #28 link and asked what it is; a Claude agent (Sonnet) read the PR and the Pull request #28 island shows the three milestones (VOI-44, VOI-54, VOI-79), the seven defects (VOI-121 to VOI-127) and the real size: of \(Self.n(Self.added)) added lines, about \(Self.k(Self.codeAdded)) (\(Self.codeShare)) are code and tests. They asked for the PR as a video; the Video island holds a two-and-a-half-minute explainer with five chapters and its transcript. With "expand" highlighted in the Progressive depth chapter they asked how it avoids making up the inside of a box; the answer was amended under that chapter with the CanvasDrawer.swift:395-437 excerpt: resolve first, and .none or .ambiguous draw nothing and say why. Finally they asked whether it is safe to merge; Canvas wrote Safe to merge?: unit suites verified, progressive depth only built, the voice hand test not run, and two explain-it-back questions that gate the merge.
            """
        }

        // MARK: - The background run that read the PR

        func prRun(t0: Date) -> Run {
            typealias Step = Run.Step
            let numstat = Self.breakdown.map { "\($0.name)\t\($0.files)\t\($0.added)\t\($0.removed)" }.joined(separator: "\n")
            return Run(
                runID: PR28IDs.prRun, verb: .claude, model: claudeModel, effort: "Medium",
                brief: "read PR #28: purpose, milestones, real size",
                started: t0.addingTimeInterval(0.61), duration: 25,
                steps: [
                    Step(said: "Reading the pull request.", tool: "Bash",
                         input: ["command": "gh pr view 28 --json title,state,additions,deletions,changedFiles,body"],
                         result: "title: VOI-44, VOI-54, VOI-79, VOI-121 through VOI-127 · state: OPEN · additions: \(Self.added) · deletions: \(Self.removed) · changedFiles: \(Self.files)", at: 2),
                    Step(said: "Listing what it touches.", tool: "Bash",
                         input: ["command": "git diff --numstat \(Self.base) \(Self.head)"],
                         result: "\(Self.files) files. Largest: Sources/CanvasCore (Swift), Tests/, docs/llm-wiki/sources (session transcripts), a vendored speech model under Vendor/, Package.resolved.", at: 6),
                    Step(said: "Separating code from transcripts, vendored code, docs and the lockfile.", tool: "Bash",
                         input: ["command": "python3 -c 'import csv,sys; ...' < pr-numstat.tsv > size-breakdown.tsv"],
                         result: "category\tfiles\tadditions\tdeletions\n" + numstat, at: 11),
                    Step(said: nil, tool: "Bash",
                         input: ["command": "awk -F'\\t' '$1 ~ /swift_source|swift_tests|web_source|web_tests/ {s+=$3} END {print s}' size-breakdown.tsv"],
                         result: "\(Self.codeAdded) (\(Self.codeShare) of \(Self.added))", at: 15),
                    Step(said: "Reading the milestone sections.", tool: "Read",
                         input: ["file_path": "pr-description.txt"],
                         result: "Progressive depth (VOI-44); Selecting on screen and asking (VOI-54); The loop (VOI-79); VOI-121 to VOI-127; Verification: 2,419 tests green; Not done: VOI-128, not hand-run, docs/handrun-voi44-54-79.md.", at: 19),
                ],
                spoken: "It's the big develop to main merge: three milestones and seven defects fixed. GitHub says \(Self.n(Self.added)) lines, but about \(Self.k(Self.codeAdded)) of that is code and tests.",
                detail: prEntry + "\n\n" + sizeEntry,
                authored: prIsland,
                finalLabel: "Pull request #28: progressive depth, anchors, the loop",
                frame: BoardRect(x: 40, y: 170, width: 560, height: 760))
        }

        // MARK: - Working memory entries the run and the islands leave behind

        func endEntries(run: Run, videoIslandID: String, mergeIslandID: String, t0: Date) -> [WorkingMemory.CacheEntry] {
            var entries: [WorkingMemory.CacheEntry] = []
            let text = """
            # BACKGROUND RUN: \(run.harness) · \(run.model) · \(run.effort) reasoning, \(run.steps.count) tool calls, \(clock(run.duration))
            ## Requested outcome
            \(run.brief)
            ## Answer
            \(run.spoken)
            ## What it did
            \(run.steps.map { "- \($0.tool) (\(($0.input.values.compactMap { $0 as? String }.first ?? "").prefix(80))): \($0.result.prefix(160))" }.joined(separator: "\n"))
            ## Result
            Written onto the board as the island "\(run.finalLabel)" (\(run.islandID)).
            """
            entries.append(.init(id: DispatchMemoryEntry.id(runID: run.runID), text: text,
                                 source: DispatchMemoryEntry.source, writtenAt: run.ended))
            let videoAt = t0.addingTimeInterval(Self.beats[2].at)
            let mergeAt = t0.addingTimeInterval(Self.beats[4].at + 2.3)
            let islands: [(String, String, String, Date)] = [
                (run.islandID, run.finalLabel,
                 "Stats for added, removed and files; a table of the ten file categories with lines and files; the code-versus-noise callout (\(Self.k(Self.codeAdded)) of \(Self.n(Self.added)) is code and tests); tagged rows for VOI-44, VOI-54, VOI-79, the seven fixes and VOI-114 not here. Figures in entries demo-01-pr28 and demo-02-pr28-size.", run.ended),
                (videoIslandID, Self.videoTitle,
                 "The two-and-a-half-minute video with its transcript, a chapter table (five chapters with start times and evidence), and, amended under Progressive depth, the answer to \"how does this avoid making up the inside of a box\" with the CanvasDrawer.swift:395-437 excerpt. Details in entry demo-03-expand.", videoAt),
                (mergeIslandID, Self.mergeTitle,
                 "Three tagged rows (verified, built, not run), the two explain-it-back questions as a form, and a callout that the merge goes ahead once both are answered. Details in entry demo-04-merge-check.", mergeAt),
            ]
            for (id, title, what, at) in islands {
                entries.append(.init(id: PainterMemoryEntry.id(islandID: id), text: "On the board: \(title)\n\(what)",
                                     source: PainterMemoryEntry.source, writtenAt: at))
            }
            return entries
        }

        // MARK: - Islands (openui-lang, as the author writes them)

        func s(_ text: String) -> String { DemoUI.s(text) }
        func strings(_ items: [String]) -> String { DemoUI.strings(items) }
        func doc(_ lines: [(String, String)]) -> String { DemoUI.doc(lines) }

        var prIsland: String {
            let rows = Self.breakdown
            return doc([
                ("root", "Card([header, stats, sizeH, size, noise, milestonesH, milestones, evidence, followUps])"),
                ("header", "CardHeader(\(s("#28: progressive depth, selection anchors, the loop")), \(s("develop → main. Three milestones and seven defects found by using them.")))"),
                ("stats", "Stats([st1, st2, st3, st4])"),
                ("st1", "Stat(\(s("Added")), \(s(Self.n(Self.added))), \(s("lines, GitHub's count")))"),
                ("st2", "Stat(\(s("Removed")), \(s(Self.n(Self.removed))), \(s("lines")))"),
                ("st3", "Stat(\(s("Files")), \(s(String(Self.files))), \(s("changed")))"),
                ("st4", "Stat(\(s("Code and tests")), \(s(Self.k(Self.codeAdded))), \(s("\(Self.codeShare) of the added lines")))"),
                ("sizeH", "TextContent(\(s("What the \(Self.n(Self.added)) lines are")), \(s("small-heavy")))"),
                ("size", "Table([c1, c2, c3, c4])"),
                ("c1", "Col(\(s("Part")), \(strings(rows.map(\.name))))"),
                ("c2", "Col(\(s("Files")), \(strings(rows.map { String($0.files) })))"),
                ("c3", "Col(\(s("Added")), \(strings(rows.map { Self.n($0.added) })))"),
                ("c4", "Col(\(s("Code?")), \(strings(rows.map { $0.code ? "code" : "—" })))"),
                ("noise", "Callout(\(s("info")), \(s("Most of the size is not code")), \(s("Session transcripts, a vendored speech model, docs and a lockfile are the other half. Measured with git diff --numstat \(Self.base) \(Self.head).")))"),
                ("milestonesH", "TextContent(\(s("What it ships")), \(s("small-heavy")))"),
                ("milestones", "ListBlock([m1, m2, m3, m4, m5])"),
                ("m1", "TaggedItem(\(s("VOI-44")), \(s("Open a box: internals come from the code graph, never from memory.")), \(s("accent")))"),
                ("m2", "TaggedItem(\(s("VOI-54")), \(s("Highlight any block and ask about it; the anchor reaches the voice turn.")), \(s("accent")))"),
                ("m3", "TaggedItem(\(s("VOI-79")), \(s("Anchored answers amend the same document; unanchored ones mint an island.")), \(s("accent")))"),
                ("m4", "TaggedItem(\(s("Fixed")), \(s("Seven defects found by using it: settings reset on read, six classifiers, one tool not three, the unanswerable confirmation, concurrent model loads (4.8 s → 2.5 s warm), placement panel, cache before network.")), \(s("good")))"),
                ("m5", "TaggedItem(\(s("Not here")), \(s("VOI-114, Canvas asking you back: blocked on three rulings. VOI-128, recogniser reloads every start (26 s).")))"),
                ("evidence", "Evidence(\(strings(["PR #28 description", "git diff --numstat \(Self.base) \(Self.head)", "size-breakdown.tsv"])))"),
                ("followUps", "FollowUpBlock([f1, f2, f3])"),
                ("f1", "FollowUpItem(\(s("Explain this PR to me as a video")))"),
                ("f2", "FollowUpItem(\(s("What are the seven defects?")))"),
                ("f3", "FollowUpItem(\(s("Is it safe to merge?")))"),
            ])
        }

        static let videoTitle = "PR #28 in two and a half minutes"
        static let mergeTitle = "Safe to merge?"
        static let expandQuestion = "How does this avoid making up the inside of a box?"

        /// `amended` adds the anchored answer under the `ch1` chapter row and bumps the revision.
        func videoIsland(id: String, amended: Bool, at: Date) -> CanvasObject {
            let chapters = Self.chapters
            var root = ["header", "video", "chaptersH", "chapters"]
            if amended { root += ["amendH", "amendA", "amendCode", "amendEv"] }
            root += ["evidence", "followUps"]
            var lines: [(String, String)] = [
                ("root", "Card(\(OpenUILang.list(root)))"),
                ("header", "CardHeader(\(s(Self.videoTitle)), \(s("Three milestones, the seven defects, and what is left. One chapter per milestone.")))"),
                ("video", "Video(\(s(Self.videoTitle)), \(s("The intro separates the real size from the noise, then one chapter per milestone.")), \(s("ready")), \(s(videoSrc)), \(s(Self.transcript)), \(strings(["PR #28 description", "git diff --numstat \(Self.base) \(Self.head)", "CanvasDrawer.swift:395-437", "FollowUpDriver.swift:570-586"])))"),
                ("chaptersH", "TextContent(\(s("Chapters")), \(s("small-heavy")))"),
                ("chapters", "ListBlock(\(OpenUILang.list(chapters.indices.map { "ch\($0 + 1)" })))"),
            ]
            for (index, chapter) in chapters.enumerated() {
                let tone = index == 0 && amended ? "accent" : "neutral"
                lines.append(("ch\(index + 1)", "TaggedItem(\(s(Self.stamp(chapter.start))), \(s("\(chapter.title) · \(chapter.evidence)")), \(s(tone)))"))
            }
            if amended {
                lines.append(("amendH", "TextContent(\(s("Under Progressive depth · you asked: \(Self.expandQuestion.lowercased().dropLast())?")), \(s("small-heavy")))"))
                lines.append(("amendA", "Prose(\(s("It resolves the label to a symbol in the code graph before drawing anything. No symbol, or several with the same name, and it draws nothing and says which of the two happened; a graph that cannot be reached is declined, not guessed. Only a single resolved symbol leads to a neighbours query, and only the graph's children become createNode ops. It also draws no edges between children, because the neighbours result cannot say that two of them call each other.")), [])"))
                lines.append(("amendCode", "CodeBlock(\(s("swift")), \(s(Self.expandExcerpt)))"))
                lines.append(("amendEv", "Evidence(\(strings(["Sources/CanvasCore/Canvas/CanvasDrawer.swift:395-437", "Sources/CanvasCore/Canvas/CodeGraph.swift:53-57", "Sources/CanvasCore/Canvas/DrawOperation.swift:26-33"])))"))
            }
            lines.append(("evidence", "Evidence(\(strings(["canvas-demo-videos/pr-28/chapters.json", "canvas-demo-videos/pr-28/narration.txt"])))"))
            lines.append(("followUps", "FollowUpBlock([f1, f2])"))
            lines.append(("f1", "FollowUpItem(\(s("What does expand do when a label matches two symbols?")))"))
            lines.append(("f2", "FollowUpItem(\(s("Is it safe to merge?")))"))

            let amendments: [IslandDocument.Amendment] = amended
                ? [IslandDocument.Amendment(jobID: PR28IDs.expandJob.uuidString.lowercased(), question: Self.expandQuestion,
                                            anchorBlockID: "ch1", revision: 2, at: at, closedByAgent: false)]
                : []
            return DemoSeed.authoredIsland(
                jobID: PR28IDs.videoJob, label: Self.videoTitle, text: doc(lines),
                spoken: amended
                    ? "It looks the label up in the code graph first. If there's no match, it draws nothing and says why."
                    : "The video is ready. It starts with progressive depth.",
                frame: BoardRect(x: 640, y: 170, width: 660, height: amended ? 1240 : 880),
                amendments: amendments)
        }

        func mergeIsland(id: String) -> CanvasObject {
            let text = doc([
                ("root", "Card([header, status, questionsH, questions, gate, evidence])"),
                ("header", "CardHeader(\(s(Self.mergeTitle)), \(s("What was verified, what was only built, and two questions first.")))"),
                ("status", "ListBlock([v1, v2, v3, v4])"),
                ("v1", "TaggedItem(\(s("Verified")), \(s("Full suite green: 2,419 tests; only the documented parallel-only flakes fail under load and pass in isolation. Design lint and the settings guard pass. Release build clean. VOI-122 checked against a live endpoint.")), \(s("good")))"),
                ("v2", "TaggedItem(\(s("Built")), \(s("Progressive depth on a large repository and the anchored loop: docs/handrun-voi44-54-79.md is the script, not yet run.")), \(s("warning")))"),
                ("v3", "TaggedItem(\(s("Not run")), \(s("Hand test of the voice path that could not ask (VOI-124). Permission and comprehension confirmations still use the old clock.")), \(s("error")))"),
                ("v4", "TaggedItem(\(s("Open")), \(s("Two agents can now write the same checkout concurrently; needs a ruling. VOI-128 recogniser reload, 26 s.")))"),
                ("questionsH", "TextContent(\(s("Before you merge, explain it back")), \(s("small-heavy")))"),
                ("questions", "ListBlock([q1, q2])"),
                ("q1", "TaggedItem(\(s("1")), \(s("What does expand do when a label matches two symbols? Say it or type it.")), \(s("accent")))"),
                ("q2", "TaggedItem(\(s("2")), \(s("Where does an answer to a highlighted question land? Say it or type it.")), \(s("accent")))"),
                ("gate", "Callout(\(s("info")), \(s("The merge goes ahead once both are answered")), \(s("The word \"merge\" triggers the explain-it-back check. Two questions, then it goes in.")))"),
                ("evidence", "Evidence(\(strings(["PR #28 description · Verification", "PR #28 description · Not done", "docs/handrun-voi44-54-79.md"])))"),
            ])
            return DemoSeed.authoredIsland(
                jobID: PR28IDs.mergeJob, label: Self.mergeTitle, text: text,
                spoken: "Mostly verified, some parts were only built. Two questions before it goes in.",
                frame: BoardRect(x: 40, y: 970, width: 560, height: 620))
        }
    }
}
#endif
