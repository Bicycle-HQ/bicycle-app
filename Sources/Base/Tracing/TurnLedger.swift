import Foundation
import Synchronization

/// Every turn as a state machine, keyed by operation id; each component is one part that moves forward only:
///     queued → started → first_output → done | failed | cancelled | timed_out
/// Every component is shown so the culprit is known. A part idle past its limit is `timed_out`.
/// Lines: `turn state op= part= state= ms=` per change; `turn summary op= at= ms= parts= open=` at turn end.
/// Also the outcome log of `TurnRecords`: a part's end is appended to its turn's record.
public enum TurnLedger {
    public enum State: String, Sendable {
        case queued, started
        case firstOutput = "first_output"
        case done, failed, cancelled
        case timedOut = "timed_out"

        public var isTerminal: Bool {
            switch self {
            case .done, .failed, .cancelled, .timedOut: true
            case .queued, .started, .firstOutput: false
            }
        }

        var rank: Int {
            switch self {
            case .queued: 0
            case .started: 1
            case .firstOutput: 2
            case .done, .failed, .cancelled, .timedOut: 3
            }
        }
    }

    /// `part` nil: model calls are named by purpose. `background`: outlives its turn and gets the longer limit.
    public struct Scope: Sendable {
        public let op: UUID
        public let part: String?
        public let background: Bool
        /// The part's code moves its state itself; model calls under it are events only.
        public let held: Bool

        public init(op: UUID, part: String? = nil, background: Bool = false, held: Bool = false) {
            self.op = op
            self.part = part
            self.background = background
            self.held = held
        }

        public func named(_ part: String?, background: Bool? = nil) -> Scope {
            Scope(op: op, part: part, background: background ?? self.background)
        }
    }

    @TaskLocal public static var scope: Scope?
    @TaskLocal public static var contextChars: Int?

    public struct Part: Sendable, Identifiable {
        public let name: String
        public internal(set) var state: State = .queued
        public internal(set) var reason: String?
        public internal(set) var background: Bool
        public let opened: Date
        public internal(set) var started: Date?
        public internal(set) var firstOutput: Date?
        public internal(set) var ended: Date?
        public internal(set) var changed: Date
        public internal(set) var fields: [String: String] = [:]
        public internal(set) var label: String?
        public internal(set) var thinking: String?
        var calls = 0
        var version = 0

        public var id: String { name }
        /// The name without its `#n` instance suffix.
        public var base: String { String(name.split(separator: "#").first ?? Substring(name)) }
    }

    public struct Turn: Sendable, Identifiable {
        public let op: UUID
        public let began: Date
        /// Never inferred from the selected board when an async model finishes.
        public internal(set) var boardID: UUID?
        public internal(set) var parts: [Part] = []
        public internal(set) var ended = false
        /// Made for a model call no turn was in reach of (a paste plan).
        public internal(set) var synthetic: Bool
        var finalWritten = false
        var generationHidden = false

        public var id: UUID { op }
        public var open: [Part] { parts.filter { !$0.state.isTerminal } }
    }

    struct Store {
        var turns: [UUID: Turn] = [:]
        var order: [UUID] = []
        var latest: UUID?
        var runs: [UUID: (op: UUID, part: String)] = [:]
        var observers: [UUID: @Sendable () -> Void] = [:]
        /// `TurnRecords` owns these; they outlive `turns`.
        var records: [UUID: TurnRecord] = [:]
        var recordOrder: [UUID] = []
        var recordLedger: (any TurnRecordLedger)?
        var restoredBoards: Set<UUID> = []
    }

    static let store = Mutex(Store())
    static let kept = 24
    public static let foregroundLimit: TimeInterval = 180
    public static let backgroundLimit: TimeInterval = 1800

    // MARK: Turns

