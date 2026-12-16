import Foundation
#if canImport(Observation)
import Observation
#endif

// No subtasks: each utterance is an instruction belonging to a task (a goal with a label), routed by Jev.

public struct BoardTask: Codable, Sendable, Equatable, Identifiable {

    public enum State: String, Codable, Sendable {
        case open
        case closed
    }

    public enum LabelSource: String, Codable, Sendable {
        /// A structured field of the voice model's reply.
        case voice
        /// The first words of the opening instruction.
        case fallback
        /// A background call after the task opened.
        case background
    }

    public static let maxInstructions = 5

    public let id: UUID
    /// Two to five words, e.g. "Bicycle landing page".
    public var label: String
    public var labelSource: LabelSource
    public let createdAt: Date
    public var updatedAt: Date
    /// Newest last.
    public var instructions: [String]
    public var state: State
    /// Oldest first; placed in the task's area.
    public var islandIDs: [String]
    /// Oldest first. Run ids survive relaunch, so Activity finds the task by run id.
    public var runIDs: [UUID]
    /// The task's labelled area, sized to its islands, in canvas coordinates. `nil` with no island, and once closed.
    public var area: BoardRect?
    /// Place among the board's open task areas, oldest first.
    public var areaSlot: Int?
    /// A linked task gets one note listing the edits at the end of each later drawing period. Nil reads as not linked.
    public var linkedWhiteboard: Bool?

    public enum AreaStatus: String, Sendable, Equatable {
        case running
        /// Waiting for the person's answer.
        case needsYou = "needs you"
        /// Last run answered; nothing running.
        case done
        /// failed, timedOut and cancelled mirror the ledger's endings: such a run is never shown as done.
        case failed
        case timedOut = "timed out"
        case cancelled

        public init(ended outcome: TurnLedger.State?) {
            switch outcome {
            case .failed: self = .failed
            case .timedOut: self = .timedOut
            case .cancelled: self = .cancelled
            default: self = .done
            }
        }
    }

    public init(id: UUID, label: String, labelSource: LabelSource = .fallback, createdAt: Date = Date(),
                instructions: [String] = [], state: State = .open, islandIDs: [String] = [], runIDs: [UUID] = []) {
        self.id = id
        self.label = label
        self.labelSource = labelSource
        self.createdAt = createdAt
        self.updatedAt = createdAt
        self.instructions = instructions
        self.state = state
        self.islandIDs = islandIDs
        self.runIDs = runIDs
    }

    /// Marks a dispatch routed to no task, so it joins none rather than the latest. Never a real task's id.
    public static let noTaskID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    /// The key the `which_task` question lists the task under.
    public var optionKey: String { Self.optionKey(id) }

    public static func optionKey(_ id: UUID) -> String {
        "bt-" + id.uuidString.lowercased().prefix(8)
    }

    /// Label plus latest two instructions, for `which_task` and the voice model's task list. Never clipped.
    public var summary: String {
        let latest = instructions.suffix(2).map { "\"" + Self.oneLine($0) + "\"" }
        guard !latest.isEmpty else { return label }
        return label + ". Latest instructions: " + latest.joined(separator: "; ")
    }

    /// e.g. "The drawing changed: renamed node "Team?" to "Team"; added a box "Enterprise"."
    public static func drawingNote(_ edits: [String]) -> String? {
        let named = edits.map(oneLine).filter { !$0.isEmpty }
        guard !named.isEmpty else { return nil }
        return "The drawing changed: " + named.joined(separator: "; ") + "."
    }

    /// Links during or just after a drawing period, when the words name the drawing, or point at something on screen.
    public static func whiteboardLinkReason(words: String, drawing: Bool, drawingEndedAt: Date?,
                                            now: Date = Date()) -> String? {
        if drawing { return "during drawing" }
        if let ended = drawingEndedAt, now.timeIntervalSince(ended) <= recentDrawing { return "after drawing" }
        let spaced = " " + words.lowercased().map { $0.isLetter || $0.isNumber || $0 == "'" ? $0 : " " }
            .reduce(into: "") { $0.append($1) } + " "
        let names = [" drawing ", " whiteboard ", " white board ", " sketch ", " diagram ", " boxes ", " box ",
                     " arrows ", " the drawn "]
        if names.contains(where: spaced.contains) { return "names the drawing" }
        guard drawingEndedAt != nil else { return nil }
        let pointers = [" this ", " these ", " those ", " that plan ", " the plans ", " the plan "]
        return pointers.contains(where: spaced.contains) ? "points at the drawing" : nil
    }

