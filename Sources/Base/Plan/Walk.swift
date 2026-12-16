import Foundation

// An ordered list of addresses with a cursor. Walks stack per person: a walk started inside another is pushed over it.

extension Address {
    /// The Jev option key (`walk_root`, `goto_step`): `surface` or `surface#part`. `BoardState` resolves it back.
    public var optionKey: String { part.map { surface + "#" + $0 } ?? surface }
}

/// One walk: its root, its steps, and where it is.
public struct Walk: Sendable, Equatable, Codable {
    /// Also the most a person can ask for ("in five steps").
    public static let maxSteps = 12

    /// One box per step while they fit; past the cap, consecutive boxes share a step, earlier
    /// groups the larger, so every box is covered.
    public static func grouped<T>(_ order: [T], cap: Int = maxSteps) -> [[T]] {
        let cap = max(1, cap)
        guard order.count > cap else { return order.map { [$0] } }
        let base = order.count / cap
        let extra = order.count % cap
        var groups: [[T]] = []
        var start = 0
        for index in 0..<cap {
            let size = base + (index < extra ? 1 : 0)
            groups.append(Array(order[start..<(start + size)]))
            start += size
        }
        return groups
    }

    public var root: Address
    public var steps: [Address]
    /// As Jev reads it in `walk_root`.
    public var label: String
    /// `nil` before the first step.
    public private(set) var cursor: Int?
    /// Moves on by itself when a step's narration has played.
    public var autoplay: Bool
    /// Set by a barge-in; "continue" resumes it.
    public private(set) var isPaused: Bool
    /// The last step heard in full when it paused; `nil` if none, or not paused.
    public private(set) var pausedAt: Int?
    /// A rewrite after an edit keeps it.
    public var way: Decide.ExplainWay?
    /// Can be one past `pausedAt`: a step can be drawn while its narration was cut.
    public private(set) var lastDrawn: Int?
    /// Played to its end, or the person declined to continue. A resume clears it.
    public private(set) var hasEnded = false

    public init(root: Address, steps: [Address], label: String? = nil, cursor: Int? = nil,
                autoplay: Bool = false, way: Decide.ExplainWay? = nil) {
        self.way = way
        self.root = root
        self.steps = steps
        self.label = label ?? root.optionKey
        self.cursor = cursor.flatMap { steps.indices.contains($0) ? $0 : nil }
        self.autoplay = autoplay
        self.isPaused = false
        self.pausedAt = nil
    }

    public var key: String { root.optionKey }

    public var current: Address? { cursor.map { steps[$0] } }

    public var isAtEnd: Bool { !steps.isEmpty && cursor == steps.count - 1 }

    /// The one walk state every reader uses. `paused`: stopped before the last step was drawn.
    /// `finished`: last step drawn and no longer playing, or ended.
    public var state: WalkState {
        if hasEnded { return .finished }
        if isPaused { return isDrawnToEnd ? .finished : .paused }
        return .playing
    }

    public var isDrawnToEnd: Bool { !steps.isEmpty && lastDrawn == steps.count - 1 }

    /// The last step drawn, else the last heard. A question is answered on this step.
    public var shownThrough: Int? {
        switch (lastDrawn, pausedAt) {
        case let (drawn?, heard?): max(drawn, heard)
        case let (drawn?, nil): drawn
        case let (nil, heard): heard
        }
    }

    /// `nil` after the drawing was put back in its start state.
    public mutating func noteDrawn(_ index: Int?) {
        lastDrawn = index.flatMap { steps.indices.contains($0) ? $0 : nil }
    }

    public mutating func end() {
        hasEnded = true
        isPaused = false
        pausedAt = nil
    }

    @discardableResult
    public mutating func next() -> Bool {
        let target = cursor.map { $0 + 1 } ?? 0
        guard steps.indices.contains(target) else { return false }
        cursor = target
        return true
    }

    @discardableResult
    public mutating func back() -> Bool {
        guard let cursor, cursor > 0 else { return false }
        self.cursor = cursor - 1
        return true
    }