    /// Ends every earlier turn not yet ended as `superseded`.
    public static func begin(_ op: UUID, boardID: UUID? = nil) {
        var lines: [String] = []
        store.withLock { store in
            for id in store.order where id != op {
                guard var turn = store.turns[id], !turn.ended, !turn.synthetic else { continue }
                turn.ended = true
                if turn.open.isEmpty { turn.finalWritten = true }
                lines.append(summaryLine(turn, at: "superseded"))
                store.turns[id] = turn
            }
            ensure(&store, op, synthetic: false)
            if let boardID { store.turns[op]?.boardID = boardID }
            store.latest = op
        }
        emit(lines)
    }

    /// The turn's foreground is over (reply stopped or cut).
    public static func end(_ op: UUID?) {
        guard let op else { return }
        var lines: [String] = []
        store.withLock { store in
            guard var turn = store.turns[op], !turn.ended else { return }
            turn.ended = true
            if turn.open.isEmpty { turn.finalWritten = true }
            lines.append(summaryLine(turn, at: "turn_end"))
            store.turns[op] = turn
        }
        emit(lines)
    }

    public static var latest: UUID? { store.withLock { $0.latest } }

    /// A completed spoken reply is not a completed visual answer.
    public struct Generation: Sendable, Equatable {
        public enum Phase: String, Sendable {
            case walkthrough, visualAnswer = "visual_answer"
            /// Between the person speaking and the voice's first word.
            case evaluating
            /// `render_mockup`: the description, the sketch and the real screen.
            case mockup

            public var text: String {
                switch self {
                case .walkthrough: "Creating example walkthrough…"
                case .visualAnswer: "Creating visual answer…"
                case .evaluating: "Evaluating…"
                case .mockup: "Drawing the screen…"
                }
            }
        }
        public let operationID: UUID
        public let phase: Phase
        public let state: State
    }

    /// Only the newest input on each board owns its pill; an older operation cannot clear or revive it.
    public static func generations() -> [UUID: Generation] {
        let visualParts: Set<String> = ["example_writer", "whiteboard", "island_author", "island_repair",
                                        "source_answer", "source_answer_section", "render_mockup"]
        let evaluatingParts: Set<String> = ["jev_turn", "jev_turn_early", "jev_turn_pause", "jev_turn_explain",
                                            "voice_reply"]
        return store.withLock { store in
            var seen = Set<UUID>()
            var result: [UUID: Generation] = [:]
            for id in store.order.reversed() {
                guard let turn = store.turns[id], let board = turn.boardID,
                      seen.insert(board).inserted else { continue }
                guard !turn.generationHidden else { continue }
                let parts = turn.parts.filter { visualParts.contains($0.base) }
                guard !parts.contains(where: {
                    $0.state == .failed || $0.state == .cancelled || $0.state == .timedOut
                }), let active = parts.filter({ !$0.state.isTerminal }).max(by: { $0.changed < $1.changed }) else {
                    let spoke = turn.parts.contains { $0.base == "speech" && $0.state != .queued && $0.state != .started }
                    if !turn.ended, !spoke,
                       let working = turn.parts.filter({ evaluatingParts.contains($0.base) && !$0.state.isTerminal })
                        .max(by: { $0.changed < $1.changed }) {
                        result[board] = Generation(operationID: turn.op, phase: .evaluating, state: working.state)
                    }
                    continue
                }
                let phase: Generation.Phase = active.base == "render_mockup" ? .mockup
                    : parts.contains(where: { $0.base == "example_writer" && $0.fields["applies"] != "no" })
                        ? .walkthrough : .visualAnswer
                result[board] = Generation(operationID: turn.op, phase: phase, state: active.state)
            }
            return result
        }
    }

    /// One rule for every host's pill (Mac `TurnLedgerModel`, web `generationStatus`). Each change is traced once.
    public final class GenerationWatch: Sendable {
        public struct Change: Sendable, Equatable {
            public let boardID: UUID
            /// Nil when it went away.
            public let now: Generation?
        }

        private let last = Mutex<[UUID: Generation]>([:])

