import Foundation

/// Boards a past chat is replayed onto. Replay turns run the normal pipeline; the places that differ ask here.
/// Holds each step's output until `takeStep`. Lock-guarded.
public final class ChatReplayBoards: @unchecked Sendable {
    public static let shared = ChatReplayBoards()

    /// Shown when the script job is done but the replay is not; later replaced by the step count and `readyLine`.
    public static let buildingLine = "Building your replay…"
    public static let readyLine = "Replay ready"
    public static func buildingLine(step: Int, of total: Int) -> String {
        "Building your replay… step \(step) of \(total)"
    }
    public static func readingLine(agent: String) -> String { "\(agent) is reading your chat" }
    public static let writingScriptLine = "Writing the replay script"
    public static func drawingLine(step: Int, of total: Int, title: String) -> String {
        let words = title.split(whereSeparator: \.isWhitespace)
        let short = words.prefix(8).joined(separator: " ") + (words.count > 8 ? "…" : "")
        return short.isEmpty ? "Drawing step \(step) of \(total)" : "Drawing step \(step) of \(total): \(short)"
    }
    public static func redrawingLine(step: Int) -> String { "Redrawing step \(step)" }

    /// The tour names a repair pass on the job's island ("Redrawing step n").
    private var repairObserver: (@Sendable (UUID) -> Void)?

    public func observeAuthoringRepairs(_ observer: (@Sendable (UUID) -> Void)?) {
        lock.withLock { repairObserver = observer }
    }

    public func authoringRepairStarted(board boardID: UUID) {
        let observer: (@Sendable (UUID) -> Void)? = lock.withLock {
            boards[boardID] == nil ? nil : repairObserver
        }
        observer?(boardID)
    }

    /// Names only.
    public struct PlanNote: Sendable, Equatable {
        public let turnID: UUID?
        public let version: Int
        public let intent: String
        public let actions: [String]

        public init(turnID: UUID?, version: Int, intent: String, actions: [String]) {
            self.turnID = turnID
            self.version = version
            self.intent = intent
            self.actions = actions
        }
    }

    public struct StepNotes: Sendable, Equatable {
        public var plans: [PlanNote] = []
        public var walks: [String] = []
        public var replies: Int = 0
        public init() {}
    }

    private struct State {
        var recordedAnswer: String?
        /// What earlier steps already put on the board, one line each, for the next step's author.
        var shownBefore: [String] = []
        var notes = StepNotes()
        var work = 0
    }

    private let lock = Lock()
    private var boards: [UUID: State] = [:]
    /// Their answer is a JSON script for the tour: not authored into an island, not announced.
    private var scriptJobs: Set<UUID> = []

    public init() {}

    public func begin(_ boardID: UUID) {
        lock.withLock { boards[boardID] = State() }
    }

    public func end(_ boardID: UUID) {
        lock.withLock { boards[boardID] = nil }
    }

    /// Ends any replay and clears replay/quiet status. Returns whether any was set.
    @discardableResult
    public func forget(_ boardID: UUID) -> Bool {
        lock.withLock {
            let replaying = boards.removeValue(forKey: boardID) != nil
            let marked = replayBoardIDs.remove(boardID) != nil
            let quiet = quietBoardIDs.remove(boardID) != nil
            return replaying || marked || quiet
        }
    }

    public func isReplaying(_ boardID: UUID?) -> Bool {
        guard let boardID else { return false }
        return lock.withLock { boards[boardID] != nil }
    }

    /// Used in place of an agent's answer for look-ups on this board.
    public func setRecordedAnswer(_ text: String?, for boardID: UUID) {
        lock.withLock { boards[boardID]?.recordedAnswer = text }
    }

    public func setShownBefore(_ lines: [String], for boardID: UUID) {
        lock.withLock { boards[boardID]?.shownBefore = lines }
    }

    public func shownBefore(for boardID: UUID?) -> [String] {
        guard let boardID else { return [] }
        return lock.withLock { boards[boardID]?.shownBefore ?? [] }
    }

    /// For the app's lifetime. Their islands hide run footer, source labels, related queries and the Brief button.
    private var replayBoardIDs: Set<UUID> = []

    public func markReplayBoard(_ boardID: UUID) {
        _ = lock.withLock { replayBoardIDs.insert(boardID) }
    }

    public func isReplayBoard(_ boardID: UUID?) -> Bool {
        guard let boardID else { return false }
        return lock.withLock { replayBoardIDs.contains(boardID) || boards[boardID] != nil }
    }

    /// Boards the tour still holds: nothing from their work is spoken or reaches the live decider.
    private var quietBoardIDs: Set<UUID> = []

    public func setQuiet(_ boardID: UUID, _ quiet: Bool) {
        _ = lock.withLock { quiet ? quietBoardIDs.insert(boardID).inserted : quietBoardIDs.remove(boardID) != nil }
    }

