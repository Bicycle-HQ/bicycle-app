#if DEBUG
// Demo boards carry paths on the owner's Mac: debug builds only.
import Base
import Runtime
import KnowledgeBase
import Compose
import Stage
import Work
import Foundation
import JournalKit

/// `swift run CanvasMac demo-seed <investment|inference|pr28|ambient|all> [--reset]`
/// Writes through the app's own persistence types. Backs up first to `~/.canvas-mac/backups/`; refuses while Canvas runs.
enum DemoSeed {

    /// Match the owner's settings.
    static let codexModel = "gpt-5.6-terra"
    static let claudeModel = "claude-sonnet-5"
    static let authorModel = "mercury-2.5"

    // MARK: - Entry

    static func run(arguments: [String]) async -> Int32 {
        let known = registryOrder
        guard let key = arguments.first, key == "all" || known.contains(key) else {
            print("usage: swift run CanvasMac demo-seed <\((known + ["all"]).joined(separator: "|"))> [--reset]")
            return 2
        }
        let reset = arguments.contains("--reset")
        let wanted = key == "all" ? known : [key]
        let specs = wanted.compactMap { name -> DemoBoardSpec? in
            guard let spec = registry[name] else {
                print("demo-seed: \(name) is not written yet; skipping it.")
                return nil
            }
            return spec
        }
        guard !specs.isEmpty else { return 1 }

        if let running = runningCanvas() {
            print("demo-seed: Canvas is running (\(running)). Quit it first: the seed writes the same journal and board files the app writes, and two writers at once can corrupt them.")
            return 1
        }

        let support = SupportDirectories.supportDirectory
        let journalURL = support.appendingPathComponent("journal.sqlite")
        let boardsURL = support.appendingPathComponent("boards", isDirectory: true)

        // Build every board first, so a missing server or file stops the seed with nothing written.
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded())
        var built: [(DemoBoardSpec, [SeedBoard])] = []
        if !reset {
            for spec in specs {
                do {
                    built.append((spec, try spec.build(now)))
                } catch {
                    print("demo-seed: could not build \(spec.key): \(error)")
                    return 1
                }
            }
        }

        let backup: URL
        do {
            backup = try makeBackup(support: support, journal: journalURL, boards: boardsURL)
        } catch {
            print("demo-seed: backup failed, nothing written: \(error)")
            return 1
        }
        print("demo-seed: backup written to \(backup.path)")

