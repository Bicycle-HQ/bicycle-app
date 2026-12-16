import Base
import Foundation

// One owner decides whether a board is busy (voice speaking, open turn, walk playing, or within `quiet` s of one); each check traces its inputs.

@MainActor
public final class BoardBusy {
    public nonisolated static let quiet: TimeInterval = 10
    nonisolated static let poll: TimeInterval = 1

    public var speaking: (@MainActor (_ boardID: UUID) -> Bool)?
    public var walking: (@MainActor (_ boardID: UUID) -> Bool)?

    private var lastBusy: [UUID: Date] = [:]
    private var waits: [String: Task<Void, Never>] = [:]
    private let trace: @Sendable (String) -> Void

    public init(trace: @escaping @Sendable (String) -> Void) {
        self.trace = trace
    }

    public struct Inputs: Sendable, Equatable {
        public var speaking: Bool
        public var turnOpen: Bool
        public var walking: Bool
        public var sinceBusy: TimeInterval?

        public var busyNow: Bool { speaking || turnOpen || walking }
        public var busy: Bool { busyNow || (sinceBusy.map { $0 < BoardBusy.quiet } ?? false) }
    }

    /// A stalled turn counts; background parts (a deep read) do not.
    static func turnState(boardID: UUID) -> (open: Bool, lastEnded: Date?) {
        var open = false
        var lastEnded: Date?
        for turn in TurnLedger.current() where !turn.synthetic && (turn.boardID == nil || turn.boardID == boardID) {
            let foreground = turn.parts.filter { !$0.background }
            if !turn.ended || foreground.contains(where: { !$0.state.isTerminal }) { open = true }
            for part in foreground {
                if let ended = part.ended, ended > (lastEnded ?? .distantPast) { lastEnded = ended }
            }
        }
        return (open, lastEnded)
    }

    @discardableResult
    public func check(_ boardID: UUID, reason: String, now: Date = Date()) -> Inputs {
        let inputs = quietCheck(boardID, now: now)
        trace("board busy check board=\(boardID.uuidString.prefix(8)) speaking=\(inputs.speaking)"
              + " turn_open=\(inputs.turnOpen) walking=\(inputs.walking)"
              + " since_busy_s=\(inputs.sinceBusy.map { String(Int($0)) } ?? "never") quiet_s=\(Int(Self.quiet))"
              + " busy=\(inputs.busy) reason=\(reason)")
        return inputs
    }

    /// Gives up after `limit` seconds; a second wait under the same `key` replaces the first.
    public func whenFree(_ boardID: UUID, key: String, reason: String, limit: TimeInterval = 1800,
                         _ action: @escaping @MainActor () -> Void) {
        waits[key]?.cancel()
        let started = Date()
        trace("board busy wait start board=\(boardID.uuidString.prefix(8)) key=\(key) reason=\(reason)")
        waits[key] = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(BoardBusy.poll))
                guard let self, !Task.isCancelled else { return }
                // Traced only when the board turns free, so a long wait does
                // not write a line every second.
                let inputs = self.quietCheck(boardID)
                if !inputs.busy {
                    self.waits[key] = nil
                    self.check(boardID, reason: reason + " (free after \(Int(Date().timeIntervalSince(started)))s)")
                    action()
                    return
                }
                if Date().timeIntervalSince(started) > limit {
                    self.waits[key] = nil
                    self.trace("board busy wait gave up board=\(boardID.uuidString.prefix(8)) key=\(key)"
                               + " after_s=\(Int(limit)) reason=\(reason)")
                    return
                }
            }
        }
    }

    private func quietCheck(_ boardID: UUID, now: Date = Date()) -> Inputs {
        let turn = Self.turnState(boardID: boardID)
        var inputs = Inputs(speaking: speaking?(boardID) ?? false, turnOpen: turn.open,
                            walking: walking?(boardID) ?? false, sinceBusy: nil)
        if inputs.busyNow { lastBusy[boardID] = now }
        let last = [lastBusy[boardID], turn.lastEnded].compactMap { $0 }.max()
        inputs.sinceBusy = last.map { max(0, now.timeIntervalSince($0)) }
        return inputs
    }
}