    @discardableResult
    public mutating func goto(_ index: Int) -> Bool {
        guard steps.indices.contains(index) else { return false }
        cursor = index
        return true
    }

    /// Pauses at the last step heard in full. `lastFullyPlayed` is `Heard.lastFullyPlayed`;
    /// `chunkSteps` maps each chunk to its step. A step counts as heard only when all its chunks
    /// played. Autoplay stops.
    public mutating func pause(atLastFullyPlayed lastFullyPlayed: Int?, chunkSteps: [Int]) {
        autoplay = false
        isPaused = true
        var heard = (chunkSteps.first ?? (cursor ?? -1) + 1) - 1
        if let lastFullyPlayed, lastFullyPlayed >= 0, !chunkSteps.isEmpty {
            let played = chunkSteps.prefix(lastFullyPlayed + 1)
            let unplayed = chunkSteps.dropFirst(lastFullyPlayed + 1)
            if let last = played.last {
                heard = unplayed.contains(last) ? last - 1 : last
            }
        }
        let step = steps.indices.contains(heard) ? heard : nil
        cursor = step
        pausedAt = step
    }

    /// The next `next()` narrates the step after the last one heard (step 0 when none was).
    public mutating func resume(autoplay: Bool) {
        isPaused = false
        pausedAt = nil
        hasEnded = false
        self.autoplay = autoplay
    }
}

extension Walk {
    /// Root part of a walk over a deep run's sketch map; Decide finds the walk by it.
    public static let deepSketchPart = "deep-sketch-walk"
    /// Canvas writes these words itself, so matching them is not reading the person's words.
    public static let deepSketchClickText = "Walk me through this map"
}

/// For every walk kind (whiteboard and island).
public enum WalkState: String, Sendable, Equatable {
    case playing
    /// Stopped before its last step was drawn.
    case paused
    /// Last step drawn (its last line may have been cut), or ended.
    case finished
}

/// A bare "next" means the person's last shown walk (else the top one); otherwise found by root.
public struct WalkStacks: Sendable, Equatable, Codable {

    public enum NextResult: Sendable, Equatable {
        case moved(Address)
        /// Popped at its last step; the walk under it is back in view at its own cursor.
        case finished(Walk, nowShowing: Address?)
        case noWalk
    }

    /// Keyed by `key(_:)` of the person, bottom to top.
    private var stacks: [String: [Walk]] = [:]
    private var shown: [String: Address] = [:]

    public init() {}

    /// Bottom to top.
    public func walks(for person: Patch.Actor) -> [Walk] {
        stacks[Self.key(person)] ?? []
    }

    public func top(for person: Patch.Actor) -> Walk? {
        walks(for: person).last
    }

    public func lastShown(for person: Patch.Actor) -> Walk? {
        walk(root: nil, for: person)
    }

    public func walk(root: Address?, for person: Patch.Actor) -> Walk? {
        index(root: root, for: person).map { walks(for: person)[$0] }
    }

    /// A walk with the same root is replaced.
    public mutating func push(_ walk: Walk, for person: Patch.Actor) {
        var stack = walks(for: person)
        stack.removeAll { $0.root == walk.root }
        stack.append(walk)
        stacks[Self.key(person)] = stack
        shown[Self.key(person)] = walk.root
    }

    /// Puts a walk directly under the top one without showing it, so a late walk does not
    /// become the latest while another plays.
    public mutating func tuck(_ walk: Walk, for person: Patch.Actor) {
        var stack = walks(for: person)
        stack.removeAll { $0.root == walk.root }
        stack.insert(walk, at: max(0, stack.count - 1))
        stacks[Self.key(person)] = stack
    }

    /// For steps that stream in; cursor and pause stay. Not shown again.
    public mutating func extendSteps(root: Address, steps: [Address], for person: Patch.Actor) {
        var stack = walks(for: person)
        guard let index = stack.firstIndex(where: { $0.root == root }), steps.count >= stack[index].steps.count
        else { return }
        stack[index].steps = steps
        stacks[Self.key(person)] = stack
    }