        do {
            let journal = try Journal(path: journalURL.path)
            let boardStore = BoardStore(directory: boardsURL)
            for spec in specs { try remove(spec, journal: journal, boardStore: boardStore) }
            if reset {
                for spec in specs {
                    print("demo-seed: removed \(spec.key): " + spec.owned.map { "\"\($0.name)\"" }.joined(separator: ", "))
                }
                print("demo-seed: nothing else was changed or restored.")
                return 0
            }
            for (_, boards) in built {
                for board in boards { try write(board, journal: journal, boardStore: boardStore) }
            }
            try report(boards: built.flatMap(\.1), journal: journal, boardStore: boardStore, backup: backup)
        } catch {
            print("demo-seed: failed: \(error)")
            print("demo-seed: to undo, quit Canvas and copy \(backup.path)/journal.sqlite and boards/ back into \(support.path)")
            return 1
        }
        return 0
    }

    // MARK: - Safety

    /// Matches the app bundle and a bare `CanvasMac` executable; skips this process and other `demo-seed` runs.
    static func runningCanvas() -> String? {
        guard let output = try? runProcess("/bin/ps", ["-axo", "pid=,command="], input: nil) else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let space = trimmed.firstIndex(of: " "),
                  let pid = Int32(trimmed[..<space]), pid != me else { continue }
            let command = trimmed[trimmed.index(after: space)...].trimmingCharacters(in: .whitespaces)
            guard !command.contains("demo-seed") else { continue }
            let executable = command.split(separator: " ").first.map(String.init) ?? ""
            if command.contains("CanvasMac.app/") || (executable as NSString).lastPathComponent == "CanvasMac" {
                return "pid \(pid): \(command.prefix(120))"
            }
        }
        return nil
    }

    static func makeBackup(support: URL, journal: URL, boards: URL) throws -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let folder = support.appendingPathComponent("backups", isDirectory: true)
            .appendingPathComponent("demo-seed-\(formatter.string(from: Date()))", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let source = URL(fileURLWithPath: journal.path + suffix)
            guard fm.fileExists(atPath: source.path) else { continue }
            try fm.copyItem(at: source, to: folder.appendingPathComponent(source.lastPathComponent))
        }
        if fm.fileExists(atPath: boards.path) {
            try fm.copyItem(at: boards, to: folder.appendingPathComponent("boards", isDirectory: true))
        }
        return folder
    }

    /// Same order as `SessionManager.deleteBoard` (tombstone first). A missing board is not an error.
    static func remove(_ spec: DemoBoardSpec, journal: Journal, boardStore: BoardStore) throws {
        for identity in spec.owned {
            let sessionID = identity.sessionID.uuidString.lowercased()
            try journal.purge(boardID: identity.boardID, sessionID: sessionID)
            try journal.purge(boardID: identity.boardID)
            try journal.purgeCards(sessionID: sessionID)
            try boardStore.delete(id: identity.boardID)
        }
        for file in spec.ownedFiles where FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }

    // MARK: - Writing one board

    static func write(_ seed: SeedBoard, journal: Journal, boardStore: BoardStore) throws {
        let board = Board(id: seed.identity.boardID, name: seed.identity.name, cwd: seed.cwd,
                          target: .headless(agent: seed.agent, sessionID: seed.identity.sessionID),
                          createdAt: seed.createdAt, autoNamed: false)
        try boardStore.save(board)

        let sessionID = board.sessionID
        // The journal replays by row id, not timestamp: append in time order.
        var lastTurnID: Int64 = 0
        var lastAt = seed.createdAt
        for (at, kind) in seed.events.sorted(by: { $0.0 < $1.0 }) {
            let recorded = try journal.append(JournalEvent(at: at, sessionID: sessionID, boardID: board.id, kind: kind))
            if case .turn = kind, let id = recorded.id { lastTurnID = id }
            lastAt = max(lastAt, at)
        }
        if let summary = seed.conversationSummary, lastTurnID > 0 {
            let at = lastAt.addingTimeInterval(1)
            try journal.append(JournalEvent(
                at: at, sessionID: sessionID, boardID: board.id,
                kind: .conversationSummary(ConversationSummary(text: summary, coversThroughEventID: lastTurnID,
                                                               generatedAt: at))))
        }
        try journal.record(seed.activity.sorted { $0.at < $1.at })

        let store = JournalWorkingMemoryStore(journal: journal)
        try store.deleteMemory(boardID: board.id)
        let memory = WorkingMemory(boardID: board.id, repoPath: seed.cwd, version: 0, disk: seed.orientation,
                                   cache: seed.memory, updatedAt: lastAt, producedByJob: "demo-seed",
                                   transcriptOffsets: [:])
        try store.save(memory, expectedVersion: 0)

        let fm = FileManager.default
        for copy in seed.files {
            try fm.createDirectory(at: copy.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: copy.destination.path) { try fm.removeItem(at: copy.destination) }
            try fm.copyItem(at: copy.source, to: copy.destination)
        }
    }

    // MARK: - Report

    /// Sizes come from `VoiceContext.assemble`, so they are what the model receives.
    static func report(boards seeded: [SeedBoard], journal: Journal, boardStore: BoardStore, backup: URL) throws {
        let store = JournalWorkingMemoryStore(journal: journal)
        let ids = Set(seeded.map(\.identity.boardID))
        let boards = try boardStore.loadAll().filter { ids.contains($0.id) }
        for board in boards {
            let scope = ConversationScope.board(id: board.id, sessionID: board.sessionID)
            let summary = try journal.latestSummary(scope)?.text
            let turns = try journal.recentTurns(scope, count: 20)
            let assembled = try VoiceContext(store: FactStore(), memoryStore: store)
                .assemble(sessionID: board.sessionID, conversationSummary: summary,
                          boardID: board.id)
            let memory = try store.load(boardID: board.id)
            let voiceMemory = memory?.renderCappedForVoice()
            let objects = CanvasReplay.state(from: try journal.events(boardID: board.id)).objects
            let runs = try journal.runs(boardID: board.id)

            print("")
            print("\(board.name)  (\(board.id.uuidString))")
            print("  board file: \(boardStore.directory.path)/\(board.id.uuidString).json")
            print("  islands: \(objects.count)  runs: \(runs.count)  turns: \(turns.count)  summary: \(summary.map { "\($0.count) chars" } ?? "none")")
            print("  working memory: v\(memory?.version ?? 0), \(memory?.cache.count ?? 0) entries, disk \(memory?.disk.count ?? 0) chars (voice cap \(WorkingMemory.maxVoiceDiskCharacters))")
            print("  memory as the voice model reads it: \(voiceMemory?.text.count ?? 0) chars, dropped entries \(voiceMemory?.droppedEntries ?? 0) (cap \(WorkingMemory.maxRenderedCharacters))")
            print("  assembled voice context: \(assembled.prompt.count) chars, cached prefix \(assembled.cacheablePrefixLength)")
            if (memory?.disk.count ?? 0) > WorkingMemory.maxVoiceDiskCharacters {
                print("  WARNING: the orientation is over the voice disk cap and will be cut in the prompt.")
            }

            var dump = assembled.prompt + "\n\n# RESUMED TURNS (sent as messages, not in the system context)\n"
            for turn in turns { dump += "\(turn.role): \(turn.text)\n" }
            let file = backup.appendingPathComponent("voice-context-\(board.id.uuidString.prefix(8))-\(board.id.uuidString.suffix(4)).txt")
            try dump.write(to: file, atomically: true, encoding: .utf8)
            print("  voice context written to \(file.path)")
        }
        print("")
        print("demo-seed: done. Open Canvas and pick the board in the sidebar.")
    }

    // MARK: - Processes

    static func runProcess(_ path: String, _ arguments: [String], input: String?) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        let inPipe = Pipe()
        if input != nil { process.standardInput = inPipe }
        try process.run()
        if let input {
            inPipe.fileHandleForWriting.write(Data(input.utf8))
            try inPipe.fileHandleForWriting.close()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - The spec a demo file provides

/// `build` runs before anything is written, so it may read servers and files and throw.
struct DemoBoardSpec {
    let key: String
    /// Fixed ids: `--reset` and a re-run remove exactly these.
    let owned: [DemoBoardIdentity]
    var ownedFiles: [URL] = []
    let build: (_ now: Date) throws -> [SeedBoard]
}

struct DemoBoardIdentity {
    let boardID: UUID
    let sessionID: UUID
    let name: String
}

struct SeedBoard {
    let identity: DemoBoardIdentity
    let cwd: String
    var agent: Board.Agent = .codex
    let createdAt: Date
    /// Cut at `WorkingMemory.maxVoiceDiskCharacters` in the voice prompt.
    let orientation: String
    /// The only way island contents reach the voice model.
    var memory: [WorkingMemory.CacheEntry] = []
    var events: [(Date, JournalEvent.Kind)] = []
    var activity: [ActivityAppend] = []
    var conversationSummary: String?
    var files: [(source: URL, destination: URL)] = []
}

// MARK: - Shared building blocks for demo files

extension DemoSeed {

    /// Replayed through `WorkingDocumentBuilder`, so activity rows match a real run.
    struct Run {
        struct Step {
            var said: String?
            var tool: String
            var input: [String: Any]
            var result: String
            var isError = false
            var at: TimeInterval
        }
        let runID: UUID
        let verb: LookupVerb
        let model: String
        let effort: String
        let brief: String
        let started: Date
        let duration: TimeInterval
        let steps: [Step]
        let spoken: String
        let detail: String
        let authored: String
        let finalLabel: String
        let frame: BoardRect

        var ended: Date { started.addingTimeInterval(duration) }
        var islandID: String { "working-\(runID.uuidString.lowercased())" }
        var harness: String { verb.displayName }
        var shortModel: String {
            model.split(separator: "-").map(String.init).filter { $0.contains(where: \.isLetter) }.last ?? model
        }
        var workingTitle: String {
            var route = [harness, shortModel]
            if effort != "Model default" { route.append(effort.lowercased()) }
            return route.joined(separator: " · ") + " — " + String(brief.prefix(48))
        }
    }

    struct BuiltRun {
        let working: CanvasObject
        let final: CanvasObject
        let activity: [ActivityAppend]
        let events: [(Date, JournalEvent.Kind)]
    }

    static func build(run: Run, boardID: UUID, sessionID: UUID, cwd: String) -> BuiltRun {
        let session = sessionID.uuidString.lowercased()
        var appends: [ActivityAppend] = []
        func add(_ fact: ActivityFact?, _ at: Date) {
            guard let fact else { return }
            appends.append(ActivityAppend(boardID: boardID, sessionID: session, runID: run.runID,
                                          islandID: run.islandID, at: at, fact: fact))
        }
        add(.runStarted(brief: run.brief, verb: run.verb.rawValue, cwd: cwd,
                        parentIslandID: nil, parentRule: "none"), run.started)

        let seed = WorkingDocumentBuilder(title: run.workingTitle).render(now: run.started)
        var builder = WorkingDocumentBuilder(title: run.workingTitle)
        for (index, step) in run.steps.enumerated() {
            let at = run.started.addingTimeInterval(step.at)
            if let said = step.said {
                add(builder.ingest(AgentStreamEvent(kind: .text(text: said), at: at), now: at), at)
            }
            let id = run.verb == .codex ? "item_\(index + 2)" : "toolu_demo_\(index + 1)"
            let input = (try? JSONSerialization.data(withJSONObject: step.input, options: [.sortedKeys]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            add(builder.ingest(AgentStreamEvent(kind: .toolUse(id: id, name: step.tool, inputJSON: input), at: at),
                               now: at), at)
            let back = at.addingTimeInterval(1.5)
            add(builder.ingest(AgentStreamEvent(kind: .toolResult(toolUseID: id, text: step.result,
                                                                 isError: step.isError), at: back), now: back), back)
        }
        add(.runEnded(rule: "answered", text: run.spoken), run.ended)

        let foldTitle = "Explored · \(builder.stepCount) tool call\(builder.stepCount == 1 ? "" : "s")"
            + (builder.fileCount > 0 ? " · \(builder.fileCount) file\(builder.fileCount == 1 ? "" : "s")" : "")
            + " · \(clock(run.duration)) · \(run.model) · \(run.effort) reasoning"
        let fold = builder.renderFolded(prefix: "w_", title: foldTitle, now: run.ended)
        let text = WorkingDocumentBuilder.combine(document: run.authored, fold: fold)

        let working = CanvasObject(
            id: run.islandID, kind: .island, frame: run.frame, label: "Working: " + String(run.brief.prefix(48)),
            revision: 0, author: .model,
            island: .init(minimized: false, islandType: "openui",
                          document: IslandDocument(text: seed, revision: 0, status: .streaming,
                                                   source: .activity(runID: run.runID))))
        var final = working
        final.label = run.finalLabel
        final.revision = 1
        final.island?.document = IslandDocument(text: text, revision: 1, status: .complete,
                                                source: .activity(runID: run.runID), spoken: run.spoken)
        let events: [(Date, JournalEvent.Kind)] = [
            (run.started, .lookupStarted(runID: run.runID, brief: run.brief, cwd: cwd,
                                         parentSessionID: session, verb: run.verb)),
            (run.started, .canvasObjectCreated(payload(working))),
            (run.ended, .lookupAnswered(runID: run.runID, spoken: run.spoken, detail: run.detail,
                                        costUSD: nil, facts: "[]", terms: [])),
            (run.ended.addingTimeInterval(0.4), .canvasObjectUpdated(payload(final))),
        ]
        return BuiltRun(working: working, final: final, activity: appends, events: events)
    }

    static func authoredIsland(jobID: UUID, label: String, text: String, spoken: String?,
                               frame: BoardRect, amendments: [IslandDocument.Amendment] = []) -> CanvasObject {
        CanvasObject(
            id: "answer-\(jobID.uuidString.lowercased())", kind: .island, frame: frame, label: label,
            revision: 1, author: .model,
            island: .init(minimized: false, islandType: "openui",
                          document: IslandDocument(text: text, revision: 1 + amendments.count, status: .complete,
                                                   source: .authored(jobID: jobID, model: authorModel),
                                                   spoken: spoken, amendments: amendments)))
    }

    struct Beat {
        let at: TimeInterval
        let you: String
        let canvas: String
        var firstAudio: TimeInterval = 0.45
    }

    static func turns(_ beats: [Beat], from t0: Date) -> [(Date, JournalEvent.Kind)] {
        var rows: [(Date, JournalEvent.Kind)] = []
        for beat in beats {
            let heard = t0.addingTimeInterval(beat.at)
            if !beat.you.isEmpty { rows.append((heard, .turn(speaker: .user, text: beat.you))) }
            rows.append((heard.addingTimeInterval(beat.firstAudio), .turn(speaker: .canvas, text: beat.canvas)))
        }
        return rows
    }

    /// Must be served by `CanvasMediaSchemeHandler`: a `file://` source is blocked inside an island.
    static func videoJob(_ jobID: UUID) -> (directory: URL, src: String)? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: false) else { return nil }
        let id = jobID.uuidString
        return (base.appendingPathComponent("Canvas/video-jobs/\(id)", isDirectory: true),
                "canvas-media://\(id)/video.mp4")
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        return "\(total / 60):" + String(format: "%02d", total % 60)
    }

    static func payload(_ object: CanvasObject) -> CanvasEventPayload {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = (try? encoder.encode(object)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return CanvasEventPayload(objectID: object.id, objectJSON: json, revision: object.revision,
                                  author: object.author.rawValue)
    }
}

/// One statement per line, as `web/openui-island/CONTRACT.md` requires.
enum DemoUI {
    static func s(_ text: String) -> String { OpenUILang.string(text) }
    static func strings(_ items: [String]) -> String { "[" + items.map(s).joined(separator: ", ") + "]" }
    static func numbers(_ items: [Double], format: String = "%.1f") -> String {
        "[" + items.map { String(format: format, $0) }.joined(separator: ", ") + "]"
    }
    static func doc(_ lines: [(String, String)]) -> String {
        lines.map { OpenUILang.statement($0.0, $0.1) }.joined(separator: "\n")
    }
}
#endif