        public init() {}

        public func refresh() -> (current: [UUID: Generation], changes: [Change]) {
            let now = TurnLedger.generations()
            let changed: [(UUID, Generation?, Generation?)] = last.withLock { previous in
                defer { previous = now }
                return Set(previous.keys).union(now.keys).compactMap { board in
                    previous[board] == now[board] ? nil : (board, now[board], previous[board])
                }
            }
            for (board, status, before) in changed {
                if let status {
                    Trace.line("generation pill board=\(String(board.uuidString.prefix(8)))"
                               + " op=\(String(status.operationID.uuidString.prefix(8)))"
                               + " phase=\(status.phase.rawValue) state=\(status.state.rawValue) visible=yes")
                } else if let before {
                    Trace.line("generation pill board=\(String(board.uuidString.prefix(8)))"
                               + " op=\(String(before.operationID.uuidString.prefix(8))) visible=no")
                }
            }
            return (now, changed.map { Change(boardID: $0.0, now: $0.1) })
        }
    }

    /// Display only; cancellation belongs to operation owners. Late events cannot revive a pill.
    public static func hideGeneration(on boardID: UUID?, reason: String) {
        guard let boardID else { return }
        var changed = false
        store.withLock { store in
            for id in store.order where store.turns[id]?.boardID == boardID {
                guard store.turns[id]?.generationHidden == false else { continue }
                store.turns[id]?.generationHidden = true
                changed = true
            }
        }
        if changed {
            emit(["generation status cleared board=\(short(boardID)) reason=\(token(reason))"])
        }
    }

    /// Clears only its own input, even if a newer request on the board has started.
    public static func hideGeneration(operationID: UUID?, reason: String) {
        guard let operationID else { return }
        let board = store.withLock { store -> UUID? in
            guard var turn = store.turns[operationID], !turn.generationHidden else { return nil }
            turn.generationHidden = true
            store.turns[operationID] = turn
            return turn.boardID
        }
        if let board {
            emit(["generation status cleared board=\(short(board)) op=\(short(operationID)) reason=\(token(reason))"])
        }
    }

    // MARK: Parts

    /// A closed part gets a new instance (`part#2`) for a non-terminal state; a backward state only merges `fields`.
    /// `deadline`: still in `state` after that many seconds means `failed` with `deadlineReason`.
    public static func mark(_ op: UUID?, _ part: String, _ state: State, reason: String? = nil,
                            fields: [String: String] = [:], background: Bool = false, label: String? = nil,
                            at: Date = Date(), deadline: TimeInterval? = nil, deadlineReason: String? = nil) {
        guard let op else { return }
        if part == "walk" { TraceEvents.walk(state, reason: reason, fields: fields) }
        var lines: [String] = []
        var watch: (String, Int, TimeInterval, State, String)?
        var ended: Part?
        store.withLock { store in
            ensure(&store, op, synthetic: false)
            guard var turn = store.turns[op] else { return }
            var index = latestIndex(turn, part)
            if let found = index, turn.parts[found].state.isTerminal, !state.isTerminal {
                // A closed part restarts only as a new instance.
                guard state.rank <= State.started.rank else { return }
                index = nil
            }
            let created = index == nil
            if index == nil {
                turn.parts.append(Part(name: instanceName(turn, part), background: background, opened: at, changed: at))
                index = turn.parts.count - 1
            }
            guard let index else { return }
            var item = turn.parts[index]
            if let label { item.label = label }
            if background { item.background = true }
            item.fields.merge(fields) { _, new in new }
            let previous = item.state
            if previous.isTerminal {
                // Reopened only from `done` or a watchdog's `timed_out` (a late end).
                let late = previous == .timedOut && (item.reason ?? "").hasPrefix("no_change_for")
                guard state.isTerminal, state != previous, previous == .done || late else {
                    turn.parts[index] = item
                    store.turns[op] = turn
                    return
                }
            } else if !created, deadline == nil, state.rank <= previous.rank, !state.isTerminal {
                turn.parts[index] = item
                store.turns[op] = turn
                return
            }
            let next = !previous.isTerminal && !state.isTerminal && state.rank < previous.rank ? previous : state
            apply(&item, next, reason: reason, at: at)
            if next.isTerminal { ended = item }
            turn.parts[index] = item
            var extra = fields
            if previous.isTerminal { extra["was"] = previous.rawValue }
            lines.append(stateLine(turn, item, extra: extra))
            if !next.isTerminal {
                let limit = deadline ?? (item.background ? backgroundLimit : foregroundLimit)
                let expiry: State = deadline == nil ? .timedOut : .failed
                watch = (item.name, item.version, limit, expiry,
                         deadlineReason ?? "no_change_for_\(Int(limit))s")
            }
            closeIfDone(&turn, &lines)
            store.turns[op] = turn
        }
        emit(lines)
        if let ended { logOutcome(op, ended) }
        if let watch {
            schedule(op, watch.0, watch.1, after: watch.2, watch.3, watch.4)
        }
    }