    public func isQuiet(_ boardID: UUID?) -> Bool {
        guard let boardID else { return false }
        return lock.withLock { boards[boardID] != nil || quietBoardIDs.contains(boardID) }
    }

    public func recordedAnswer(for boardID: UUID?) -> String? {
        guard let boardID else { return nil }
        return lock.withLock { boards[boardID]?.recordedAnswer }
    }

    public func notePlan(_ plan: PlanNote, board boardID: UUID?) {
        guard let boardID else { return }
        lock.withLock { boards[boardID]?.notes.plans.append(plan) }
    }

    public func noteWalk(root: String, board boardID: UUID) {
        lock.withLock { boards[boardID]?.notes.walks.append(root) }
    }

    public func noteReply(board boardID: UUID) {
        lock.withLock { boards[boardID]?.notes.replies += 1 }
    }

    /// Work no job list shows yet (a whiteboard drawing, a voice-turn island before its job exists).
    public func workStarted(board boardID: UUID?) {
        guard let boardID else { return }
        lock.withLock { boards[boardID]?.work += 1 }
    }

    public func workEnded(board boardID: UUID?) {
        guard let boardID else { return }
        lock.withLock {
            guard let current = boards[boardID]?.work else { return }
            boards[boardID]?.work = max(0, current - 1)
        }
    }

    public func workInFlight(board boardID: UUID) -> Int {
        lock.withLock { boards[boardID]?.work ?? 0 }
    }

    /// Runs whose result the tour says itself; their reports and landing lines skip the live call.
    private var tourVoicedRuns: Set<UUID> = []

    public func markTourVoiced(run runID: UUID) {
        _ = lock.withLock { tourVoicedRuns.insert(runID) }
    }

    public func isTourVoiced(run runID: UUID?) -> Bool {
        guard let runID else { return false }
        return lock.withLock { tourVoicedRuns.contains(runID) }
    }

    public func isTourVoiced(island islandID: String?) -> Bool {
        guard let islandID else { return false }
        return lock.withLock { tourVoicedRuns.contains { WorkRun.workingIslandID(runID: $0) == islandID } }
    }

    /// Answered with no authoring, announcement or notification; its working island is minimised.
    public func markScriptJob(_ runID: UUID) {
        _ = lock.withLock { scriptJobs.insert(runID) }
    }

    /// Registered before sending so the run is known as the script job from its first moment.
    private var expectedScriptBrief: String?
    public static let scriptJobTitle = "Replay one of your chats"

    public func expectScriptJob(brief: String) {
        lock.withLock { expectedScriptBrief = String(brief.prefix(120)) }
    }

    /// Does not claim it. The dispatch sends that job at low reasoning effort.
    public func isExpectedScriptBrief(_ brief: String) -> Bool {
        lock.withLock {
            guard let expected = expectedScriptBrief, !expected.isEmpty else { return false }
            return brief.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(
                expected.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        }
    }

    /// True, and the run marked, when `brief` is the expected script brief.
    public func claimScriptJob(_ runID: UUID, brief: String) -> Bool {
        lock.withLock {
            if scriptJobs.contains(runID) { return true }
            guard let expected = expectedScriptBrief, !expected.isEmpty,
                  brief.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(
                      expected.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)) else { return false }
            expectedScriptBrief = nil
            scriptJobs.insert(runID)
            return true
        }
    }

    /// The step being drawn while the script job runs; shown on the job's card instead of its stage.
    private var scriptHeadline: String?

    public func setScriptJobHeadline(_ text: String?) {
        lock.withLock { scriptHeadline = text }
    }

    public var scriptJobHeadline: String? { lock.withLock { scriptHeadline } }

    public func isScriptJob(_ runID: UUID) -> Bool {
        lock.withLock { scriptJobs.contains(runID) }
    }

    /// Script jobs whose steps file is complete, so the run's own end does not change the card's status.
    private var streamedScriptJobs: Set<UUID> = []

    public func markScriptStreamComplete(_ runID: UUID) {
        _ = lock.withLock { streamedScriptJobs.insert(runID) }
    }

    public func scriptStreamComplete(_ runID: UUID) -> Bool {
        lock.withLock { streamedScriptJobs.contains(runID) }
    }

    /// Without clearing it.
    public func peekStep(board boardID: UUID) -> StepNotes {
        lock.withLock { boards[boardID]?.notes ?? StepNotes() }
    }

    /// Clears it for the next step.
    public func takeStep(board boardID: UUID) -> StepNotes {
        lock.withLock {
            let notes = boards[boardID]?.notes ?? StepNotes()
            boards[boardID]?.notes = StepNotes()
            return notes
        }
    }
}
