import Foundation
import Base
import RuntimeCore

// A typed message is a `UserTurnFrame` for the voice model: into the live pipeline on this board,
// else a text-only one, which writes Canvas's lines to the transcript and never speaks them.

public enum TypedTurnLane: Sendable, Equatable {
    case liveConversation
    case textOnly
}

/// Sits after the draw sink, before the chunker: every `TTSTextFrame` here is one of Canvas's own lines, not the model's reply.
public actor TranscriptLineWriter: FrameProcessor {
    private let history: any ConversationLineWriting

    public init(history: any ConversationLineWriting) {
        self.history = history
    }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case let line as TTSTextFrame:
            await write(line.chunk.text)
        case let outcome as OutcomeFrame:
            if case let .dispatched(_, spoken, _) = outcome.outcome { await write(spoken) }
        default:
            break
        }
        return .pass
    }

    private func write(_ text: String) async {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        await history.appendCanvasLine(line)
    }
}

// MARK: - The ledger gate

/// Clearing or deleting a board closes it synchronously, so a reply still streaming cannot write into the purged board.
public final class GatedConversationLedger: ConversationLedger, TurnIDReading, @unchecked Sendable {
    private let base: any ConversationLedger
    private let lock = NSLock()
    private var open = true
    private let onCanvasTurn: @Sendable () -> Void

    public init(_ base: any ConversationLedger, onCanvasTurn: @escaping @Sendable () -> Void = {}) {
        self.base = base
        self.onCanvasTurn = onCanvasTurn
    }

    public var isOpen: Bool { lock.withLock { open } }
    public func close() { lock.withLock { open = false } }

    public func recordTurn(_ scope: ConversationScope, speaker: JournalEvent.Speaker, text: String) throws {
        guard isOpen else { return }
        try base.recordTurn(scope, speaker: speaker, text: text)
        if speaker == .canvas { onCanvasTurn() }
    }
    public func recordReply(_ scope: ConversationScope, text: String, islandIDs: [String]) throws {
        guard isOpen else { return }
        try base.recordReply(scope, text: text, islandIDs: islandIDs)
        onCanvasTurn()
    }
    public func recordSpokenUserTurn(_ scope: ConversationScope, id: UUID, text: String) throws {
        guard isOpen else { return }
        try base.recordSpokenUserTurn(scope, id: id, text: text)
    }
    public func recordEnded(_ scope: ConversationScope, by: JournalEvent.Speaker) throws {
        guard isOpen else { return }
        try base.recordEnded(scope, by: by)
    }
    public func recordInterrupted(_ scope: ConversationScope, heard: String, by: String) throws {
        guard isOpen else { return }
        try base.recordInterrupted(scope, heard: heard, by: by)
    }
    public func recentTurns(_ scope: ConversationScope, count: Int) throws -> [ConversationMessage] {
        try base.recentTurns(scope, count: count)
    }
    public func allTurns(_ scope: ConversationScope) throws -> [ConversationMessage] {
        try base.allTurns(scope)
    }
    public func turns(_ scope: ConversationScope, since: Date) throws -> [ConversationMessage] {
        try base.turns(scope, since: since)
    }
    public func latestSummary(_ scope: ConversationScope) throws -> ConversationSummary? {
        try base.latestSummary(scope)
    }
    public func recordSummary(_ scope: ConversationScope, summary: ConversationSummary) throws {
        guard isOpen else { return }
        try base.recordSummary(scope, summary: summary)
    }
    public func unsummarisedTokens(_ scope: ConversationScope) throws -> Int {
        try base.unsummarisedTokens(scope)
    }
    public func newestTurnID(_ scope: ConversationScope) throws -> Int64? {
        guard let reader = base as? any TurnIDReading else { return nil }
        return try reader.newestTurnID(scope)
    }
}

// MARK: - Typed turns

/// Main-actor so two builds cannot interleave.
@MainActor
public final class TypedTurns {
    public struct TextSession: Sendable {
        public let pipeline: Pipeline
        public let history: any ConversationLineWriting
        public let hasPendingQuestion: @Sendable () async -> Bool
        public init(pipeline: Pipeline, history: any ConversationLineWriting,
                    hasPendingQuestion: @escaping @Sendable () async -> Bool = { false }) {
            self.pipeline = pipeline
            self.history = history
            self.hasPendingQuestion = hasPendingQuestion
        }
    }

    nonisolated public static let droppedPendingLine =
        "I dropped the request I was waiting for you to confirm, because a voice conversation started. Ask again if you still want it."


    public typealias LedgerGate = @Sendable (any ConversationLedger) -> GatedConversationLedger

    /// The pipeline must write the ledger through the gate it is handed.
    public typealias Build = @MainActor (ConversationScope, @escaping LedgerGate) async throws -> TextSession

    private struct Live {
        let scope: ConversationScope
        let session: TextSession
        let gates: GateBox
    }

