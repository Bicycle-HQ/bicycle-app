import Foundation
import Testing
import Base
import RuntimeCore
import KnowledgeBase
import Decide
import Compose
import Stage
import AssemblyCore
import VoiceTurn

// Cross-host plan, step 0: the same question must behave the same on the Mac and the web.
@Suite("Core input parity: what each host feeds the turn", .serialized)
@MainActor
struct CoreInputParityTests {
    static let boardID = UUID(uuidString: "0C1D2E3F-4A5B-4C6D-8E7F-90A1B2C3D4E5")!

    init() {
        CoreParityTests.useTemporarySupport()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/PresentationSkills", isDirectory: true)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("no-home-\(UUID().uuidString)")
        PresentationSkillRegistry.shared.loadAtLaunch(builtInRoot: root, home: home)
    }

    /// The Mac's voice prompt for a board, as `VoicePipelineFactory` builds it: `VoiceContext.assemble` over
    /// the fact store, with the board's guide block (the skill's voice goals and the general plan,
    /// `VoiceModel`).
    static func macPrompt(boardID: UUID, sessionID: String) throws -> String {
        let guide = [PresentationSkillRegistry.shared.voiceBlock(board: boardID),
                     GeneralPlanStore.shared.voiceBlock(board: boardID)]
            .compactMap { $0 }.filter { !$0.isEmpty }
        let context = VoiceContext(store: FactStore())
        return try context.assemble(sessionID: sessionID, boardID: boardID,
                                    guide: guide.isEmpty ? nil : guide.joined(separator: "\n\n")).prompt
    }

    /// The engine's voice prompt, as `BicycleEngine.voiceTurnSpec` builds it, with the Mac's capability flags
    /// unless a test names others.
    static func enginePrompt(boardID: UUID?, capabilities: CapabilityFlags = .mac,
                             teachingDepth: String? = nil) -> String {
        CoreAssembler.voiceContext(boardID: boardID, teachingDepth: teachingDepth, capabilities: capabilities).prompt
    }

    @Test("a fresh board: the voice prompt is the same on both hosts")
    func freshBoardPrompt() throws {
        let board = UUID()
        let mac = try Self.macPrompt(boardID: board, sessionID: "parity-\(board.uuidString.prefix(8))")
        let engine = Self.enginePrompt(boardID: board)
        #expect(mac == engine, "first difference: \(Self.firstDifference(mac, engine))")
        #expect(!mac.contains("no project summary yet"), "a board with no folder has no knowledge base to wait for")
    }

    @Test("a board with a skill: the skill's voice goals reach the voice on both hosts")
    func skillVoiceGoalsReachBothPrompts() throws {
        let board = UUID()
        let learn = try #require(PresentationSkillRegistry.shared.skill("learn"), "the learn pack loads")
        PresentationSkillRegistry.shared.setBoardContext(learn, plan: nil, board: board)
        defer {
            // The general skill clears a board's context (`setBoardContext`).
            if let general = PresentationSkillRegistry.shared.skill("general") {
                PresentationSkillRegistry.shared.setBoardContext(general, plan: nil, board: board)
            }
        }
        let block = try #require(PresentationSkillRegistry.shared.voiceBlock(board: board))
        let mac = try Self.macPrompt(boardID: board, sessionID: "parity-\(board.uuidString.prefix(8))")
        let engine = Self.enginePrompt(boardID: board)
        #expect(mac.contains(block), "the Mac's prompt carries the skill block")
        #expect(mac == engine, "first difference: \(Self.firstDifference(mac, engine))")
    }

