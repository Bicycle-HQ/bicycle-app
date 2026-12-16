import Base
import Runtime
import KnowledgeBase
import Foundation

/// One interactive `claude -p` run, shared by both lanes so the handshake and permission bridge exist once.
/// The permission bridge blocks the reader thread on a semaphore until the main-actor broker answers; the CLI is blocked on the answer anyway.
public enum AgentConversation {

    public typealias PermissionHandler = @Sendable (PermissionRequest) async -> PermissionDecision

    /// A denial, never an allow: a run nobody wired must refuse, not write unasked.
    public static let noHandlerReason = "Bicycle has no way to ask anyone right now"

    /// Backstop past the broker's two minutes; without it a reader thread could park forever, since `run()` never wakes its readers.
    static let handlerBackstopSeconds: TimeInterval = 150

    /// `--permission-prompt-tool stdio` (absent from `--help`) is what makes the CLI ask; without it every request is denied silently.
    public static let flags = ["--input-format", "stream-json", "--permission-prompt-tool", "stdio"]

    /// Short, because on CLI 2.1.260 this delay is added to every answer.
    public static let endOfTurnGrace: TimeInterval = 2

    /// Long enough for a next turn that opens with a long thinking block; below the 120 s idle window.
    public static let foldedTurnGrace: TimeInterval = 75

    static func queuedTurnCount(in line: String) -> Int? {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (object["queued_turn_count"] as? NSNumber)?.intValue
    }

    /// Under `--json-schema` the run closes its own channel at `StructuredOutput`, so the Stop hook must not close it.
    public static func endsItsOwnTurn(args: [String]) -> Bool {
        args.contains("--json-schema")
    }

    /// Blocking; call off the main actor. `idleTimeout` limits silence, not total duration.
    /// A running `claude -p` cannot be told a tool failed; the only interrupt is terminating the child.
    public static func run(
        binary: String,
        args: [String],
        prompt: String,
        idleTimeout: TimeInterval,
        readerGrace: TimeInterval,
        label: String,
        sessionID: String,
        currentDirectory: URL?,
        cancellation: ProcessRunner.CancelToken?,
        permissionHandler: PermissionHandler?,
        channels: AgentStdinRegistry = .shared,
        toolCap: TimeInterval = 600,
        onEvent: (@Sendable (AgentProtocol.Event) -> Void)? = nil,
        onRawEvent: (@Sendable (AgentStreamEvent) -> Void)? = nil,
        onStdoutLine: (@Sendable (String) -> Void)? = nil,
        foldedTurnGrace: TimeInterval = AgentConversation.foldedTurnGrace,
        onFinalResult: (@Sendable (String) -> Void)? = nil,
        onStarted: (@Sendable (Process) -> Void)? = nil
    ) throws -> ProcessRunner.Output {
        let channel = ProcessRunner.StdinChannel()
        // Both opening lines are queued before spawn; pacing the prompt behind the ack would only add a way to hang.
        channel.send(AgentProtocol.initializeRequest())
        channel.send(AgentProtocol.userMessage(prompt))
        // Registered before spawn so an early Stop event still finds a channel.
        channels.register(channel, for: sessionID)
        if endsItsOwnTurn(args: args) { channels.markLive(sessionID) }
        defer { channels.forget(sessionID) }

        let watch = TurnWatch()
        // The runner's idle rule reads this, so a tool call in flight is not counted as silence.
        let flight = ProcessRunner.ToolFlight()
        return try ProcessRunner.run(
            binary: binary,
            args: args,
            idleTimeout: idleTimeout,
            readerGrace: readerGrace,
            label: label,
            input: .interactive(channel),
            currentDirectory: currentDirectory,
            environmentOverrides: AgentEnvironment.overrides(),
            cancellation: cancellation,
            toolFlight: flight,
            toolCap: toolCap,
            onStdoutLine: { line in
                onStdoutLine?(line)
                // Decoded even without a tap: the end-of-turn signal reads these events.
                for raw in AgentStreamEvent.decode(line: line) {
                    if watch.noteEvent() { channels.turnStarted(sessionID, since: watch.resultMark) }
                    flight.accept(raw)
                    onRawEvent?(raw)
                    guard let reason = watch.endOfTurn(raw) else { continue }
                    // Not when a message was delivered for a later turn: the timer's turn is not the last one.
                    let turn = watch.turn
                    DispatchQueue.global(qos: .userInitiated)
                        .asyncAfter(deadline: .now() + endOfTurnGrace) {
                            guard !watch.sawResult, watch.turn == turn,
                                  !channels.owesTurn(sessionID) else { return }
                            channels.close(sessionID: sessionID, reason: reason)
                        }
                }
                let event = AgentProtocol.decode(line: line)
                switch event {
                case let .permissionRequest(request):
                    let decision = Self.decide(request, with: permissionHandler)
                    channel.send(AgentProtocol.permissionResponse(to: request, decision: decision))
                case .result:
                    // Under `--input-format stream-json` the CLI stays alive after its result; EOF on stdin is what ends the session.
                    let queued = Self.queuedTurnCount(in: line)
                    let finality = channels.settleResult(sessionID: sessionID, queuedTurnCount: queued)
                    if finality == .continues {
                        let mark = channels.deliveryMark(sessionID)
                        watch.nextTurn(deliveryMark: mark)
                        // Only when the CLI did not report `queued_turn_count`; a reported next turn is waited for however long it takes.
                        if queued == nil {
                            let seen = watch.eventCount
                            DispatchQueue.global(qos: .userInitiated)
                                .asyncAfter(deadline: .now() + foldedTurnGrace) {
                                    guard watch.eventCount == seen,
                                          channels.claimFoldedAnswer(sessionID, since: mark),
                                          watch.claimFinal() else { return }
                                    onFinalResult?(line)
                                    channels.close(sessionID: sessionID, reason: "fold-grace")
                                }
                        }
                        onEvent?(event)
                        break
                    }
                    if watch.claimFinal() { onFinalResult?(line) }
                    watch.markResult()
                    channels.close(sessionID: sessionID, reason: "result")
                    onEvent?(event)
                default:
                    onEvent?(event)
                }
            },
            onStarted: onStarted
        )
    }