    /// An event that does not change state, written with `event=`.
    public static func note(_ op: UUID?, _ part: String, event: String, fields: [String: String] = [:]) {
        guard let op else { return }
        var lines: [String] = []
        store.withLock { store in
            guard var turn = store.turns[op], let index = latestIndex(turn, part) else { return }
            turn.parts[index].fields.merge(fields) { _, new in new }
            turn.parts[index].version += 1
            turn.parts[index].changed = Date()
            var extra = fields
            extra["event"] = event
            lines.append(stateLine(turn, turn.parts[index], extra: extra))
            store.turns[op] = turn
        }
        emit(lines)
    }

    /// Shown, never logged.
    public static func thinking(_ op: UUID?, _ part: String, _ text: String) {
        guard let op else { return }
        let line = text.split(whereSeparator: \.isNewline).last.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !line.isEmpty else { return }
        let changed: Bool = store.withLock { store in
            guard var turn = store.turns[op], let index = latestIndex(turn, part),
                  !turn.parts[index].state.isTerminal else { return false }
            turn.parts[index].thinking = String(line.suffix(140))
            store.turns[op] = turn
            return true
        }
        if changed { notify() }
    }

    public static func markScoped(_ state: State, part: String? = nil, reason: String? = nil,
                                  fields: [String: String] = [:]) {
        guard let scope, let name = part ?? scope.part else { return }
        mark(scope.op, name, state, reason: reason, fields: fields, background: scope.background)
    }

    // MARK: Model calls (fed by `ModelTrace`)

    /// An open part with no call in flight takes it, else a new instance. Returns the name the call is filed under.
    public static func callStarted(op: UUID, part: String, background: Bool, synthetic: Bool, held: Bool = false,
                                   fields: [String: String]) -> String {
        let now = Date()
        var lines: [String] = []
        var watch: (String, Int, TimeInterval)?
        let name: String = store.withLock { store in
            ensure(&store, op, synthetic: synthetic)
            guard var turn = store.turns[op] else { return part }
            var index = latestIndex(turn, part)
            if let found = index, !held, turn.parts[found].state.isTerminal || turn.parts[found].calls > 0 {
                index = nil
            }
            if index == nil {
                turn.parts.append(Part(name: instanceName(turn, part), background: background, opened: now, changed: now))
                index = turn.parts.count - 1
            }
            guard let index else { return part }
            var item = turn.parts[index]
            var extra = fields
            if item.state == .queued { extra["queued_ms"] = String(ms(item.opened, now)) }
            item.fields.merge(extra) { _, new in new }
            item.calls += 1
            if background { item.background = true }
            if item.state.rank < State.started.rank { apply(&item, .started, reason: nil, at: now) }
            else { item.version += 1 }
            turn.parts[index] = item
            lines.append(stateLine(turn, item, extra: extra))
            watch = (item.name, item.version, item.background ? backgroundLimit : foregroundLimit)
            store.turns[op] = turn
            return item.name
        }
        emit(lines)
        if let watch {
            schedule(op, watch.0, watch.1, after: watch.2, .timedOut, "no_change_for_\(Int(watch.2))s")
        }
        return name
    }