    @Test("the web's prompt differs from the Mac's only by its capability line")
    func webDiffersOnlyByCapabilityLine() throws {
        let board = UUID()
        let mac = try Self.macPrompt(boardID: board, sessionID: "parity-\(board.uuidString.prefix(8))")
        let web = Self.enginePrompt(boardID: board, capabilities: CapabilityFlags(
            hasEmbeddings: false, hasSources: false, hasAgents: false, hasLocalModels: false, hasFolders: false))
        let line = try #require(CoreAssembler.capabilityLine(CapabilityFlags(
            hasEmbeddings: false, hasSources: false, hasAgents: false, hasLocalModels: false, hasFolders: false)))
        #expect(web.replacingOccurrences(of: "## What you can do here\n" + line + "\n\n", with: "") == mac)
    }

    @Test("teaching depth renders the same line on both hosts")
    func teachingDepthIsShared() throws {
        let board = UUID()
        let depth = try #require(CoreAssemblerSettings(teachingDepth: "deep").teachingDepthLine)
        let mac = try VoiceContext(store: FactStore()).assemble(sessionID: "parity-depth-\(board.uuidString.prefix(8))",
                                                                 boardID: board, teachingDepth: depth).prompt
        let engine = Self.enginePrompt(boardID: board, teachingDepth: depth)
        #expect(mac == engine, "first difference: \(Self.firstDifference(mac, engine))")
        #expect(engine.contains(depth))
    }

    @Test("the engine installs an example writer, as the Mac's CollaborationPresenter does")
    func engineInstallsExampleWriter() async {
        ExampleWriterTasks.shared.setWriter(nil)
        let models = CoreParityTests.CannedModels(reply: CoreParityTests.reply, route: CoreParityTests.islandOnlyRoute)
        let engine = CoreAssembler.make(capabilities: CoreParityTests.capabilities(models: models))
        #expect(ExampleWriterTasks.shared.hasWriter, "a teaching turn finds a writer")
        await engine.finish()
        #expect(!ExampleWriterTasks.shared.hasWriter, "finish removes the engine's writer")
    }

    @Test("an engine built inside a host that has a writer keeps the host's")
    func engineKeepsTheHostsWriter() async {
        let hostWriter: ExampleWriterTasks.Writer = { _ in .failed("host") }
        ExampleWriterTasks.shared.setWriter(hostWriter)
        defer { ExampleWriterTasks.shared.setWriter(nil) }
        let models = CoreParityTests.CannedModels(reply: CoreParityTests.reply, route: CoreParityTests.islandOnlyRoute)
        let engine = CoreAssembler.make(capabilities: CoreParityTests.capabilities(models: models))
        await engine.finish()
        #expect(ExampleWriterTasks.shared.hasWriter, "the host's writer survives the engine's finish")
    }

    @Test("the unsure band is one shared setting with the Mac's default")
    func unsureBandIsShared() {
        var settings = CoreAssemblerSettings()
        #expect(settings.unsureBand == UnsureBandChoice(stored: nil), "the same default as the Mac's setting")
        settings.apply(CoreSettings([UnsureBandChoice.storageKey: .string("answer")]))
        #expect(settings.unsureBand == .answer)
        #expect(settings.effective(merging: CoreSettings([:])).values[UnsureBandChoice.storageKey] == .string("answer"))
    }

    @Test("a board with working memory: the same memory gives the same prompt on both hosts")
    func workingMemoryPromptIsShared() async throws {
        let board = UUID()
        let store = try await BlobWorkingMemoryStore.open(blobs: MemoryBlobStore(), sessionFacts: FactStore())
        let entry = WorkingMemory.CacheEntry(
            id: PainterMemoryEntry.id(islandID: "answer-1"), text: "Heap: the smallest item is on top.",
            source: PainterMemoryEntry.source, writtenAt: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try store.save(WorkingMemory(boardID: board, repoPath: nil, version: 0, disk: "", cache: [entry],
                                         updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                                         producedByJob: nil, transcriptOffsets: [:]), expectedVersion: 0)
        let mac = try VoiceContext(store: FactStore(), memoryStore: store)
            .assemble(sessionID: "parity-mem-\(board.uuidString.prefix(8))", boardID: board).prompt
        let engine = CoreAssembler.voiceContext(boardID: board, memory: try store.load(boardID: board)).prompt
        #expect(mac.contains("Heap: the smallest item is on top."), "the Mac's prompt carries the memory")
        #expect(mac == engine, "first difference: \(Self.firstDifference(mac, engine))")
    }

    @Test("the engine keeps working memory: an island it writes leaves the author's entry, as on the Mac")
    func engineWritesPainterEntry() async throws {
        let models = CoreParityTests.CannedModels(reply: CoreParityTests.reply, route: CoreParityTests.islandOnlyRoute)
        let engine = CoreAssembler.make(capabilities: CoreParityTests.capabilities(models: models,
                                                                                  http: CoreParityTests.AuthorHTTP()))
        await engine.handle(.start(StartConfig()))
        await engine.handle(.userText(text: "How does a heap work?", boardID: Self.boardID))
        _ = await CoreParityTests.collect(engine) { received in
            CoreParityTests.islandLanded(received)
                && received.contains { if case .turnState(.off) = $0 { true } else { false } }
        }
        // The writer hands each write to its own task; give it a moment.
        var entries: [WorkingMemory.CacheEntry] = []
        for _ in 0..<200 {
            entries = engine.workingMemory.load(Self.boardID)?.cache ?? []
            if !entries.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await engine.finish()
        #expect(entries.contains { $0.source == PainterMemoryEntry.source }, "the landed island wrote its entry")
    }

    @Test("default models: a fresh Mac and the engine send every lane to the same Bicycle Cloud route")
    func defaultModelsAreShared() throws {
        // A fresh Mac: no saved rows, as `SettingsService.assemble` reads an empty store.
        let mac = VoiceTuningSettings(asr: ASRConfig(rows: [:]), tts: TTSConfig(rows: [:]),
                                      voiceLLM: VoiceLLMConfig(rows: [:]), authoringLLM: AuthoringLLMConfig(rows: [:]),
                                      agent: AgentConfig(rows: [:]), app: AppConfig(rows: [:]))
        let engine = CoreAssemblerSettings()
        #expect(mac.usesBicycleVoice && mac.usesBicycleAuthoring, "a fresh Mac answers and writes on Bicycle Cloud")
        #expect(engine.credential.kind == FastMode.credential.kind)
        #expect(try ClassifierRoute.voice(settings: mac, credential: FastMode.credential).model == engine.model,
                "the voice lane")
        #expect(AuthoringLanePlan.model(settings: mac) == engine.model, "the island author and example writer")
    }

    /// Where two prompts first part, with a little context, for the failure line.
    static func firstDifference(_ a: String, _ b: String) -> String {
        let x = Array(a), y = Array(b)
        var i = 0
        while i < min(x.count, y.count), x[i] == y[i] { i += 1 }
        if i == x.count && i == y.count { return "none" }
        let window = { (s: [Character]) in String(s[max(0, i - 40)..<min(s.count, i + 80)]) }
        return "at \(i) of \(x.count)/\(y.count): mac «\(window(x))» engine «\(window(y))»"
    }
}