    private static func decide(
        _ request: PermissionRequest, with handler: PermissionHandler?
    ) -> PermissionDecision {
        let decision = ask(request, with: handler)
        let subject = (request.string("command") ?? request.string("file_path") ?? request.string("url") ?? "")
            .replacingOccurrences(of: "\n", with: " ").prefix(200)
        let outcome = switch decision {
        case .allow: "allow"
        case let .allowWithSuggestion(rule): "allow+\(rule.type)"
        case .answered: "answered"
        case let .deny(reason): "deny(\(reason))"
        }
        Trace.line("permission ask tool=\(request.toolName) subject=\(subject) decision=\(outcome)")
        return decision
    }

    private static func ask(
        _ request: PermissionRequest, with handler: PermissionHandler?
    ) -> PermissionDecision {
        guard let handler else { return .deny(reason: noHandlerReason) }

        let box = DecisionBox()
        let answered = DispatchSemaphore(value: 0)
        Task {
            box.set(await handler(request))
            answered.signal()
        }
        if answered.wait(timeout: .now() + handlerBackstopSeconds) == .timedOut {
            return .deny(reason: "Bicycle did not get an answer in time")
        }
        return box.value ?? .deny(reason: noHandlerReason)
    }
}

/// Reads the stream for the `StructuredOutput` tool result that ends a `--json-schema` turn, independent of the withheld `result` envelope.
/// The final assistant text is not the end: the CLI may force a StructuredOutput call after it. A lock because the grace timer reads from another queue.
final class TurnWatch: @unchecked Sendable {
    /// The CLI's own wire name for the `--json-schema` answer tool.
    static let structuredOutputTool = "StructuredOutput"

    private let lock = NSLock()
    private var structuredOutputID: String?
    private var resultSeen = false

    func endOfTurn(_ event: AgentStreamEvent) -> String? {
        switch event.kind {
        case let .toolUse(id, name, _) where name == Self.structuredOutputTool:
            lock.lock(); structuredOutputID = id; lock.unlock()
            return nil
        case let .toolResult(toolUseID, _, isError):
            // A failed structured-output call is retried by the agent; closing here would cut off the retry.
            guard !isError else { return nil }
            lock.lock(); let pending = structuredOutputID; lock.unlock()
            guard let pending, pending == toolUseID else { return nil }
            return "structured-output"
        default:
            return nil
        }
    }

    func markResult() { lock.lock(); resultSeen = true; lock.unlock() }
    var sawResult: Bool { lock.lock(); defer { lock.unlock() }; return resultSeen }

    private var turnIndex = 0
    var turn: Int { lock.lock(); defer { lock.unlock() }; return turnIndex }
    private var mark = 0
    var resultMark: Int { lock.lock(); defer { lock.unlock() }; return mark }
    func nextTurn(deliveryMark: Int = 0) {
        lock.lock(); turnIndex += 1; structuredOutputID = nil; turnPending = true; mark = deliveryMark; lock.unlock()
    }

    private var events = 0
    private var turnPending = false
    @discardableResult
    func noteEvent() -> Bool {
        lock.lock(); defer { lock.unlock() }
        events += 1
        if turnPending { turnPending = false; return true }
        return false
    }
    var eventCount: Int { lock.lock(); defer { lock.unlock() }; return events }

    private var finalClaimed = false
    func claimFinal() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if finalClaimed { return false }
        finalClaimed = true
        return true
    }
}

/// A lock, not an actor: the waiting side is a plain thread.
private final class DecisionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var decision: PermissionDecision?
    func set(_ value: PermissionDecision) { lock.lock(); decision = value; lock.unlock() }
    var value: PermissionDecision? { lock.lock(); defer { lock.unlock() }; return decision }
}
