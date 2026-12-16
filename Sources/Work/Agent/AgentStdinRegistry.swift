import Base
import Runtime
import KnowledgeBase
import Foundation

/// Open `claude -p` stdin channels by session id, so the Stop hook can close one it has no other reference to.
/// CLI 2.1.260 withholds the final `result` until stdin is read or closed; closing only on `result` deadlocks.
public final class AgentStdinRegistry: @unchecked Sendable {

    public static let shared = AgentStdinRegistry()

    private let lock = NSLock()
    private var open: [String: ProcessRunner.StdinChannel] = [:]
    private var live: Set<String> = []
    /// Turns owed for messages delivered mid-run; while one is owed, stdin stays open and a result is not the answer.
    private var owed: [String: Int] = [:]
    /// A message sent to an answered run would never be read as part of the answer.
    private var answered: Set<String> = []
    private var deliveries: [String: Int] = [:]
    private var sink: @Sendable (String) -> Void = { Trace.line($0) }

    public init() {}

    /// Tests install their own to read which signal closed a run.
    public var trace: @Sendable (String) -> Void {
        get { lock.lock(); defer { lock.unlock() }; return sink }
        set { lock.lock(); sink = newValue; lock.unlock() }
    }

    /// Call before spawn, so an early Stop event still finds the channel.
    func register(_ channel: ProcessRunner.StdinChannel, for sessionID: String) {
        lock.lock(); open[sessionID] = channel; lock.unlock()
    }

    func forget(_ sessionID: String) {
        lock.lock(); open[sessionID] = nil; live.remove(sessionID); owed[sessionID] = nil
        answered.remove(sessionID); deliveries[sessionID] = nil; lock.unlock()
    }

    /// The CLI reads the message as the next user turn; that later answer is the run's answer.
    /// Returns false, sending nothing, when the run has no open channel.
    @discardableResult
    public func deliver(_ text: String, toSessionID sessionID: String) -> Bool {
        lock.lock()
        guard let channel = open[sessionID], !channel.isClosed, !answered.contains(sessionID) else {
            lock.unlock(); return false
        }
        owed[sessionID, default: 0] += 1
        deliveries[sessionID, default: 0] += 1
        let sink = self.sink
        lock.unlock()
        channel.send(AgentProtocol.userMessage(text))
        sink("lookup message delivered run=\(sessionID) chars=\(text.count)")
        return true
    }

    public enum ResultFinality: Sendable, Equatable {
        case final
        case continues
    }

    /// Atomic with `deliver`. Prefers the CLI's `queued_turn_count` (0 = last result); without it the owed-turn count decides.
    public func settleResult(sessionID: String, queuedTurnCount: Int?) -> ResultFinality {
        lock.lock(); defer { lock.unlock() }
        if let queuedTurnCount {
            guard queuedTurnCount > 0 else {
                answered.insert(sessionID); owed[sessionID] = nil
                return .final
            }
            owed[sessionID] = queuedTurnCount
            return .continues
        }
        if let count = owed[sessionID], count > 0 {
            owed[sessionID] = count - 1
            return .continues
        }
        answered.insert(sessionID)
        return .final
    }

    func deliveryMark(_ sessionID: String) -> Int {
        lock.lock(); defer { lock.unlock() }; return deliveries[sessionID] ?? 0
    }

    /// Refused only when a message was delivered after `mark`. Under the lock `deliver` takes.
    func claimFoldedAnswer(_ sessionID: String, since mark: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !answered.contains(sessionID), (deliveries[sessionID] ?? 0) <= mark else { return false }
        answered.insert(sessionID)
        owed[sessionID] = nil
        return true
    }

    /// Sends delivered after the result marked `mark` are still owed.
    func turnStarted(_ sessionID: String, since mark: Int) {
        lock.lock(); defer { lock.unlock() }
        let after = max(0, (deliveries[sessionID] ?? 0) - mark)
        owed[sessionID] = after > 0 ? after : nil
    }


    public func owesTurn(_ sessionID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (owed[sessionID] ?? 0) > 0 && !answered.contains(sessionID)
    }


    public func isOpen(_ sessionID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }; return open[sessionID] != nil
    }

    /// A Stop hook says a turn ended, not the run: under `--json-schema` the model may pause mid-run, so the hook must not close it.
    func markLive(_ sessionID: String) {
        lock.lock(); live.insert(sessionID); lock.unlock()
    }

    /// `close` removes the entry, so a run that has emitted its `result` is not alive.
    public func isChildAlive(_ sessionID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return open[sessionID] != nil && live.contains(sessionID)
    }

    /// The Stop hook's close; for a live self-closing run it is traced and dropped.
    @discardableResult
    public func closeOnStopEvent(sessionID: String) -> Bool {
        // Closing here would end the conversation before the owed turn.
        if owesTurn(sessionID) {
            lock.lock(); let sink = self.sink; lock.unlock()
            sink("lookup stop event ignored run=\(sessionID) reason=message delivered")
            return false
        }
        if isChildAlive(sessionID) {
            lock.lock(); let sink = self.sink; lock.unlock()
            sink("lookup stop event ignored run=\(sessionID) reason=child alive")
            return false
        }
        return close(sessionID: sessionID, reason: "stop-hook")
    }

    /// EOF on stdin ends the session and flushes a withheld `result`. Idempotent by removal, so the trace fires once.
    /// Returns false for a session with no channel (e.g. the user's own terminal).
    @discardableResult
    public func close(sessionID: String, reason: String) -> Bool {
        lock.lock()
        let channel = open.removeValue(forKey: sessionID)
        live.remove(sessionID)
        owed[sessionID] = nil
        let sink = self.sink
        lock.unlock()
        guard let channel else { return false }
        channel.close()
        sink("lookup stdin closed run=\(sessionID) reason=\(reason)")
        return true
    }
}