    public static func callFirstOutput(op: UUID, name: String, fields: [String: String] = [:]) {
        mark(op, name, .firstOutput, fields: fields)
    }

    /// The part closes once no call on it is in flight.
    public static func callEnded(op: UUID, name: String, state: State, reason: String?, fields: [String: String],
                                 held: Bool = false) {
        if held {
            var extra = fields
            extra["call"] = state.rawValue
            if let reason { extra["call_reason"] = reason }
            callCount(op, name, -1)
            note(op, name, event: "call_ended", fields: extra)
            return
        }
        let open: Bool = store.withLock { store in
            guard var turn = store.turns[op], let index = turn.parts.firstIndex(where: { $0.name == name }) else {
                return false
            }
            turn.parts[index].calls = max(0, turn.parts[index].calls - 1)
            store.turns[op] = turn
            return turn.parts[index].calls > 0
        }
        if open {
            note(op, name, event: "call_ended", fields: fields)
        } else {
            markExact(op, name, state, reason: reason, fields: fields)
        }
    }

    private static func callCount(_ op: UUID, _ name: String, _ delta: Int) {
        store.withLock { store in
            guard var turn = store.turns[op], let index = turn.parts.firstIndex(where: { $0.name == name }) else { return }
            turn.parts[index].calls = max(0, turn.parts[index].calls + delta)
            store.turns[op] = turn
        }
    }

    /// No new instance.
    private static func markExact(_ op: UUID, _ name: String, _ state: State, reason: String?,
                                  fields: [String: String]) {
        var lines: [String] = []
        var ended: Part?
        store.withLock { store in
            guard var turn = store.turns[op], let index = turn.parts.firstIndex(where: { $0.name == name }) else {
                return
            }
            var item = turn.parts[index]
            item.fields.merge(fields) { _, new in new }
            // A call's end never overrides an explicitly given state, except a watchdog's `timed_out`.
            let late = item.state == .timedOut && (item.reason ?? "").hasPrefix("no_change_for")
            guard !item.state.isTerminal || late else {
                turn.parts[index] = item
                store.turns[op] = turn
                return
            }
            var extra = fields
            if late { extra["was"] = State.timedOut.rawValue }
            apply(&item, state, reason: reason, at: Date())
            if state.isTerminal { ended = item }
            turn.parts[index] = item
            lines.append(stateLine(turn, item, extra: extra))
            closeIfDone(&turn, &lines)
            store.turns[op] = turn
        }
        emit(lines)
        if let ended { logOutcome(op, ended) }
    }

    // MARK: Background runs

    public static func bindRun(_ runID: UUID, op: UUID?, part: String) {
        guard let op else { return }
        store.withLock { $0.runs[runID] = (op, part) }
        TurnRecords.append(op: op, TurnRecord.Outcome(part: part, state: "bound", runID: runID))
    }

    public static func run(_ runID: UUID) -> (op: UUID, part: String)? {
        store.withLock { $0.runs[runID] }
    }

    public static func markRun(_ runID: UUID, _ state: State, reason: String? = nil, fields: [String: String] = [:],
                               deadline: TimeInterval? = nil, deadlineReason: String? = nil) {
        guard let bound = run(runID) else { return }
        mark(bound.op, bound.part, state, reason: reason, fields: fields, background: true,
             deadline: deadline, deadlineReason: deadlineReason)
    }

    // MARK: Reading (the Debug island and the pill)

    /// The latest turn plus every turn with an open part, newest first.
    public static func current() -> [Turn] {
        store.withLock { store in
            store.order.reversed().compactMap { id -> Turn? in
                guard let turn = store.turns[id] else { return nil }
                if id == store.latest || !turn.open.isEmpty { return turn }
                return nil
            }
            .prefix(4).map { $0 }
        }
    }