    @discardableResult
    public mutating func pop(for person: Patch.Actor) -> Walk? {
        var stack = walks(for: person)
        let top = stack.popLast()
        store(stack, for: person, removed: top?.root)
        return top
    }

    /// `root` nil means the last shown. At its last step the walk is finished and popped.
    @discardableResult
    public mutating func next(root: Address? = nil, for person: Patch.Actor) -> NextResult {
        guard let index = index(root: root, for: person) else { return .noWalk }
        var stack = walks(for: person)
        if stack[index].next(), let current = stack[index].current {
            stacks[Self.key(person)] = stack
            shown[Self.key(person)] = stack[index].root
            return .moved(current)
        }
        let finished = stack.remove(at: index)
        store(stack, for: person, removed: finished.root)
        return .finished(finished, nowShowing: stack.last?.current)
    }

    @discardableResult
    public mutating func back(root: Address? = nil, for person: Patch.Actor) -> Address? {
        update(root: root, for: person) { $0.back() }
    }

    @discardableResult
    public mutating func goto(_ index: Int, root: Address? = nil, for person: Patch.Actor) -> Address? {
        update(root: root, for: person) { $0.goto(index) }
    }

    public mutating func pause(atLastFullyPlayed lastFullyPlayed: Int?, chunkSteps: [Int],
                               root: Address? = nil, for person: Patch.Actor) {
        update(root: root, for: person) { $0.pause(atLastFullyPlayed: lastFullyPlayed, chunkSteps: chunkSteps) }
    }

    public mutating func resume(autoplay: Bool, root: Address? = nil, for person: Patch.Actor) {
        update(root: root, for: person) { $0.resume(autoplay: autoplay) }
    }

    /// The walk is not shown.
    public mutating func noteDrawn(_ index: Int?, root: Address, for person: Patch.Actor) {
        var stack = walks(for: person)
        guard let at = stack.lastIndex(where: { $0.root == root }) else { return }
        stack[at].noteDrawn(index)
        stacks[Self.key(person)] = stack
    }

    /// The walk stays in the stack, so its drawing keeps its steps.
    public mutating func end(root: Address, for person: Patch.Actor) {
        var stack = walks(for: person)
        guard let at = stack.lastIndex(where: { $0.root == root }) else { return }
        stack[at].end()
        stacks[Self.key(person)] = stack
    }

    static func key(_ person: Patch.Actor) -> String { person.traceName }

    private func index(root: Address?, for person: Patch.Actor) -> Int? {
        let stack = walks(for: person)
        if let root { return stack.lastIndex { $0.root == root } }
        if let shown = shown[Self.key(person)], let index = stack.lastIndex(where: { $0.root == shown }) {
            return index
        }
        return stack.isEmpty ? nil : stack.count - 1
    }

    private mutating func store(_ stack: [Walk], for person: Patch.Actor, removed: Address?) {
        let key = Self.key(person)
        stacks[key] = stack.isEmpty ? nil : stack
        if shown[key] == removed { shown[key] = stack.last?.root }
    }

    @discardableResult
    private mutating func update(root: Address?, for person: Patch.Actor,
                                 _ move: (inout Walk) -> Void) -> Address? {
        guard let index = index(root: root, for: person) else { return nil }
        var stack = walks(for: person)
        move(&stack[index])
        stacks[Self.key(person)] = stack
        shown[Self.key(person)] = stack[index].root
        return stack[index].current
    }
}

extension Decide.BoardState {
    // A flowchart walk is its boxes in arrow order, grouped to `Walk.maxSteps`.
    public func flowWalkGroups(_ surface: SurfaceID) -> [[Address]] {
        guard let boxes = flowWalks[surface], !boxes.isEmpty else { return [] }
        return Walk.grouped(boxes)
    }
}
