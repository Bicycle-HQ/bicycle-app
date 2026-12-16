import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

// A process answer as an ordered step script: each step edits the drawing in place by id and has one or two cued sentences.

/// The steps of one process drawing, checked and ready to play.
public struct WalkScript: Equatable, Sendable {
    /// One step as the model wrote it, before it is checked.
    public struct Draft: Equatable, Sendable {
        public var narration: String
        public var ops: [CollaborationOp]
        public var errors: [String]
        /// The pseudocode line the step runs, when the walk has code support. 1-based.
        public var line: Int?
        /// On a code walk, the record state reached after record step `state`; checked by R5.
        public var state: Int?

        public init(narration: String, ops: [CollaborationOp], errors: [String] = [], line: Int? = nil,
                    state: Int? = nil) {
            self.narration = narration
            self.ops = ops
            self.errors = errors
            self.line = line
            self.state = state
        }
    }

    public struct Step: Equatable, Sendable {
        public let key: String
        /// Its cue markers name only ids that exist once the step's ops are applied.
        public let narration: String
        /// Empty for a narration-only step, such as a closing line.
        public let ops: [CollaborationOp]
        /// The edits as the drawer's operations: the step's one batch.
        public let operations: [DrawOperation]
        /// The first element its narration points at, else the first one it changes.
        public let address: Address
        public var line: Int? = nil
        /// Walk tokens: the trace line for the tokens the step adds or
        /// moves, `nil` when it touches none.
        public var tokenNote: String? = nil
        /// One beat per cued clause. Empty when the step is one beat.
        public var beats: [Beat] = []
    }

    /// Applied when that clause's audio starts.
    public struct Beat: Equatable, Sendable {
        public let narration: String
        public let operations: [DrawOperation]
        public let ids: [String]
    }

    public struct BeatPlayback: Sendable {
        public let narration: String
        public let ids: [String]
        public let apply: @Sendable () async -> Bool
    }

    /// One step as the walk runtime plays it. The runtime's own
    /// `WalkStepPlayback` takes `address`, `narration` and `apply`.
    public struct Playback: Sendable {
        public let key: String
        public let address: Address
        public let narration: String
        public var line: Int? = nil
        public var beats: [BeatPlayback] = []
        /// `false` when the board drifted, so the runtime pauses the walk.
        public let apply: @Sendable () async -> Bool
    }

    public static let maxSteps = Walk.maxSteps

    public let drawingID: SurfaceID
    public let steps: [Step]
    /// What was dropped and why, for the trace.
    public let problems: [String]
    /// Restores the drawing to its state before step 1. Empty until `recordingStart(from:)`.
    public private(set) var reset: [DrawOperation]
    /// The request the walk was written for; `nil` names it by its drawing.
    public var label: String?
    public var way: Decide.ExplainWay?
    /// Said before step 1, while the start state is on screen.
    public var startLine: String?
    /// On a walk rewritten after an edit, what turns out differently. Said before the start line.
    public var changed: String?
    /// Stored so a later layer over the same drawing copies its facts instead of recomputing them.
    public var record: ExampleRecord?
    public var exampleNamespace: String? = nil
    /// Each drawing walks under its own root, so a new walk never replaces another drawing's steps. `nil` walks under the whiteboard.
    public var root: Address?
    /// A script from a turn that is not current on its board is dropped.
    public var operation: UUID?

