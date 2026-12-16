import Crypto
import Foundation
import Synchronization

/// Decision replay: each turn plan's inputs and result, so `CanvasMac replay-decide` can remake it without the app.
/// On with `CANVAS_MODEL_TRACE`/`CANVAS_TRACE` or `CANVAS_DECIDE_TRACE=1`. One `decide-<session>.jsonl` per process beside
/// the model traces, private to the user (boards include documents). Lines:
///     {"type":"board","hash":…,"board":{…}}           once per distinct board state
///     {"type":"plan","index":n,"moment":…,"turn":{…},"answers":{…}|null,
///      "previous":k|null,"board":hash,"thresholds":{…},"channels":[…],"plan":…,"look":…}
/// `previous` is the record whose plan was this call's previous plan; the replay makes it first.
public enum DecideRecording {
    public static let enabled: Bool = {
        let env = ProcessInfo.processInfo.environment
        let value = env["CANVAS_DECIDE_TRACE"] ?? env["CANVAS_MODEL_TRACE"] ?? env["CANVAS_TRACE"] ?? "0"
        return ["1", "true", "yes"].contains(value.lowercased())
    }()

    public struct Record: Codable, Sendable {
        public var type = "plan"
        public var index: Int
        public var at: Double
        public var moment: Decide.PlanSource
        public var turn: Decide.Turn
        public var answers: JevAnswers?
        public var previous: Int?
        public var board: String
        public var thresholds: Decide.Thresholds
        public var channels: [String]
        public var plan: String
        public var look: String?
    }

    public struct BoardLine: Codable, Sendable {
        public var type = "board"
        public var hash: String
        public var board: Decide.BoardState
    }

    private struct State {
        var handle: FileHandle?
        var failed = false
        var next = 0
        var boards: Set<String> = []
        var recent: [(index: Int, plan: Decide.TurnPlan)] = []
        var suspended = false
    }

    private static let state = Mutex(State())
    static let keptPlans = 64

    /// The replay makes plans too; they are not recorded again.
    public static func suspend() { state.withLock { $0.suspended = true } }

    public static func record(turn: Decide.Turn, answers: JevAnswers?, moment: Decide.PlanSource,
                              previous: Decide.TurnPlan?, board: Decide.BoardState, thresholds: Decide.Thresholds,
                              channels: [String], plan: Decide.TurnPlan) {
        guard enabled else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let boardData = try? encoder.encode(board) else { return }
        let hash = SHA256.hash(data: boardData).prefix(12).map { String(format: "%02x", $0) }.joined()
        state.withLock { s in
            guard !s.suspended, !s.failed else { return }
            let index = s.next
            s.next += 1
            let previousIndex = previous.flatMap { p in s.recent.last(where: { $0.plan == p })?.index }
            var lines: [Data] = []
            if !s.boards.contains(hash), let line = try? encoder.encode(BoardLine(hash: hash, board: board)) {
                s.boards.insert(hash)
                lines.append(line)
            }
            let record = Record(index: index, at: Date().timeIntervalSince1970, moment: moment, turn: turn,
                                answers: answers, previous: previousIndex, board: hash, thresholds: thresholds,
                                channels: channels, plan: plan.traceLine, look: plan.lookDecision)
            guard let line = try? encoder.encode(record) else { return }
            lines.append(line)
            s.recent.append((index, plan))
            if s.recent.count > keptPlans { s.recent.removeFirst() }
            write(lines, &s)
        }
    }

    private static func write(_ lines: [Data], _ s: inout State) {
        do {
            if s.handle == nil {
                let env = ProcessInfo.processInfo.environment
                let directory = env["CANVAS_MODEL_TRACE_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
                    ?? FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent(".canvas-mac/model-traces", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let path = directory.appendingPathComponent("decide-\(UUID().uuidString).jsonl")
                guard FileManager.default.createFile(atPath: path.path, contents: nil,
                                                     attributes: [.posixPermissions: 0o600]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                s.handle = try FileHandle(forWritingTo: path)
                FileHandle.standardError.write(Data("[canvas decide trace] \(path.path)\n".utf8))
            }
            for var line in lines {
                line.append(0x0a)
                try s.handle?.write(contentsOf: line)
            }
        } catch {
            s.failed = true
            FileHandle.standardError.write(Data("[canvas decide trace] off after a write failure\n".utf8))
        }
    }
}
