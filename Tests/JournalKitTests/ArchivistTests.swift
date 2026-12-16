import Foundation
import Testing
import Base
import KnowledgeBase
import Work
import GRDB
@testable import JournalKit

// The archivist writes a cited record of each finished job, with likely follow-up answers, to files, `board_documents` and the retrieval index. The runner is a fake.

/// A runner that answers from a script and records every request. With `gate` set, each call waits for it.
final class FakeArchivistRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String]
    private var recorded: [ArchivistRunRequest] = []
    private var threads: [Bool] = []
    let gate: DispatchSemaphore?
    let started = DispatchSemaphore(value: 0)

    init(answers: [String], gated: Bool = false) {
        self.answers = answers
        self.gate = gated ? DispatchSemaphore(value: 0) : nil
    }

    var requests: [ArchivistRunRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
    var ranOnMainThread: [Bool] { lock.lock(); defer { lock.unlock() }; return threads }

    func run(_ request: ArchivistRunRequest) -> Result<String, ArchivistRunError> {
        lock.lock()
        recorded.append(request)
        threads.append(Thread.isMainThread)
        let answer = answers.isEmpty ? "" : answers.removeFirst()
        lock.unlock()
        started.signal()
        gate?.wait()
        return .success(answer)
    }
}

final class TraceLines: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return stored }
}

struct ArchivistTests {
    static let board = UUID(uuidString: "00000000-0000-0000-0000-0000000A5C41")!
    static let finished = Date(timeIntervalSince1970: 1_790_000_000) // 2026-09-21 UTC

    static func job(_ id: String, brief: String = "Where does the echo canceller run?",
                    content: BackgroundJobResult.Content? = nil, repoPath: String? = "/tmp/repo") -> BackgroundJobResult {
        BackgroundJobResult(boardID: board, jobID: id, brief: brief, sessionID: "s1", repoPath: repoPath,
                            finishedAt: finished,
                            content: content ?? .lookup(LookupAnswer(
                                spoken: "Before recognition.", detail: "The echo canceller runs first.",
                                memories: [BoardMemory(source: "/tmp/repo/docs/design.md", title: "Design",
                                                       text: "The echo canceller runs before recognition.",
                                                       locator: "line 3")])))
    }

    static func answer(jobIDs: [String], updates: String = "[]") -> String {
        // The likely next questions live inside each record.
        let records = jobIDs.map { id in
            """
            {"job_id": "\(id)", "title": "Where the echo canceller runs (\(id))",
             "asked": "The person asked where the echo canceller runs.",
             "did": "Read docs/design.md [1] and ran git log on it [2].",
             "how": "Read the design document, then checked the history.",
             "why": "The design document is where the pipeline order is written down.",
             "found": "The echo canceller runs before recognition [1].",
             "changed": "", "open": "Whether the order changes with the new microphone (unverified).",
             "citations": [{"marker": 1, "reference": "docs/design.md:3-3"},
                           {"marker": 2, "reference": "git log -- docs/design.md: 4f2a1c0 Move AEC first"}],
             "next_questions": [
               {"question": "Why does the echo canceller run before recognition?",
                "answer": "So recognition hears the person, not the speaker's own voice [1].",
                "gap": false, "gap_reason": "", "citations": [{"marker": 1, "reference": "docs/design.md:3-5"}]},
               {"question": "How long is the ring buffer?", "answer": "", "gap": true,
                "gap_reason": "No file read states it.", "citations": []}]}
            """
        }.joined(separator: ",")
        return """
        {"records": [\(records)], "updates": \(updates), "overview": ""}
        """
    }

    struct Rig {
        let journal: Journal
        let index: BoardRetrievalIndex
        let runner: FakeArchivistRunner
        let archivist: Archivist
        let directory: URL
        let trace: TraceLines
    }

