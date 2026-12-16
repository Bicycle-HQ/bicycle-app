import Foundation
import Testing
import Base
import Runtime
import RuntimeCore
import Compose
import AssemblyCore

// Cross-host eval, web side: asks `internal/evals/cross-host/questions.jsonl` through the engine the web worker runs
// (`CoreAssembler.make` with the web's capability flags and packs), against real models, without the browser.
@Suite("Cross-host eval: the web engine against real models", .serialized)
@MainActor
struct CrossHostWebEval {
    nonisolated static let env = ProcessInfo.processInfo.environment

    struct Question: Decodable {
        let id: String
        let text: String
        let after: String?
    }

    final class Lines: Tracer, @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        var isEnabled: Bool { true }
        func write(_ line: String) { lock.withLock { lines.append(line) } }
        func write(_ line: String, channel: TraceChannel) { write("[\(channel.rawValue)] " + line) }
        var count: Int { lock.withLock { lines.count } }
        func since(_ start: Int) -> [String] { lock.withLock { Array(lines[min(start, lines.count)...]) } }
    }

    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The pack files the web sends in `start`: every `_` folder plus the packs the web's capabilities allow
    /// (`packsToStart`: general, learn, read).
    static func webSkillFiles(packs: [String]) throws -> [String: Data] {
        let root = repoRoot.appendingPathComponent("Resources/PresentationSkills")
        var files: [String: Data] = [:]
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])!
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let relative = String(url.path.dropFirst(root.path.count + 1))
            let folder = relative.split(separator: "/").first.map(String.init) ?? ""
            guard folder.hasPrefix("_") || packs.contains(folder) else { continue }
            files[relative] = try Data(contentsOf: url)
        }
        return files
    }

    @Test("ask every question on a fresh board", .enabled(if: env["XH_EVAL"] == "1"))
    func run() async throws {
        CoreParityTests.useTemporarySupport()
        let out = URL(fileURLWithPath: Self.env["XH_OUT"] ?? NSTemporaryDirectory() + "xh-web", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let questions = try String(contentsOf: Self.repoRoot.appendingPathComponent("internal/evals/cross-host/questions.jsonl"),
                                   encoding: .utf8)
            .split(separator: "\n").filter { !$0.isEmpty }
            .map { try JSONDecoder().decode(Question.self, from: Data($0.utf8)) }
        let only = Set((Self.env["XH_ONLY"] ?? "").split(separator: ",").map(String.init))
        let byID = Dictionary(uniqueKeysWithValues: questions.map { ($0.id, $0) })

        let tracer = Lines()
        let attachment = Trace.add(tracer)
        defer { Trace.remove(attachment) }

        let packs = ["general", "learn", "read"]
        let openUI = (try? String(contentsOfFile: Self.env["XH_OPENUI"] ?? "", encoding: .utf8)) ?? ""
        let http = URLSessionHTTPClient()
        let capabilities = CapabilitySet(models: HTTPModelClient(traceComponent: "xh-web"), http: http,
                                         jev: HTTPSystemOne(http: http), blobs: MemoryBlobStore(),
                                         sessions: NoSessions(), hostFlags: .webV1)
        let engine = CoreAssembler.make(capabilities: capabilities, skills: try Self.webSkillFiles(packs: packs),
                                        openUIPrompt: openUI)
        defer { Task { await engine.finish() } }

        // One reader for the whole run; each turn reads the commands that arrived since it was asked.
        final class Received: @unchecked Sendable {
            let lock = NSLock()
            var commands: [(Date, CoreCommand)] = []
            func append(_ c: CoreCommand) { lock.withLock { commands.append((Date(), c)) } }
            var count: Int { lock.withLock { commands.count } }
            func since(_ i: Int) -> [(Date, CoreCommand)] { lock.withLock { Array(commands[min(i, commands.count)...]) } }
        }
        let received = Received()
        // The page's speaker: each utterance plays for a short time scaled to its length, so walks advance as
        // they do in the browser.
        let reader = Task {
            for await command in engine.commands {
                received.append(command)
                if case let .speak(id, text, _, _, _) = command {
                    Task {
                        await engine.handle(.speechStarted(id: id))
                        try? await Task.sleep(for: .milliseconds(min(3000, 15 * text.count)))
                        await engine.handle(.speechEnded(id: id, heard: Heard(playbacks: [])))
                    }
                }
            }
        }
        defer { reader.cancel() }

        await engine.handle(.start(StartConfig(skillPacks: packs, openUIPrompt: openUI.isEmpty ? nil : openUI,
                                               capabilities: .webV1)))
        try await Task.sleep(for: .seconds(1))

        var boards: [String: UUID] = [:]
        var report: [[String: Any]] = []

        /// Asks one question and waits for the turn to end and the board to go quiet.
        func ask(_ q: Question, board: UUID) async throws -> [String: Any] {
            let traceStart = tracer.count, commandStart = received.count
            let started = Date()
            await engine.handle(.userText(text: q.text, boardID: board))
            var sawOff = false
            var lastActivity = Date()
            var lastCount = commandStart
            while Date().timeIntervalSince(started) < 180 {
                try await Task.sleep(for: .milliseconds(250))
                let now = received.since(commandStart)
                if now.contains(where: { if case .turnState(.off) = $0.1 { true } else { false } }) { sawOff = true }
                let total = commandStart + now.count + tracer.count
                if total != lastCount { lastCount = total; lastActivity = Date() }
                if sawOff && Date().timeIntervalSince(lastActivity) > 12 { break }
            }
            let commands = received.since(commandStart).map(\.1)
            let lines = tracer.since(traceStart)
                + commands.compactMap { if case let .trace(l) = $0 { l.joined(separator: "\n") } else { nil } }
            try lines.joined(separator: "\n").write(to: out.appendingPathComponent("\(q.id).trace.txt"),
                                                    atomically: true, encoding: .utf8)
            var islands: [String] = []
            var whiteboard = 0
            var captions: [String] = []
            var shows: [String] = []
            for c in commands {
                switch c {
                case let .board(.mintIsland(_, _, type, title, _, _, _, _)): islands.append("\(type): \(title)")
                case .whiteboard: whiteboard += 1
                case let .board(.show(_, address, _)): shows.append("\(address)")
                case let .caption(text): captions.append(text)
                case let .speak(_, text, _, _, _): captions.append(text)
                default: break
                }
            }
            let pick = { (needle: String) in lines.filter { $0.contains(needle) }.map { String($0.prefix(300)) } }
            return [
                "id": q.id, "text": q.text, "board": board.uuidString,
                "seconds": Int(Date().timeIntervalSince(started)), "turnEnded": sawOff,
                "packs": pick("presentation-skills:"), "place": pick("presentation place="),
                "jev": pick("jev").prefix(6).map { $0 }, "router": pick("turn router").prefix(6).map { $0 },
                "islands": islands, "whiteboardCommands": whiteboard, "shows": shows,
                "walk": pick("walk ").filter { $0.contains("stalled") || $0.contains("step=") || $0.contains("cancelled") }.prefix(8).map { $0 },
                "reply": String(captions.joined(separator: " ").prefix(400)),
            ]
        }

        for q in questions where only.isEmpty || only.contains(q.id) {
            let board: UUID
            if let base = q.after {
                if let existing = boards[base] {
                    board = existing
                } else {
                    let fresh = UUID()
                    boards[base] = fresh
                    if let b = byID[base] { report.append(try await ask(b, board: fresh)) }
                    board = fresh
                }
            } else {
                board = UUID()
                boards[q.id] = board
            }
            let row = try await ask(q, board: board)
            report.append(row)
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: out.appendingPathComponent("report.json"))
            print("[xh] \(q.id) packs=\(row["packs"] ?? []) place=\(row["place"] ?? []) islands=\(row["islands"] ?? [])")
        }
    }
}