    /// Seconds.
    public static let recentDrawing: TimeInterval = 60

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    public mutating func add(instruction: String, at date: Date = Date()) {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if instructions.last != text { instructions.append(text) }
        if instructions.count > Self.maxInstructions {
            instructions.removeFirst(instructions.count - Self.maxInstructions)
        }
        updatedAt = date
    }

    /// Openers that say nothing about the task. Longest first, matched on lowercased words.
    static let leadingFiller: [[String]] = [
        ["i", "would", "like", "you", "to"], ["i'd", "like", "you", "to"], ["i", "want", "you", "to"],
        ["i", "need", "you", "to"], ["can", "you", "please"], ["could", "you", "please"],
        ["would", "you", "please"], ["i", "want", "to"], ["can", "you"], ["could", "you"], ["would", "you"],
        ["let", "us"], ["let's"], ["lets"], ["no"], ["nope"], ["yes"], ["yeah"], ["okay"], ["ok"], ["so"],
        ["um"], ["uh"], ["umm"], ["uhh"], ["sir"], ["please"], ["hey"], ["well"], ["actually"], ["right"],
        ["and"], ["then"], ["now"], ["also"], ["just"],
    ]

    /// Punctuation stripped, curly apostrophes straightened.
    static func plainWords(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\u{2019}", with: "'")
            .split(whereSeparator: { $0.isWhitespace })
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
    }

    /// Removes `leadingFiller` repeatedly.
    static func droppingLeadingFiller(_ words: [String]) -> [String] {
        var rest = words
        var dropped = true
        while dropped, !rest.isEmpty {
            dropped = false
            let lower = rest.map { $0.lowercased() }
            for phrase in leadingFiller where lower.starts(with: phrase) {
                rest.removeFirst(phrase.count)
                dropped = true
                break
            }
        }
        return rest
    }

    /// The first clause of the person's words with leading filler dropped: at most six words, sentence case.
    public static func provisionalLabel(from instruction: String) -> String {
        let clauses = instruction.split(whereSeparator: { ",.;:!?\n".contains($0) })
        let words = clauses.lazy.map { droppingLeadingFiller(plainWords(String($0))) }.first { !$0.isEmpty } ?? []
        guard let first = words.first else { return "Untitled task" }
        return ([first.prefix(1).uppercased() + first.dropFirst()] + words.dropFirst().prefix(5)).joined(separator: " ")
    }

    /// Corrects or restates the latest instruction ("no, I meant…", "actually…"), so it joins that task. Bare "no" does not.
    public static func isCorrection(_ text: String) -> Bool {
        let words = plainWords(text).map { $0.lowercased() }
        guard words.count >= 3 else { return false }
        let openers: [[String]] = [
            ["no"], ["nope"], ["nah"], ["actually"], ["i", "meant"], ["i", "mean"], ["not", "that"],
            ["wait"], ["sorry"], ["rather"], ["instead"], ["correction"], ["scratch", "that"],
        ]
        return openers.contains { words.starts(with: $0) }
    }

