import Foundation
import Base

// One store per board: a walk's addresses name that board's islands. `BoardState.walks` is `snapshot()`.

public actor WalkStore {
    public enum Mover: String, Sendable {
        case cue, player, control
    }

    private var stacks = WalkStacks()
    /// A barge-in puts the cursor back to the block before this one.
    private var speaking: (person: Patch.Actor, root: Address, step: Int)?
    /// Cues of a cut reply move nothing until the next reply opens.
    private var cut = false
    private let trace: @Sendable (String) -> Void
    private nonisolated let inbox = Inbox()

    public init(trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.trace = trace
    }

    public func snapshot() -> WalkStacks { stacks }

    public func walk(root: Address?, for person: Patch.Actor) -> Walk? {
        stacks.walk(root: root, for: person)
    }

    public func push(_ walk: Walk, for person: Patch.Actor) {
        stacks.push(walk, for: person)
        if speaking?.root == walk.root { speaking = nil }
    }

    public func tuck(_ walk: Walk, for person: Patch.Actor) {
        stacks.tuck(walk, for: person)
        if speaking?.root == walk.root { speaking = nil }
    }

    /// A growing walk gets its longer step list; cursor and pause stay.
    public func extendSteps(root: Address, steps: [Address], for person: Patch.Actor) {
        stacks.extendSteps(root: root, steps: steps, for: person)
    }

    @discardableResult
    public func next(root: Address? = nil, for person: Patch.Actor, by mover: Mover = .control)
        -> WalkStacks.NextResult {
        moving(root, for: person, by: mover) { $0.next(root: root, for: person) }
    }

    @discardableResult
    public func back(root: Address? = nil, for person: Patch.Actor, by mover: Mover = .control) -> Address? {
        moving(root, for: person, by: mover) { $0.back(root: root, for: person) }
    }

    @discardableResult
    public func goto(_ index: Int, root: Address? = nil, for person: Patch.Actor,
                     by mover: Mover = .control) -> Address? {
        moving(root, for: person, by: mover) { $0.goto(index, root: root, for: person) }
    }

    public func pause(atLastFullyPlayed lastFullyPlayed: Int?, chunkSteps: [Int],
                      root: Address? = nil, for person: Patch.Actor, by mover: Mover = .control) {
        moving(root, for: person, by: mover) {
            $0.pause(atLastFullyPlayed: lastFullyPlayed, chunkSteps: chunkSteps, root: root, for: person)
        }
    }

    public func resume(autoplay: Bool, root: Address? = nil, for person: Patch.Actor) {
        stateChange(root, for: person, reason: "resumed") {
            $0.resume(autoplay: autoplay, root: root, for: person)
        }
    }

    /// `nil`: the drawing was reset. A walk stopped while its last step was drawing is finished now.
    public func noteDrawn(_ index: Int?, root: Address, for person: Patch.Actor) {
        stateChange(root, for: person, reason: "step drawn") {
            $0.noteDrawn(index, root: root, for: person)
        }
    }

    public func end(root: Address, for person: Patch.Actor, reason: String) {
        stateChange(root, for: person, reason: reason) { $0.end(root: root, for: person) }
    }

    // MARK: - Island walks narrated by the voice

    /// A cue never moves the cursor back, and a cue of a reply a barge-in cut moves nothing.
    public func cueShown(_ address: Address, for person: Patch.Actor) {
        guard !cut, address.part != nil, let walk = stacks.lastShown(for: person),
              let step = walk.steps.firstIndex(of: address) else { return }
        guard step >= (walk.cursor ?? -1) else {
            trace("walk cue ignored root=\(walk.root.optionKey) step=\(step + 1): behind the cursor")
            return
        }
        speaking = (person, walk.root, step)
        guard walk.cursor != step || walk.isPaused else { return }
        if walk.isPaused { stacks.resume(autoplay: walk.autoplay, root: walk.root, for: person) }
        goto(step, root: walk.root, for: person, by: .cue)
    }

    /// `speechWasPlaying` false means the reply was heard in full and the cursor stays; else pause
    /// at the block before.
    public func voiceCut(speechWasPlaying: Bool) {
        cut = true
        defer { speaking = nil }
        guard speechWasPlaying, let speaking,
              stacks.walk(root: speaking.root, for: speaking.person) != nil else { return }
        pause(atLastFullyPlayed: nil, chunkSteps: [speaking.step], root: speaking.root, for: speaking.person,
              by: .cue)
    }

    public func replyEnded() {
        speaking = nil
        cut = false
    }

    // MARK: - Cue events, in order

    public enum CueEvent: Sendable, Equatable {
        case cue(Address, for: Patch.Actor)
        case cut(speechWasPlaying: Bool)
        case replyEnded
    }

    /// Events run in send order, whatever order their carrying tasks run in.
    public nonisolated func send(_ event: CueEvent) {
        inbox.append(event)
        Task { await self.drain() }
    }

    func drain() {
        while let event = inbox.next() {
            switch event {
            case let .cue(address, person): cueShown(address, for: person)
            case let .cut(playing): voiceCut(speechWasPlaying: playing)
            case .replyEnded: replyEnded()
            }
        }
    }

    final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [CueEvent] = []

        func append(_ event: CueEvent) {
            lock.lock(); defer { lock.unlock() }
            events.append(event)
        }

        func next() -> CueEvent? {
            lock.lock(); defer { lock.unlock() }
            return events.isEmpty ? nil : events.removeFirst()
        }
    }

    // MARK: - Trace

    /// Trace `n` is 1-based, 0 before the first step.
    private func moving<T>(_ root: Address?, for person: Patch.Actor, by mover: Mover,
                           _ move: (inout WalkStacks) -> T) -> T {
        let before = stacks.walk(root: root, for: person)
        let result = move(&stacks)
        if let before, let after = stacks.walk(root: before.root, for: person), after.cursor != before.cursor {
            trace("walk cursor root=\(after.root.optionKey) step=\(after.cursor.map { $0 + 1 } ?? 0) "
                  + "of=\(after.steps.count) by=\(mover.rawValue)")
        }
        if let before { traceState(before, root: before.root, for: person, reason: "moved by \(mover.rawValue)") }
        return result
    }

    private func stateChange(_ root: Address?, for person: Patch.Actor, reason: String,
                             _ change: (inout WalkStacks) -> Void) {
        let before = stacks.walk(root: root, for: person)
        change(&stacks)
        if let before { traceState(before, root: before.root, for: person, reason: reason) }
    }

    /// `N` is the last step the board shows.
    private func traceState(_ before: Walk, root: Address, for person: Patch.Actor, reason: String) {
        guard let after = stacks.walk(root: root, for: person), after.state != before.state else { return }
        let why = after.state == .finished && after.isPaused ? "last step drawn, its line cut" : reason
        trace("walk state=\(after.state.rawValue) island=\(root.surface) root=\(root.traceName)"
              + " step=\(after.shownThrough.map { $0 + 1 } ?? 0)/\(after.steps.count) reason=\(why)")
    }
}

/// Lock-backed: the voice pipeline asks for a store off the main actor.
public final class WalkRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var stores: [UUID: WalkStore] = [:]

    public init() {}

    public func store(for boardID: UUID) -> WalkStore {
        lock.lock(); defer { lock.unlock() }
        if let store = stores[boardID] { return store }
        let store = WalkStore()
        stores[boardID] = store
        return store
    }

    public func remove(_ boardID: UUID) {
        lock.lock(); defer { lock.unlock() }
        stores[boardID] = nil
    }
}