    static func rig(answers: [String], gated: Bool = false, enabled: Bool = true,
                    ledger: (any ConversationLedger)? = nil) throws -> Rig {
        let journal = try Journal.inMemory()
        let index = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(), trace: { _ in })
        let runner = FakeArchivistRunner(answers: answers, gated: gated)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("archivist-\(UUID().uuidString)", isDirectory: true)
        let trace = TraceLines()
        let archivist = Archivist(
            enabled: { enabled },
            plan: { _ in ArchivistPlan(harness: .claude, model: "test-model", repoPath: "/tmp/repo") },
            documents: journal, index: index, ledger: ledger,
            runner: { runner.run($0) }, directory: directory, trace: { trace.append($0) })
        return Rig(journal: journal, index: index, runner: runner, archivist: archivist,
                   directory: directory, trace: trace)
    }

    // MARK: - Output

    @Test("a run writes the record, with its likely next questions, to a file, the journal and the index")
    func writesFilesRowsAndIndex() async throws {
        let rig = try Self.rig(answers: [Self.answer(jobIDs: ["job-1"])])
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        rig.archivist.submit(Self.job("job-1"))
        #expect(rig.archivist.drain(timeout: 10))
        await rig.index.drain()

        let records = try rig.journal.boardDocuments(boardID: Self.board, kind: .record)
        #expect(records.map(\.docID) == ["job-1"])
        let record = try #require(records.first)
        #expect(record.jobID == "job-1")
        for section in ["## Asked", "## Did", "## How", "## Why", "## Found", "## Changed", "## Open", "## Citations"] {
            #expect(record.markdown.contains(section), "record has \(section)")
        }
        #expect(record.markdown.contains("[1] docs/design.md:3-3"))
        let recordFile = rig.directory.appendingPathComponent(
            "\(Self.board.uuidString)/understanding/records/2026-09-21-job-1.md")
        #expect(try String(contentsOf: recordFile, encoding: .utf8) == record.markdown)

        // The likely next questions are part of the record.
        #expect(record.markdown.contains("## Likely next questions"))
        #expect(record.markdown.contains("So recognition hears the person"))
        #expect(record.markdown.contains("Gap: No file read states it."))

        #expect(try rig.journal.boardSourceIDs(boardID: Self.board, kind: .record) == ["record:job-1"])

        let line = try #require(rig.trace.lines.first { $0.contains(" archivist board=") })
        #expect(line.hasPrefix("[canvas memory] archivist board=\(Self.board.uuidString) job=job-1 record="))
        #expect(line.contains(" questions=2 gaps=1 took="))
    }

    @Test("a malformed answer writes nothing and traces why")
    func malformedWritesNothing() async throws {
        let rig = try Self.rig(answers: ["{\"records\": 3}"])
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        rig.archivist.submit(Self.job("job-1"))
        #expect(rig.archivist.drain(timeout: 10))
        await rig.index.drain()
        #expect(try rig.journal.boardDocuments(boardID: Self.board, kind: nil).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: rig.directory
            .appendingPathComponent("\(Self.board.uuidString)/understanding/records").path))
        #expect(try rig.journal.boardSourceIDs(boardID: Self.board, kind: .record).isEmpty)
        #expect(rig.trace.lines.contains {
            $0.hasPrefix("[canvas memory] archivist board=\(Self.board.uuidString) job=job-1 failed: ")
        })
    }

    // MARK: - Concurrency

    @Test("one run per board; jobs that finish during a run coalesce into one follow-up run")
    func coalesces() throws {
        let rig = try Self.rig(answers: [Self.answer(jobIDs: ["job-1"]), Self.answer(jobIDs: ["job-2", "job-3"])],
                               gated: true)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        rig.archivist.submit(Self.job("job-1"))
        #expect(rig.runner.started.wait(timeout: .now() + 5) == .success)
        rig.archivist.submit(Self.job("job-2"))
        rig.archivist.submit(Self.job("job-3"))
        rig.runner.gate?.signal()
        #expect(rig.runner.started.wait(timeout: .now() + 5) == .success)
        rig.runner.gate?.signal()
        #expect(rig.archivist.drain(timeout: 10))

        #expect(rig.runner.requests.count == 2)
        let second = try #require(rig.runner.requests.last)
        #expect(second.prompt.contains("job-2") && second.prompt.contains("job-3"))
        #expect(!second.prompt.contains("Job job-1,"), "the first job is not written twice")
        #expect(Set(try rig.journal.boardDocuments(boardID: Self.board, kind: .record).map(\.docID))
                == ["job-1", "job-2", "job-3"])
    }

    @Test("the archivist starts after the fact writer records the job, off the calling thread, never inside it")
    func notOnTheVoicePath() throws {
        let rig = try Self.rig(answers: [Self.answer(jobIDs: ["job-1"])], gated: true)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        let base = RecordingWriter()
        let pass = JobFollowUpPass(base: base, index: nil, archivist: rig.archivist)
        let completed = Box<JobRecordOutcome?>(nil)
        pass.recordJobFinished(Self.job("job-1")) { completed.value = $0 }
        // The writer has completed while the archivist's runner is held at the gate.
        #expect(completed.value == .saved)
        #expect(base.jobs.map(\.jobID) == ["job-1"])
        #expect(rig.runner.started.wait(timeout: .now() + 5) == .success)
        #expect(pass.drain(timeout: 0.1), "draining the writer does not wait for the archivist")
        rig.runner.gate?.signal()
        #expect(rig.archivist.drain(timeout: 10))
        #expect(rig.runner.ranOnMainThread == [false])
    }

    @Test("with the archivist off, a finished job runs no agent")
    func offRunsNothing() throws {
        let rig = try Self.rig(answers: [Self.answer(jobIDs: ["job-1"])], enabled: false)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        rig.archivist.submit(Self.job("job-1"))
        #expect(rig.archivist.drain(timeout: 5))
        #expect(rig.runner.requests.isEmpty)
    }

    // MARK: - Inputs

    @Test("the archivist reads the trajectory with its own limits, not the memory manager's")
    func trajectoryLimits() throws {
        let long = String(repeating: "r", count: 3_000) + "END-OF-RESULT"
        let lines = [
            #"{"type":"user","uuid":"u1","message":{"role":"user","content":"Find the order"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"role":"assistant","content":[{"type":"tool_use","name":"Read","input":{"file_path":"docs/design.md"}}]}}"#,
            #"{"type":"user","uuid":"r1","parentUuid":"a1","message":{"role":"user","content":[{"type":"tool_result","content":"\#(long)"}]}}"#,
        ]
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("trajectory-\(UUID().uuidString).jsonl")
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        try data.write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let window = TurnWindow(transcriptPath: path.path, startOffset: 0, endOffset: UInt64(data.count),
                                rootUUID: "u1", promptID: "")
        let digest = Digest(summary: "Found the order.", changes: [], verification: "", nextSteps: [], blockers: [],
                            completionStatus: .completed, verificationStatus: .notVerified, evidence: [])

        #expect(try !TrajectoryReader.read(window: window).contains("END-OF-RESULT"),
                "the manager's limit cuts the result at 600 characters")

        let rig = try Self.rig(answers: [Self.answer(jobIDs: ["job-1"])])
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        rig.archivist.submit(Self.job("job-1", content: .dispatch(digest, window)))
        #expect(rig.archivist.drain(timeout: 10))
        let prompt = try #require(rig.runner.requests.first?.prompt)
        #expect(prompt.contains(long), "the archivist keeps a 3,000-character result whole")
        #expect(TrajectoryReader.Limits.archivist == .init(toolInput: 2_000, toolResult: 4_000, characters: 200_000))
        #expect(TrajectoryReader.Limits.standard == .init(toolInput: 400, toolResult: 600, characters: 60_000))
    }

    @Test("a run is told what the job was, the findings, and the board's existing records by id")
    func promptCarriesJobAndExistingTitles() async throws {
        let rig = try Self.rig(answers: [Self.answer(jobIDs: ["job-1"]), Self.answer(jobIDs: ["job-2"])])
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        rig.archivist.submit(Self.job("job-1"))
        #expect(rig.archivist.drain(timeout: 10))
        rig.archivist.submit(Self.job("job-2", brief: "What changed in the capture path?"))
        #expect(rig.archivist.drain(timeout: 10))

        let first = try #require(rig.runner.requests.first)
        #expect(first.harness == .claude && first.model == "test-model" && first.cwd == "/tmp/repo")
        #expect(first.prompt.contains("Where does the echo canceller run?"))
        #expect(first.prompt.contains("The echo canceller runs before recognition."), "the lookup's findings")
        let second = try #require(rig.runner.requests.last)
        #expect(second.prompt.contains("record:job-1"))
        #expect(second.prompt.contains("Where the echo canceller runs (job-1)"))
        // Anticipated answers live inside their record, so only records are listed.
        #expect(!second.prompt.contains("Why does the echo canceller run before recognition?"))
    }

    @Test("an update revises an earlier answer by id, in the journal, the file and the index")
    func updatesReviseEarlierDocuments() async throws {
        let rig = try Self.rig(answers: [Self.answer(jobIDs: ["job-1"])])
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        rig.archivist.submit(Self.job("job-1"))
        #expect(rig.archivist.drain(timeout: 10))
        let earlier = try #require(try rig.journal.boardDocuments(boardID: Self.board, kind: .record)
            .first { $0.docID == "job-1" })

        let update = """
        [{"id": "record:\(earlier.docID)", "title": "How long is the ring buffer?",
          "markdown": "# How long is the ring buffer?\\n\\nFour seconds [1].\\n\\n[1] Sources/Ring.swift:12"}]
        """
        let second = Self.answer(jobIDs: ["job-2"], updates: update)
        // A fresh archivist over the same journal and directory, with the new answer.
        let runner = FakeArchivistRunner(answers: [second])
        let archivist = Archivist(
            enabled: { true },
            plan: { _ in ArchivistPlan(harness: .claude, model: "test-model", repoPath: "/tmp/repo") },
            documents: rig.journal, index: rig.index, runner: { runner.run($0) },
            directory: rig.directory, trace: { _ in })
        archivist.submit(Self.job("job-2"))
        #expect(archivist.drain(timeout: 10))
        await rig.index.drain()

        let revised = try #require(try rig.journal.boardDocuments(boardID: Self.board, kind: .record)
            .first { $0.docID == earlier.docID })
        #expect(revised.markdown.contains("Four seconds"))
        let file = rig.directory.appendingPathComponent(
            "\(Self.board.uuidString)/understanding/records/2026-09-21-\(earlier.docID).md")
        #expect(try String(contentsOf: file, encoding: .utf8).contains("Four seconds"))
        let texts = try await rig.journal.queue.read { db in
            try String.fetchAll(db, sql: "SELECT text FROM board_chunks WHERE sourceID = ?",
                                arguments: ["record:\(earlier.docID)"])
        }
        #expect(texts.contains { $0.contains("Four seconds") })
    }

    @Test("a record file that went missing is written again from its journal row")
    func missingFileIsRestored() throws {
        let rig = try Self.rig(answers: [Self.answer(jobIDs: ["job-1"]), Self.answer(jobIDs: ["job-2"])])
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        rig.archivist.submit(Self.job("job-1"))
        #expect(rig.archivist.drain(timeout: 10))
        let file = rig.directory.appendingPathComponent(
            "\(Self.board.uuidString)/understanding/records/2026-09-21-job-1.md")
        try FileManager.default.removeItem(at: file)
        rig.archivist.submit(Self.job("job-2"))
        #expect(rig.archivist.drain(timeout: 10))
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: - Journal

    @Test("board documents are upserted by id and removed with their board")
    func journalDocuments() throws {
        let journal = try Journal.inMemory()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let document = BoardDocument(boardID: Self.board, docID: "job-1", kind: .record, title: "T",
                                     markdown: "# T", jobID: "job-1", createdAt: now, updatedAt: now)
        try journal.upsertBoardDocument(document)
        var edited = document
        edited.markdown = "# T\n\nMore."
        edited.updatedAt = now.addingTimeInterval(60)
        try journal.upsertBoardDocument(edited)
        let stored = try journal.boardDocuments(boardID: Self.board, kind: .record)
        #expect(stored == [edited])
        try journal.purge(boardID: Self.board, sessionID: "s1")
        #expect(try journal.boardDocuments(boardID: Self.board, kind: nil).isEmpty)
        try journal.upsertBoardDocument(document)
        #expect(try journal.boardDocuments(boardID: Self.board, kind: nil).isEmpty, "a purged board gains none")
    }

    // MARK: - Ranking and budget

    @Test("a job record outranks a project document that mentions the same terms")
    func recordOutranksDocument() async throws {
        let journal = try Journal.inMemory()
        let index = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(), trace: { _ in })
        // Only the open board is embedded.
        index.warm(boardID: Self.board)
        let at = Date()
        index.upsert(BoardRetrievalSource(boardID: Self.board, sourceID: "doc:ring.md", kind: .doc,
                                          provenance: "/ring.md", title: "Ring buffer notes",
                                          text: "The ring buffer length was checked in the capture code.",
                                          recordedAt: at))
        index.upsert(BoardRetrievalSource(boardID: Self.board, sourceID: "record:job-1", kind: .record,
                                          provenance: "/r.md", title: "How long is the ring buffer?",
                                          text: "How long is the ring buffer? The ring buffer length is four seconds.",
                                          recordedAt: at))
        await index.drain()
        let passages = try await BoardRetriever(store: journal, embedder: ConceptEmbedder(), cache: index.cache,
                                                trace: { _ in })
            .retrieve(boardID: Self.board, query: "how long is the ring buffer")
        #expect(passages.first?.chunk.kind == .record)
        let fusion = BoardRankFusion()
        let order: [BoardSourceKind] = [.record, .overview, .memory, .source, .doc, .island, .workingMemory]
        for (higher, lower) in zip(order, order.dropFirst()) {
            #expect((fusion.kindPrior[higher] ?? 0) > (fusion.kindPrior[lower] ?? 0), "\(higher) over \(lower)")
        }
    }

    @Test("an explicit character budget is still respected by the cut")
    func budget() {
        // No default limit; `select` still honours one.
        #expect(BoardRetrievalOptions().maxCharacters == .max)
        let chunk = { (id: Int64) in
            BoardChunk(id: id, boardID: Self.board, sourceID: "record:\(id)", ordinal: 0, kind: .record,
                       provenance: "p", title: "t", locator: "",
                       text: String(repeating: "word ", count: 180), recordedAt: Date())
        }
        let candidates = (1...6).map { BoardPassage(chunk: chunk($0), score: 1) }
        let chosen = BoardRankFusion.select(candidates, maxPassages: 5, maxCharacters: 3_000)
        #expect(chosen.reduce(0) { $0 + $1.text.count } <= 3_000)
        #expect(chosen.count == 4)
    }

    // MARK: - The agent command

    @Test("Claude runs read-only with a JSON schema; Codex runs in a read-only sandbox with an output schema")
    func commandShapes() {
        let request = ArchivistRunRequest(harness: .claude, model: "claude-opus-5", cwd: "/repo",
                                          prompt: "p", schema: ArchivistOutput.jobSchemaJSON, timeout: 600)
        let claude = ArchivistAgentCLI.claudeArguments(request)
        #expect(claude.starts(with: ["-p", "--model", "claude-opus-5"]))
        #expect(claude.contains("--json-schema") && claude.contains("--safe-mode"))
        let allowed = claude[(claude.firstIndex(of: "--allowedTools") ?? 0) + 1]
        #expect(allowed.contains("Read") && allowed.contains("Bash(git log:*)"))
        #expect(!claude.joined(separator: " ").contains("Edit") && !claude.joined(separator: " ").contains("Write"))

        let codex = ArchivistAgentCLI.codexArguments(
            ArchivistRunRequest(harness: .codex, model: "gpt-5.6-sol", cwd: "/repo", prompt: "p",
                                schema: ArchivistOutput.jobSchemaJSON, timeout: 600),
            schemaPath: "/tmp/s.json", outputPath: "/tmp/o.json")
        #expect(codex.first == "exec")
        #expect(codex.contains("read-only") && codex.contains("--output-schema") && codex.contains("-o"))
        #expect(codex.last == "-")
    }

    @Test("knowledge base runs pass low effort: --effort on Claude, model_reasoning_effort on Codex")
    func effortFlags() throws {
        let claude = ArchivistAgentCLI.claudeArguments(ArchivistRunRequest(
            harness: .claude, model: "claude-opus-5-5", cwd: "/repo", prompt: "p",
            schema: ArchivistOutput.jobSchemaJSON, timeout: 600, effort: "low"))
        let i = try #require(claude.firstIndex(of: "--effort"))
        #expect(claude[i + 1] == "low")

        let codex = ArchivistAgentCLI.codexArguments(ArchivistRunRequest(
            harness: .codex, model: "gpt-6-sol", cwd: "/repo", prompt: "p",
            schema: ArchivistOutput.jobSchemaJSON, timeout: 600, effort: "low"),
            schemaPath: "/tmp/s.json", outputPath: "/tmp/o.json")
        let j = try #require(codex.firstIndex(of: "-c"))
        #expect(codex[j + 1] == "model_reasoning_effort=\"low\"")
        #expect(codex.last == "-")

        let none = ArchivistAgentCLI.claudeArguments(ArchivistRunRequest(
            harness: .claude, model: nil, cwd: "/repo", prompt: "p", schema: "{}", timeout: 600))
        #expect(!none.contains("--effort"))
    }

    @Test("the plans that write the knowledge base carry low effort")
    func plansCarryLowEffort() {
        let board = Board(name: "b", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID()))
        let codexBoard = Board(name: "c", cwd: "/repo", target: .headless(agent: .codex, sessionID: UUID()))
        #expect(ArchivistPlan.forBoard(board)?.effort == "low")
        #expect(ArchivistPlan.forBoard(codexBoard)?.effort == "low")
    }

    @Test("the job schema is strict: every object closes its keys and requires every property")
    func strictSchema() throws {
        for schema in [ArchivistOutput.jobSchemaJSON] {
            let root = try #require(try JSONSerialization.jsonObject(with: Data(schema.utf8)) as? [String: Any])
            func check(_ node: Any) {
                guard let object = node as? [String: Any] else { return }
                if let properties = object["properties"] as? [String: Any] {
                    #expect(object["additionalProperties"] as? Bool == false)
                    #expect(Set(object["required"] as? [String] ?? []) == Set(properties.keys))
                    properties.values.forEach(check)
                }
                if let items = object["items"] { check(items) }
            }
            check(root)
        }
    }
}