    /// The voice never states planned work as done.
    public struct Background: Sendable, Equatable {
        public let name: String
        public let state: State
        public let reason: String?
        public let thisTurn: Bool
    }

    /// Seconds a closed background part is still told to the voice.
    public static let backgroundRecent: TimeInterval = 600

    /// This turn's in any state, plus others open or recently closed; newest first, at most four.
    public static func background(op: UUID?) -> [Background] {
        let now = Date()
        func isBackgroundWork(_ part: Part) -> Bool {
            part.background && (part.base.hasPrefix("deep_run") || part.base == "deep_read")
        }
        return store.withLock { store in
            var out: [Background] = []
            for id in store.order.reversed() {
                guard let turn = store.turns[id] else { continue }
                for part in turn.parts.reversed() where isBackgroundWork(part) {
                    let mine = id == op
                    let recent = !part.state.isTerminal || (part.ended.map { now.timeIntervalSince($0) <= backgroundRecent } ?? false)
                    guard mine || recent else { continue }
                    out.append(Background(name: part.base, state: part.state, reason: part.reason, thisTurn: mine))
                }
            }
            return Array(out.prefix(4))
        }
    }

    /// Called after every change, on whatever thread made it.
    @discardableResult
    public static func observe(_ observer: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        store.withLock { $0.observers[id] = observer }
        return id
    }

    /// Nil for a part the pill does not name. Never a provider or model name.
    public static func step(for part: Part) -> String? {
        if let label = part.label { return label }
        let base = part.base
        if base.hasPrefix("deep_run") { return "Working on it in the background" }
        switch base {
        case "example_writer": return "Writing the example"
        case "whiteboard": return "Drawing on the whiteboard"
        case "island_author":
            return part.fields["placement"] == "amend" ? "Adding to the island" : "Drawing the island"
        case "island_repair": return "Fixing the island"
        case "follow_ups": return "Writing follow-up questions"
        case "source_answer": return "Checking the answer against the source"
        case "paste_plan": return "Reading what you pasted"
        case "brief", "dispatch_brief": return "Writing the brief for the agent"
        case "deep_read": return "Reading it in the background"
        case "author": return "Writing the answer"
        default: return nil
        }
    }

    /// The last-changed open model part, with its latest reasoning line.
    public static func pillLine() -> String? {
        let parts = current().flatMap(\.open).filter { step(for: $0) != nil }
        guard let part = parts.max(by: { $0.changed < $1.changed }), let step = step(for: part) else { return nil }
        guard let thinking = part.thinking, !thinking.isEmpty else { return step }
        return step + " — " + String(thinking.suffix(80))
    }

    // MARK: Lines

    private static func stateLine(_ turn: Turn, _ part: Part, extra: [String: String]) -> String {
        var line = "turn state op=\(short(turn.op)) part=\(part.name) state=\(part.state.rawValue)"
            + " ms=\(ms(turn.began, part.changed))"
        if let reason = part.reason, part.state == .failed || part.state == .cancelled || part.state == .timedOut {
            line += " reason=\(token(reason))"
        }
        if part.background { line += " background=yes" }
        for key in extra.keys.sorted() { line += " \(key)=\(token(extra[key] ?? ""))" }
        return line
    }

    static func summaryLine(_ turn: Turn, at: String) -> String {
        func rel(_ date: Date?) -> String { date.map { String(ms(turn.began, $0)) } ?? "-" }
        let parts = turn.parts.map { part in
            "\(part.name):\(part.state.rawValue):\(rel(part.started))/\(rel(part.firstOutput))/\(rel(part.ended))"
                + (part.reason.map { "(\(token($0)))" } ?? "")
        }
        let open = turn.open.map(\.name)
        return "turn summary op=\(short(turn.op)) at=\(at) ms=\(ms(turn.began, Date()))"
            + " parts=\(parts.isEmpty ? "-" : parts.joined(separator: ","))"
            + " open=\(open.isEmpty ? "-" : open.joined(separator: ","))"
    }