    /// What the player says before step 1: what changed, then the start line.
    public var intro: String? {
        let parts = [changed, startLine].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    public init(drawingID: SurfaceID, steps: [Step], problems: [String] = [], reset: [DrawOperation] = []) {
        self.drawingID = drawingID
        self.steps = steps
        self.problems = problems
        self.reset = reset
    }

    /// A script of narration alone is not adopted as a walk.
    public var isPlayable: Bool { steps.contains { !$0.operations.isEmpty } }

    public var walk: Walk {
        Walk(root: root ?? Address(surface: drawingID), steps: steps.map(\.address), label: label, way: way)
    }

    // MARK: Reading the answer

    /// Reads `{"ops":[…],"steps":[{"say":"…","ops":[…]}]}`. A plain array is a drawing with no steps.
    public static func parseAnswer(_ answer: String)
        -> (ops: [CollaborationOp], errors: [String], steps: [Draft]?) {
        for value in candidates(in: answer) {
            guard let object = value as? [String: Any], object["ops"] != nil || object["steps"] != nil else { continue }
            var ops: [CollaborationOp] = []
            var errors: [String] = []
            if let array = object["ops"] as? [Any] {
                (ops, errors) = CollaborationOp.parse(elements: array)
            } else if object["ops"] != nil {
                errors.append("`ops` was not a JSON array of operations.")
            }
            let steps = (object["steps"] as? [Any] ?? []).compactMap { element -> Draft? in
                guard let fields = element as? [String: Any] else { return nil }
                let narration = (fields["say"] as? String) ?? (fields["narration"] as? String) ?? ""
                let parsed: (ops: [CollaborationOp], errors: [String]) = (fields["ops"] as? [Any]).map { CollaborationOp.parse(elements: $0) } ?? ([], [])
                let line = (fields["line"] as? NSNumber).map(\.intValue).flatMap { $0 > 0 ? $0 : nil }
                let state = (fields["state"] as? NSNumber).map(\.intValue).flatMap { $0 >= 0 ? $0 : nil }
                return Draft(narration: narration, ops: parsed.ops, errors: parsed.errors, line: line, state: state)
            }
            return (ops, errors, steps)
        }
        if let array = fenced(answer).lazy.compactMap({ decode($0) as? [Any] }).first {
            let plain = CollaborationOp.parse(elements: array)
            return (plain.ops, plain.errors, nil)
        }
        let plain = CollaborationOp.parse(answer)
        return (plain.ops, plain.errors, nil)
    }

    public static func extras(in answer: String) -> (startSay: String?, changed: String?) {
        for value in candidates(in: answer) {
            guard let object = value as? [String: Any], object["ops"] != nil || object["steps"] != nil else { continue }
            func text(_ key: String) -> String? {
                (object[key] as? String).map(tidied).flatMap { $0.isEmpty ? nil : $0 }
            }
            return (text("start_say"), text("changed"))
        }
        return (nil, nil)
    }

    /// A line said over `board`: cue markers kept only for its ids, and a
    /// bare marker followed by the element's label.
    public static func checkedNarration(_ text: String, on board: CollaborationBoard) -> String {
        namingBareCues(keepingCues(text, naming: board.ids), labels: board.nodes)
    }

    /// Each fenced block, then each `{` to the last `}`, so braces in prose before the object do not hide it.
    static func candidates(in answer: String) -> [Any] {
        var found = fenced(answer).compactMap { decode($0) }
        guard let end = answer.lastIndex(of: "}") else { return found }
        var index = answer.startIndex
        var tries = 0
        while tries < 20, let brace = answer[index...].firstIndex(of: "{"), brace < end {
            if let value = decode(answer[brace...end]) { found.append(value) }
            index = answer.index(after: brace)
            tries += 1
        }
        return found
    }

    static func fenced(_ answer: String) -> [Substring] {
        let parts = answer.components(separatedBy: "```")
        guard parts.count >= 3 else { return [] }
        return stride(from: 1, to: parts.count - 1, by: 2).map { index in
            let body = Substring(parts[index])
            if let newline = body.firstIndex(of: "\n"), !body[..<newline].contains(where: { "{[".contains($0) }) {
                return body[body.index(after: newline)...]
            }
            return body
        }
    }

    static func decode(_ text: Substring) -> Any? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8))
    }

    // MARK: Checking the steps

    /// Each step is checked on the board the steps before it leave. Edits that move what the person drew or name ids not yet there are dropped.
    public static func build(_ drafts: [Draft], drawingID: SurfaceID, after board: CollaborationBoard) -> WalkScript {
        var board = board
        var steps: [Step] = []
        var problems: [String] = []
        for (index, draft) in drafts.enumerated() {
            let number = index + 1
            problems += draft.errors.map { "Step \(number): \($0)" }
            let locked = draft.ops.compactMap { op -> String? in
                if case let .move(id, _) = op, CollaborationBoard.isPersonCreated(id) { return id }
                return nil
            }
            if !locked.isEmpty {
                problems.append("Step \(number): \(locked.joined(separator: ", ")) was drawn by the person "
                                + "and is not moved.")
            }
            let unlocked = draft.ops.filter { op in
                if case let .move(id, _) = op { return !locked.contains(id) }
                return true
            }
            let (kept, dropped) = CollaborationPlan.droppingUnknownIDs(unlocked, on: board)
            if !dropped.isEmpty {
                problems.append("Step \(number): dropped \(dropped.count) edit(s) naming ids not on the board.")
            }
            // A step whose operations could not be read is not a closing line.
            let narrationOnly = draft.ops.isEmpty && draft.errors.isEmpty && !tidied(draft.narration).isEmpty
            guard !kept.isEmpty || narrationOnly else {
                problems.append("Step \(number) changed nothing and was dropped.")
                continue
            }
            let simulation = CollaborationPlan.simulated(kept, on: board)
            guard simulation.validation.errors.isEmpty else {
                problems.append("Step \(number) was dropped: " + simulation.validation.errors.joined(separator: " "))
                continue
            }
            guard steps.count < maxSteps else {
                problems.append("Steps from \(number) on were dropped; a walk keeps at most \(maxSteps).")
                break
            }
            let operations = CollaborationPlan.drawOperations(kept, board: board, markingUnverified: false)
            let tokenNote = Self.tokenNote(kept, number: steps.count + 1, after: simulation.after)
            board = simulation.after
            let codeRows = Self.codeRowNumbers(board.nodes)
            let numbered = numberingCodeCues(keepingCues(draft.narration, naming: board.ids.subtracting(locked)),
                                             rows: codeRows)
            if numbered.fixed > 0 {
                Trace.line("walk narration line numbers fixed n=\(numbered.fixed) step=\(steps.count + 1)")
            }
            let narration = namingBareCues(numbered.text, labels: board.nodes.filter { codeRows[$0.id] == nil })
            let part = cuedIDs(narration).first ?? kept.lazy.compactMap(\.subject).first
            var built = Step(key: "s\(steps.count + 1)", narration: narration, ops: kept, operations: operations,
                             address: Address(surface: drawingID, part: part), line: draft.line,
                             tokenNote: tokenNote)
            built.beats = beats(narration, operations: operations)
            steps.append(built)
        }
        return WalkScript(drawingID: drawingID, steps: steps, problems: problems)
    }

    /// Walk tokens: "walk token add/move" for a step's tokens, `nil` when
    /// it touches none. `after` is the board once the step applied.
    static func tokenNote(_ ops: [CollaborationOp], number: Int, after: CollaborationBoard) -> String? {
        let tokens = Set(after.nodes.filter { $0.kind == .token }.map(\.id))
        let parts = ops.compactMap { op -> String? in
            switch op {
            case let .addToken(id, node, box, _): return "add \(id) for=\(node) into=\(box)"
            case let .move(id, .into(box)) where tokens.contains(id): return "move \(id) into=\(box)"
            case let .move(id, .before(member)): return "move \(id) before=\(member)"
            case let .delete(id) where id.hasPrefix("t_"): return "delete \(id)"
            default: return nil
            }
        }
        return parts.isEmpty ? nil : "walk token add/move step=\(number) " + parts.joined(separator: "; ")
    }

    /// The reset batch restores what the steps move, restyle and relabel, and deletes what they create. A deleted node is not brought back.
    public func recordingStart(from document: CanvasDocument) -> WalkScript {
        var moved: [String] = [], restyled: [String] = [], relabeled: [String] = [], created: [String] = []
        var reordered: [String] = [], faded: [String] = []
        var tableResets: [String: DrawOperation] = [:]
        func note(_ id: String, in list: inout [String]) { if !list.contains(id) { list.append(id) } }
        for op in steps.flatMap(\.ops) {
            switch op {
            case let .move(id, target):
                note(id, in: &moved)
                if case .before = target { note(id, in: &reordered) }
            case let .restyle(id, _): note(id, in: &restyled)
            case let .fade(id, _): note(id, in: &faded)
            case let .update(id, _): note(id, in: &relabeled)
            case let .createNode(id, _, _, _, _): if document[id] == nil { note(id, in: &created) }
            case let .addToken(id, _, _, _): if document[id] == nil { note(id, in: &created) }
            case let .connect(from, to, _):
                let edge = DrawPlanner.edgeID(from: from, to: to)
                if document[edge] == nil { note(edge, in: &created) }
            case .annotate, .delete: continue
            case let .table(id, title, table, nextTo):
                for child in op.createdIDs where document[child] == nil { note(child, in: &created) }
                if document[id] != nil, tableResets[id] == nil {
                    var start = table
                    start.rows = (1..<table.rowLines.count).map { row in
                        table.columns.indices.map { column in document["\(id)_\(row + 1)_c\(column + 1)"]?.label ?? "" }
                    }
                    var reset = DrawOperation(op: DrawOperation.table, id: id,
                                              label: document[id + "_title"]?.label ?? title, nextTo: nextTo)
                    reset.table = start
                    tableResets[id] = reset
                }
            case .code, .geometry: for id in op.createdIDs where document[id] == nil { note(id, in: &created) }
            }
        }
        let holds = WhiteboardWalk(objects: Array(document.objects.values)).holds
        var outside: [DrawOperation] = []
        var inside: [(box: String, slot: Int, op: DrawOperation)] = []
        for id in moved {
            guard let object = document[id] else { continue }
            var op = DrawOperation(op: DrawOperation.move, id: id)
            if let box = object.parentID, let slot = holds[box]?.firstIndex(of: id) {
                op.into = box
                inside.append((box, slot, op))
            } else {
                op.x = object.frame.minX
                op.y = object.frame.minY
                outside.append(op)
            }
        }
        let restyles = restyled.compactMap { id -> DrawOperation? in
            guard let object = document[id] else { return nil }
            return DrawOperation(op: DrawOperation.restyle, id: id,
                                 style: (WalkStyle(style: object.style) ?? .normal).rawValue)
        }
        let labels = relabeled.compactMap { id -> DrawOperation? in
            guard let object = document[id] else { return nil }
            return DrawOperation(op: DrawOperation.update, id: id, label: object.label ?? "")
        }
        let fades = faded.compactMap { id -> DrawOperation? in
            guard let object = document[id] else { return nil }
            var op = DrawOperation(op: DrawOperation.fade, id: id)
            op.opacity = Double(object.style.opacity ?? 100) / 100
            return op
        }
        // Edges first, so a node delete that takes an edge along does not leave a delete naming a missing id.
        let deletes = (created.filter { $0.hasPrefix("edge:") } + created.filter { !$0.hasPrefix("edge:") })
            .map { DrawOperation(op: DrawOperation.delete, id: $0) }
        // A reordered row gets its start order back, built from the right end.
        let rows = Set(reordered.compactMap { document[$0]?.parentID }).sorted()
        let order = rows.flatMap { box -> [DrawOperation] in
            let members = holds[box] ?? []
            guard members.count >= 2 else { return [] }
            return (0..<(members.count - 1)).reversed().map { index in
                var op = DrawOperation(op: DrawOperation.move, id: members[index])
                op.before = members[index + 1]
                return op
            }
        }
        var copy = self
        copy.reset = tableResets.keys.sorted().compactMap { tableResets[$0] } + outside + inside.sorted { ($0.box, $0.slot) < ($1.box, $1.slot) }.map(\.op) + order
            + restyles + fades + labels + deletes
        return copy
    }

    /// Over a drawing already walked the board is in its end state, so the reset is rebuilt from the example record's start state.
    public func resettingTo(start holds: [String: [String]], in document: CanvasDocument) -> WalkScript {
        let items = Set(holds.values.joined())
        guard !items.isEmpty else { return self }
        let kept = reset.filter { op in
            guard let id = op.id, items.contains(id) else { return true }
            return op.op != DrawOperation.move && op.op != DrawOperation.restyle
        }
        var moves: [DrawOperation] = []
        var order: [DrawOperation] = []
        var restyles: [DrawOperation] = []
        for box in holds.keys.sorted() where document[box] != nil {
            let members = (holds[box] ?? []).filter { document[$0] != nil }
            for id in members {
                var op = DrawOperation(op: DrawOperation.move, id: id)
                op.into = box
                moves.append(op)
                restyles.append(DrawOperation(op: DrawOperation.restyle, id: id, style: WalkStyle.normal.rawValue))
            }
            guard members.count >= 2 else { continue }
            order += (0..<(members.count - 1)).reversed().map { index in
                var op = DrawOperation(op: DrawOperation.move, id: members[index])
                op.before = members[index + 1]
                return op
            }
        }
        var copy = self
        // Deletes stay last, as `recordingStart` orders them.
        let deletes = kept.filter { $0.op == DrawOperation.delete }
        copy.reset = kept.filter { $0.op != DrawOperation.delete } + moves + order + restyles + deletes
        return copy
    }

    /// The last step also settles every place to the record's final state, so the outro starts on the result. Idempotent.
    public func settlingLastStep(to holds: [String: [String]]) -> WalkScript {
        guard let last = steps.last, !holds.isEmpty else { return self }
        var moves: [DrawOperation] = []
        var order: [DrawOperation] = []
        for box in holds.keys.sorted() {
            let members = holds[box] ?? []
            for id in members {
                var op = DrawOperation(op: DrawOperation.move, id: id)
                op.into = box
                moves.append(op)
            }
            guard members.count >= 2 else { continue }
            order += (0..<(members.count - 1)).reversed().map { index in
                var op = DrawOperation(op: DrawOperation.move, id: members[index])
                op.before = members[index + 1]
                return op
            }
        }
        return adding(moves + order, toStep: last.key)
    }

    /// Appends to step `key`'s batch, after its own edits. An unknown key leaves the script unchanged.
    public func adding(_ operations: [DrawOperation], toStep key: String) -> WalkScript {
        guard !operations.isEmpty, let index = steps.firstIndex(where: { $0.key == key }) else { return self }
        var steps = steps
        let step = steps[index]
        var beats = step.beats
        if let first = beats.first {
            beats[0] = Beat(narration: first.narration, operations: first.operations + operations, ids: first.ids)
        }
        steps[index] = Step(key: step.key, narration: step.narration, ops: step.ops,
                            operations: step.operations + operations, address: step.address, line: step.line,
                            tokenNote: step.tokenNote, beats: beats)
        var copy = WalkScript(drawingID: drawingID, steps: steps, problems: problems, reset: reset)
        copy.label = label
        copy.way = way
        copy.startLine = startLine
        copy.changed = changed
        copy.record = record
        copy.exampleNamespace = exampleNamespace
        copy.root = root
        copy.operation = operation
        return copy
    }

    // MARK: Playing

    /// The writes one step makes to `document`: the batch path every
    /// drawing takes. Pure, for a player that applies step N as one patch.
    public static func plan(_ step: Step, in document: CanvasDocument, layout: any LayoutEngine) -> DrawPlan {
        DrawPlanner.plan(step.operations, in: document, layout: layout)
    }

    /// Each playback drops operations naming ids not in `live` before applying.
    public func playbacks(using drawer: any CanvasDrawing,
                          live: @escaping @Sendable () async -> CanvasDocument?) -> [Playback] {
        steps.map { step in
            let operations = step.operations
            let tokenNote = step.tokenNote
            let beats = step.beats.enumerated().map { index, beat in
                let operations = beat.operations
                return BeatPlayback(narration: beat.narration, ids: beat.ids, apply: {
                    if index == 0, let tokenNote { Trace.line(tokenNote) }
                    return await Self.apply(operations, using: drawer, live: live)
                })
            }
            return Playback(key: step.key, address: step.address, narration: step.narration, line: step.line,
                            beats: beats,
                            apply: {
                                if let tokenNote { Trace.line(tokenNote) }
                                return await Self.apply(operations, using: drawer, live: live)
                            })
        }
    }

    /// The reset as a playback keyed "s0", with no narration: applied before
    /// step 1 on a replay or a start over.
    public func resetPlayback(using drawer: any CanvasDrawing,
                              live: @escaping @Sendable () async -> CanvasDocument?) -> Playback {
        let operations = reset
        return Playback(key: "s0", address: Address(surface: drawingID), narration: "",
                        apply: { await Self.apply(operations, using: drawer, live: live) })
    }

    /// `true` when applied as planned. A delete of an id already gone counts as done.
    static func apply(_ operations: [DrawOperation], using drawer: any CanvasDrawing,
                      live: @Sendable () async -> CanvasDocument?) async -> Bool {
        guard !operations.isEmpty else { return true }
        guard let document = await live() else { return false }
        let (kept, drifted) = present(operations, in: document)
        guard !kept.isEmpty else { return !drifted }
        let plan = DrawPlanner.plan(kept, in: document, layout: LayeredLayout())
        let outcome = await drawer.draw(kept)
        return !drifted && plan.skipped.isEmpty && (outcome.wrote || plan.writes.isEmpty)
    }

    /// The operations whose ids are all in `document` or created earlier in the batch, and whether anything
    /// other than a delete of a missing id was dropped.
    static func present(_ operations: [DrawOperation], in document: CanvasDocument)
        -> (kept: [DrawOperation], drifted: Bool) {
        var known = Set(document.objects.keys)
        var kept: [DrawOperation] = []
        var drifted = false
        for operation in operations {
            if operation.op == DrawOperation.delete {
                if let id = operation.id, known.contains(id) { kept.append(operation); known.remove(id) }
                continue
            }
            var named = [operation.parent, operation.from, operation.to, operation.into, operation.nextTo,
                         operation.below, operation.before].compactMap { $0 }
            let creates = [DrawOperation.createNode, DrawOperation.table, DrawOperation.geometry, DrawOperation.code]
            if !creates.contains(operation.op), let id = operation.id { named.append(id) }
            guard named.allSatisfy(known.contains) else { drifted = true; continue }
            kept.append(operation)
            if creates.contains(operation.op), let id = operation.id { known.insert(id) }
            if operation.op == DrawOperation.table, let id = operation.id, let table = operation.table {
                known.formUnion(table.objectIDs(id))
            }
            if operation.op == DrawOperation.connect, let from = operation.from, let to = operation.to {
                known.insert(DrawPlanner.edgeID(from: from, to: to))
            }
        }
        return (kept, drifted)
    }

    // MARK: Beats

    /// The token an id stands for counts as its item: `t_a` and `d1_t_a`
    /// are `a` (`d1_a`).
    static func itemKey(_ id: String) -> String {
        if id.hasPrefix("t_") { return String(id.dropFirst(2)) }
        if let range = id.range(of: "_t_", options: .backwards) { return id.replacingCharacters(in: range, with: "_") }
        return id
    }

    /// Cuts the narration at each cue on a moved or restyled element, back to the clause break. Empty when beat order would change the step's move order.
    static func beats(_ narration: String, operations: [DrawOperation]) -> [Beat] {
        let changing: Set<String> = [DrawOperation.move, DrawOperation.restyle, DrawOperation.update]
        let subjects = operations.filter { [DrawOperation.move, DrawOperation.restyle].contains($0.op) }
            .compactMap(\.id)
        let subjectKeys = Set(subjects.map(itemKey))
        var parser = CueParser()
        let pieces = parser.feed(narration) + parser.finish()
        var keys: [String] = []
        for piece in pieces {
            if case let .marker(.show(key, _)) = piece, subjectKeys.contains(itemKey(key)),
               !keys.map(itemKey).contains(itemKey(key)) {
                keys.append(key)
            }
        }
        guard keys.count >= 2 else { return [] }
        var texts: [String] = [""]
        var seen = 0
        for piece in pieces {
            switch piece {
            case let .text(value):
                texts[texts.count - 1] += value
            case let .marker(.show(key, _)):
                if keys.contains(key), seen < keys.count, keys[seen] == key {
                    seen += 1
                    if seen >= 2 {
                        let current = texts[texts.count - 1]
                        // Never cut inside a marker already written: "⟨hl:d1273_B⟩" has a colon.
                        if let cut = Self.lastClauseBreak(in: current) {
                            let after = current.index(after: cut)
                            texts[texts.count - 1] = String(current[..<after])
                            texts.append(String(current[after...]))
                        } else {
                            texts.append("")
                        }
                    }
                }
                texts[texts.count - 1] += CueMarkers.canonical(.show(key: key))
            case .marker, .malformed:
                break
            }
        }
        guard texts.count == keys.count else { return [] }
        var batches = Array(repeating: [DrawOperation](), count: keys.count)
        var order: [Int] = []
        for operation in operations {
            var beat = 0
            if changing.contains(operation.op), let id = operation.id,
               let index = keys.firstIndex(where: { itemKey($0) == itemKey(id) }) {
                beat = index
            }
            if operation.op == DrawOperation.move { order.append(beat) }
            batches[beat].append(operation)
        }
        guard order == order.sorted() else {
            Trace.line("walk beats kept whole: the narration names the moves in another order than they apply")
            return []
        }
        return keys.indices.map { index in
            let ids = batches[index].filter { [DrawOperation.move, DrawOperation.restyle].contains($0.op) }
                .compactMap(\.id)
            var unique = Set<String>()
            return Beat(narration: tidied(texts[index]), operations: batches[index],
                        ids: ids.filter { unique.insert($0).inserted })
        }
    }

    /// The last clause break (`,` `;` `:` `.` `—`) in `text` that is outside
    /// every cue marker span (`⟨…⟩`, `〈…〉`, `<hl:…>`).
    static func lastClauseBreak(in text: String) -> String.Index? {
        let breaks: Set<Character> = [",", ";", ":", ".", "—"]
        var depth = 0
        var found: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character == "⟨" || character == "〈" || (character == "<" && text[index...].hasPrefix("<hl:")) {
                depth += 1
            } else if depth > 0, character == "⟩" || character == "〉" || character == ">" {
                depth -= 1
            } else if depth == 0, breaks.contains(character) {
                found = index
            }
            index = text.index(after: index)
        }
        return found
    }

    // MARK: Narration

    /// `text` with every `⟨hl:KEY⟩` whose key is not in `ids` removed, other markers removed too, and the
    /// spacing a removed cue leaves tidied.
    static func keepingCues(_ text: String, naming ids: Set<String>) -> String {
        var parser = CueParser()
        let kept = (parser.feed(text) + parser.finish()).map { piece -> String in
            switch piece {
            case let .text(value): value
            case let .marker(.show(key, _)) where ids.contains(key): CueMarkers.canonical(.show(key: key))
            case .marker, .malformed: ""
            }
        }.joined()
        return tidied(kept)
    }

    /// Each code row on the board by id, with its 1-based line number (`<block>_<n>` under a code block).
    static func codeRowNumbers(_ nodes: [DiagramNode]) -> [String: Int] {
        let blocks = Set(nodes.filter { $0.source == "code" && $0.parent == nil }.map(\.id))
        var rows: [String: Int] = [:]
        for node in nodes where node.source == "code" {
            guard let parent = node.parent, blocks.contains(parent), node.id.hasPrefix(parent + "_"),
                  let number = Int(node.id.dropFirst(parent.count + 1)) else { continue }
            rows[node.id] = number
        }
        return rows
    }

    /// A cue on a code row is said as "line N"; a "Line" right before the cue is dropped.
    static func numberingCodeCues(_ text: String, rows: [String: Int]) -> (text: String, fixed: Int) {
        guard !rows.isEmpty else { return (text, 0) }
        var parser = CueParser()
        let pieces = parser.feed(text) + parser.finish()
        var out = ""
        var fixed = 0
        for (index, piece) in pieces.enumerated() {
            switch piece {
            case let .text(value):
                out += value
            case let .marker(.show(key, _)):
                guard let number = rows[key] else {
                    out += CueMarkers.canonical(.show(key: key))
                    continue
                }
                if let range = out.range(of: #"\b[Ll]ine\s*$"#, options: .regularExpression) {
                    out.removeSubrange(range)
                    if !out.isEmpty, !(out.last?.isWhitespace ?? true) { out += " " }
                }
                out += CueMarkers.canonical(.show(key: key))
                var following = ""
                if index + 1 < pieces.count, case let .text(next) = pieces[index + 1] { following = next }
                let said = following.drop { $0.isWhitespace }.lowercased()
                if !said.hasPrefix("line \(number)") {
                    out += " line \(number)"
                    if let first = following.first, !first.isWhitespace, first.isLetter || first.isNumber { out += " " }
                    fixed += 1
                }
            case .marker, .malformed:
                break
            }
        }
        return (tidied(out), fixed)
    }

    /// Words after which a marker still names nothing.
    static let connectives: Set<String> = ["and", "to", "at", "or", "then", "but"]

    /// Markers are stripped before speaking, so a marker followed by no words gets its node's label written after it.
    static func namingBareCues(_ text: String, labels nodes: [DiagramNode]) -> String {
        let labels = Dictionary(nodes.map { ($0.id, $0.label.trimmingCharacters(in: .whitespacesAndNewlines)) },
                                uniquingKeysWith: { first, _ in first })
        var parser = CueParser()
        let pieces = parser.feed(text) + parser.finish()
        var out = ""
        for (index, piece) in pieces.enumerated() {
            switch piece {
            case let .text(value):
                out += value
            case let .marker(.show(key, _)):
                out += CueMarkers.canonical(.show(key: key))
                guard let label = labels[key], !label.isEmpty else { continue }
                var following = ""
                if index + 1 < pieces.count, case let .text(next) = pieces[index + 1] { following = next }
                let rest = following.drop { $0.isWhitespace }
                let firstWord = rest.prefix { $0.isLetter || $0.isNumber }.lowercased()
                let bare = rest.isEmpty || firstWord.isEmpty || connectives.contains(firstWord)
                guard bare else { continue }
                out += " " + label
                // "⟨hl:x⟩and" (the parser can eat the space) needs one back.
                if let first = following.first, !first.isWhitespace, first.isLetter || first.isNumber { out += " " }
            case .marker, .malformed:
                break
            }
        }
        return tidied(out)
    }

    static func tidied(_ text: String) -> String {
        text.replacingOccurrences(of: #"[ \t]+([,.;:!?])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cuedIDs(_ text: String) -> [String] {
        var parser = CueParser()
        return (parser.feed(text) + parser.finish()).compactMap { piece in
            if case let .marker(.show(key, _)) = piece { return key }
            return nil
        }
    }
}