    private final class GateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var gates: [GatedConversationLedger] = []
        private var closed = false
        func add(_ gate: GatedConversationLedger) {
            lock.withLock {
                if closed { gate.close() }
                gates.append(gate)
            }
        }
        func close() { lock.withLock { closed = true; gates.forEach { $0.close() } } }
    }

    private var live: Live?
    private var pending: (scope: ConversationScope, id: UUID, gates: GateBox, task: Task<TextSession, Error>)?
    private var turnInFlight = false

    public init() {}

    public var textScope: ConversationScope? { live?.scope }

    public var isTurnInFlight: Bool { turnInFlight }

    /// Throws `CancellationError` when the pipeline was ended during its build; nothing was pushed.
    @discardableResult
    public func send(_ text: String, scope: ConversationScope,
                     live liveConversation: (scope: ConversationScope, pipeline: Pipeline)?,
                     context: String? = nil, originIslandID: String? = nil, originBlockID: String? = nil,
                     source: Decide.TurnSource, pressed: AskPress? = nil,
                     build: @escaping Build) async throws -> TypedTurnLane {
        let frame = UserTurnFrame(text: text, context: context, originIslandID: originIslandID,
                                  originBlockID: originBlockID, source: source, pressed: pressed)
        if let liveConversation, liveConversation.scope == scope {
            await liveConversation.pipeline.push(frame)
            return .liveConversation
        }
        let session = try await textSession(for: scope, build: build)
        turnInFlight = true
        await session.pipeline.push(frame)
        return .textOnly
    }

    public func warm(scope: ConversationScope, build: @escaping Build) async {
        _ = try? await textSession(for: scope, build: build)
    }

    /// Waits up to `wait` seconds for a typed turn in flight so its reply is written; a build in progress is abandoned.
    public func end(waitingForReplyUpTo wait: TimeInterval = 20) async {
        let deadline = Date().addingTimeInterval(wait)
        while turnInFlight, live != nil, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let replyStillOpen = turnInFlight
        pending = nil
        turnInFlight = false
        guard let current = live else { return }
        live = nil
        // A typed request held for an answer is not dropped silently.
        let heldQuestion = await current.session.hasPendingQuestion()
        if heldQuestion {
            await current.session.history.appendCanvasLine(Self.droppedPendingLine)
        }
        // Close the ledger first unless a reply is still streaming, so the stop's commit writes no duplicate or empty row.
        if heldQuestion || !replyStillOpen { current.gates.close() }
        await current.session.pipeline.stop()
    }

    /// The ledger is closed before this returns; the pipeline stops in the background.
    public func discard(sessionID: String) {
        if let pending, pending.scope.sessionID == sessionID {
            pending.gates.close()
            self.pending = nil
        }
        guard let current = live, current.scope.sessionID == sessionID else { return }
        current.gates.close()
        live = nil
        turnInFlight = false
        Task { await current.session.pipeline.stop() }
    }

    // MARK: Canvas's own lines

    public enum LineKind: Sendable {
        case canvasLine
        case agentResult
    }

    /// A spoken-lane line is spoken; a typed-lane line is written to `scope`'s transcript.
    @discardableResult
    public func route(_ text: String, kind: LineKind, lane: TurnLane, scope: ConversationScope?,
                      live liveConversation: (scope: ConversationScope, history: any ConversationLineWriting)?,
                      ledger: (any ConversationLedger)?,
                      speak: @Sendable () async -> Void) async -> Bool {
        guard lane == .typed else {
            await speak()
            return false
        }
        guard let scope else { return false }
        let history = liveConversation?.scope == scope ? liveConversation?.history : history(for: scope)
        if let history {
            switch kind {
            case .canvasLine: await history.appendCanvasLine(text)
            case .agentResult: await history.appendAgent(text)
            }
        } else {
            try? ledger?.recordTurn(scope, speaker: kind == .agentResult ? .agent : .canvas, text: text)
        }
        return true
    }

    /// `false` when no text-only pipeline is up for that board.
    public func askConsent(_ question: String, consentID: String, scope: ConversationScope) async -> Bool {
        guard let live, live.scope == scope else { return false }
        await live.session.pipeline.push(ConsentQuestionFrame(question: question, consentID: consentID))
        return true
    }

    public func history(for scope: ConversationScope) -> (any ConversationLineWriting)? {
        live?.scope == scope ? live?.session.history : nil
    }

    public func replyCommitted(scope: ConversationScope) {
        if live?.scope == scope || pending?.scope == scope { turnInFlight = false }
    }

    // MARK: Building

    private func textSession(for scope: ConversationScope, build: @escaping Build) async throws -> TextSession {
        if let live, live.scope == scope { return live.session }
        if let pending, pending.scope == scope {
            _ = try await pending.task.value
            if let live, live.scope == scope { return live.session }
            throw CancellationError()
        }
        await end()
        let id = UUID()
        let gates = GateBox()
        let task = Task { @MainActor () throws -> TextSession in
            let session = try await build(scope) { [weak self] base in
                let gate = GatedConversationLedger(base, onCanvasTurn: {
                    Task { @MainActor in self?.replyCommitted(scope: scope) }
                })
                gates.add(gate)
                return gate
            }
            await session.pipeline.start()
            return session
        }
        pending = (scope, id, gates, task)
        let session: TextSession
        do {
            session = try await task.value
        } catch {
            if pending?.id == id { pending = nil }
            throw error
        }
        guard pending?.id == id else {
            // Ended or discarded during the build: stop what it produced.
            gates.close()
            await session.pipeline.stop()
            throw CancellationError()
        }
        pending = nil
        live = Live(scope: scope, session: session, gates: gates)
        return session
    }
}