    // MARK: Internals

    private static func ensure(_ store: inout Store, _ op: UUID, synthetic: Bool) {
        guard store.turns[op] == nil else { return }
        store.turns[op] = Turn(op: op, began: Date(), synthetic: synthetic)
        store.order.append(op)
        if !synthetic { store.latest = store.latest ?? op }
        var index = 0
        while store.order.count > kept, index < store.order.count {
            let id = store.order[index]
            if id != op, store.turns[id]?.open.isEmpty ?? true {
                store.order.remove(at: index)
                store.turns[id] = nil
                store.runs = store.runs.filter { $0.value.op != id }
            } else {
                index += 1
            }
        }
    }

    private static func latestIndex(_ turn: Turn, _ part: String) -> Int? {
        turn.parts.lastIndex { $0.name == part || $0.base == part }
    }

    private static func instanceName(_ turn: Turn, _ part: String) -> String {
        let count = turn.parts.filter { $0.base == part }.count
        return count == 0 ? part : "\(part)#\(count + 1)"
    }

    private static func apply(_ part: inout Part, _ state: State, reason: String?, at: Date) {
        part.state = state
        part.version += 1
        part.changed = at
        if state.rank >= State.started.rank, part.started == nil, !state.isTerminal { part.started = at }
        if state.rank >= State.firstOutput.rank, part.firstOutput == nil, !state.isTerminal { part.firstOutput = at }
        if state.isTerminal {
            part.ended = at
            part.reason = reason
            part.thinking = nil
        }
    }

    private static func closeIfDone(_ turn: inout Turn, _ lines: inout [String]) {
        guard turn.ended || turn.synthetic, !turn.finalWritten, turn.open.isEmpty, !turn.parts.isEmpty else { return }
        turn.finalWritten = true
        lines.append(summaryLine(turn, at: "all_done"))
    }

    private static func schedule(_ op: UUID, _ name: String, _ version: Int, after limit: TimeInterval,
                                 _ expiry: State, _ reason: String) {
        afterDelay(limit) {
            var lines: [String] = []
            var ended: Part?
            store.withLock { store in
                guard var turn = store.turns[op], let index = turn.parts.firstIndex(where: { $0.name == name }),
                      turn.parts[index].version == version, !turn.parts[index].state.isTerminal else { return }
                var item = turn.parts[index]
                let was = item.state
                apply(&item, expiry, reason: reason, at: Date())
                ended = item
                turn.parts[index] = item
                lines.append(stateLine(turn, item, extra: ["was": was.rawValue]))
                closeIfDone(&turn, &lines)
                store.turns[op] = turn
            }
            emit(lines)
            if let ended { logOutcome(op, ended) }
        }
    }

    private static func logOutcome(_ op: UUID, _ part: Part) {
        TurnRecords.append(op: op, TurnRecord.Outcome(part: part.name, state: part.state.rawValue, reason: part.reason,
                                                      at: part.ended ?? Date()))
    }

    private static func emit(_ lines: [String]) {
        for line in lines { Trace.line(line) }
        notify()
    }

    private static func notify() {
        let observers = store.withLock { Array($0.observers.values) }
        for observer in observers { observer() }
    }

    static func ms(_ from: Date, _ to: Date) -> Int { max(0, Int(to.timeIntervalSince(from) * 1000)) }

    static func short(_ op: UUID) -> String { String(op.uuidString.lowercased().prefix(8)) }

    /// No spaces, at most 120 characters.
    static func token(_ value: String) -> String {
        let flat = value.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard !flat.isEmpty else { return "-" }
        return String(flat.replacingOccurrences(of: " ", with: "_").prefix(120))
    }
}
