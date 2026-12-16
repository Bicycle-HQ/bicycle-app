import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Work

// VOI-202: L1 is always on and detailed. There is no working-memory switch:
// every finished job on a board runs the memory manager, the voice turn
// carries the whole L1 up to about 8k tokens, and the memory model picker
// offers Sonnet 5, Haiku 4.5 and GPT-5.6 Terra beside Opus and Sol.

/// A memory-manager transport that answers every call the same way and
/// counts them.
final class L1CountingTransport: @unchecked Sendable, ModelCalling {
    private let lock = NSLock()
    private var _users: [String] = []
    private var _efforts: [String?] = []
    private let answer: String
    /// Answers given first, in order, before `answer` for every later call.
    private var script: [String]
    var gate: DispatchSemaphore?

    init(answer: String = "<disk>A detailed L1.</disk>\n<reasons>Rewrote it.</reasons>", script: [String] = []) {
        self.answer = answer
        self.script = script
    }

    var users: [String] { lock.lock(); defer { lock.unlock() }; return _users }
    /// Each call's `output_config.effort` (Anthropic) or `reasoning_effort`
    /// (chat completions), in order.
    var efforts: [String?] { lock.lock(); defer { lock.unlock() }; return _efforts }

    private func record(_ user: String, effort: String?) -> (DispatchSemaphore?, String) {
        lock.lock(); defer { lock.unlock() }
        _users.append(user)
        _efforts.append(effort)
        return (gate, script.isEmpty ? answer : script.removeFirst())
    }

    func call(_ call: ModelCall) async -> Result<ModelReply, ModelCallFailure> {
        let request = call.request.urlRequest
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
        let user = ((body?["messages"] as? [[String: Any]])?.last?["content"] as? String) ?? ""
        let effort = (body?["output_config"] as? [String: Any])?["effort"] as? String
            ?? body?["reasoning_effort"] as? String
        let (gate, text) = record(user, effort: effort)
        if let gate {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async { gate.wait(); continuation.resume() }
            }
        }
        return .success(ModelReply(text: text, stopReason: "end_turn", inputTokens: 10, outputTokens: 10))
    }
}

/// Lines a component traced, in order.
final class L1Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return stored }
}

/// A writer that must never be reached: L1 has no off switch to fall back on.
private final class UnreachedWriter: FactStoreWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var _jobs: [String] = []
    var jobs: [String] { lock.lock(); defer { lock.unlock() }; return _jobs }
    func recordDispatched(sessionID: String, repoPath: String?, turnID: String, digest: Digest,
                          at: Date) -> FactStorePass.PassResult { FactStorePass.PassResult() }
    func recordTyped(sessionID: String, repoPath: String?, turnID: String, message: String,
                     at: Date) -> FactStorePass.PassResult { FactStorePass.PassResult() }
    func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
        lock.lock(); _jobs.append(job.jobID); lock.unlock()
        completion(.skipped("fallback"))
    }
}

@Suite("L1 always on (VOI-202)")
struct L1AlwaysOnTests {
    static let board = UUID(uuidString: "00000000-0000-0000-0000-0000000011A1")!