    /// One line, no surrounding quotes or end punctuation. Never clipped. `nil` when empty.
    public static func cleanLabel(_ raw: String) -> String? {
        let text = oneLine(raw)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'\u{201C}\u{201D}.,;:!"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

/// Declared here so Base does not link SQLite; the journal implements it.
public protocol BoardTaskLedger: Sendable {
    func readBoardTasks(boardID: UUID) throws -> [BoardTask]
    func writeBoardTasks(_ tasks: [BoardTask], boardID: UUID) throws
}

/// Loaded from the ledger on first read, written back after each change. An instruction never routes to another board's task.
@MainActor
@Observable
public final class BoardTaskStore {

    /// Set when the journal opens; `nil` keeps tasks for this launch only.
    @ObservationIgnored public var ledger: (any BoardTaskLedger)?
    /// Returns a better label, or `nil` to keep the provisional one. Never awaited on the voice path.
    @ObservationIgnored public var labeler: (@Sendable (_ instruction: String, _ provisional: String) async -> String?)?

    /// Not observed: a first read loads it, and a view must not see a change while reading. `changes` is observed.
    @ObservationIgnored private var tasks: [UUID: [BoardTask]] = [:]
    private var changes = 0
    /// The task of the board's latest routed turn; new agent runs link to it. Routing to no task clears it.
    @ObservationIgnored private var current: [UUID: UUID] = [:]
    /// So a later version of the same turn does not add the instruction twice. `nil` value: routed to none.
    @ObservationIgnored private var routedTurns: [UUID: UUID?] = [:]
    @ObservationIgnored private var writeChain: Task<Void, Never>?
    /// The board's canvas lays out task areas from these.
    @ObservationIgnored private var changeHandlers: [UUID: @MainActor () -> Void] = [:]

    public init(ledger: (any BoardTaskLedger)? = nil) {
        self.ledger = ledger
    }

    /// One handler per board; a later one replaces it, `nil` removes it.
    public func onChange(boardID: UUID, _ handler: (@MainActor () -> Void)?) {
        changeHandlers[boardID] = handler
    }

    /// Oldest first.
    public func tasks(boardID: UUID) -> [BoardTask] {
        _ = changes
        if let loaded = tasks[boardID] { return loaded }
        let read = (try? ledger?.readBoardTasks(boardID: boardID)) ?? []
        tasks[boardID] = read
        return read
    }

    /// Most recently updated last.
    public func openTasks(boardID: UUID) -> [BoardTask] {
        tasks(boardID: boardID).filter { $0.state == .open }.sorted { $0.updatedAt < $1.updatedAt }
    }

    public func task(_ id: UUID, boardID: UUID) -> BoardTask? {
        tasks(boardID: boardID).first { $0.id == id }
    }

    public func task(forRun runID: UUID, boardID: UUID) -> BoardTask? {
        tasks(boardID: boardID).first { $0.runIDs.contains(runID) }
    }

    public func task(forIsland islandID: String, boardID: UUID) -> BoardTask? {
        tasks(boardID: boardID).first { $0.islandIDs.contains(islandID) }
    }

    public func currentTask(boardID: UUID) -> BoardTask? {
        current[boardID].flatMap { task($0, boardID: boardID) }
    }

    /// `join` adds the instruction, `open` opens a task with a provisional label, `none` opens nothing.
    public func apply(turn: UUID, boardID: UUID, join: UUID?, open: (id: UUID, label: String)?,
                      instruction: String, islandIDs: [String], at date: Date = Date()) {
        var list = tasks(boardID: boardID)
        if let earlier = routedTurns[turn], let taskID = earlier {
            if let index = list.firstIndex(where: { $0.id == taskID }) {
                addIslands(islandIDs, to: &list[index])
                tasks[boardID] = list
                changed(boardID)
            }
            return
        }
        guard let target = join ?? open?.id else {
            routedTurns[turn] = .some(nil)
            current[boardID] = nil
            return
        }
        routedTurns[turn] = target
        if routedTurns.count > 200 { routedTurns.removeAll() }
        current[boardID] = target
        if let index = list.firstIndex(where: { $0.id == target }) {
            list[index].add(instruction: instruction, at: date)
            list[index].state = .open
            addIslands(islandIDs, to: &list[index])
        } else if let open {
            var task = BoardTask(id: open.id, label: open.label, labelSource: .fallback, createdAt: date)
            task.add(instruction: instruction, at: date)
            addIslands(islandIDs, to: &task)
            list.append(task)
            Trace.line("task label set id=\(Self.traceID(open.id)) label=\(open.label) source=fallback")
            requestLabel(for: open.id, boardID: boardID, instruction: instruction, provisional: open.label)
        } else {
            return
        }
        tasks[boardID] = list
        changed(boardID)
    }

    public func addRun(_ runID: UUID, to taskID: UUID, boardID: UUID) {
        var list = tasks(boardID: boardID)
        guard let index = list.firstIndex(where: { $0.id == taskID }),
              !list[index].runIDs.contains(runID) else { return }
        list[index].runIDs.append(runID)
        tasks[boardID] = list
        changed(boardID)
    }

    /// A voice-written label is not replaced by a background one.
    public func setLabel(_ label: String, for taskID: UUID, boardID: UUID, source: BoardTask.LabelSource) {
        var list = tasks(boardID: boardID)
        guard let index = list.firstIndex(where: { $0.id == taskID }),
              let clean = BoardTask.cleanLabel(label) else { return }
        if source == .background, list[index].labelSource == .voice { return }
        list[index].label = clean
        list[index].labelSource = source
        tasks[boardID] = list
        changed(boardID)
        Trace.line("task label set id=\(Self.traceID(taskID)) label=\(clean) source=\(source.rawValue)")
    }

    /// No longer offered to `which_task`, no area, islands unassigned (they stay). Runs stay recorded for Activity.
    public func close(_ taskID: UUID, boardID: UUID) {
        var list = tasks(boardID: boardID)
        guard let index = list.firstIndex(where: { $0.id == taskID }) else { return }
        list[index].state = .closed
        list[index].islandIDs = []
        list[index].area = nil
        list[index].areaSlot = nil
        if current[boardID] == taskID { current[boardID] = nil }
        tasks[boardID] = list
        changed(boardID)
    }

    /// The empty list is written after any pending write, so an older list never comes back.
    public func forget(boardID: UUID) {
        tasks[boardID] = []
        current[boardID] = nil
        changed(boardID)
    }

    public func setArea(_ rect: BoardRect, slot: Int, for taskID: UUID, boardID: UUID) {
        var list = tasks(boardID: boardID)
        guard let index = list.firstIndex(where: { $0.id == taskID }),
              list[index].area != rect || list[index].areaSlot != slot else { return }
        list[index].area = rect
        list[index].areaSlot = slot
        tasks[boardID] = list
        changed(boardID)
    }

    /// An agent's working island or preview, placed in the task's area.
    public func addIsland(_ islandID: String, to taskID: UUID, boardID: UUID) {
        var list = tasks(boardID: boardID)
        guard let index = list.firstIndex(where: { $0.id == taskID }),
              !list[index].islandIDs.contains(islandID) else { return }
        list[index].islandIDs.append(islandID)
        tasks[boardID] = list
        changed(boardID)
    }

    /// Returns whether it was not linked before.
    @discardableResult
    public func linkWhiteboard(to taskID: UUID, boardID: UUID) -> Bool {
        var list = tasks(boardID: boardID)
        guard let index = list.firstIndex(where: { $0.id == taskID }),
              list[index].linkedWhiteboard != true else { return false }
        list[index].linkedWhiteboard = true
        tasks[boardID] = list
        changed(boardID)
        return true
    }

    public func whiteboardTasks(boardID: UUID) -> [BoardTask] {
        openTasks(boardID: boardID).filter { $0.linkedWhiteboard == true }
    }

    /// Added to instructions so the next run and the voice model see it.
    public func addNote(_ note: String, to taskID: UUID, boardID: UUID) {
        var list = tasks(boardID: boardID)
        guard let index = list.firstIndex(where: { $0.id == taskID }) else { return }
        list[index].add(instruction: note)
        tasks[boardID] = list
        changed(boardID)
    }

    /// For a duplicated board, with re-minted ids.
    public func replaceAll(_ list: [BoardTask], boardID: UUID) {
        tasks[boardID] = list
        changed(boardID)
    }

    nonisolated public static func traceID(_ id: UUID) -> String { String(id.uuidString.lowercased().prefix(8)) }

    private func addIslands(_ ids: [String], to task: inout BoardTask) {
        for id in ids where !task.islandIDs.contains(id) { task.islandIDs.append(id) }
    }

    private func requestLabel(for taskID: UUID, boardID: UUID, instruction: String, provisional: String) {
        guard let labeler else { return }
        Task { [weak self] in
            guard let label = await labeler(instruction, provisional) else { return }
            await MainActor.run { self?.setLabel(label, for: taskID, boardID: boardID, source: .background) }
        }
    }

    private func changed(_ boardID: UUID) {
        changes += 1
        save(boardID)
        changeHandlers[boardID]?()
    }

    private func save(_ boardID: UUID) {
        guard let ledger, let list = tasks[boardID] else { return }
        // Off the main actor so a turn never waits; chained so an older list never lands after a newer one.
        let previous = writeChain
        writeChain = Task.detached(priority: .utility) {
            await previous?.value
            do {
                try ledger.writeBoardTasks(list, boardID: boardID)
            } catch {
                Trace.line("task store write failed board=\(boardID.uuidString.lowercased()): "
                           + error.localizedDescription)
            }
        }
    }
}