extension CollaborationOp {
    var subject: String? {
        switch self {
        case let .createNode(id, _, _, _, _), let .annotate(id, _), let .update(id, _), let .move(id, _),
             let .restyle(id, _), let .fade(id, _), let .delete(id), let .addToken(id, _, _, _), let .code(id, _, _, _),
             let .table(id, _, _, _),
             let .geometry(id, _, _):
            id
        case let .connect(_, to, _):
            to
        }
    }
}

/// So a replay or start over reuses the script with no model call.
public final class WalkScriptStore: @unchecked Sendable {
    private let lock = Lock()
    private var scripts: [String: WalkScript] = [:]
    private var order: [String] = []

    public init() {}

    public func script(for key: String) -> WalkScript? {
        lock.withLock { scripts[key] }
    }

    public func remember(_ script: WalkScript, for key: String) {
        lock.withLock {
            scripts[key] = script
            order.removeAll { $0 == key }
            order.append(key)
        }
    }

    /// Keys are "<board>#<drawing>".
    public func record(board: String) -> ExampleRecord? {
        lock.withLock {
            order.reversed().first { $0.hasPrefix(board + "#") }.flatMap { scripts[$0]?.record }
        }
    }

    /// Clear Board: forgets the board's scripts. Returns how many went.
    @discardableResult
    public func forget(board: String) -> Int {
        lock.withLock {
            let keys = scripts.keys.filter { $0.hasPrefix(board + "#") }
            for key in keys { scripts[key] = nil }
            order.removeAll { $0.hasPrefix(board + "#") }
            return keys.count
        }
    }
}