    static func tempStore() -> FactStore {
        FactStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("l1-always-on-\(UUID().uuidString)", isDirectory: true))
    }

    static func job(_ id: String) -> BackgroundJobResult {
        BackgroundJobResult(boardID: board, jobID: id, brief: "brief for \(id)", sessionID: "s1", repoPath: "/repo",
                            finishedAt: Date(timeIntervalSince1970: 1_000),
                            content: .lookup(LookupAnswer(spoken: "answer \(id)", detail: "detail \(id)")))
    }

    // MARK: - No switch

    @Test("a finished job on a board always runs the memory manager; nothing is forwarded to the old writer")
    func jobAlwaysRunsManager() async throws {
        let transport = L1CountingTransport()
        let fallback = UnreachedWriter()
        let store = Self.tempStore()
        let pass = WorkingMemoryPass(
            fallback: fallback, store: store, config: { WorkingMemoryConfig() },
            route: { _ in MemoryRoute(credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"), model: nil) },
            project: { _ in "" }, transcriptPath: { _, _ in nil }, transport: transport, trace: { _ in })
        #expect(pass.runsManager(for: Self.job("j1")))
        pass.recordJobFinished(Self.job("j1")) { _ in }
        #expect(await pass.drainOffPool(timeout: 5))
        #expect(transport.users.count == 1)
        #expect(fallback.jobs.isEmpty)
        #expect(try store.load(boardID: Self.board)?.disk == "A detailed L1.")
    }

    @Test("the memory settings have no on/off row, and a stored one from before is ignored")
    func noSwitchRow() {
        #expect(!AppConfig.fieldNames.contains("workingMemoryEnabled"))
        let app = AppConfig(rows: ["workingMemoryEnabled": "false", "workingMemoryEffort": "high"])
        #expect(app.rows["workingMemoryEnabled"] == nil)
        #expect(WorkingMemoryConfig(settings: VoiceTuningSettings(firstChunkCharacters: 40, workingMemoryEffort: "high"))
                .effort == "high")
    }

    // MARK: - About 8k tokens in every voice prompt

    static func sections(_ count: Int, each: Int) -> String {
        let headings = ["What it is", "Parts and how they fit", "How the features work", "Decisions and why",
                        "Research findings", "Open questions", "Likely next questions", "Important files",
                        "Active work", "Unresolved"]
        return (0..<count).map { index in
            let heading = headings[index % headings.count]
            return "## \(heading) \(index)\n\n" + String(repeating: "Detail \(index). ", count: each / 10)
                .trimmingCharacters(in: .whitespaces)
        }.joined(separator: "\n\n")
    }

    @Test("the whole detailed L1 goes to the voice model, every section included, up to 30,000 characters")
    func wholeL1InVoice() {
        let disk = Self.sections(10, each: 2_000) // about 20,000 characters
        let memory = WorkingMemory(boardID: Self.board, repoPath: nil, version: 1, disk: disk, cache: [],
                                   updatedAt: Date(), producedByJob: nil, transcriptOffsets: [:])
        let rendered = memory.renderCappedForVoice().text
        #expect(rendered.contains(disk))
        for heading in ["Open questions", "Likely next questions", "Important files", "Active work", "Unresolved"] {
            #expect(rendered.contains("## \(heading)"), "\(heading) is kept")
        }
        #expect(WorkingMemory.maxVoiceCharacters == 30_000)
    }

    @Test("an L1 over the limit is cut at a paragraph boundary, within 30,000 characters")
    func overLimitCut() {
        let disk = Self.sections(20, each: 2_500) // about 50,000 characters
        let memory = WorkingMemory(boardID: Self.board, repoPath: nil, version: 1, disk: disk, cache: [],
                                   updatedAt: Date(), producedByJob: nil, transcriptOffsets: [:])
        let rendered = memory.renderCappedForVoice().text
        #expect(rendered.count <= WorkingMemory.maxVoiceCharacters)
        #expect(rendered.count > 25_000, "most of the budget is used")
        let body = rendered.replacingOccurrences(of: "# PROJECT\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(disk.hasPrefix(body), "a prefix of the disk, cut between paragraphs")
    }

    @Test("with a full disk the recent-work entries are dropped first, and the total stays within the limit")
    func cacheDroppedFirst() {
        let disk = Self.sections(12, each: 2_400) // about 29,000 characters
        let cache = (1...5).map {
            WorkingMemory.CacheEntry(id: "e\($0)", text: String(repeating: "finding ", count: 200), source: "manager",
                                     writtenAt: Date())
        }
        let memory = WorkingMemory(boardID: Self.board, repoPath: nil, version: 1, disk: disk, cache: cache,
                                   updatedAt: Date(), producedByJob: nil, transcriptOffsets: [:])
        let (text, dropped) = memory.renderCappedForVoice()
        #expect(text.count <= WorkingMemory.maxVoiceCharacters)
        #expect(dropped > 0)
        #expect(text.contains(disk))
    }

    @Test("the memory manager is asked for the detailed L1: its sections, next questions, about 8k tokens")
    func promptAsksForDetailedL1() {
        let system = MemoryManagerPrompt.system
        for phrase in ["8,000 tokens", "30,000 characters", "likely next questions", "research findings",
                       "decisions", "open questions", "sources and dates"] {
            #expect(system.lowercased().contains(phrase.lowercased()), "\(phrase)")
        }
    }

    // MARK: - The picker

    @Test("the picker offers Sonnet 5, Haiku 4.5 and GPT-5.6 Terra beside the board's agent, Opus and Sol")
    func pickerChoices() {
        #expect(WorkingMemoryModelChoice.pickerChoices.map(\.label)
                == ["Matches the board", "Claude Opus", "GPT-Sol", "Claude Sonnet 5.5", "Claude Sonnet 5", "Claude Haiku 4.5", "GPT-5.6 Terra"])
        #expect(WorkingMemoryModelChoice.claudeSonnet.stored == ModelCatalog.ID.claudeSonnet5)
        #expect(WorkingMemoryModelChoice.claudeHaiku.stored == ModelCatalog.ID.claudeHaiku45)
        #expect(WorkingMemoryModelChoice.gptTerra.stored == ModelCatalog.ID.gpt56Terra)
        for choice in WorkingMemoryModelChoice.pickerChoices {
            #expect(WorkingMemoryModelChoice(stored: choice.stored) == choice, "\(choice.label) round-trips")
        }
    }

    @Test("each new choice runs on its own provider's route")
    func pickerPlans() {
        let codexBoard = Board(name: "x", cwd: "/r", target: .headless(agent: .codex, sessionID: UUID()))
        func plan(_ choice: WorkingMemoryModelChoice) -> MemoryModelPlan {
            MemoryModelPlan.resolve(settings: VoiceTuningSettings(firstChunkCharacters: 40,
                                                                  workingMemoryModel: choice.stored),
                                    board: codexBoard)
        }
        #expect(plan(.claudeSonnet) == .claude(model: "claude-sonnet-5"))
        #expect(plan(.claudeHaiku) == .claude(model: "claude-haiku-4-5"))
        #expect(plan(.gptTerra) == .openAI(model: "gpt-5.6-terra"))
        #expect(plan(.boardAgent) == .openAI(model: "gpt-6-sol"))
    }
}
