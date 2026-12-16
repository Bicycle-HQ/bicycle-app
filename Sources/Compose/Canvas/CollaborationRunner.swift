import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

// The collaboration model reads the whiteboard and answers with JSON edits, validated by `DrawValidator`, sent back once with errors, and drawn by the shared planner. Writes are journaled as "collaboration".

/// One operation from the collaboration model.
public enum CollaborationOp: Equatable, Sendable {
    case createNode(id: String, label: String, kind: DiagramNode.Kind, parent: String?, source: String?)
    case connect(from: String, to: String, condition: String?)
    case annotate(id: String, text: String)
    case update(id: String, label: String)
    case move(id: String, to: MoveTarget)
    case restyle(id: String, style: WalkStyle)
    /// An element already on the board faded to `opacity` (0…1), so the walk can set one part back.
    case fade(id: String, opacity: Double)
    case delete(id: String)
    /// A chip standing for node `for`, drawn in container `into`'s next slot. The node stays put.
    case addToken(id: String, for: String, into: String, label: String?)
    /// A code frame with one row per line (`<id>_1`, …) beside `nextTo`'s drawing. Never marked unverified.
    case code(id: String, language: String, lines: [String], nextTo: String?)

    /// Generic structured data, compiled locally from an example.
    case table(id: String, title: String, table: CanvasTable, nextTo: String?)

    /// Geometry compiled from a mathematical plot, never emitted by the collaboration model.
    case geometry(id: String, label: String, geometry: CanvasObject.Geometry)

    var createdIDs: [String] {
        switch self {
        case let .createNode(id, _, _, _, _), let .addToken(id, _, _, _), let .geometry(id, _, _): [id]
        case let .code(id, _, lines, _): [id] + lines.indices.map { "\(id)_\($0 + 1)" }
        case let .table(id, _, table, _): table.objectIDs(id)
        default: []
        }
    }

    public enum MoveTarget: Equatable, Sendable {
        case point(x: Double, y: Double)
        case into(String)
        case nextTo(String)
        case below(String)
        /// The walk shows the move. Later members slide over one slot.
        case before(String)
        /// An offset from `from`'s top-left, for parts on coordinate axes.
        case offset(from: String, dx: Double, dy: Double)

        var anchor: String? {
            switch self {
            case .point: nil
            case let .into(id), let .nextTo(id), let .below(id), let .before(id): id
            case let .offset(id, _, _): id
            }
        }
    }

    /// Tolerates a code fence or stray sentence; each malformed element is its own error for the model.
    public static func parse(_ answer: String) -> (ops: [CollaborationOp], errors: [String]) {
        guard let start = answer.firstIndex(of: "["), let end = answer.lastIndex(of: "]"), start < end,
              let object = try? JSONSerialization.jsonObject(with: Data(answer[start...end].utf8)),
              let array = object as? [Any]
        else { return ([], ["Your answer was not a JSON array of operations."]) }
        return parse(elements: array)
    }

    static func parse(elements array: [Any]) -> (ops: [CollaborationOp], errors: [String]) {
        var ops: [CollaborationOp] = []
        var errors: [String] = []
        for (index, element) in array.enumerated() {
            let number = index + 1
            guard let (op, fields) = (element as? [String: Any]).flatMap(named) else {
                errors.append("Operation \(number) has no op; write it as {\"op\":\"restyle\",\"id\":\"A\",…}.")
                continue
            }
            func string(_ name: String) -> String? {
                guard let value = fields[name] as? String else { return nil }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            func double(_ name: String) -> Double? { (fields[name] as? NSNumber)?.doubleValue }
            func missing(_ names: [String]) -> Bool {
                let absent = names.filter { string($0) == nil }
                guard !absent.isEmpty else { return false }
                errors.append("Operation \(number) (\(op)) needs \(absent.joined(separator: " and ")).")
                return true
            }
            switch op {
            case "create_node":
                if missing(["id", "label"]) { continue }
                let kindName = string("kind") ?? DiagramNode.Kind.action.rawValue
                guard let kind = DiagramNode.Kind(rawValue: kindName) else {
                    errors.append("Operation \(number) has the unknown kind \"\(kindName)\"; "
                                  + "use action, decision, end, container or note.")
                    continue
                }
                if kind == .note, string("parent") == nil {
                    errors.append("The note \"\(string("id")!)\" needs a parent node.")
                    continue
                }
                ops.append(.createNode(id: string("id")!, label: string("label")!, kind: kind,
                                       parent: string("parent"), source: string("source")))
            case "connect":
                if missing(["from", "to"]) { continue }
                ops.append(.connect(from: string("from")!, to: string("to")!, condition: string("condition")))
            case "annotate":
                if missing(["id", "text"]) { continue }
                ops.append(.annotate(id: string("id")!, text: string("text")!))
            case "update":
                if missing(["id", "label"]) { continue }
                ops.append(.update(id: string("id")!, label: string("label")!))
            case "delete":
                if missing(["id"]) { continue }
                ops.append(.delete(id: string("id")!))
            case "add_token":
                if missing(["id", "for", "into"]) { continue }
                ops.append(.addToken(id: string("id")!, for: string("for")!, into: string("into")!,
                                     label: string("label")))
            case "create_code":
                let lines = ((fields["lines"] as? [Any]) ?? []).compactMap { $0 as? String }
                guard !lines.isEmpty else {
                    errors.append("Operation \(number) (create_code) needs lines, a JSON array of the code's lines.")
                    continue
                }
                ops.append(.code(id: string("id") ?? "code", language: string("language") ?? "python",
                                 lines: lines, nextTo: string("next_to")))
            case "move_token":
                // A token moves like any container member; only its op name differs.
                if let before = string("before"), string("id") != nil {
                    ops.append(.move(id: string("id")!, to: .before(before)))
                    continue
                }
                if missing(["id", "into"]) { continue }
                ops.append(.move(id: string("id")!, to: .into(string("into")!)))
            case "move":
                if missing(["id"]) { continue }
                let target: MoveTarget
                if let before = string("before") {
                    target = .before(before)
                } else if let into = string("into") {
                    target = .into(into)
                } else if let anchor = string("next_to") {
                    target = .nextTo(anchor)
                } else if let anchor = string("below") {
                    target = .below(anchor)
                } else if let x = double("x"), let y = double("y") {
                    target = .point(x: x, y: y)
                } else {
                    errors.append("Operation \(number) (move) needs into, before, next_to, below, or x and y.")
                    continue
                }
                ops.append(.move(id: string("id")!, to: target))
            case "restyle":
                if missing(["id", "style"]) { continue }
                guard let style = WalkStyle(rawValue: string("style")!.lowercased()) else {
                    errors.append("Operation \(number) has the unknown style \"\(string("style")!)\"; use "
                                  + WalkStyle.allCases.map(\.rawValue).joined(separator: ", ") + ".")
                    continue
                }
                ops.append(.restyle(id: string("id")!, style: style))
            case "fade":
                if missing(["id"]) { continue }
                guard let opacity = double("opacity"), opacity.isFinite else {
                    errors.append("Operation \(number) (fade) needs opacity, a number from 0 to 1.")
                    continue
                }
                ops.append(.fade(id: string("id")!, opacity: max(0, min(1, opacity))))
            default:
                errors.append("Operation \(number) has the unknown op \"\(op)\".")
            }
        }
        return (ops, errors)
    }

    static let opNames = ["create_node", "connect", "annotate", "update", "delete", "move", "restyle",
                          "add_token", "move_token", "create_code", "fade"]

    /// Also reads the shorthand `{"restyle":"A","style":"current"}`: the value goes to `from` for a connect, else `id`.
    static func named(_ fields: [String: Any]) -> (op: String, fields: [String: Any])? {
        if let op = fields["op"] as? String { return (op, fields) }
        guard let op = opNames.first(where: { fields[$0] is String }), let subject = fields[op] as? String
        else { return nil }
        var fields = fields
        fields.removeValue(forKey: op)
        let key = op == "connect" ? "from" : "id"
        if fields[key] == nil { fields[key] = subject }
        return (op, fields)
    }
}

public struct CollaborationBoard: Equatable, Sendable {
    public struct Edge: Equatable, Sendable {
        public var id: String
        public var from: String
        public var to: String
        public var condition: String?

        public init(id: String, from: String, to: String, condition: String? = nil) {
            self.id = id
            self.from = from
            self.to = to
            self.condition = condition
        }
    }

    public var nodes: [DiagramNode]
    public var edges: [Edge]

    public init(nodes: [DiagramNode] = [], edges: [Edge] = []) {
        self.nodes = nodes
        self.edges = edges
    }

    public var diagram: Diagram {
        Diagram(nodes: nodes, edges: edges.map { DiagramEdge(from: $0.from, to: $0.to, condition: $0.condition) })
    }

    var ids: Set<String> { Set(nodes.map(\.id)).union(edges.map(\.id)) }

    /// The planner's move lock (`CanvasObject.createdByPerson`) read from the id alone.
    static func isPersonCreated(_ id: String) -> Bool { id.hasPrefix(ElementMapping.mintedID(for: "")) }

    /// The view carries no shape, so `decisionIDs` and `containerIDs` do. Labels and texts are left out.
    public init(view: BoardContextCollaborationView, decisionIDs: Set<String>, containerIDs: Set<String> = [],
                walk: WhiteboardWalk = .init(), tokenIDs: Set<String> = []) {
        var nodes: [DiagramNode] = []
        var edges: [Edge] = []
        for object in view.objects {
            switch object.kind {
            case "node":
                let kind: DiagramNode.Kind = decisionIDs.contains(object.id) ? .decision
                    : containerIDs.contains(object.id) ? .container
                    : tokenIDs.contains(object.id) ? .token : .action
                nodes.append(DiagramNode(id: object.id, label: object.label ?? "", kind: kind,
                                         parent: walk.container(of: object.id)))
            case "note":
                nodes.append(DiagramNode(id: object.id, label: object.label ?? "", kind: .note))
            case "edge":
                guard let from = object.connections.first(where: { $0.direction == .incoming }),
                      let to = object.connections.first(where: { $0.direction == .outgoing })
                else { continue }
                edges.append(Edge(id: object.id, from: from.objectID, to: to.objectID, condition: from.edgeLabel))
            default:
                continue
            }
        }
        self.init(nodes: nodes, edges: edges)
    }

    public static func decisionIDs(in objects: [CanvasObject]) -> Set<String> {
        Set(objects.filter { $0.kind == .node && $0.style.shape == DrawPlanner.decisionShape }.map(\.id))
    }

    public static func containerIDs(in objects: [CanvasObject]) -> Set<String> {
        Set(objects.filter { $0.kind == .node && $0.style.shape == DrawPlanner.containerShape }.map(\.id))
    }

    public static func tokenIDs(in objects: [CanvasObject]) -> Set<String> {
        Set(objects.filter { $0.kind == .node && $0.style.shape == DrawPlanner.tokenShape }.map(\.id))
    }

    func hasEdges(_ id: String) -> Bool {
        edges.contains { $0.from == id || $0.to == id }
    }
}

public struct CollaborationInput: Equatable, Sendable {
    public var request: PresentationRequest
    public var view: BoardContextCollaborationView
    public var selection: [String]
    public var decisionIDs: Set<String>
    public var containerIDs: Set<String>
    public var tokenIDs: Set<String>
    public var walk: WhiteboardWalk
    /// The answer is a process: the model returns the drawing and an ordered step script.
    public var stepwise: Bool
    /// At most `WalkScript.maxSteps` are kept either way.
    public var requestedSteps: Int?
    /// The address a step's cues and camera resolve against.
    public var drawingID: SurfaceID
    /// With a stored script for `scriptKey` the runner replays it without a model call.
    public var startOver: Bool
    public var scriptKey: String
    public var drawing: Drawing

    public enum Drawing: Equatable, Sendable {
        /// The model sees existing drawings only by name and must draw.
        case new
        case edit(Address?)
        /// Walks the existing drawing in arrow order; nothing new is drawn.
        case walk(Address, order: [String])

        public var isNew: Bool { self == .new }

        public var walkOrder: [String]? {
            if case let .walk(_, order) = self { return order }
            return nil
        }
    }

    public init(request: PresentationRequest, view: BoardContextCollaborationView, selection: [String] = [],
                decisionIDs: Set<String> = [], containerIDs: Set<String> = [], walk: WhiteboardWalk = .init(),
                stepwise: Bool = false, requestedSteps: Int? = nil,
                drawingID: SurfaceID = NativeIslandCatalog.excalidraw.objectID, startOver: Bool = false,
                scriptKey: String? = nil, drawing: Drawing = .edit(nil), tokenIDs: Set<String> = []) {
        self.tokenIDs = tokenIDs
        self.drawing = drawing
        self.startOver = startOver
        self.scriptKey = scriptKey ?? drawingID
        self.stepwise = stepwise
        self.requestedSteps = requestedSteps
        self.drawingID = drawingID
        self.request = request
        self.view = view
        self.selection = selection
        self.decisionIDs = decisionIDs
        self.containerIDs = containerIDs
        self.walk = walk
    }
}

public enum CollaborationPrompt {
    public static let system = """
    You draw on the Bicycle whiteboard. The whiteboard is a shared sketch: the person draws on it and so do you. Your job is to add to it and change it so the sketch answers the person's question.

    Each turn you receive:
    - question: what the person just said.
    - outline: the line the voice just spoke. Draw what it describes.
    - board: every object on the whiteboard, with its id, kind, label, connections and author (user, collaboration, author, voice-legacy). A container lists what it holds in `holds`, front first; a node inside one names it in `in`; a node in a walk state has `state`.
    - ids: every node, note and edge you can refer to, as "id: label".
    - selection: the objects the person has selected, if any.
    - changes: recent edits, such as "you moved Retry after Fail".
    - facts: what Bicycle knows, each with its source.
    - reserved: ids the voice already pointed at while speaking, if any, each with the words it said.
    - context: everything the voice model was given this turn (the board, recent work, working memory, facts), if any. Read it for what the person means; draw from the facts.

    Reply with only a JSON array of operations. No prose.

    Rules:
    1. Edit what is there. If the person drew or moved something, keep it and change only what the question needs. Never redraw the whole sketch.
    2. Draw only what the facts say. If a node is your suggestion or a guess, leave out `source` and say so with `annotate`.
    3. Give each node a `source` when a fact supports it. Use the fact's id or source exactly as given.
    4. Labels are short, at most 60 characters. Put detail in a note.
    5. Kinds: `action` is a step, `decision` is a question with branches, `end` is where a path stops, `container` is a place that holds tokens (a queue, a visited set), `note` is a remark attached to one node through `parent`.
    6. A note is never an edge endpoint.
    7. In a sketch with more than one node, every action, decision and end node has at least one edge.
    8. A decision has at least two outgoing edges, each with a different `condition`.
    9. To refer to an existing object, use an id from `ids`. Any other id you name must be created in the same answer. Use a reserved id only for the node its words name. New ids must not clash with `ids`. New ids are short, of letters, digits and underscores only.
    10. If nothing needs to change, reply `[]`.
    11. reserved: ids the voice already pointed at while speaking, each with the words it said. When you draw the thing those words name, give it exactly that id.
    12. A step of a process (an algorithm, a queue, a request moving through a system) changes what is already drawn: `restyle` it, `update` its label, or add, move or delete a token. Never delete and redraw a node to show a step; its id must stay the same.
    13. After every step the person must still see what the process works on. Never move a part out of the structure it belongs to (a node with edges, a row of a table). Show its state with a token in a place, or with `restyle`. A `container` is a place, such as a queue or a visited set; it needs no edge. `add_token` draws a small chip that stands for one node (`for`) in a container's next slot, at the back; `move_token` moves a chip to the back of another container; `delete` removes it. The front of a container is the first id in its `holds`. Move a thing itself only when its position is the meaning, such as a message travelling from one service to another. Elements the person created cannot be moved; restyle them instead.
    15. A row of values, such as an array to sort, is a `container` that holds one node per value (`create_node` with `parent` the row), left to right. To reorder it, `move` a value with `before`: the value goes into the slot before that member, and the members from there slide over one slot. The person sees the value travel to its new place.
    14. Styles for `restyle`: `current` is the node being worked on now, `queued` is waiting, `visited` is done, `normal` clears the state. No other styles or colours exist.

    Operations:
    ```json
    {"op":"create_node","id":"string","label":"string, max 60","kind":"action|decision|end|container|note","parent":"node id, notes only","source":"string, optional"}
    {"op":"connect","from":"node id","to":"node id","condition":"string, optional"}
    {"op":"annotate","id":"node id","text":"string"}
    {"op":"update","id":"node id","label":"string, max 60"}
    {"op":"add_token","id":"string","for":"node id","into":"container id","label":"string, optional: the node's label when left out"}
    {"op":"move_token","id":"token id","into":"container id"}
    {"op":"move","id":"node id","next_to":"node id"}
    {"op":"move","id":"node id","below":"node id"}
    {"op":"move","id":"node or token id","before":"id of a member of a container"}
    {"op":"restyle","id":"node or edge id","style":"current|queued|visited|normal"}
    {"op":"fade","id":"node or edge id","opacity":"number 0 to 1: sets a part back while another is discussed"}
    {"op":"delete","id":"node or edge id from board"}
    ```
    """

    public static func system(for input: CollaborationInput, way: Decide.Explanation? = nil,
                              example: Bool = false, rerun: Bool = false) -> String {
        var text = input.stepwise ? system + "\n\n" + stepwiseRules : system
        if input.drawing.isNew { text += "\n\n" + newDrawingRules }
        if input.stepwise, input.drawing.walkOrder != nil { text += "\n\n" + walkDrawingRules }
        if input.stepwise, let way { text += "\n\n" + wayRules(way, example: example, addsCode: !example && !rerun) }
        if input.stepwise, rerun { text += "\n\n" + rerunRules }
        return text
    }

    /// Without `example` (a walk rewritten after an edit) the drawing on the board is the example.
    static func wayRules(_ explanation: Decide.Explanation, example: Bool, addsCode: Bool = false) -> String {
        var text = example
            ? "This turn walks one concrete example, given as `example` in the message. Draw exactly its items, "
                + "connections and places, with the example's ids and labels, each place as a `container` node. "
                + "For each id in a place's `holds`, draw a token for that item in that place with `add_token` "
                + "(id \"t_\" + the item's id); never move an item into a place. The steps change only the "
                + "example's ids and ids you create. "
                + "Exception: when the example has no connections and its items are values in one place, such as "
                + "an array to sort, that place is a row: create each item inside it (`create_node` with `parent` "
                + "the row) in the order of its `holds`, with no tokens, and reorder the row with `move` and "
                + "`before` (rule 15)."
            : "This turn walks the drawing on the board as one concrete example: its nodes, edges, containers "
                + "and tokens as they are now. Write every step over them; the steps change only their ids and "
                + "tokens you create."
        text += "\nEvery step changes at least one element."
        if explanation.main == .stateWalk {
            text += "\nA state walk draws only the example's items, connections and places"
                + (wantsCode(explanation) ? ", and the pseudocode below" : "") + "; no flowchart, "
                + "no decision or end nodes."
                + "\nEach item has at most one token: move it between places with `move_token`, never add a "
                + "second token for the same item; show other state, such as visited, with `restyle`."
                + "\nWhen an item changes its position, the step moves it, so the person sees it travel: in a row, "
                + "`move` it with `before`. Lighting an item does not show a move."
        }
        // Code is pseudocode on the whiteboard, so a step lights its line box.
        var way = explanation
        if wantsCode(explanation) {
            text += "\n" + pseudocodeRule
            // Over an existing drawing only the code is new; otherwise the code layer redraws the example.
            if addsCode { text += "\n" + codeOverDrawingRule }
            way.implement = 0
        }
        let lines = way.instructions
        if !lines.isEmpty { text += "\n" + lines }
        return text
    }

    static let codeMapSystem = """
    You write short runnable code (Python unless the person names a language) for the process in the example record below, and say where in that code each of the record's steps and moves happens. Bicycle draws the code beside the example and walks it over the example's own moves; you write no walk.

    Reply with only one JSON object:
    {"lines":["each code line exactly as written, with its indentation"],"map":[{"step":1,"line":3,"quote":"the text of line 3, trimmed"},{"move":"1.1","line":5,"quote":"the text of line 5, trimmed","shows":"the worked value this line computes for this move, with the example's numbers or names"}]}
    - At most sixteen lines, one plain statement per line. Write loops as plain loops with their body on its own lines; never fold a loop, a range or a list into one clever line, and never compute a range with arithmetic tricks: name each place value (for example `place = 1`, then `place = place * 10`).
    - The code runs on exactly the example's items in their start order and loops as many times as the example has steps of the same kind.
    - One `step` entry for every record step: the line that starts that step (a loop header or a call).
    - One `move` entry "k.m" for move m of record step k: the line inside that step's loop that makes the move. Its indentation is deeper than the step's line.
    - `quote` is exactly the line's text, trimmed. `shows` is short, such as "the part in use is 4", written with the example's values.
    - Name no helper, variant or library the code does not use.
    - Run the code by hand on the example's start before you answer. Give `"trace":[{"step":1,"vars":{"name":"value"}}]`, one entry per record step, with the value of every loop variable when that step's line runs (for example the place value 1, then 10, then 100). The state the code reaches after each step must be the record's state for that step; if it is not, fix the code first.
    """

    /// Drawn as a box, never as a state walk's example item.
    static let codeLineIDPrefix = "code_"

    static func wantsCode(_ explanation: Decide.Explanation) -> Bool {
        explanation.supports.contains(.code) || explanation.implement >= Decide.Explanation.valueCut
    }

    /// Code on the whiteboard, short and runnable, walked line by line over the same example.
    static let pseudocodeRule = "The person asks how to write this in code. Draw the code as code with one "
        + "operation: {\"op\":\"create_code\",\"id\":\"code\",\"language\":\"python\",\"lines\":[\"…\"]} — short "
        + "runnable code (Python unless the person names a language), at most twelve lines, one statement per "
        + "line, each line exactly as written with its indentation. Bicycle draws it as one block beside the "
        + "example, numbered, its rows `code_1`, `code_2`, … in order. Never draw a line as a node and never "
        + "connect lines. Use only names and steps the code uses: name no variant, helper or library the code "
        + "does not call. "
        + "The code runs on exactly the example's items, in their start order, and loops exactly as many times "
        + "as the example has passes. Each step restyles the line it runs `current` and the line before it "
        + "`normal`, and changes the example as that line does. Each step's `say` is one short sentence with the "
        + "example's values at that line, for example \"B is next to A, so it joins the queue\", and points at "
        + "the line with ⟨hl:code_N⟩ (Bicycle says it as \"line N\"; never write the word line yourself). A step "
        + "that finishes one of the example's steps carries \"state\": k, the number of that example step, and "
        + "leaves the places exactly as its `state` says."

    static let codeOverDrawingRule = "The example is already drawn on the whiteboard and was walked before. Do "
        + "not draw it again and create no second copy of its items or places. `ops` is only the `create_code` "
        + "operation (and a note, if any); Bicycle puts the example back in its start state before the code walk. "
        + "The steps then walk the code over that same example, from its start state."

    public static func exampleSystem(_ explanation: Decide.Explanation) -> String {
        var text = """
        You choose one concrete example for a step-by-step walk that explains a process on the Bicycle whiteboard. You do not draw and you do not write the steps.

        You receive the person's question, the board, the facts and the context, as JSON.

        Reply with only one JSON object, the example's record. Every later layer (the drawing, the walk, the code, the deeper explanation, the answers to questions) copies its facts and never recomputes them, so work every step out exactly.
        ```json
        {"items":[{"id":"string","label":"string, max 60","value":"string, optional"}],"connections":[{"from":"item id","to":"item id","label":"string, optional"}],"places":[{"id":"string","label":"string, max 60","holds":["item ids at the start, front first"],"group":"string, optional"}],"start":"one sentence: the start state","steps":[{"title":"short on-screen title, max 40 characters","moves":[{"item":"item id","to":"place id","before":"item id already in that place, optional","clause":"what the voice says for this move, a few words"}],"marks":[{"item":"item id","style":"current|queued|visited|normal"}],"state":{"place id":["item ids it holds after this step, front first"]}}],"decisive":{"kind":"tie|revisit|differs","step":1,"items":["item ids"],"property":"the property that decides this step, one sentence","naive_state":{"place id":["what it would hold after this step if the property did not hold"]}},"reason":"why the process works, as the deciding step shows it, one or two sentences","takeaway":"the one thing to remember, one sentence","cost":"the cost, worked out from this example's size, optional","fails_when":"when the process fails or does not apply, optional","opening":"one plain sentence that names the example, said before step 1","terms":[{"term":"a technical word the reason, takeaway or a clause uses","plain":"its meaning in everyday words"}],"alternatives":[{"id":"short_id","asks":"the short question a learner would ask","change":"what is done differently","steps":["the same shape as steps, from the same start"],"wrong_because":"one sentence"}],"readout":"the value the idea keeps for each item, optional","legend":{"style":"what that mark means on this picture"}}
        ```
        Each step may also carry `"values":{"item id":"its readout after this step"}` and `"labels":{"place id or group name":"its label from this step on"}`.
        - `items` are the concrete things the process acts on, such as the nodes of a graph or the messages sent.
        - `places` hold state, such as a queue, a visited set or a row. `holds` lists the items each holds at the start, front first. `[]` when the process has none.
        - Name each place for what it is (such as "List" or "Queue"), not for whether it is done. When the items leave a place and come back to it, that is one place, not an input place and an output place.
        - Places that play one role (several boxes of the same kind) share a `group`, the name of that role; give them in their natural order.
        - Places are the real containers the process sorts or groups the items into: one place for each distinct value the step tells apart (one box per key, per bucket, per partition). Never make one place per phase or pass; a phase is a step title, not a place. A step that moves every item into one place in the order they already had shows nothing and is rejected.
        - Ids are short, of letters, digits and underscores only, and unique across items and places.
        - Labels: when the items are names (the nodes of a graph, two computers), use plain names such as A, B, C, or Alice and Bob. When the items are values that the process compares, choose the values yourself so that every step of the walk changes something: they start out of order, and when the process works on each value part by part (a digit, a letter, a field), every value has enough parts for every pass, and the parts differ between values. Never copy a sample from these rules. For example, a process that compares words letter by letter gets words of the same length that differ in more than their first letter.
        - Values in a row, such as an array to sort, are items with no connections, held in one place in their start order.
        - For a graph, at least one node is reached from two others, so the walk meets an item it has already seen.
        - `steps` is the whole walk, in order. A move takes the item out of the place it is in and puts it at the back of `to`, or just before `before`. `state` is what every place holds after the step: replay the moves from the start to write it.
        - Size: 5 to 8 items for values in a row; 5 to 7 nodes for a graph; 3 to 6 messages for an exchange. The main behaviour happens at least two times.
        - `opening` is one plain sentence that names the example in everyday words, such as "Here are six cards; we put them in order one at a time." It names what is on the picture, never the person or anything they did.
        - `alternatives`: one or two what-ifs a learner would ask (doing a part in the other order, skipping the property, a message that is lost). Work each out as its own `steps` from the same start, so its result can be drawn beside the real one; its result must differ from the real result.
        - `terms`: every technical word that `reason`, `takeaway`, `property` or a clause uses, each with a plain meaning. Use no technical word that is not in `terms`.
        - `readout`: when the idea keeps a value for each item (a distance, a level, a pass, the part in use), name it, and give each step's `values` for every item that step moves or marks, and only for those.
        - `labels`: when a step reads a different part of the items than the step before, relabel the places or the group on that step, so the picture says which part is in use.
        - `legend`: for every mark style the steps use, what it means on this picture.
        - A clause that says an item is skipped because it is already somewhere or already marked must match what the picture shows just before that step: the picture shows the state the rule reads, at the moment the rule reads it.
        - Collect steps (items leaving several places back into one) are short cued clauses, one per item, such as "then 31".
        - `reason` and `takeaway` are required. `takeaway` states the guarantee the method gives (what is always true of its result), not a detail of this example.
        - Each move's `clause` is one short plain clause that names the item, where it goes and why, such as "B is next to A, so it joins the queue". Never a bare value or a count ("digit 1 first"), and no term the picture has not shown.
        - Every step visibly changes something, and the result is reached only at the last step. No state before the last step already shows the final result: if it does, the later steps teach nothing, so pick other items.
        - Include the deciding case: choose items so that one step contains the case where the naive way fails, and give `decisive` with that step, its items, the property, and `naive_state`, the state after that step if the property did not hold. A `tie` is two or more items that land in one place, whose order from an earlier step decides the result; then that earlier order must differ from the start order. A `revisit` is an item met again after it was handled. `differs` is one case that turns out differently from the others. When the process is correct because of a property (it keeps an order, it never visits twice), the deciding case puts that property to work: prefer `tie` or `revisit` over `differs`.
        """
        if explanation.main == .sequence {
            // The exchange form is sent only to an exchange.
            text += "\n" + #"- An exchange between parties (two computers, a client and a server, two people) is `"kind":"exchange"` with `"parties":[{"id","label"}]`, `"messages":[{"id","from","to","label","fields":{"name":"value"}}]`, `"own":{"party id":["name=value it knows at the start"]}`, and steps `{"title","send":"message id","outcome":"delivered|lost","knows":{"party id":["every name=value it knows after this step"]},"proves":"what this step lets a party be sure of"}` instead of items, places and moves. A party learns a field only from a message delivered to it; a lost message delivers nothing; what a party knows never shrinks; each step proves something new. Give values on messages, and one what-if in `alternatives` with a lost message."#
                + "\n- Each step's `proves` is said aloud; write it as one plain sentence. Give every step"
                + " `\"labels\":{\"party id\":\"STATE\"}`: each party's state after the step as a short state name (at most"
                + " 18 characters, such as SYN_SENT or ESTABLISHED, never a number); numbers go in the message's `fields`."
                + " The record's `reason` answers why the exchange needs this many messages and not fewer, from what a"
                + " party could not be sure of with one message less."
                + " The what-if's steps are the whole exchange with its change; its last step's `knows` says what each"
                + " party believes afterwards."
            text += "\n- This idea is an exchange between parties. Answer with the exchange form"
                + " (`\"kind\":\"exchange\"`, parties, messages, own, steps), never with items and places."
        }
        if explanation.forced {
            // A forced walk has no escape clause; the model once declined it.
            text += "\n- Bicycle has already decided to walk an example. Make up the smallest example yourself; "
                + "nothing on the board or in the question needs to give it. Always return an example."
                + "\n- A \"why\" question is answered by walking the example to the step where the reason shows."
        } else {
            text += "\n- If the person's question has no process to walk through (it asks for facts, a list, the "
                + "latest changes, or to see or find something), reply with only "
                + "{\"applies\":false,\"reason\":\"one short sentence\"} instead."
        }
        if explanation.main == .stateWalk {
            text += "\n- An item is in at most one place at a time: its one token moves from place to place."
        }
        if wantsCode(explanation) {
            text += "\n- The walk goes through code: when the board or the context already shows an example of this "
                + "process, use that same example."
        }
        let lines = explanation.instructions
        if !lines.isEmpty { text += "\n\nThe walk that will use the example:\n" + lines }
        return text
    }

    public static let newDrawingRules = """
    This turn draws a new diagram for this question. The whiteboard already holds other drawings; `existing` names them, and they are not in `board` or `ids`. Bicycle places the new diagram in free space beside them.
    - Rule 1 and rule 10 do not apply this turn: never reply with no operations. Draw the whole new diagram.
    - Create every element you use, with new ids. Do not edit, move, restyle, connect to or redraw anything in `existing`.
    - On a process, `ops` is the full starting drawing: it is not on the board yet.
    """

    /// Walks an existing drawing box by box, drawing nothing new.
    public static let walkDrawingRules = """
    This turn walks through a drawing already on the whiteboard. `walk_order` lists its boxes by id, in arrow order.
    - Draw nothing new: `ops` is `[]`, or only puts the drawing back in its starting state. No step creates, connects, moves or deletes anything, and no step adds a token.
    - One step per box, in `walk_order`: each step restyles its box `current` and the box before it `visited`, and its `say` names the box with ⟨hl:id⟩ and explains what that box does and what it hands to the next one.
    - Do not walk any other drawing on the board.
    """

    /// The one retry when a new diagram came back empty.
    public static func mustDraw(stepwise: Bool) -> String {
        "You must draw a new diagram: your answer drew nothing. Draw the whole diagram for the question, "
            + "creating every element with a new id. "
            + (stepwise ? #"Answer with the JSON object {"ops":[…],"steps":[…]}, with at least one step."#
                : "Answer with the JSON array of operations.")
    }

    /// The board's ids are taken; the model creates its own.
    static func newDrawingFixUp(taken board: CollaborationBoard) -> String {
        let taken = board.nodes.map(\.id) + board.edges.map(\.id)
        return " This is a new diagram: create every id you use."
            + (taken.isEmpty ? "" : " These ids belong to existing drawings and are taken: "
                + taken.joined(separator: ", ") + ".")
    }

    /// Each drawing named by its first labels; a drawing is nodes joined by edges or a shared container. At most `maxExistingDrawings`.
    public static func drawingNames(_ board: CollaborationBoard) -> [String] {
        let nodes = board.nodes.filter { $0.kind != .note }
        guard !nodes.isEmpty else { return [] }
        var group = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0.id) })
        func find(_ id: String) -> String {
            var id = id
            while let up = group[id], up != id { id = up }
            return id
        }
        func join(_ a: String, _ b: String) {
            guard group[a] != nil, group[b] != nil else { return }
            let (ra, rb) = (find(a), find(b))
            if ra != rb { group[rb] = ra }
        }
        for edge in board.edges { join(edge.from, edge.to) }
        for node in nodes { if let parent = node.parent { join(parent, node.id) } }
        var order: [String] = []
        var members: [String: [DiagramNode]] = [:]
        for node in nodes {
            let root = find(node.id)
            if members[root] == nil { order.append(root) }
            members[root, default: []].append(node)
        }
        return order.prefix(maxExistingDrawings).map { root in
            let labels = members[root, default: []].map { $0.label.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let shown = labels.prefix(3).joined(separator: ", ")
            let more = labels.count - min(3, labels.count)
            if shown.isEmpty { return "an unlabeled drawing" }
            return more > 0 ? "\(shown), and \(more) more" : shown
        }
    }

    static let maxExistingDrawings = 8

    public static let stepwiseRules = """
    This turn is a process with states over time, such as an algorithm, a pipeline or a lifecycle. Draw it once, then walk through it step by step.

    Reply with only one JSON object instead of an array:
    ```json
    {"ops":[operations],"start_say":"two or three sentences","steps":[{"say":"one or two sentences","ops":[operations]}]}
    ```
    - `ops` is the starting drawing, under the rules above: every element the walk uses, its containers included (such as a queue and a visited set), and the tokens the start state holds (`add_token`), in their starting state. If the drawing is already on the board, `ops` only puts it back in its starting state (`move_token` tokens back where they start or `delete` them, restyle nodes `normal`, restore labels), and is `[]` when it is already there.
    - `start_say` is what the voice says before step 1, while the start state is on screen: where the process starts, what each place holds and why, and how the main place works. For example: "We start at ⟨hl:n1⟩ Node 1. The queue holds only Node 1 and nothing is visited yet. The queue serves first in, first out." Cue markers work as in `say`.
    - Rule 10 does not apply this turn: always reply with the object, with at least one step.
    - `steps` come in order, at most \(WalkScript.maxSteps). Each step sees the board as the steps before it left it, and its ops are applied together.
    - A step changes elements already drawn, by id: `restyle` a node `current`, `queued` or `visited`, `update` its label, or `add_token`, `move_token` or `delete` a token. A step creates a node only with `create_node`. No step moves a node that has edges, no step redraws the picture, and no step deletes a node to draw it again.
    - `say` is what the voice speaks for the step. It names the elements the step changes, with ⟨hl:id⟩ written just before the words that name each one, never in place of them: the marker is silent, so "enters at ⟨hl:A⟩;" is heard as "enters at;". Write "enters at ⟨hl:A⟩ the intake check;". Use only ids that exist once that step's ops are applied.
    - Every operation in a step is written as in the list above, with its `op` key. One step, for example: {"say":"Take ⟨hl:A⟩ node A from the front of the queue and mark it visited.","ops":[{"op":"restyle","id":"A","style":"visited"},{"op":"move_token","id":"t_A","into":"S"}]}
    """

    /// A walk rewritten after an edit sees the previous walk and says what changed.
    public static let rerunRules = """
    This walk was run before the person changed the drawing; `previous_walk` lists what each of its steps said. Also return `changed` in the object, beside `ops`, `start_say` and `steps`: one or two sentences on what turns out differently now, for example "Node 5 is now reached from Node 3, not Node 2." No cue markers in `changed`.
    """

    static func structureMoveError(_ id: String, into box: String) -> String {
        "move of \"\(id)\" into \"\(box)\": \"\(id)\" has edges, so it never leaves its structure. "
            + "Show its state with a token instead: {\"op\":\"add_token\",\"id\":\"t_\(id)\",\"for\":\"\(id)\","
            + "\"into\":\"\(box)\"}, then {\"op\":\"move_token\",\"id\":\"t_\(id)\",\"into\":\"…\"} in later steps."
    }

    public static let fixUpPreface = "Errors in your last drawing, fix them and answer again: "

    public static func fixUp(_ errors: [String], board: CollaborationBoard? = nil, stepwise: Bool = false) -> String {
        var text = fixUpPreface + errors.joined(separator: " ")
        if stepwise {
            text += " Answer with the same JSON object, {\"ops\":[…],\"steps\":[…]}, and keep your steps."
        }
        if let board {
            let ids = idList(board)
            text += ids.isEmpty
                ? " The board is empty; create every id you use."
                : " Ids on the board: " + ids.joined(separator: "; ") + "."
        }
        return text
    }

    /// On a walk over an example, an edgeless box is an example item: the fix-up says to connect it, never remove it. `prefix` is stripped before matching.
    static func exampleEdgeErrors(_ errors: [String], example: Any?, prefix: String) -> [String] {
        guard let object = example as? [String: Any] else { return errors }
        let items = Set(((object["items"] as? [Any]) ?? []).compactMap { ($0 as? [String: Any])?["id"] as? String })
        let connections: [(from: String, to: String)] = ((object["connections"] as? [Any]) ?? []).compactMap {
            guard let link = $0 as? [String: Any], let from = link["from"] as? String, let to = link["to"] as? String
            else { return nil }
            return (from, to)
        }
        return errors.map { error in
            guard error.hasPrefix("\""), error.hasSuffix("\"" + DrawValidator.noEdgeTail) else { return error }
            let quoted = error.dropLast(DrawValidator.noEdgeTail.count)
            let id = String(quoted.dropFirst().dropLast())
            let own = !prefix.isEmpty && id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : id
            guard !connections.isEmpty || items.contains(own) else { return error }
            let links = connections.filter { $0.from == own || $0.to == own }.map { "\($0.from) -> \($0.to)" }
            return "\"\(id)\" has no edge; connect it as the example's connections say"
                + (links.isEmpty ? "." : ": " + links.joined(separator: ", ") + ".")
        }
    }

    /// The drawing is already on the board, so only the steps come back.
    public static func stepFixUp(_ problems: [String], board: CollaborationBoard) -> String {
        let ids = idList(board)
        var text = "Errors in your steps, fix them and answer again: " + problems.joined(separator: " ")
        text += " Answer with the same JSON object with \"ops\" as [] and every step corrected."
        text += #" Write each operation with its op key, such as {"op":"restyle","id":"A","style":"current"}."#
        if !ids.isEmpty { text += " Ids on the board: " + ids.joined(separator: "; ") + "." }
        return text
    }

    public static func idList(_ board: CollaborationBoard) -> [String] {
        board.nodes.map { node in
            let label = node.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let kind = node.kind == .note ? "note on \(node.parent ?? "?"): " : ""
            return label.isEmpty && kind.isEmpty ? node.id : "\(node.id): \(kind)\(label)"
        } + board.edges.map { edge in
            "\(edge.id): edge \(edge.from) -> \(edge.to)" + (edge.condition.map { " (\($0))" } ?? "")
        }
    }

    static let factCharacters = 600

    /// `forExampleWriter`: nothing the voice said and no walk length, so the writer can start beside the voice.
    public static func userMessage(_ input: CollaborationInput, example: Any? = nil,
                                   previousWalk: [String]? = nil, forExampleWriter: Bool = false) -> String {
        let board = CollaborationBoard(view: input.view, decisionIDs: input.decisionIDs,
                                       containerIDs: input.containerIDs, walk: input.walk, tokenIDs: input.tokenIDs)
        let kinds = Dictionary(board.nodes.map { ($0.id, $0.kind.rawValue) }, uniquingKeysWith: { first, _ in first })
        let objects: [[String: Any]] = input.view.objects.compactMap { object in
            var entry: [String: Any] = ["id": object.id, "author": object.author.rawValue]
            if object.lastEditedBy != object.author { entry["lastEditedBy"] = object.lastEditedBy.rawValue }
            if object.kind == "edge" {
                guard let edge = board.edges.first(where: { $0.id == object.id }) else { return nil }
                entry["kind"] = "edge"
                entry["from"] = edge.from
                entry["to"] = edge.to
                if let condition = edge.condition { entry["condition"] = condition }
                return entry
            }
            entry["kind"] = kinds[object.id] ?? object.kind
            if let label = object.label { entry["label"] = label }
            // So a step can take the front of a queue and skip what is visited.
            if let holds = input.walk.holds[object.id] { entry["holds"] = holds }
            if let box = input.walk.container(of: object.id) { entry["in"] = box }
            if let state = input.walk.states[object.id] { entry["state"] = state.rawValue }
            let outgoing = object.connections.filter { $0.direction == .outgoing }
            if !outgoing.isEmpty {
                entry["connections"] = outgoing.map { connection -> [String: Any] in
                    var link: [String: Any] = ["to": connection.objectID]
                    if let condition = connection.edgeLabel { link["condition"] = condition }
                    return link
                }
            }
            return entry
        }
        let facts: [[String: Any]] = input.view.facts.enumerated().map { index, fact in
            let text = fact.text.count > factCharacters ? String(fact.text.prefix(factCharacters)) + "…" : fact.text
            return ["id": "F\(index + 1)", "title": fact.title, "text": text, "source": fact.source]
        }
        var message: [String: Any] = [
            "question": input.request.question,
            "outline": input.request.spokenGist,
            "place": input.request.place == .whiteboardNamed
                ? "the person asked for the whiteboard"
                : "you are starting a sketch together",
            "board": objects,
            "ids": idList(board),
            "selection": input.selection,
            "changes": input.view.changes.map(ChangeLog.sentence(for:)),
            "facts": facts,
        ]
        // A new diagram sees existing drawings by name only, so it neither redraws nor edits them.
        if input.drawing.isNew {
            message["board"] = [Any]()
            message["ids"] = [String]()
            message["selection"] = [String]()
            message["changes"] = [String]()
            message["existing"] = drawingNames(board)
            message["drawing"] = "a new diagram for this question, beside the drawings in existing"
        }
        // The walked drawing's boxes in arrow order.
        if let order = input.drawing.walkOrder {
            message["walk_order"] = order
            message["drawing"] = "the drawing already on the whiteboard whose boxes are in walk_order; draw nothing new"
        }
        if let held = input.request.teachingExample {
            message["topic"] = held.subject
            message["subject"] = ["skill": held.skill, "question": held.subject]
            message["subject_rule"] = "Teach the subject selected for this request. The newest question asks"
                + " what to explain about it. Older examples in context belong to their own subjects."
            // A pack's `example` prompt says what its worked example runs. Whiteboard-walk packs already get it in `context`; not sent twice.
            if let pack = PresentationSkillRegistry.shared.skill(held.skill)?.presentation,
               let rule = pack.prompt("example"),
               !(pack.walksOnWhiteboard() && pack.prompt("whiteboard_walk") != nil) {
                message["pack_example"] = rule
            }
        } else if let topic = input.view.topic { message["topic"] = topic }
        if let example { message["example"] = example }
        if let previousWalk, !previousWalk.isEmpty { message["previous_walk"] = previousWalk }
        // Every model in a turn gets the voice model's context.
        let context = input.request.voiceContext.trimmingCharacters(in: .whitespacesAndNewlines)
        if !context.isEmpty { message["context"] = context }
        if input.stepwise, let order = input.drawing.walkOrder, !order.isEmpty {
            // More boxes than a walk keeps: walk consecutive groups so every box is covered.
            let groups = Walk.grouped(order, cap: WalkScript.maxSteps)
            if groups.count < order.count {
                message["walk_groups"] = groups
                message["steps"] = "walk it in exactly \(groups.count) steps, one per group in walk_groups, in order. "
                    + "Each step restyles every box of its group current and names each of them with its ⟨hl:id⟩ marker."
            } else {
                message["steps"] = "walk it in \(order.count) steps, one per box in walk_order"
            }
        } else if input.stepwise {
            message["steps"] = input.requestedSteps.map { "walk it in \(min($0, WalkScript.maxSteps)) steps" }
                ?? "walk it in as many steps as the process needs, at most \(WalkScript.maxSteps)"
        }
        if forExampleWriter, let scene = input.request.voiceScene, !scene.isEmpty {
            // The writer gets the voice's own opening sentences.
            message["scene"] = "Spoken by the voice just before the walk (its scene, its tension, the idea and a turn to the picture): \""
                + scene + "\" Do not repeat it; start `say` at the example, inside this scene."
        } else if forExampleWriter, input.request.voiceSpeaksScene {
            // The voice's words did not arrive in time.
            message["scene"] = "Spoken by the voice just before the walk: the scene, its tension and the idea."
                + " Do not repeat them; start `say` at the example."
        }
        if forExampleWriter {
            message["outline"] = nil
            message["steps"] = nil
            message["walk_groups"] = nil
        }
        // Only when the voice reserved ids.
        if !forExampleWriter, !input.request.reservedParts.isEmpty {
            message["reserved"] = input.request.reservedParts.map { part in
                part.words.isEmpty ? part.id : "\(part.id): \(part.words)"
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys, .prettyPrinted]),
              let text = String(data: data, encoding: .utf8)
        else { return "" }
        return text
    }
}

public enum CollaborationPlan {

    /// Edge deletes first (so an edge can be redrawn with a new condition), then nodes, notes, relabels, edges, annotations, node deletes last.
    static func ordered(_ ops: [CollaborationOp], board: CollaborationBoard) -> [CollaborationOp] {
        let edgeIDs = Set(board.edges.map(\.id))
        func rank(_ op: CollaborationOp) -> Int {
            switch op {
            case let .delete(id): return edgeIDs.contains(id) ? 0 : 6
            case let .createNode(_, _, kind, _, _): return kind == .note ? 2 : 1
            case .addToken: return 2
            case .code, .table, .geometry: return 1
            case .update, .move, .restyle, .fade: return 3
            case .connect: return 4
            case .annotate: return 5
            }
        }
        return ops.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    /// Collapses whitespace and shortens long labels; the full text is annotated so a long label is never an error sent back.
    public static func normalized(_ ops: [CollaborationOp]) -> [CollaborationOp] {
        let limit = DrawValidator.maxLabelLength
        let referenced = Set(ops.flatMap { op -> [String] in
            switch op {
            case let .createNode(_, _, _, parent, _): return parent.map { [$0] } ?? []
            case let .connect(from, to, _): return [from, to]
            case let .annotate(id, _), let .update(id, _), let .delete(id), let .restyle(id, _), let .fade(id, _): return [id]
            case let .move(id, target): return [id] + (target.anchor.map { [$0] } ?? [])
            case let .addToken(id, node, box, _): return [id, node, box]
            case let .code(id, _, _, nextTo), let .table(id, _, _, nextTo): return [id] + (nextTo.map { [$0] } ?? [])
            case let .geometry(id, _, _): return [id]
            }
        })
        var out: [CollaborationOp] = []
        var fullTexts: [CollaborationOp] = []
        for op in ops {
            switch op {
            case let .createNode(id, label, kind, parent, source):
                let tidy = tidied(label)
                guard tidy.count > limit else {
                    out.append(.createNode(id: id, label: tidy, kind: kind, parent: parent, source: source))
                    continue
                }
                if kind == .note, let parent, !referenced.contains(id) {
                    out.append(.annotate(id: parent, text: tidy))
                    continue
                }
                out.append(.createNode(id: id, label: shortened(tidy), kind: kind, parent: parent, source: source))
                fullTexts.append(.annotate(id: id, text: tidy))
            case let .update(id, label):
                let tidy = tidied(label)
                out.append(.update(id: id, label: tidy.count > limit ? shortened(tidy) : tidy))
                if tidy.count > limit { fullTexts.append(.annotate(id: id, text: tidy)) }
            case let .annotate(id, text):
                out.append(.annotate(id: id, text: tidied(text)))
            case let .connect(from, to, condition):
                out.append(.connect(from: from, to: to, condition: condition.map(tidied)))
            case .delete, .move, .restyle, .fade, .code, .table, .geometry:
                out.append(op)
            case let .addToken(id, node, box, label):
                out.append(.addToken(id: id, for: node, into: box, label: label.map(tidied).map { shortened($0) }))
            }
        }
        return out + fullTexts
    }

    static func tidied(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Cut at the last space in the second half, else mid-word.
    static func shortened(_ text: String, limit: Int = DrawValidator.maxLabelLength) -> String {
        guard text.count > limit else { return text }
        var head = String(text.prefix(limit - 1))
        if let space = head.lastIndex(of: " "), head.distance(from: head.startIndex, to: space) >= limit / 2 {
            head = String(head[..<space])
        }
        while let last = head.last, last.isWhitespace || ",;:-".contains(last) { head.removeLast() }
        return head + "…"
    }

    /// Drops edits naming unknown ids (repeatedly) and moves into non-containers, so one bad reference does not cost the drawing.
    public static func droppingUnknownIDs(_ ops: [CollaborationOp], on board: CollaborationBoard)
        -> (kept: [CollaborationOp], dropped: [CollaborationOp]) {
        var kept = ops
        var dropped: [CollaborationOp] = []
        while true {
            let created = Set(kept.flatMap(\.createdIDs))
            let nodes = Set(board.nodes.map(\.id)).union(created)
            let edges = Set(board.edges.map(\.id))
            let containers = Set(board.nodes.filter { $0.kind == .container }.map(\.id)).union(kept.compactMap { op in
                if case let .createNode(id, _, .container, _, _) = op { return id }
                return nil
            })
            func unknown(_ op: CollaborationOp) -> Bool {
                switch op {
                case let .createNode(_, _, _, parent, _): return parent.map { !nodes.contains($0) } ?? false
                case let .connect(from, to, _): return !nodes.contains(from) || !nodes.contains(to)
                case let .annotate(id, _), let .update(id, _): return !nodes.contains(id)
                case let .delete(id): return !nodes.contains(id) && !edges.contains(id)
                case let .restyle(id, _), let .fade(id, _): return !nodes.contains(id) && !edges.contains(id)
                case let .move(id, .into(box)): return !nodes.contains(id) || !containers.contains(box) || id == box
                case let .move(id, target): return !nodes.contains(id) || target.anchor.map { !nodes.contains($0) } == true
                case let .addToken(id, node, box, _): return !nodes.contains(node) || !containers.contains(box) || id == node
                case .code, .table, .geometry: return false
                }
            }
            let bad = kept.filter(unknown)
            guard !bad.isEmpty else { return (kept, dropped) }
            dropped += bad
            kept.removeAll(where: unknown)
        }
    }

    /// Replays each step on the board the earlier steps leave: every id it touches or cues must exist or be created, and each step changes something.
    static func replayProblems(_ drafts: [WalkScript.Draft], from start: CollaborationBoard) -> [String] {
        var board = start
        var problems: [String] = []
        for (index, draft) in drafts.enumerated() {
            let number = index + 1
            let created = Set(draft.ops.flatMap(\.createdIDs))
            let named = Set(draft.ops.flatMap(namedIDs) + WalkScript.cuedIDs(draft.narration))
            let unknown = named.subtracting(board.ids).subtracting(created).sorted()
            if !unknown.isEmpty {
                problems.append("Step \(number) names \(unknown.joined(separator: ", ")), which the example and "
                                + "the drawing do not have.")
            }
            if draft.ops.isEmpty {
                problems.append("Step \(number) changes nothing; every step changes at least one element.")
            }
            board = simulated(droppingUnknownIDs(draft.ops, on: board).kept, on: board).after
        }
        return problems
    }

    /// At least two steps change the items `checks` names. `prefix` optional on match.
    static func checksProblems(_ drafts: [WalkScript.Draft], example: Any?, prefix: String) -> [String] {
        guard let checks = (example as? [String: Any])?["checks"] as? [String: Any] else { return [] }
        let items = ((checks["items"] as? [Any]) ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty }
        guard !items.isEmpty else { return [] }
        let ids = Set(items + (prefix.isEmpty ? [] : items.map { prefix + $0 }))
        let changing = drafts.filter { draft in draft.ops.contains { !Set(namedIDs($0)).isDisjoint(with: ids) } }
        guard changing.count < 2 else { return [] }
        let behaviour = (checks["behaviour"] as? String).map { " (\($0))" } ?? ""
        return ["The main behaviour\(behaviour) changes \(items.joined(separator: ", ")) in \(changing.count) step(s); "
                + "the walk must show it in at least two steps, each changing those items, and one case that turns "
                + "out differently."]
    }

    /// At most three characters: a letter or number word, else initials, else the first three letters.
    static func tokenLabel(_ label: String) -> String {
        var plain = label
        while let open = plain.firstIndex(of: "("), let close = plain[open...].firstIndex(of: ")") {
            plain.removeSubrange(open...close)
        }
        let words = plain.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        if let short = words.last(where: { $0.count <= 3 && ($0.allSatisfy(\.isNumber) || $0 == $0.uppercased()) }) {
            return short
        }
        if words.count > 1 { return String(words.compactMap(\.first).prefix(3)).uppercased() }
        let word = words.first ?? label
        return String(word.prefix(3))
    }

    /// One token per item: a second `add_token` becomes a `move_token`, and later references are renamed to the kept token.
    static func oneTokenPerItem(_ ops: [CollaborationOp], steps: [WalkScript.Draft]?)
        -> (ops: [CollaborationOp], steps: [WalkScript.Draft]?, notes: [String]) {
        var tokenOf: [String: (id: String, place: String)] = [:]
        var alias: [String: String] = [:]
        var notes: [String] = []
        func pass(_ list: [CollaborationOp]) -> [CollaborationOp] {
            // A second add in the same batch is dropped, so the first place keeps it.
            var addedHere: Set<String> = []
            return list.compactMap { op -> CollaborationOp? in
                switch op {
                case let .addToken(id, item, box, label):
                    if let held = tokenOf[item], held.place != box, addedHere.contains(item) {
                        alias[id] = held.id
                        notes.append("id=\(id) dropped: \(held.id) for=\(item) stays in \(held.place) this step")
                        return nil
                    }
                    if let held = tokenOf[item], held.place != box {
                        alias[id] = held.id
                        tokenOf[item] = (held.id, box)
                        notes.append("id=\(id) to=\(held.id) for=\(item) into=\(box)")
                        return .move(id: held.id, to: .into(box))
                    }
                    if tokenOf[item] == nil { tokenOf[item] = (id, box) }
                    addedHere.insert(item)
                    return .addToken(id: id, for: item, into: box, label: label)
                case let .move(id, .into(box)):
                    let id = alias[id] ?? id
                    if let item = tokenOf.first(where: { $0.value.id == id })?.key { tokenOf[item] = (id, box) }
                    return .move(id: id, to: .into(box))
                case let .move(id, target): return .move(id: alias[id] ?? id, to: target)
                case let .delete(id):
                    let id = alias[id] ?? id
                    if let item = tokenOf.first(where: { $0.value.id == id })?.key { tokenOf[item] = nil }
                    return .delete(id: id)
                case let .restyle(id, style): return .restyle(id: alias[id] ?? id, style: style)
                case let .fade(id, opacity): return .fade(id: alias[id] ?? id, opacity: opacity)
                default: return op
                }
            }
        }
        let kept = pass(ops)
        let steps = steps?.map { draft -> WalkScript.Draft in
            var draft = draft
            draft.ops = pass(draft.ops)
            for (old, new) in alias { draft.narration = draft.narration.replacingOccurrences(of: "⟨hl:\(old)⟩", with: "⟨hl:\(new)⟩") }
            return draft
        }
        return (kept, steps, notes)
    }

    /// A state walk draws only the example's items, connections and places; a decision or end node is an error.
    static func stateWalkProblems(_ ops: [CollaborationOp]) -> [String] {
        ops.compactMap { op in
            guard case let .createNode(id, _, kind, _, _) = op, kind == .decision || kind == .end else { return nil }
            return "\"\(id)\" is a \(kind.rawValue) node. A state walk draws only the example's items, connections "
                + "and places; draw no flowchart, decision or end nodes."
        }
    }

    static func droppingFlowchart(_ ops: [CollaborationOp]) -> [CollaborationOp] {
        let banned = Set(ops.compactMap { op -> String? in
            guard case let .createNode(id, _, kind, _, _) = op, kind == .decision || kind == .end else { return nil }
            return id
        })
        guard !banned.isEmpty else { return ops }
        return ops.filter { op in
            switch op {
            case let .createNode(id, _, _, parent, _): return !banned.contains(id) && !(parent.map(banned.contains) ?? false)
            case let .connect(from, to, _): return !banned.contains(from) && !banned.contains(to)
            default: return Set(namedIDs(op)).isDisjoint(with: banned)
            }
        }
    }

    /// A graph example must reach one item twice, or BFS-style walks never meet a seen node. `nil` when it does or has no connections.
    static func exampleRevisitProblem(_ example: [String: Any]) -> String? {
        let connections = (example["connections"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        guard !connections.isEmpty else { return nil }
        var incoming: [String: Set<String>] = [:]
        for connection in connections {
            guard let from = connection["from"] as? String, let to = connection["to"] as? String else { continue }
            incoming[to, default: []].insert(from)
        }
        if incoming.values.contains(where: { $0.count >= 2 }) { return nil }
        if ((example["decisive"] as? [String: Any])?["kind"] as? String)?.lowercased() == "revisit" { return nil }
        let different = (((example["checks"] as? [String: Any])?["different"] as? String) ?? "").lowercased()
        let items = (example["items"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        let names = items.flatMap { [($0["id"] as? String) ?? "", ($0["label"] as? String) ?? ""] }
            .map { $0.lowercased() }.filter { $0.count > 1 }
        let seen = ["already", "seen", "visited", "again", "twice", "skipped"].contains { different.contains($0) }
        if seen, names.contains(where: { different.contains($0) }) { return nil }
        return "Your example reaches no item twice: no item has two incoming connections. Choose an example in "
            + "which at least one node is reached from two others, so the walk meets an item it has already seen, "
            + "and make that case the `decisive` step (kind revisit). Answer again with the whole JSON object."
    }

    /// A state before the last that already shows the final order teaches nothing. Walks whose items never move are not checked.
    static func exampleEarlyResultProblem(_ example: [String: Any]) -> String? {
        let states = (((example["checks"] as? [String: Any])?["states"] as? [Any]) ?? [])
            .compactMap { $0 as? String }
        guard states.count >= 2 else { return nil }
        let items = (example["items"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        let names = Set(items.flatMap { [($0["label"] as? String) ?? "", ($0["value"] as? String) ?? ""] }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        func key(_ state: String) -> [String] {
            state.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { names.contains($0) }
        }
        let keys = states.map(key)
        // The start order: what the places hold, by item label.
        var labelOf: [String: String] = [:]
        for item in items {
            guard let id = item["id"] as? String else { continue }
            labelOf[id] = ((item["label"] as? String) ?? id).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let start = (example["places"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
            .flatMap { (($0["holds"] as? [Any]) ?? []).compactMap { $0 as? String } }
            .compactMap { labelOf[$0] }.filter { names.contains($0) }
        guard let last = keys.last, last.count >= 2, start != last,
              let early = keys.dropLast().firstIndex(of: last) else { return nil }
        return "In your checks.states, the state after step \(early + 1) (\(states[early])) already shows the final "
            + "result (\(states[states.count - 1])), so the steps after it change nothing the person can see. Choose "
            + "other items so that every step visibly changes the state and the final result appears only at the "
            + "last step. Include one edge case the process handles, such as an item of a different size or two "
            + "items that tie. Answer again with the whole JSON object."
    }

    static func namedIDs(_ op: CollaborationOp) -> [String] {
        switch op {
        case let .createNode(id, _, _, parent, _): return [id] + (parent.map { [$0] } ?? [])
        case let .connect(from, to, _): return [from, to]
        case let .annotate(id, _), let .update(id, _), let .delete(id), let .restyle(id, _), let .fade(id, _): return [id]
        case let .move(id, target): return [id] + (target.anchor.map { [$0] } ?? [])
        case let .addToken(id, node, box, _): return [id, node, box]
        case let .code(id, _, _, nextTo), let .table(id, _, _, nextTo): return [id] + (nextTo.map { [$0] } ?? [])
        case let .geometry(id, _, _): return [id]
        }
    }

    /// A node with edges stays in its structure; a token shows its state.
    static func structureMoves(_ ops: [CollaborationOp], on board: CollaborationBoard) -> [String] {
        let after = simulated(ops, on: board).after
        return ops.compactMap { op in
            guard case let .move(id, target) = op, after.hasEdges(id) || board.hasEdges(id) else { return nil }
            switch target {
            case let .into(box): return CollaborationPrompt.structureMoveError(id, into: box)
            case let .before(member):
                guard let box = board.nodes.first(where: { $0.id == member })?.parent else { return nil }
                return CollaborationPrompt.structureMoveError(id, into: box)
            default: return nil
            }
        }
    }

    static func structureMoves(_ drafts: [WalkScript.Draft], from start: CollaborationBoard) -> [String] {
        var board = start
        var problems: [String] = []
        for (index, draft) in drafts.enumerated() {
            problems += structureMoves(draft.ops, on: board).map { "Step \(index + 1): \($0)" }
            board = simulated(droppingUnknownIDs(draft.ops, on: board).kept, on: board).after
        }
        return problems
    }

    /// Renames created ids under the drawing's prefix so they never collide; names it only references stay, so `touchingExisting` still catches edits.
    static func namespaced(_ ops: [CollaborationOp], steps: [WalkScript.Draft]?, prefix: String,
                           keeping: Set<String>, created earlier: Set<String> = [])
        -> (ops: [CollaborationOp], steps: [WalkScript.Draft]?) {
        let created = earlier.union(createdIDs(ops, steps: steps, prefix: prefix, keeping: keeping))
        guard !created.isEmpty else { return (ops, steps) }
        func name(_ id: String) -> String { created.contains(id) ? prefix + id : id }
        func renamed(_ op: CollaborationOp) -> CollaborationOp {
            switch op {
            case let .createNode(id, label, kind, parent, source):
                return .createNode(id: name(id), label: label, kind: kind, parent: parent.map(name), source: source)
            case let .connect(from, to, condition): return .connect(from: name(from), to: name(to), condition: condition)
            case let .annotate(id, text): return .annotate(id: name(id), text: text)
            case let .update(id, label): return .update(id: name(id), label: label)
            case let .delete(id):
                // An edge is deleted by its planner id, "edge:<from>-><to>".
                if id.hasPrefix("edge:"), let arrow = id.range(of: "->") {
                    let from = String(id[id.index(id.startIndex, offsetBy: 5)..<arrow.lowerBound])
                    let to = String(id[arrow.upperBound...])
                    return .delete(id: DrawPlanner.edgeID(from: name(from), to: name(to)))
                }
                return .delete(id: name(id))
            case let .restyle(id, style): return .restyle(id: name(id), style: style)
            case let .fade(id, opacity): return .fade(id: name(id), opacity: opacity)
            case let .move(id, target):
                let moved: CollaborationOp.MoveTarget
                switch target {
                case .point: moved = target
                case let .into(box): moved = .into(name(box))
                case let .nextTo(anchor): moved = .nextTo(name(anchor))
                case let .below(anchor): moved = .below(name(anchor))
                case let .before(member): moved = .before(name(member))
                case let .offset(anchor, dx, dy): moved = .offset(from: name(anchor), dx: dx, dy: dy)
                }
                return .move(id: name(id), to: moved)
            case let .addToken(id, node, box, label):
                return .addToken(id: name(id), for: name(node), into: name(box), label: label)
            case let .code(id, language, lines, nextTo):
                return .code(id: name(id), language: language, lines: lines, nextTo: nextTo.map(name))
            case let .table(id, title, table, nextTo):
                return .table(id: name(id), title: title, table: table, nextTo: nextTo.map(name))
            case let .geometry(id, label, geometry):
                return .geometry(id: name(id), label: label, geometry: geometry)
            }
        }
        func narration(_ text: String) -> String { namespacedNarration(text, prefix: prefix, created: created) }
        let renamedSteps = steps?.map { draft in
            WalkScript.Draft(narration: narration(draft.narration), ops: draft.ops.map(renamed), errors: draft.errors,
                             line: draft.line, state: draft.state)
        }
        return (ops.map(renamed), renamedSteps)
    }

    static func namespacedNarration(_ text: String, prefix: String, created: Set<String>) -> String {
        var out = text
        for id in created {
            for (open, close) in [("⟨hl:", "⟩"), ("<hl:", ">")] {
                out = out.replacingOccurrences(of: open + id + close, with: open + prefix + id + close)
            }
        }
        return out
    }

    static func createdIDs(_ ops: [CollaborationOp], steps: [WalkScript.Draft]?, prefix: String,
                           keeping: Set<String>) -> Set<String> {
        var created = Set<String>()
        for op in ops + (steps ?? []).flatMap(\.ops) {
            if case let .createNode(id, _, _, _, _) = op, !keeping.contains(id), !id.hasPrefix(prefix) {
                created.insert(id)
            }
            if case let .addToken(id, _, _, _) = op, !keeping.contains(id), !id.hasPrefix(prefix) {
                created.insert(id)
            }
            if case .geometry = op {
                for id in op.createdIDs where !keeping.contains(id) && !id.hasPrefix(prefix) { created.insert(id) }
            }
            if case .table = op {
                for id in op.createdIDs where !keeping.contains(id) && !id.hasPrefix(prefix) { created.insert(id) }
            }
            if case .code = op {
                for id in op.createdIDs where !keeping.contains(id) && !id.hasPrefix(prefix) { created.insert(id) }
            }
        }
        return created
    }

    /// On a new diagram: edits that touch an existing drawing, each with its error.
    static func touchingExisting(_ ops: [CollaborationOp], on board: CollaborationBoard)
        -> (ops: [CollaborationOp], errors: [String]) {
        let taken = board.ids
        let touching = ops.filter { !Set(namedIDs($0)).isDisjoint(with: taken) }
        let errors = touching.map { op in
            let ids = namedIDs(op).filter(taken.contains).map { "\"\($0)\"" }.joined(separator: ", ")
            return "\(ids) belongs to an existing drawing; this turn draws a new diagram, so use new ids only."
        }
        return (touching, errors)
    }

    /// Reports only errors the edits introduced: a loose box the person drew is not the model's mistake.
    public static func validate(_ ops: [CollaborationOp], on board: CollaborationBoard) -> DrawValidation {
        simulated(ops, on: board).validation
    }

    /// A step script checks each step against the board the earlier steps leave.
    public static func simulated(_ ops: [CollaborationOp], on board: CollaborationBoard)
        -> (after: CollaborationBoard, validation: DrawValidation) {
        let ops = normalized(ops)
        var after = board
        var errors: [String] = []
        var unverified: [String] = []
        for op in ordered(ops, board: board) {
            switch op {
            case let .createNode(id, label, kind, parent, source):
                guard !after.ids.contains(id) else {
                    errors.append("The id \"\(id)\" is already on the board; pick a new id.")
                    continue
                }
                after.nodes.append(DiagramNode(id: id, label: label, kind: kind, parent: parent, source: source))
                if kind != .note, kind != .container, kind != .token, source == nil { unverified.append(id) }
            case let .geometry(id, label, _):
                guard !after.ids.contains(id) else { errors.append("Geometry id \(id) already exists"); continue }
                after.nodes.append(DiagramNode(id: id, label: label, kind: .container, source: "geometry"))
            case let .update(id, label):
                guard let index = after.nodes.firstIndex(where: { $0.id == id }) else {
                    errors.append("update names an unknown id \"\(id)\".")
                    continue
                }
                after.nodes[index].label = label
            case let .connect(from, to, condition):
                let id = DrawPlanner.edgeID(from: from, to: to)
                guard !after.edges.contains(where: { $0.from == from && $0.to == to }) else { continue }
                after.edges.append(.init(id: id, from: from, to: to, condition: condition))
            case let .annotate(id, _):
                if !after.nodes.contains(where: { $0.id == id }) {
                    errors.append("annotate names an unknown id \"\(id)\".")
                }
            case let .delete(id):
                if let index = after.edges.firstIndex(where: { $0.id == id }) {
                    after.edges.remove(at: index)
                } else if after.nodes.contains(where: { $0.id == id }) {
                    after.nodes.removeAll { $0.id == id || ($0.kind == .note && $0.parent == id) }
                    after.edges.removeAll { $0.from == id || $0.to == id }
                } else {
                    errors.append("delete names an unknown id \"\(id)\".")
                }
            case let .move(id, target):
                guard let index = after.nodes.firstIndex(where: { $0.id == id }) else {
                    errors.append("move names an unknown id \"\(id)\".")
                    continue
                }
                // The planner never moves what the person drew; neither does the simulation.
                if CollaborationBoard.isPersonCreated(id) { continue }
                let leftContainer = after.nodes.first { $0.id == after.nodes[index].parent }?.kind == .container
                if case let .into(box) = target {
                    guard box != id, after.nodes.first(where: { $0.id == box })?.kind == .container else {
                        errors.append("move into \"\(box)\": it is not a container; create one with kind container.")
                        continue
                    }
                    // A node with edges never leaves its structure; a token shows its state.
                    if after.hasEdges(id) {
                        errors.append(CollaborationPrompt.structureMoveError(id, into: box))
                        continue
                    }
                    after.nodes[index].parent = box
                } else if case let .before(member) = target {
                    guard member != id, let box = after.nodes.first(where: { $0.id == member })?.parent,
                          after.nodes.first(where: { $0.id == box })?.kind == .container else {
                        errors.append("move before \"\(member)\": it is not in a container; name a member of the row.")
                        continue
                    }
                    if after.hasEdges(id) {
                        errors.append(CollaborationPrompt.structureMoveError(id, into: box))
                        continue
                    }
                    var node = after.nodes.remove(at: index)
                    node.parent = box
                    let at = after.nodes.firstIndex { $0.id == member } ?? after.nodes.endIndex
                    after.nodes.insert(node, at: at)
                } else {
                    if let anchor = target.anchor, !after.nodes.contains(where: { $0.id == anchor }) {
                        errors.append("move names an unknown id \"\(anchor)\".")
                        continue
                    }
                    if leftContainer { after.nodes[index].parent = nil }
                }
            case let .restyle(id, _):
                if !after.nodes.contains(where: { $0.id == id }), !after.edges.contains(where: { $0.id == id }) {
                    errors.append("restyle names an unknown id \"\(id)\".")
                }
            case let .fade(id, _):
                if !after.nodes.contains(where: { $0.id == id }), !after.edges.contains(where: { $0.id == id }) {
                    errors.append("fade names an unknown id \"\(id)\".")
                }
            case let .addToken(id, node, box, label):
                guard !after.ids.contains(id) else {
                    errors.append("The id \"\(id)\" is already on the board; pick a new id for the token.")
                    continue
                }
                guard let target = after.nodes.first(where: { $0.id == node }) else {
                    errors.append("add_token \"\(id)\" is for an unknown id \"\(node)\".")
                    continue
                }
                guard box != id, after.nodes.first(where: { $0.id == box })?.kind == .container else {
                    errors.append("add_token into \"\(box)\": it is not a container; create one with kind container.")
                    continue
                }
                after.nodes.append(DiagramNode(id: id, label: label ?? target.label, kind: .token, parent: box))
            case let .table(id, title, table, _):
                let ids = Set(table.objectIDs(id))
                after.nodes.removeAll { ids.contains($0.id) }
                after.nodes.append(DiagramNode(id: id, label: String(title.prefix(DrawValidator.maxLabelLength)),
                                              kind: .container, source: "table"))
                for child in table.objectIDs(id).dropFirst() {
                    after.nodes.append(DiagramNode(id: child, label: "", kind: .action, parent: id, source: "table"))
                }
            case let .code(id, language, lines, _):
                // A block redrawn with the same id replaces its rows, as the planner does.
                if let existing = after.nodes.first(where: { $0.id == id }),
                   existing.source == "code" || after.nodes.contains(where: { $0.id == "\(id)_1" && $0.parent == id }) {
                    after.nodes.removeAll { $0.parent == id && $0.id.hasPrefix(id + "_") }
                    for (index, line) in lines.enumerated() {
                        after.nodes.append(DiagramNode(id: "\(id)_\(index + 1)",
                                                       label: String(DrawPlanner.codeRowLabel(index + 1, line).prefix(60)),
                                                       kind: .action, parent: id, source: "code"))
                    }
                    continue
                }
                guard !after.ids.contains(id) else {
                    errors.append("The id \"\(id)\" is already on the board; pick a new id for the code.")
                    continue
                }
                after.nodes.append(DiagramNode(id: id, label: language, kind: .container, parent: nil, source: "code"))
                for (index, line) in lines.enumerated() {
                    after.nodes.append(DiagramNode(id: "\(id)_\(index + 1)",
                                                   label: String(DrawPlanner.codeRowLabel(index + 1, line).prefix(60)),
                                                   kind: .action, parent: id, source: "code"))
                }
            }
        }
        let baseline = Set(DrawValidator.validate(board.diagram).errors)
        // A value tracked by a token in a place belongs to the walk through its token and needs no edge.
        let tokened = Set(ops.compactMap { op -> String? in
            if case let .addToken(_, node, _, _) = op { return DrawValidator.noEdgeError(node) }
            return nil
        })
        errors += DrawValidator.validate(after.diagram).errors.filter { !baseline.contains($0) && !tokened.contains($0) }
        return (after, DrawValidation(errors: errors, unverified: unverified))
    }

    /// The node carries `DrawPlanner.unverifiedMarker`; not drawn as a note.
    public static let unverifiedNote = "unverified"

    /// A new node with no source gets the unverified marker unless the model annotated it. `markingUnverified` false for walk steps; `graphItems` draws items as small circles.
    public static func drawOperations(_ ops: [CollaborationOp], board: CollaborationBoard,
                                      markingUnverified: Bool = true, graphItems: Bool = false) -> [DrawOperation] {
        // The model's own annotations, before a long label's full text is added as one.
        let annotated = Set(ops.compactMap { op -> String? in
            if case let .annotate(id, _) = op { return id }
            return nil
        })
        let ordered = ordered(normalized(ops), board: board)
        var labels = Dictionary(board.nodes.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
        for op in ordered {
            if case let .createNode(id, label, _, _, _) = op { labels[id] = label }
            if case let .update(id, label) = op { labels[id] = label }
        }
        var out: [DrawOperation] = []
        var unverified: [String] = []
        for op in ordered {
            switch op {
            case let .createNode(id, label, kind, parent, source):
                let item = graphItems && kind == .action && !id.hasPrefix(CollaborationPrompt.codeLineIDPrefix)
                let drawn = item ? "item" : kind.rawValue
                out.append(DrawOperation(op: DrawOperation.createNode, id: id, label: label, kind: drawn,
                                         parent: parent))
                // A container box holds a walk's state; it makes no claim.
                if markingUnverified, kind != .note, kind != .container, kind != .token, source == nil,
                   !annotated.contains(id) {
                    unverified.append(id)
                }
            case let .connect(from, to, condition):
                out.append(DrawOperation(op: DrawOperation.connect, label: condition, from: from, to: to))
            case let .annotate(id, text):
                out.append(DrawOperation(op: DrawOperation.annotate, id: id, text: text))
            case let .update(id, label):
                out.append(DrawOperation(op: DrawOperation.update, id: id, label: label))
            case let .delete(id):
                out.append(DrawOperation(op: DrawOperation.delete, id: id))
            case let .move(id, target):
                var operation = DrawOperation(op: DrawOperation.move, id: id)
                // A walk shows the move, so a moved element travels to its new place.
                operation.travel = true
                switch target {
                case let .point(x, y): operation.x = x; operation.y = y
                case let .into(box): operation.into = box
                case let .nextTo(anchor): operation.nextTo = anchor
                case let .below(anchor): operation.below = anchor
                case let .before(member): operation.before = member
                case let .offset(anchor, dx, dy): operation.nextTo = anchor; operation.x = dx; operation.y = dy
                }
                out.append(operation)
            case let .restyle(id, style):
                out.append(DrawOperation(op: DrawOperation.restyle, id: id, style: style.rawValue))
            case let .fade(id, opacity):
                var operation = DrawOperation(op: DrawOperation.fade, id: id)
                operation.opacity = opacity
                out.append(operation)
            case let .addToken(id, node, box, label):
                // The chip carries the item's short name unless the model gave one.
                out.append(DrawOperation(op: DrawOperation.createNode, id: id,
                                         label: tokenLabel(label ?? labels[node] ?? node),
                                         kind: DiagramNode.Kind.token.rawValue, parent: box))
            case let .geometry(id, label, geometry):
                var operation = DrawOperation(op: DrawOperation.geometry, id: id, label: label)
                operation.geometry = geometry
                out.append(operation)
            case let .table(id, title, table, nextTo):
                var operation = DrawOperation(op: DrawOperation.table, id: id, label: title, nextTo: nextTo)
                operation.table = table
                out.append(operation)
            case let .code(id, language, lines, nextTo):
                var operation = DrawOperation(op: DrawOperation.code, id: id, label: language,
                                              text: lines.joined(separator: "\n"))
                operation.nextTo = nextTo
                out.append(operation)
            }
        }
        // Before the node deletes, so a marker is never set on a node the batch removes.
        let edgeIDs = Set(board.edges.map(\.id))
        let firstNodeDelete = out.firstIndex { operation in
            operation.op == DrawOperation.delete && !edgeIDs.contains(operation.id ?? "")
        } ?? out.endIndex
        out.insert(contentsOf: unverified.map {
            DrawOperation(op: DrawOperation.restyle, id: $0, style: DrawPlanner.unverifiedMarker)
        }, at: firstNodeDelete)
        return out
    }
}

/// A protocol so tests use a fake.
public protocol CollaborationModel: Sendable {
    func answer(system: String, messages: [ConversationMessage]) async throws -> String
}

/// Asks, validates, asks once more with the errors, and draws what is valid.
public struct CollaborationRunner: Sendable {
    public static let journalAuthor = BoardContext.Author.collaboration.rawValue

    public enum Outcome: Equatable, Sendable {
        /// The edits were drawn. `attempts` is 1, or 2 after a fix-up.
        case drawn(DrawOutcome, attempts: Int)
        case nothingToChange(attempts: Int)
        /// Two invalid answers, the second still invalid after dropping unknown ids; nothing drawn.
        case rejected(errors: [String])
        /// The explain step added the drawing and there is no process; nothing drawn, no fallback.
        case skipped(reason: String)
        case failed(String)
    }

    private let model: any CollaborationModel
    private let drawer: any CanvasDrawing
    private let trace: @Sendable (String) -> Void
    private let speak: @Sendable (String) -> Void
    /// A step script records its start state from it once the drawing has landed.
    private let liveDocument: (@Sendable () async -> CanvasDocument?)?
    /// So "animate it" or "start over" replays without a model call.
    private let scripts: WalkScriptStore
    /// Examples are rendered without a second-model review.
    private let exampleWriter: ExampleWriterModel?
    /// A run of an old turn keeps no script and no example record.
    private let owns: @Sendable () -> Bool

    /// So the person is not left waiting for a sketch that will not come.
    public static let nothingDrawnLine = "I couldn't put that on the whiteboard; here's the idea in words."
    public static let walkSkippedLine = "The example is on the whiteboard, but I couldn't step through it this time."

    public init(model: any CollaborationModel, drawer: any CanvasDrawing,
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) },
                speak: @escaping @Sendable (String) -> Void = { _ in },
                liveDocument: (@Sendable () async -> CanvasDocument?)? = nil,
                scripts: WalkScriptStore = WalkScriptStore(),
                exampleWriter: ExampleWriterModel? = nil,
                owns: @escaping @Sendable () -> Bool = { true }) {
        self.exampleWriter = exampleWriter
        self.owns = owns
        self.model = model
        self.drawer = drawer
        self.trace = trace
        self.speak = speak
        self.liveDocument = liveDocument
        self.scripts = scripts
    }

    public func run(_ input: CollaborationInput) async -> Outcome {
        await runWithScript(input).outcome
    }

    /// On a process request the step script comes back too, checked against the board the drawing leaves; a start over replays the stored script.
    /// The reply held past its gist for this walk is dropped when the walk has steps, and said when it has none.
    public func runWithScript(_ input: CollaborationInput) async -> (outcome: Outcome, script: WalkScript?) {
        let result = await drawWithScript(input)
        if let held = PresentationSkillRegistry.shared.endWalk(PresentationSkillRegistry.whiteboardWalk,
                                                               turn: input.request.operationID,
                                                               failed: result.script?.steps.isEmpty != false) {
            speak(held)
        }
        return result
    }

    private func drawWithScript(_ input: CollaborationInput) async -> (outcome: Outcome, script: WalkScript?) {
        if input.stepwise, input.startOver, let stored = scripts.script(for: input.scriptKey) {
            trace("collaboration: walk replayed from the stored script steps=\(stored.steps.count); no model call")
            return (.nothingToChange(attempts: 0), stored)
        }
        let board = CollaborationBoard(view: input.view, decisionIDs: input.decisionIDs,
                                       containerIDs: input.containerIDs, walk: input.walk, tokenIDs: input.tokenIDs)
        // A rewalk after an edit sees the previous walk's lines; adding code over a walked example is not a rewalk.
        let addsCode = input.request.explanation.map(CollaborationPrompt.wantsCode) == true
            && !board.nodes.contains { $0.id.contains(CollaborationPrompt.codeLineIDPrefix) }
        if input.stepwise, addsCode, !input.drawing.isNew {
            trace("collaboration: code layer over the drawing already there; the example is not drawn again")
        }
        let previousWalk: [String]? = input.stepwise && !input.drawing.isNew && !addsCode
            ? scripts.script(for: input.scriptKey).map { stored in
                stored.steps.map { WalkScript.keepingCues($0.narration, naming: []) }.filter { !$0.isEmpty }
            } : nil
        let rerun = !(previousWalk ?? []).isEmpty
        // New drawing: call 1 returns the example as data, call 2 draws it with steps. An existing drawing is the example.
        var way = input.stepwise ? input.request.explanation : nil
        var example: Any?
        /// From call 1 on a new drawing; the stored one on an existing drawing.
        var record: ExampleRecord?
        if let explanation = way {
            if input.drawing.isNew || board.nodes.isEmpty {
                switch await exampleData(input, explanation) {
                case let .example(object):
                    example = object
                    record = ExampleRecord.parse(object).flatMap { $0.steps.isEmpty ? nil : $0 }
                    if let record {
                        TraceEvents.decision("example_written", ["kind": .string(String(describing: record.kind)),
                                                                 "frames": .int(record.steps.count)])
                    } else {
                        TraceEvents.decision("plan_parse_failed", ["stage": .string("example_record"),
                                                                   "reason": .string("no_steps")])
                    }
                case let .notAProcess(reason):
                    // A drawing the person did not ask for is not drawn when there is no process.
                    TraceEvents.decision("walk_skipped", ["reason": .string("not_a_process"),
                                                          "forced": .bool(explanation.forced),
                                                          "added_by_explain": .bool(input.request.drawingAddedByExplain)])
                    if input.request.drawingAddedByExplain {
                        trace("collaboration: explain way skipped: not a process (\(reason)); the drawing was added "
                              + "by the explain step, so nothing is drawn")
                        return (.skipped(reason: "not a process: \(reason)"), nil)
                    }
                    trace("collaboration: explain way skipped: not a process (\(reason)); drawn without a walk")
                    // A walk the plan promised but cannot play is corrected in one line.
                    if explanation.forced {
                        trace("collaboration: explain way promised walk skipped; said the correction")
                        speak(Self.walkSkippedLine)
                    }
                    var plain = input
                    plain.stepwise = false
                    return await drawWithScript(plain)
                case .none: way = nil
                case let .failed(reason):
                    trace("collaboration: explain way example failed (\(reason)); no picture, no drawing model call")
                    TraceEvents.decision("plan_parse_failed", ["stage": .string("example"), "reason": .string("example_failed")])
                    TraceEvents.decision("walk_skipped", ["reason": .string("example_failed")])
                    speak("I couldn't read the generated example, so its walkthrough hasn't played.")
                    return (.skipped(reason: "example form failed: \(reason)"), nil)
                }
            } else {
                trace("collaboration: explain way \(explanation.main.rawValue) over the drawing as it is")
                // The code layer gets the stored record rather than recomputing the example.
                record = scripts.script(for: input.scriptKey)?.record
                trace("example record " + (record.map { "loaded key=\(input.scriptKey) steps=\($0.steps.count)" }
                    ?? "none stored key=\(input.scriptKey); the walk reads the drawing as it is"))
            }
        }
        var system = CollaborationPrompt.system(for: input, way: way, example: example != nil, rerun: rerun)
        if example == nil, record != nil, way != nil { system += "\n" + CollaborationPrompt.storedRecordRule }
        if example != nil, record != nil, way != nil { system += "\n" + CollaborationPrompt.recordStepsRule }
        if rerun { trace("collaboration: walk rerun with the previous walk steps=\(previousWalk?.count ?? 0)") }
        let isNew = input.drawing.isNew
        let idPrefix = DrawingNamespace.prefix(for: input.request.operationID ?? UUID())
        let reservedIDs = Set(input.request.reservedParts.map(\.id))
        /// The model's own ids on a new diagram, renamed under `idPrefix`.
        var createdIDs = Set<String>()
        if isNew { trace("collaboration: drawing a new diagram beside \(CollaborationPrompt.drawingNames(board).count) existing") }
        var messages = [ConversationMessage(role: .user, text: CollaborationPrompt.userMessage(
            input, example: example ?? record?.jsonObject, previousWalk: previousWalk))]
        var lastErrors: [String] = []
        // A fix-up answered with a plain array keeps the first answer's steps.
        var drafts: [WalkScript.Draft]?
        var lastAnswer = ""
        /// The answer's `start_say` and `changed` (walk tokens).
        var extras: (startSay: String?, changed: String?) = (nil, nil)
        /// The drawing and steps were compiled from the record, with no drawing model call.
        var compiled = false
        var boardRecord = isNew ? record?.prefixed(idPrefix) : record
        func script(after ops: [CollaborationOp]) async -> WalkScript? {
            guard input.stepwise, var current = drafts else { return nil }
            let start = CollaborationPlan.simulated(ops, on: board).after
            var built = WalkScript.build(current, drawingID: input.drawingID, after: start)
            // One repair round: unreadable steps, and on an explanation way steps failing replay, go back with their errors.
            var problems: [String] = []
            if current.contains(where: { !$0.errors.isEmpty }) {
                trace("collaboration: walk steps have op errors; asking once for corrected steps "
                      + "problems=\(built.problems.joined(separator: " | "))")
                problems = built.problems
            }
            // A step moving a node with edges into a container goes back with the token fix.
            let structure = CollaborationPlan.structureMoves(current, from: start)
            if !structure.isEmpty {
                trace("collaboration: walk steps move structure nodes; asking once for tokens "
                      + "problems=\(structure.joined(separator: " | "))")
                problems += structure
            }
            if way != nil {
                let replay = CollaborationPlan.replayProblems(current, from: start)
                    + CollaborationPlan.checksProblems(current, example: example, prefix: isNew ? idPrefix : "")
                if !replay.isEmpty {
                    trace("collaboration: explain way replay check failed; asking once for corrected steps "
                          + "problems=\(replay.joined(separator: " | "))")
                    problems += replay
                }
            }
            // The walk's places against the record.
            if let boardRecord {
                let states = CollaborationPlan.placeStates(
                    start: isNew ? [:] : addsCode ? boardRecord.startState : input.walk.holds, ops: ops,
                    drafts: current)
                let findings = boardRecord.conformance(walk: states)
                let mismatched = Set(findings.compactMap(\.step))
                let changing = Set(boardRecord.places.map(\.id))
                var number = 0
                var last = Dictionary(uniqueKeysWithValues: changing.map { ($0, boardRecord.startState[$0] ?? []) })
                for state in states {
                    let projected = Dictionary(uniqueKeysWithValues: changing.map { ($0, state[$0] ?? []) })
                    guard projected != last else { continue }
                    last = projected
                    number += 1
                    if !mismatched.contains(number) { trace("walk conformance step=\(number) ok") }
                }
                for finding in findings {
                    trace("walk conformance " + (finding.step.map { "step=\($0) " } ?? "")
                          + "mismatch \(finding.traceDetail)")
                }
                if !findings.isEmpty, !compiled, !addsCode { problems += findings.map(\.message) }
                // A code walk's steps that name a record state must reach it.
                if addsCode, states.count == current.count {
                    let tagged = current.indices.filter { current[$0].state != nil }
                    let code = tagged.map { ExampleRecord.CodeStep(stateRef: current[$0].state, state: states[$0]) }
                    let codeFindings = boardRecord.codeConformance(code)
                    for (position, index) in tagged.enumerated() {
                        let bad = codeFindings.contains { $0.step == position + 1 }
                        trace("code walk conformance step=\(index + 1) state_ref=\(current[index].state ?? 0) "
                              + (bad ? "mismatch" : "ok"))
                    }
                    if tagged.isEmpty { trace("code walk conformance none: no step names a record state") }
                    for finding in codeFindings where finding.step == nil || finding.place == nil {
                        trace("code walk conformance mismatch \(finding.message.prefix(160))")
                    }
                    if !codeFindings.isEmpty, !compiled { problems += codeFindings.map(\.message) }
                }
                // No step may claim a relation the record does not have.
                let claims = boardRecord.relationClaims(current.map(\.narration).joined(separator: " "))
                if !claims.isEmpty {
                    trace("walk narration claims n=\(claims.count) first=\(claims[0].message.prefix(120))")
                    if !compiled { problems += claims.map(\.message) }
                }
            }
            if !problems.isEmpty, compiled {
                trace("collaboration: compiled walk problems=\(problems.joined(separator: " | ")); no repair call")
            } else if !problems.isEmpty, !ExampleChecks.strict {
                trace("collaboration: walk step repair skipped strict=no call=repairedSteps problems="
                      + problems.joined(separator: " | ").prefix(300))
            } else if !problems.isEmpty {
                if var repaired = await repairedSteps(problems, start: start, after: lastAnswer) {
                    if isNew {
                        repaired = CollaborationPlan.namespaced([], steps: repaired, prefix: idPrefix,
                                                                keeping: reservedIDs, created: createdIDs).steps
                            ?? repaired
                    }
                    let single = CollaborationPlan.oneTokenPerItem(ops, steps: repaired)
                    for note in single.notes { trace("walk token add→move " + note) }
                    current = single.steps ?? repaired
                    built = WalkScript.build(current, drawingID: input.drawingID, after: start)
                }
            }
            if let liveDocument, let document = await liveDocument() {
                built = built.recordingStart(from: document)
                // Over a drawing already walked the board shows the walk's end; reset to the record's start.
                if !isNew, let boardRecord {
                    built = built.resettingTo(start: boardRecord.startState, in: document)
                    trace("walk reset from record start places=\(boardRecord.startState.count)"
                          + " items=\(boardRecord.startState.values.joined().count) code=\(addsCode ? "yes" : "no")")
                }
            }
            // The start line, said before step 1: the model's `start_say`, else the example's `start`.
            var startLine = extras.startSay
            // The record's `opening` names the example in plain words; bare `start` is the fallback.
            if startLine == nil, !(addsCode && boardRecord != nil),
               let opening = record?.opening ?? ((example as? [String: Any])?["opening"] as? String) {
                startLine = opening
            }
            if startLine == nil, !(addsCode && boardRecord != nil),
               let sentence = (example as? [String: Any])?["start"] as? String {
                startLine = sentence
            }
            if let line = startLine {
                built.startLine = WalkScript.checkedNarration(line, on: start)
            }
            // What changed since the previous walk.
            if rerun, let changed = extras.changed.map(WalkScript.tidied), !changed.isEmpty {
                built.changed = WalkScript.keepingCues(changed, naming: [])
                trace("walk rerun changed=\(built.changed ?? "")")
                // On the drawing's first structural node, not on a token or a place.
                if let anchor = start.nodes.first(where: {
                    $0.kind == .action || $0.kind == .decision || $0.kind == .end
                })?.id {
                    let note = DrawOperation(op: DrawOperation.annotate, id: anchor,
                                             text: "What changed: " + (built.changed ?? ""))
                    let wrote = await drawer.draw([note]).wrote
                    trace("walk rerun changed note anchor=\(anchor) wrote=\(wrote)")
                }
            } else if rerun {
                trace("walk rerun changed=none; the answer had no changed line")
            }
            // The walk is named by its request's first line; a rewrite puts its note on later lines.
            let named = input.request.question.split(separator: "\n", maxSplits: 1).first
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            if !named.isEmpty { built.label = named }
            built.way = way?.main
            built.record = boardRecord
            built.exampleNamespace = isNew ? idPrefix : scripts.script(for: input.scriptKey)?.exampleNamespace
            if !addsCode, let boardRecord, boardRecord.primitives == nil, boardRecord.kind == .state,
               let final = boardRecord.steps.last?.state,
               !final.isEmpty {
                built = built.settlingLastStep(to: final)
                trace("walk final state settled places=\(final.count) items=\(final.values.joined().count)")
            }
            if let boardRecord {
                trace("example record stored key=\(input.scriptKey) steps=\(boardRecord.steps.count)")
            }
            trace("collaboration: walk script steps=\(built.steps.count) of=\(current.count) reset=\(built.reset.count)"
                  + (built.problems.isEmpty ? "" : " problems=\(built.problems.joined(separator: " | "))"))
            guard built.isPlayable else {
                trace("collaboration: walk script not adopted; no step changes the drawing")
                TraceEvents.decision("walk_skipped", ["reason": .string("collaboration_not_adopted")])
                return nil
            }
            // An old turn's script is not kept and its record is not the board's example.
            guard owns() else {
                trace("walk result dropped part=record key=\(input.scriptKey) reason=stale_turn")
                return built
            }
            // A replay says its start line again, not what changed.
            var stored = built
            stored.changed = nil
            scripts.remember(stored, for: input.scriptKey)
            if let boardRecord, let subject = input.request.teachingExample,
               let boardID = UUID(uuidString: input.scriptKey.split(separator: "#").first.map(String.init) ?? "") {
                PresentationSkillRegistry.shared.notePackExample(boardRecord, requested: subject, board: boardID,
                                                                 surface: input.drawingID)
            }
            return built
        }
        func repairedSteps(_ problems: [String], start: CollaborationBoard, after answer: String) async
            -> [WalkScript.Draft]? {
            let repair = messages + [
                ConversationMessage(role: .assistant, text: answer),
                ConversationMessage(role: .user, text: CollaborationPrompt.stepFixUp(problems, board: start)),
            ]
            do {
                let fixed = try await model.answer(system: system, messages: repair)
                saveRawOutput(fixed, scriptKey: input.scriptKey)
                guard let steps = WalkScript.parseAnswer(fixed).steps, !steps.isEmpty else {
                    trace("collaboration: walk step repair had no steps; keeping the first steps")
                    return nil
                }
                let left = steps.reduce(0) { $0 + $1.errors.count }
                trace("collaboration: walk steps repaired steps=\(steps.count) op_errors=\(left)")
                return steps
            } catch {
                trace("collaboration: walk step repair failed error=\(error.localizedDescription)")
                return nil
            }
        }
        // A record with no connections is drawn and walked from the record; no drawing model call.
        if isNew, input.stepwise, let record, let explanation = way, !CollaborationPrompt.wantsCode(explanation) {
            if let made = CollaborationPlan.compiled(record) {
                createdIDs.formUnion(CollaborationPlan.createdIDs(made.ops, steps: made.drafts, prefix: idPrefix,
                                                                  keeping: reservedIDs))
                let spaced = CollaborationPlan.namespaced(made.ops, steps: made.drafts, prefix: idPrefix,
                                                          keeping: reservedIDs, created: createdIDs)
                let validation = CollaborationPlan.validate(spaced.ops, on: board)
                // A form's drawing is drawn as compiled; what the planner cannot place it skips.
                if !validation.errors.isEmpty, record.primitives != nil {
                    trace("walk compile errors traced only errors=\(validation.errors.joined(separator: " | ").prefix(400))")
                }
                if validation.errors.isEmpty || record.primitives != nil {
                    compiled = true
                    drafts = spaced.steps
                    let operations = CollaborationPlan.drawOperations(spaced.ops, board: board, markingUnverified: false,
                                                                      graphItems: true)
                    let outcome = await drawer.draw(operations)
                    trace("walk compiled from record steps=\(made.drafts.count) "
                          + "beats=\(record.steps.reduce(0) { $0 + $1.moves.count }) model_call=skipped "
                          + "ops=\(operations.count) wrote=\(outcome.wrote)")
                    let first = outcome.wrote ? await script(after: spaced.ops) : nil
                    // Drawn from the first streamed record; the walk grows as the writer streams.
                    if let first, record.primitives != nil,
                       let growth = ExampleWriterTasks.shared.growth(input.request.operationID),
                       growth.state.record != nil {
                        let state = growth.state
                        let latest = state.record
                        if !state.finished || (latest?.steps.count ?? 0) > record.steps.count
                            || latest?.takeaway != record.takeaway || latest?.reason != record.reason {
                            trace("example stream first picture drawn steps=\(record.steps.count)"
                                  + " ms_from_turn_end=\(TurnEndClock.msSinceTurnEnd().map(String.init) ?? "none")")
                            let startDocument = await liveDocument?()
                            growWalk(first, growth: growth, from: record, drawnOps: spaced.ops, board: board,
                                     input: input, idPrefix: idPrefix, reservedIDs: reservedIDs,
                                     startDocument: startDocument)
                        }
                    }
                    return (.drawn(outcome, attempts: 1), first)
                }
                trace("walk compile invalid errors=\(validation.errors.joined(separator: " | ")); "
                      + "drawing model call as before")
            } else if record.primitives != nil {
                trace("walk compile skipped: the form has no step; no picture, no drawing model call")
                return (.skipped(reason: "example form has no step"), nil)
            } else {
                trace("walk compile skipped: the record has connections, a place problem or unreplayable moves; "
                      + "drawing model call as before")
            }
        }
        // The code layer over a walked record: the model writes only the code and the line map; the spoken line is the lit row by construction.
        if input.stepwise, addsCode, !isNew, let boardRecord, boardRecord.kind == .state, !boardRecord.steps.isEmpty,
           let map = await codeLineMap(input, record: boardRecord) {
            let codeID = "code"
            compiled = true
            drafts = CollaborationPlan.compiledCode(record: boardRecord, map: map, codeID: codeID)
            let codeReset = scripts.script(for: input.scriptKey)?.reset ?? []
            if !codeReset.isEmpty {
                let wrote = await drawer.draw(codeReset).wrote
                trace("code layer reset to the record's start ops=\(codeReset.count) wrote=\(wrote)")
            }
            let ops: [CollaborationOp] = [.code(id: codeID, language: "python", lines: map.lines, nextTo: nil)]
            var operations = CollaborationPlan.drawOperations(ops, board: board, markingUnverified: false, graphItems: true)
            if let anchor = boardRecord.places.first?.id {
                for index in operations.indices where operations[index].op == DrawOperation.code {
                    operations[index].nextTo = anchor
                }
            }
            let outcome = await drawer.draw(operations)
            for entry in map.map where entry.move != nil {
                trace("code line said=\(entry.line) lit=\(codeID)_\(entry.line) step=\(entry.step) move=\(entry.move ?? 0)")
            }
            trace("code walk compiled from record steps=\(boardRecord.steps.count) beats="
                  + "\(boardRecord.steps.reduce(0) { $0 + $1.moves.count + 1 }) lines=\(map.lines.count) wrote=\(outcome.wrote)")
            return (.drawn(outcome, attempts: 1), outcome.wrote ? await script(after: ops) : nil)
        }
        for attempt in 1...2 {
            let answer: String
            do {
                answer = try await model.answer(system: system, messages: messages)
                lastAnswer = answer
                saveRawOutput(answer, scriptKey: input.scriptKey)
            } catch {
                trace("collaboration: model failed attempt=\(attempt) error=\(error.localizedDescription)")
                nothingDrawn(input)
                return (.failed(error.localizedDescription), nil)
            }
            let parsed: (ops: [CollaborationOp], errors: [String], steps: [WalkScript.Draft]?)
            if input.stepwise {
                parsed = WalkScript.parseAnswer(answer)
                let found = WalkScript.extras(in: answer)
                extras = (found.startSay ?? extras.startSay, found.changed ?? extras.changed)
                if parsed.steps == nil, drafts != nil {
                    trace("collaboration: answer had no steps attempt=\(attempt); keeping the earlier answer's steps")
                }
                drafts = parsed.steps ?? drafts
            } else {
                let plain = CollaborationOp.parse(answer)
                parsed = (plain.ops, plain.errors, nil)
            }
            var ops = parsed.ops
            if isNew {
                // The model's ids live under this drawing's prefix, so they never collide.
                createdIDs.formUnion(CollaborationPlan.createdIDs(ops, steps: drafts, prefix: idPrefix,
                                                                  keeping: reservedIDs))
                let spaced = CollaborationPlan.namespaced(ops, steps: drafts, prefix: idPrefix, keeping: reservedIDs,
                                                          created: createdIDs)
                ops = spaced.ops
                drafts = spaced.steps
                extras.startSay = extras.startSay.map {
                    CollaborationPlan.namespacedNarration($0, prefix: idPrefix, created: createdIDs)
                }
            }
            // One token per item.
            if input.stepwise {
                let single = CollaborationPlan.oneTokenPerItem(ops, steps: drafts)
                ops = single.ops
                drafts = single.steps
                for note in single.notes { trace("walk token add→move " + note) }
            }
            // Over a walked drawing, the stored reset restores the example's start; the code answer only adds code.
            let codeReset = addsCode && !isNew ? (scripts.script(for: input.scriptKey)?.reset ?? []) : []
            if !codeReset.isEmpty {
                let before = ops.count
                ops = ops.filter { op in
                    switch op {
                    case .code, .annotate: true
                    case let .createNode(_, _, kind, _, _): kind == .note
                    default: false
                    }
                }
                if ops.count != before {
                    trace("code layer: dropped \(before - ops.count) op(s) that redraw or move the example; "
                          + "the stored reset puts it back")
                }
            }
            let stateWalk = way?.main == .stateWalk
            var validation = CollaborationPlan.validate(ops, on: board)
            lastErrors = parsed.errors + CollaborationPrompt.exampleEdgeErrors(
                validation.errors, example: example, prefix: isNew ? idPrefix : "")
            if stateWalk { lastErrors += CollaborationPlan.stateWalkProblems(ops) }
            // A new diagram leaves existing drawings alone.
            let touching: (ops: [CollaborationOp], errors: [String]) = isNew
                ? CollaborationPlan.touchingExisting(ops, on: board) : ([], [])
            lastErrors += touching.errors
            // A new diagram that drew nothing is asked once more.
            if isNew, ops.isEmpty, lastErrors.isEmpty, attempt == 1, !ExampleChecks.strict {
                trace("collaboration: new diagram came back empty; retry skipped strict=no call=empty_diagram_retry")
            }
            if isNew, ops.isEmpty, lastErrors.isEmpty, attempt == 1, ExampleChecks.strict {
                trace("collaboration: new diagram came back empty attempt=\(attempt); asking once more")
                messages.append(ConversationMessage(role: .assistant, text: answer))
                messages.append(ConversationMessage(role: .user,
                                                    text: CollaborationPrompt.mustDraw(stepwise: input.stepwise)))
                continue
            }
            if !lastErrors.isEmpty {
                trace("collaboration: invalid attempt=\(attempt) errors=\(lastErrors.joined(separator: " | "))")
                if attempt == 1, !ExampleChecks.strict {
                    trace("collaboration: fix-up skipped strict=no call=fix_up; invalid ops dropped")
                }
                guard attempt == 2 || !ExampleChecks.strict else {
                    messages.append(ConversationMessage(role: .assistant, text: answer))
                    var fixUp = CollaborationPrompt.fixUp(lastErrors, board: isNew ? nil : board,
                                                          stepwise: input.stepwise)
                    if isNew {
                        fixUp += ops.isEmpty ? " " + CollaborationPrompt.mustDraw(stepwise: input.stepwise)
                            : CollaborationPrompt.newDrawingFixUp(taken: board)
                    }
                    messages.append(ConversationMessage(role: .user, text: fixUp))
                    continue
                }
                // After the fix-up: drop edits naming unknown ids (and, on a new diagram, edits touching existing drawings) and draw what is valid.
                var candidates = isNew ? ops.filter { !touching.ops.contains($0) } : ops
                if stateWalk { candidates = CollaborationPlan.droppingFlowchart(candidates) }
                let (kept, dropped) = CollaborationPlan.droppingUnknownIDs(
                    candidates, on: isNew ? CollaborationBoard() : board)
                let rest = CollaborationPlan.validate(kept, on: board)
                guard !kept.isEmpty, rest.errors.isEmpty else {
                    // A process over an existing drawing: its valid steps still play.
                    if !isNew, let walk = await script(after: []) {
                        trace("collaboration: drawing edits rejected after fix-up; steps kept over the board as it is")
                        return (.nothingToChange(attempts: attempt), walk)
                    }
                    break
                }
                trace("collaboration: dropped \(dropped.count + parsed.errors.count) invalid op(s) attempt=\(attempt) "
                      + "dropped=\(dropped.map { "\($0)" }.joined(separator: " | "))")
                ops = kept
                validation = rest
            }
            guard !ops.isEmpty else {
                if isNew {
                    // Asked twice: the caller falls back to an island.
                    trace("collaboration: new diagram still empty attempt=\(attempt); nothing drawn")
                    return (.nothingToChange(attempts: attempt), nil)
                }
                trace("collaboration: nothing to change attempt=\(attempt)")
                // "Animate it" on a drawing already there: steps only.
                return (.nothingToChange(attempts: attempt), await script(after: []))
            }
            // A state walk's items are states, not source claims; nothing is drawn dashed.
            if !codeReset.isEmpty {
                let wrote = await drawer.draw(codeReset).wrote
                trace("code layer reset to the record's start ops=\(codeReset.count) wrote=\(wrote)")
            }
            var operations = CollaborationPlan.drawOperations(ops, board: board, markingUnverified: !stateWalk,
                                                              graphItems: stateWalk)
            // A code block with no `next_to` goes beside the record's first place.
            if let anchor = boardRecord?.places.first?.id ?? board.nodes.first(where: { $0.kind == .container })?.id {
                for index in operations.indices where operations[index].op == DrawOperation.code
                    && operations[index].nextTo == nil {
                    operations[index].nextTo = anchor
                }
            }
            let outcome = await drawer.draw(operations)
            let tokens = ops.compactMap { op -> String? in
                if case let .addToken(id, node, box, _) = op { return "\(id) for=\(node) into=\(box)" }
                return nil
            }
            if !tokens.isEmpty { trace("walk token add start count=\(tokens.count) " + tokens.joined(separator: "; ")) }
            trace("collaboration: drew attempt=\(attempt) ops=\(operations.count) wrote=\(outcome.wrote) "
                  + "unverified=\(validation.unverified.joined(separator: ","))" + (isNew ? " drawing=new" : ""))
            return (.drawn(outcome, attempts: attempt), outcome.wrote ? await script(after: ops) : nil)
        }
        trace("collaboration: rejected after fix-up; nothing drawn")
        nothingDrawn(input)
        return (.rejected(errors: lastErrors), nil)
    }

    /// Said only when the drawing was the answer; otherwise trace only.
    private func nothingDrawn(_ input: CollaborationInput) {
        guard input.request.drawingIsAnswer else {
            trace("collaboration: nothing drawn beside the turn's answer; not said")
            return
        }
        speak(Self.nothingDrawnLine)
    }

    /// The example as JSON for the island's author, or the writer's word that there is no process.
    public func exampleJSON(_ input: CollaborationInput, _ explanation: Decide.Explanation) async -> WalkExample? {
        switch await exampleData(input, explanation) {
        case let .example(object):
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
                return nil
            }
            return String(data: data, encoding: .utf8).map(WalkExample.json)
        case let .notAProcess(reason):
            return .notAProcess(reason: reason)
        case .none, .failed:
            return nil
        }
    }

    /// One small call, at most 6 s.
    func fillReasonTakeaway(_ object: inout [String: Any], needsReason: Bool, needsTakeaway: Bool) async {
        guard let call = SourceAnswerWriterHook.shared.current,
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            trace("example fields not filled reason=no stronger route")
            return
        }
        let system = "You read one worked example of an idea, as JSON. Write only what is asked, from the example's own"
            + " items and steps, in plain sentences.\nREASON: <why the idea needs these steps and not fewer, or why it"
            + " works, in one or two sentences>\nTAKEAWAY: <the one sentence the learner keeps>"
        let started = Date()
        let task = Task { try? await call(system, json) }
        let timeout = Task { try? await sleepWithoutStalling(for: .seconds(6)); task.cancel() }
        let reply = await task.value
        timeout.cancel()
        var filled: [String] = []
        for raw in (reply?.text ?? "").split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if needsReason, line.uppercased().hasPrefix("REASON:") {
                object["reason"] = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                filled.append("reason")
            } else if needsTakeaway, line.uppercased().hasPrefix("TAKEAWAY:") {
                object["takeaway"] = String(line.dropFirst(9)).trimmingCharacters(in: .whitespaces)
                filled.append("takeaway")
            }
        }
        trace("example fields filled fields=\(filled.isEmpty ? "none" : filled.joined(separator: ","))"
              + " model=\(reply?.model ?? "none") ms=\(Int(Date().timeIntervalSince(started) * 1000))")
    }

    /// Grows a walk started on a streamed prefix as later records arrive. No step plays before its record is here.
    private func growWalk(_ first: WalkScript, growth: ExampleGrowth, from record: ExampleRecord,
                          drawnOps: [CollaborationOp], board: CollaborationBoard, input: CollaborationInput,
                          idPrefix: String, reservedIDs: Set<String>, startDocument: CanvasDocument?) {
        let drawing = first.drawingID
        WalkScriptGrowth.shared.begin(drawing: drawing, token: idPrefix, script: first)
        let drawer = self.drawer
        let owns = self.owns
        let scripts = self.scripts
        let trace = self.trace
        Task {
            var count = record.steps.count
            var drawn = drawnOps
            var current = first
            while true {
                let (next, finished) = await growth.next(after: count)
                if let next, let made = CollaborationPlan.compiled(next) {
                    let created = CollaborationPlan.createdIDs(made.ops, steps: made.drafts, prefix: idPrefix,
                                                               keeping: reservedIDs)
                    let spaced = CollaborationPlan.namespaced(made.ops, steps: made.drafts, prefix: idPrefix,
                                                              keeping: reservedIDs, created: created)
                    let extra = spaced.ops.filter { !drawn.contains($0) }
                    if !extra.isEmpty {
                        let operations = CollaborationPlan.drawOperations(extra, board: board, markingUnverified: false,
                                                                          graphItems: true)
                        let wrote = await drawer.draw(operations).wrote
                        trace("example stream drawing grew ops=\(extra.count) wrote=\(wrote)")
                        drawn += extra
                    }
                    let start = CollaborationPlan.simulated(spaced.ops, on: board).after
                    var script = WalkScript.build(spaced.steps ?? [], drawingID: input.drawingID, after: start)
                    if let startDocument { script = script.recordingStart(from: startDocument) }
                    script.startLine = current.startLine
                    script.label = current.label
                    script.way = current.way
                    script.exampleNamespace = current.exampleNamespace
                    script.record = next.prefixed(idPrefix)
                    if script.steps.count >= current.steps.count {
                        current = script
                        WalkScriptGrowth.shared.update(drawing: drawing, token: idPrefix, script: script,
                                                       finished: finished)
                        trace("example stream walk grew steps=\(script.steps.count) final=\(finished ? "yes" : "no")"
                              + " takeaway=\(next.takeaway == nil ? "no" : "yes")")
                    } else {
                        trace("example stream walk kept steps=\(current.steps.count); record gave \(script.steps.count)")
                    }
                    count = max(count, next.steps.count)
                } else if let next {
                    trace("example stream record steps=\(next.steps.count) did not compile; walk keeps its steps")
                    count = max(count, next.steps.count)
                }
                if finished || Task.isCancelled {
                    WalkScriptGrowth.shared.update(drawing: drawing, token: idPrefix, script: current, finished: true)
                    var stored = current
                    stored.changed = nil
                    if owns() {
                        scripts.remember(stored, for: input.scriptKey)
                    } else {
                        trace("walk result dropped part=record key=\(input.scriptKey) reason=stale_turn")
                    }
                    trace("example stream walk done steps=\(current.steps.count)")
                    return
                }
            }
        }
    }

    enum ExampleData {
        /// One concrete example as JSON data.
        case example([String: Any])
        /// The writer says the question has no process to walk.
        case notAProcess(String)
        /// The model failed or gave no items.
        case none
        /// No example form could be read; the turn goes on without a picture.
        case failed(String)
    }

    /// `notAProcess` when the writer answers `"applies": false`.
    private func exampleData(_ input: CollaborationInput, _ explanation: Decide.Explanation) async -> ExampleData {
        // The six-primitive form is the default; one writer task per turn serves whiteboard and island.
        if ExampleFormMode.current == .primitives {
            let runner = self
            let task = ExampleWriterTasks.shared.task(op: input.request.operationID,
                                                      from: input.request.place == .island ? "island" : "whiteboard") {
                await runner.primitivesOutcome(input, explanation)
            }
            // A whiteboard walk starts on the first streamed record; the island's exchange walk reads the finished record.
            let streams = input.request.place != .island && explanation.main != .sequence && input.stepwise
            let outcome: ExampleOutcome
            if streams, let first = await ExampleWriterTasks.shared.firstOutcome(input.request.operationID) {
                outcome = first
            } else {
                outcome = await task.value
            }
            switch outcome {
            case let .record(record):
                // The island's exchange walk maps the same form onto parties and messages; no second writer runs.
                guard explanation.main == .sequence else { return .example(record.jsonObject) }
                guard let form = record.primitives else { return .example(record.jsonObject) }
                let mapped = form.exchangeRecord()
                if let exchange = mapped.record {
                    trace("example form=primitives exchange=mapped parties=\(exchange.parties.count)"
                          + " messages=\(exchange.messages.count) steps=\(exchange.steps.count)"
                          + (mapped.reason.isEmpty ? "" : " notes=\(mapped.reason)"))
                    return .example(exchange.jsonObject)
                }
                // A sequence form with no two parties sending to each other falls back to the mould writer.
                trace("example form=primitives exchange=unmapped reason=\(mapped.reason) fallback=moulds")
            case let .notAProcess(reason): return .notAProcess(reason)
            case let .failed(reason): return .failed(reason)
            }
        }
        do {
            let system = CollaborationPrompt.exampleSystem(explanation)
            var messages = [ConversationMessage(role: .user,
                                                text: CollaborationPrompt.userMessage(input, forExampleWriter: true))]
            // One writer, the authoring route, for every user.
            let writer = exampleWriter?.model ?? model
            let writerName = await exampleWriter?.name() ?? "authoring"
            let writerEffort = await exampleWriter?.effort() ?? "default"
            let traceLine = self.trace
            func call(_ history: [ConversationMessage]) async throws -> String {
                // Names the trace and Bicycle Cloud's per-purpose slot.
                try await ModelTrace.$purpose.withValue(BicycleCloudModels.Purpose.exampleWriter) {
                    try await ExampleWriterModel.traced(
                        writer, role: "writer", name: writerName, effort: writerEffort, system: system,
                        messages: history, trace: traceLine)
                }
            }
            func object(in answer: String) -> [String: Any]? {
                for value in WalkScript.candidates(in: answer) {
                    guard let object = value as? [String: Any] else { continue }
                    let exchange = (object["kind"] as? String)?.lowercased() == "exchange"
                    let items = (object[exchange ? "parties" : "items"] as? [Any]) ?? []
                    guard !items.isEmpty else { continue }
                    trace("collaboration: explain way example way=\(explanation.main.rawValue) items=\(items.count) "
                          + "places=\((object["places"] as? [Any])?.count ?? 0)")
                    return object
                }
                return nil
            }
            func ask() async throws -> (answer: String, object: [String: Any]?) {
                let answer = try await call(messages)
                saveRawOutput(answer, scriptKey: input.scriptKey)
                return (answer, object(in: answer))
            }
            var first = try await ask()
            var emptyRetried = false
            // The writer can return the empty template; asked once more, naming the form.
            if first.object == nil, Self.notAProcess(first.answer) == nil, !ExampleChecks.strict {
                trace("collaboration: explain way example empty; retry skipped strict=no call=empty_example_retry")
            }
            if first.object == nil, Self.notAProcess(first.answer) == nil, ExampleChecks.strict {
                emptyRetried = true
                let exchange = explanation.main == .sequence
                trace("collaboration: explain way example empty; asking once more form="
                      + (exchange ? "exchange" : "items"))
                messages += [ConversationMessage(role: .assistant, text: first.answer),
                             ConversationMessage(role: .user, text: "Your JSON object is empty. Fill it with one "
                                + "concrete example, every field worked out."
                                + (exchange ? " This idea is an exchange between parties: use the exchange form, "
                                    + "\"kind\":\"exchange\" with parties, messages, own and steps." : "")
                                + " Answer again with the whole JSON object.")]
                if let again = try? await ask() { first = again }
            }
            // The writer says there is no process to walk.
            if first.object == nil, let reason = Self.notAProcess(first.answer) {
                trace("collaboration: explain way example not a process way=\(explanation.main.rawValue) "
                      + "reason=\(reason.prefix(160))")
                return .notAProcess(reason)
            }
            // With `ExampleChecks.strict` off the writer is trusted (one call); a record that does not replay is not used.
            if !ExampleChecks.strict, let object = first.object,
               let record = ExampleRecord.parse(object), !record.steps.isEmpty {
                let current = object
                let currentRecord = record
                let reason = emptyRetried ? "empty" : "none"
                let fired = ExampleChecks.firedIDs(record, extra: Self.extraFired(record, object, explanation))
                let blocking = ExampleChecks.blocking(record)
                trace("example record " + record.traceSummary + " retry=0 " + record.round3Summary
                      + (blocking.isEmpty ? "" : " problems=\(blocking.map(\.message).joined(separator: " | ").prefix(400))"))
                if !blocking.isEmpty {
                    // One call or none with checks off.
                    trace("example checks strict=no retried=no reason=replay call=replay_retry skipped"
                          + " skipped_findings=" + fired.joined(separator: ","))
                    trace("example record rejected: does not replay; no retry with strict=no; one call as before,"
                          + " with no record")
                    return .none
                }
                // A what-if that has no steps or cannot replay is dropped.
                let pruned = ExampleChecks.droppingBrokenAlternatives(current, record: currentRecord)
                for id in pruned.dropped { trace("example record alternative dropped id=\(id) reason=no steps or no replay") }
                let skipped = ExampleChecks.firedIDs(currentRecord,
                                                     extra: Self.extraFired(currentRecord, current, explanation))
                trace("example checks strict=no retried=\(reason == "replay" || reason == "empty" ? "yes" : "no")"
                      + " reason=\(reason) skipped_findings=\(skipped.isEmpty ? "none" : skipped.joined(separator: ","))")
                if !skipped.isEmpty {
                    trace("example record findings kept without retry "
                          + currentRecord.findings().map(\.message).joined(separator: " | ").prefix(400))
                }
                return .example(pruned.object)
            }
            if !ExampleChecks.strict, let object = first.object {
                // An answer without steps: revisit and early-result are traced only.
                var extra: [String] = []
                if explanation.main == .stateWalk, CollaborationPlan.exampleRevisitProblem(object) != nil {
                    extra.append("revisit")
                }
                if CollaborationPlan.exampleEarlyResultProblem(object) != nil { extra.append("R2") }
                trace("example checks strict=no retried=\(emptyRetried ? "yes" : "no")"
                      + " reason=\(emptyRetried ? "empty" : "none")"
                      + " skipped_findings=\(extra.isEmpty ? "none" : extra.joined(separator: ","))")
                return .example(object)
            }
            if let object = first.object, ExampleRecord.parse(object).map({ !$0.steps.isEmpty }) == true {
                func problems(_ object: [String: Any]) -> (hard: [String], soft: [String]) {
                    guard let record = ExampleRecord.parse(object) else { return (["The example has no items."], []) }
                    var hard: [String] = []
                    var soft: [String] = []
                    for finding in record.findings() {
                        if [.listPlace, .term, .values, .doneRule].contains(finding.check) {
                            soft.append(finding.message)
                        } else {
                            hard.append(finding.message)
                        }
                    }
                    if let size = record.sizeFinding() { soft.append(size.message) }
                    // An order-keeping idea whose example never ties.
                    if let tie = record.concreteTieAsk() {
                        // Kept as a retry: a stable sort's walk with no tie never shows the property.
                        hard.append(tie)
                        trace("example tie ask=yes")
                    }
                    if explanation.main == .stateWalk, let revisit = CollaborationPlan.exampleRevisitProblem(object) {
                        hard.append(revisit)
                    }
                    return (hard, soft)
                }
                var current = object
                var answer = first.answer
                var retries = 0
                let firstDecisive = ExampleRecord.parse(object)?.decisiveFindings().isEmpty == true
                /// A wrong tie is repaired with no model call when swapping start positions fixes it.
                func mechanical(_ object: [String: Any]) -> [String: Any] {
                    // What a party knows is repaired here, with no retry.
                    if let record = ExampleRecord.parse(object), record.kind == .exchange,
                       record.exchangeFindings().contains(where: ExampleRecord.isKnowsFinding) {
                        let repaired = record.withKnowsRepaired()
                        trace("example record knows repaired dropped=\(repaired.dropped.count) facts="
                              + repaired.dropped.prefix(8).joined(separator: "; "))
                        var merged = object
                        for (key, value) in repaired.record.jsonObject where ["steps", "alternatives"].contains(key) {
                            merged[key] = value
                        }
                        return merged
                    }
                    guard let record = ExampleRecord.parse(object), !record.decisiveFindings().isEmpty,
                          let repaired = record.repairedDecisive() else { return object }
                    trace("example decisive repaired=mechanical \(repaired.note) r3=ok")
                    var merged = object
                    for (key, value) in repaired.record.jsonObject { merged[key] = value }
                    return merged
                }
                current = mechanical(current)
                while true {
                    let found = problems(current)
                    let record = ExampleRecord.parse(current)
                    trace("example record " + (record?.traceSummary ?? "unreadable") + " retry=\(retries)"
                          + (record.map { " " + $0.round3Summary } ?? "")
                          + (found.hard.isEmpty ? "" : " problems=\(found.hard.joined(separator: " | ").prefix(400))"))
                    // Only hard findings retry; soft ones are traced and kept (a soft retry cost 73 s).
                    if found.hard.isEmpty {
                        if !found.soft.isEmpty, retries == 0 {
                            trace("example record soft findings kept without retry count=\(found.soft.count) "
                                  + found.soft.joined(separator: " | ").prefix(300))
                        }
                        break
                    }
                    // At most one retry.
                    guard retries < 1 else {
                        // Optional parts are dropped one by one rather than discarding a self-consistent record.
                        if let kept = Self.degraded(current, trace: { self.trace($0) }) {
                            return .example(kept)
                        }
                        trace("example record rejected after retries=\(retries) problems="
                              + found.hard.joined(separator: " | ").prefix(400)
                              + "; one call as before, with no record")
                        return .none
                    }
                    let lead = retries == 0 ? "" : "Your corrected example still has these problems. "
                    let concrete = record?.concreteSwapAsk().map { [$0] } ?? []
                    let fix = lead + (found.hard + found.soft + concrete).joined(separator: " ")
                        + " Answer again with the whole JSON object."
                    messages += [ConversationMessage(role: .assistant, text: answer),
                                 ConversationMessage(role: .user, text: fix)]
                    retries += 1
                    guard let again = try? await ask() else { continue }
                    answer = again.answer
                    if let next = again.object, ExampleRecord.parse(next) != nil { current = mechanical(next) }
                }
                if !firstDecisive {
                    let ok = ExampleRecord.parse(current)?.decisiveFindings().isEmpty == true
                    trace("example decisive retry=\(retries) ok=\(ok ? "yes" : "no")")
                }
                return .example(current)
            }
            // An answer without steps: a graph must revisit an item and the result must not show early; both go back in one retry.
            if var object = first.object {
                let revisit = explanation.main == .stateWalk ? CollaborationPlan.exampleRevisitProblem(object) : nil
                let early = CollaborationPlan.exampleEarlyResultProblem(object)
                if revisit != nil {
                    trace("collaboration: explain way example reaches no item twice; asking once more")
                }
                if let early {
                    trace("collaboration: explain way example result shows before the last step; asking once more "
                          + "problem=\(early.prefix(200))")
                }
                let problem = [revisit, early].compactMap { $0 }.joined(separator: " ")
                if !problem.isEmpty {
                    messages += [ConversationMessage(role: .assistant, text: first.answer),
                                 ConversationMessage(role: .user, text: problem)]
                    if let again = try? await ask().object {
                        object = again
                        if revisit != nil {
                            trace("collaboration: explain way example revisit="
                                  + (CollaborationPlan.exampleRevisitProblem(again) == nil ? "yes" : "no"))
                        }
                        if early != nil {
                            trace("collaboration: explain way example result at last step="
                                  + (CollaborationPlan.exampleEarlyResultProblem(again) == nil ? "yes" : "no"))
                        }
                    }
                }
                let states = ((object["checks"] as? [String: Any])?["states"] as? [Any])?.count ?? 0
                trace("collaboration: explain way example states=\(states) early_result="
                      + (CollaborationPlan.exampleEarlyResultProblem(object) == nil ? "no" : "yes"))
                return .example(object)
            }
            trace("collaboration: explain way example had no items; one call as before")
        } catch {
            trace("collaboration: explain way example failed error=\(error.localizedDescription); one call as before")
        }
        return .none
    }

    /// No semantic review, model repair, or verification deadline runs before playback.
    public func primitivesOutcome(_ input: CollaborationInput, _ explanation: Decide.Explanation) async
        -> ExampleOutcome {
        // A redraw of a picture on the board walks that picture's record without holder-only tokens; no writer call. Exchange records are not reused.
        if input.request.place != .island, let shown = input.request.redrawOf,
           let stored = ExchangeRecordStore.shared.walkedRecord(island: shown.surface),
           let form = stored.primitives, !form.isExchange {
            let redraw = stored.forWhiteboardRedraw()
            if let held = redraw.record {
                trace("example form=primitives reused record of=\(shown.surface) steps=\(held.steps.count)"
                      + " items=\(held.items.count) pointer_holders="
                      + (redraw.pointers.isEmpty ? "none" : redraw.pointers.joined(separator: ","))
                      + " model_call=skipped reason=redraw of the picture on the board")
                return .record(held)
            }
            trace("example form=primitives record of=\(shown.surface) not reused pointer_holders="
                  + redraw.pointers.joined(separator: ",") + " reason=nothing left to walk")
        }
        let system = CollaborationPrompt.examplePrimitivesSystem(explanation)
        // The writer works from the question and shared context, never from what the voice said.
        let messages = [ConversationMessage(role: .user,
                                            text: CollaborationPrompt.userMessage(input, forExampleWriter: true))]
        let writer = exampleWriter?.model ?? model
        let writerName = await exampleWriter?.name() ?? "authoring"
        let writerEffort = await exampleWriter?.effort() ?? "default"
        let traceLine = self.trace
        let operation = input.request.operationID
        func failed(_ reason: String) -> ExampleOutcome {
            trace("example form=primitives failed reason=\(reason); no picture this turn")
            TurnLedger.mark(operation, "example_writer", Task.isCancelled ? .cancelled : .failed, reason: reason)
            return .failed(reason)
        }
        // The writer's JSON is read as it streams.
        let growth = ExampleWriterTasks.shared.makeGrowth(operation)
        let reader = StreamReader(started: Date(), growth: growth, trace: traceLine)
        let answer: String
        do {
            answer = try await ExampleStream.$sink.withValue({ chunk in reader.feed(chunk) }) {
                try await ModelTrace.$purpose.withValue(BicycleCloudModels.Purpose.exampleWriter) {
                    try await ExampleWriterModel.traced(
                        writer, role: "writer form=primitives", name: writerName, effort: writerEffort, system: system,
                        messages: messages, trace: traceLine)
                }
            }
        } catch {
            growth?.finish(nil)
            return failed("writer_error \(error.localizedDescription)")
        }
        defer { reader.finished(); growth?.finish(nil) }
        saveRawOutput(answer, scriptKey: input.scriptKey)
        guard let written = WalkScript.candidates(in: answer).compactMap({ $0 as? [String: Any] })
            .compactMap(ExampleForm.parse).first(where: { !$0.steps.isEmpty }) else {
            if let reason = Self.notAProcess(answer) {
                trace("collaboration: explain way example not a process way=\(explanation.main.rawValue) "
                      + "reason=\(reason.prefix(160))")
                return .notAProcess(reason)
            }
            return failed("unreadable: no JSON object with steps")
        }
        let played = written.played()
        for problem in played.startProblems { trace("example form=primitives start problem=\(problem)") }
        for skip in played.skipped {
            trace("example form=primitives step \(skip.step) skipped reason=\(skip.reason) title=\(skip.title)")
        }
        let form = played.form
        let report = form.checks()
        trace(form.traceLine(report, skipped: played.skipped.count))
        if !report.all.isEmpty {
            trace("example form=primitives findings traced only " + report.all.joined(separator: " | ").prefix(400))
        }
        let lowered = form.lowered()
        guard let record = lowered.record else { return failed(lowered.reason) }
        trace("example form=primitives lowered parts=\(form.partsSummary) items=\(record.items.count) "
              + "places=\(record.places.count) links=\(record.connections.count) steps=\(record.steps.count)"
              + " exchange=\(form.isExchange ? "yes" : "no")")
        // The whole record ends the stream; a prefix walk takes its last steps, reason and takeaway from it.
        growth?.finish(record)
        return .record(record)
    }

    /// Publishes a record of the steps so far after each step once the picture's parts are complete.
    final class StreamReader: @unchecked Sendable {
        private let lock = Lock()
        private var scanner = ExampleStreamScanner()
        private let started: Date
        private let growth: ExampleGrowth?
        private let trace: @Sendable (String) -> Void
        private var published = 0
        private var ended = false

        init(started: Date, growth: ExampleGrowth?, trace: @escaping @Sendable (String) -> Void) {
            self.started = started
            self.growth = growth
            self.trace = trace
        }

        private var ms: Int { Int(Date().timeIntervalSince(started) * 1000) }

        func feed(_ chunk: String) {
            lock.withLock {
                guard !ended else { return }
                for event in scanner.feed(chunk) {
                    switch event {
                    case let .part(name, _):
                        trace("example stream part=\(name) ms=\(ms)")
                    case let .step(number, end):
                        trace("example stream part=steps[\(number)] ms=\(ms)")
                        guard let growth, let object = scanner.prefixObject(endingAt: end),
                              let form = ExampleForm.parse(object), !form.steps.isEmpty else {
                            trace("example stream prefix steps=\(number) unreadable; waiting for more")
                            continue
                        }
                        let played = form.played()
                        guard let record = played.form.lowered().record, record.steps.count > published else {
                            continue
                        }
                        published = record.steps.count
                        growth.publish(record)
                        trace("example stream published steps=\(record.steps.count) ms=\(ms)")
                    }
                }
            }
        }

        func finished() {
            lock.withLock {
                ended = true
                trace("example stream done ms=\(ms) published_steps=\(published)")
            }
        }
    }

    /// The code layer's one model call: code lines and each step's line. Nil when unusable (the walk model call runs instead).
    private func codeLineMap(_ input: CollaborationInput, record: ExampleRecord) async -> CodeLineMap? {
        let system = CollaborationPrompt.codeMapSystem
        var messages = [ConversationMessage(role: .user, text: "Question: " + input.request.question + "\n\n"
                                            + record.factsBlock + "\n\nThe record as JSON:\n"
                                            + ((try? JSONSerialization.data(withJSONObject: record.jsonObject,
                                                                            options: [.sortedKeys]))
                                                .flatMap { String(data: $0, encoding: .utf8) } ?? ""))]
        var retry = 0
        // The authoring route, one call, no second-model review.
        let writer = exampleWriter?.model ?? model
        let writerName = await exampleWriter?.name() ?? "authoring"
        let writerEffort = await exampleWriter?.effort() ?? "default"
        let traceLine = self.trace
        func call(_ history: [ConversationMessage]) async throws -> String {
            try await ModelTrace.$purpose.withValue(BicycleCloudModels.Purpose.exampleWriter) {
                try await ExampleWriterModel.traced(
                    writer, role: "writer layer=code", name: writerName, effort: writerEffort, system: system,
                    messages: history, trace: traceLine)
            }
        }
        func mapIn(_ answer: String) -> CodeLineMap? {
            WalkScript.candidates(in: answer).compactMap { $0 as? [String: Any] }.compactMap(CodeLineMap.parse).first
        }
        while true {
            guard let answer = try? await call(messages) else {
                trace("code walk map failed: model error; walk model call as before")
                return nil
            }
            saveRawOutput(answer, scriptKey: input.scriptKey)
            guard let map = mapIn(answer) else {
                // With checks off the map is one call.
                if ExampleChecks.strict, retry < 1 {
                    trace("code walk map unreadable retry=\(retry); asking once more")
                    retry += 1
                    messages += [ConversationMessage(role: .assistant, text: answer),
                                 ConversationMessage(role: .user, text: "Your answer has no readable JSON object with "
                                                     + "`lines` and `map`. Answer again with the whole JSON object.")]
                    continue
                }
                trace("code walk map unreadable retry=\(retry)"
                      + (ExampleChecks.strict ? "" : " strict=no call=code_map_retry skipped")
                      + "; walk model call as before")
                return nil
            }
            var findings = map.findings(record: record)
            // One hand-trace entry per record step, values changing step to step, or the one retry asks again.
            let traceEntries = WalkScript.candidates(in: answer).compactMap { $0 as? [String: Any] }
                .compactMap { $0["trace"] as? [[String: Any]] }.first ?? []
            let varsPerStep = traceEntries.map { entry -> String in
                let vars = (entry["vars"] as? [String: Any]) ?? [:]
                return vars.keys.sorted().map { "\($0)=\(vars[$0].map { "\($0)" } ?? "")" }.joined(separator: ",")
            }
            let stepLoops = record.steps.count > 1
            if traceEntries.count != record.steps.count {
                findings.append(ExampleRecord.Finding(check: .lineMap, message: "Give `trace` with exactly "
                    + "\(record.steps.count) entries, one per record step, each with the loop variables' values."))
            } else if stepLoops, Set(varsPerStep).count == 1 {
                findings.append(ExampleRecord.Finding(check: .lineMap, message: "Your hand trace gives the same loop "
                    + "values for every step (\(varsPerStep.joined(separator: " | "))); each step's line runs with new "
                    + "values. Check the loop's range and step by hand on the example."))
            }
            trace("code walk hand trace entries=\(traceEntries.count) of=\(record.steps.count) vars="
                  + varsPerStep.joined(separator: " | ").prefix(200))
            trace("code walk map lines=\(map.lines.count) entries=\(map.map.count) map_ok=\(findings.isEmpty ? "yes" : "no")"
                  + " retry=\(retry)" + (findings.isEmpty ? "" : " problems=\(findings.map(\.message).joined(separator: " | ").prefix(300))"))
            if findings.isEmpty { return map }
            if !ExampleChecks.strict {
                // Findings are traced only; a map is asked again only when its lines cannot be lit.
                let usable = !map.lines.isEmpty && map.map.allSatisfy({ map.lines.indices.contains($0.line - 1) })
                trace("code walk checks strict=no usable=\(usable ? "yes" : "no") skipped_findings="
                      + Array(Set(findings.map(ExampleChecks.id))).sorted().joined(separator: ","))
                if usable { return map }
                // One call with the checks off.
                trace("code walk map unusable strict=no call=code_map_retry skipped; walk model call as before")
                return nil
            }
            guard retry < 1 else {
                // Code whose hand trace does not match the record's states is never shown.
                let wrong = findings.filter { finding in
                    finding.check == .codeConformance || finding.message.hasPrefix("Code:")
                        || finding.message.hasPrefix("Your hand trace") || finding.message.hasPrefix("Give `trace`")
                }
                if !wrong.isEmpty {
                    trace("code walk not shown reason=hand trace does not match the record problems="
                          + wrong.map(\.message).joined(separator: " | ").prefix(240))
                    return nil
                }
                return map.map.allSatisfy({ map.lines.indices.contains($0.line - 1) }) ? map : nil
            }
            retry += 1
            messages += [ConversationMessage(role: .assistant, text: answer),
                         ConversationMessage(role: .user, text: findings.map(\.message).joined(separator: " ")
                                             + " Answer again with the whole JSON object.")]
        }
    }

    /// Checks that would retry with `ExampleChecks.strict` on. Traced only.
    static func extraFired(_ record: ExampleRecord, _ object: [String: Any],
                           _ explanation: Decide.Explanation) -> [String] {
        var out: [String] = []
        if record.concreteTieAsk() != nil { out.append("tie_ask") }
        if explanation.main == .stateWalk, CollaborationPlan.exampleRevisitProblem(object) != nil { out.append("revisit") }
        return out
    }

    /// Keeps a record that failed its retry part by part; only a non-self-consistent or empty one is rejected (`nil`).
    static func degraded(_ object: [String: Any], trace: (String) -> Void) -> [String: Any]? {
        guard var record = ExampleRecord.parse(object), !record.steps.isEmpty else { return nil }
        var out = object
        // A sound exchange is never rejected for what a party knows; those facts are dropped and traced.
        if record.kind == .exchange, record.exchangeFindings().contains(where: ExampleRecord.isKnowsFinding) {
            let repaired = record.withKnowsRepaired()
            record = repaired.record
            for (key, value) in record.jsonObject where ["steps", "alternatives"].contains(key) { out[key] = value }
            trace("example record knows repaired dropped=\(repaired.dropped.count) facts="
                  + repaired.dropped.prefix(8).joined(separator: "; "))
        }
        // A step that changes nothing is dropped, not the record.
        let idle = record.findings().filter { $0.check == .earlyResult && $0.message.contains("leaves every place") }
            .compactMap(\.step)
        if record.kind == .state, !idle.isEmpty, var steps = out["steps"] as? [Any], steps.count > idle.count {
            for step in idle.sorted(by: >) where steps.indices.contains(step - 1) { steps.remove(at: step - 1) }
            out["steps"] = steps
            if var decisive = out["decisive"] as? [String: Any],
               let at = (decisive["step"] as? NSNumber)?.intValue {
                decisive["step"] = at - idle.filter { $0 < at }.count
                out["decisive"] = decisive
            }
            trace("example record idle steps dropped steps=\(idle.map(String.init).joined(separator: ","))")
            guard let reparsed = ExampleRecord.parse(out) else { return nil }
            record = reparsed
        }
        let core: Set<ExampleRecord.Finding.Check> = [.selfConsistent, .earlyResult, .uninformativeStep, .exchange]
        let failing = record.findings().filter { finding in
            guard core.contains(finding.check) else { return false }
            // X5 is wording, not soundness.
            if record.kind == .exchange, finding.check == .exchange {
                return !ExampleRecord.isKnowsFinding(finding) && !finding.message.contains(" proves ")
            }
            return true
        }
        guard failing.isEmpty else {
            trace("example record degrade refused core=\(failing.map(\.message).joined(separator: " | ").prefix(300))")
            return nil
        }
        func id(_ value: Any?) -> String? {
            if let string = value as? String { return string }
            return (value as? NSNumber)?.stringValue
        }
        let altFindings = record.alternativeFindings()
        var dropped: [String] = []
        for alternative in record.alternatives {
            guard let finding = altFindings.first(where: { $0.message.contains("\"\(alternative.id)\"") }) else { continue }
            dropped.append(alternative.id)
            trace("example record alternative dropped id=\(alternative.id) reason=\(finding.message.prefix(160))")
        }
        var decisive = "ok"
        if record.kind == .state, !record.decisiveFindings().isEmpty {
            if let repaired = record.repairedDecisive() {
                for (key, value) in repaired.record.jsonObject { out[key] = value }
                trace("example decisive repaired=mechanical \(repaired.note) r3=ok")
                decisive = "repaired"
            } else {
                out.removeValue(forKey: "decisive")
                decisive = "weak"
            }
        }
        if !dropped.isEmpty {
            out["alternatives"] = (out["alternatives"] as? [Any] ?? []).filter { entry in
                id((entry as? [String: Any])?["id"]).map { !dropped.contains($0) } ?? false
            }
        }
        trace("example record kept after retries=1 decisive_check=\(decisive)"
              + " alternatives_dropped=\(dropped.isEmpty ? "none" : dropped.joined(separator: ","))")
        return out
    }

    static func notAProcess(_ answer: String) -> String? {
        for value in WalkScript.candidates(in: answer) {
            guard let object = value as? [String: Any], object["applies"] as? Bool == false else { continue }
            return (object["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        return nil
    }

    /// Trace-only: writes the raw answer to `/tmp/canvas-author/` so an unusable drawing can be read after the run.
    private func saveRawOutput(_ raw: String, scriptKey: String) {
        #if os(WASI)
        return  // No /tmp to read it back from on the web.
        #else
        guard Trace.isEnabled else { return }
        let folder = URL(fileURLWithPath: "/tmp/canvas-author", isDirectory: true)
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        let board = scriptKey.split(separator: "#").first.map(String.init) ?? "board"
        let url = folder.appendingPathComponent("whiteboard-\(board)-\(stamp).txt")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(raw.utf8).write(to: url)
            trace("collaboration raw saved path=\(url.path) bytes=\(raw.utf8.count)")
        } catch {
            trace("collaboration raw save failed \(error.localizedDescription)")
        }
        #endif
    }
}

/// One plain request, no tools, on the route `route` resolves per call.
public struct CollaborationHTTPModel: CollaborationModel {
    public struct Route: Sendable {
        public var credential: VoiceCredential
        public var model: String
        public var authorize: ModelCall.Authorize?
        /// For the example writer and the line map. Nil sends none.
        public var effort: String?

        public init(credential: VoiceCredential, model: String, authorize: ModelCall.Authorize? = nil,
                    effort: String? = nil) {
            self.credential = credential
            self.model = model
            self.authorize = authorize
            self.effort = effort
        }
    }

    /// Luna takes `none`, other GPT-5 models `low`, Claude gets thinking off, chat completions keeps the person's setting (nil).
    public static func lowestEffort(model: String, wire: VoiceCredential.WireFormat) -> String? {
        switch wire {
        case .anthropicMessages:
            return "low"
        case .openAIResponses, .chatGPTResponses:
            let id = model.lowercased()
            if id == ModelCatalog.ID.gpt56Luna { return "none" }
            return id.hasPrefix("gpt-5") || id.hasPrefix("o") ? "low" : nil
        case .openAIChatCompletions:
            return nil
        }
    }

    public enum Failure: Error, LocalizedError {
        case noRoute
        case http(status: Int, body: String)
        case provider(String)

        public var errorDescription: String? {
            switch self {
            case .noRoute: "no route is configured for the collaboration model"
            case let .http(status, body): "HTTP \(status): \(body.prefix(300))"
            case let .provider(message): message
            }
        }
    }

    private let route: @Sendable () async -> Route?
    private let client: any HTTPClient

    public init(client: any HTTPClient, route: @escaping @Sendable () async -> Route?) {
        self.client = client
        self.route = route
    }

    public func answer(system: String, messages: [ConversationMessage]) async throws -> String {
        guard let route = await route() else { throw Failure.noRoute }
        do {
            return try await answer(system: system, messages: messages, route: route, effort: route.effort)
        } catch let Failure.http(status, body) where status == 400 && route.effort != nil
                    && (body.lowercased().contains("effort") || body.lowercased().contains("reasoning")
                        || body.lowercased().contains("thinking")) {
            // A model that does not take the effort field: once more without.
            Trace.line("collaboration model effort=\(route.effort ?? "") refused by \(route.model); sent again "
                       + "without it")
            return try await answer(system: system, messages: messages, route: route, effort: nil)
        }
    }

    /// On Bicycle Cloud with the per-purpose switch, the slot's values, not the route's. For the trace.
    public static func sent(_ request: HTTPRequest) -> (model: String?, effort: String?) {
        guard let data = request.body,
              let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return (nil, nil) }
        let effort = (body["reasoning_effort"] as? String)
            ?? ((body["reasoning"] as? [String: Any])?["effort"] as? String)
        return (body["model"] as? String, effort)
    }

    private func answer(system: String, messages: [ConversationMessage], route: Route,
                        effort: String?) async throws -> String {
        // The purpose picks the Bicycle Cloud slot and names the `[model]` line.
        let purpose = ModelTrace.purpose ?? BicycleCloudModels.Purpose.whiteboard
        var request = try VoiceRequest.buildPlain(credential: route.credential, system: system, messages: messages,
                                                  model: route.model, streaming: true, reasoningEffort: effort,
                                                  purpose: purpose)
        if let authorize = route.authorize {
            try await authorize(&request)
        }
        let traceID = ModelTrace.$purpose.withValue(purpose) {
            ModelTrace.request(component: "collaboration.http", request: request)
        }
        let sentFields = Self.sent(request)
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        // Measures where the time goes: the example writer took 35–131 s at effort=low.
        let sent = Date()
        do {
            let response = try await client.openLines(request)
            let headersMs = Int(Date().timeIntervalSince(sent) * 1000)
            ModelTrace.event(traceID, stage: "response.headers", data: ["status": response.status])
            if response.status != 200 {
                var body = ""
                for try await line in response.body { body += line + "\n" }
                throw Failure.http(status: response.status, body: body)
            }
            let lines = AsyncThrowingStream<String, Error> { continuation in
                let task = Task {
                    do {
                        for try await line in response.body {
                            ModelTrace.line(traceID, line)
                            continuation.yield(line)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
            var text = ""
            var firstTextMs: Int?
            var otherEvents = 0
            let sink = ExampleStream.sink
            for try await delta in VoiceStream.events(from: lines, wireFormat: route.credential.wireFormat) {
                switch delta {
                case let .text(chunk):
                    if firstTextMs == nil { firstTextMs = Int(Date().timeIntervalSince(sent) * 1000) }
                    text += chunk
                    sink?(chunk)
                case let .providerError(message): throw Failure.provider(message)
                default: otherEvents += 1
                }
            }
            let totalMs = Int(Date().timeIntervalSince(sent) * 1000)
            let streamMs = max(1, totalMs - (firstTextMs ?? totalMs))
            Trace.line("collaboration model timing model=\(sentFields.model ?? route.model) purpose=\(purpose)"
                       + " wire=\(route.credential.wireFormat)"
                       + " effort_sent=\(sentFields.effort ?? "none") stream=yes headers_ms=\(headersMs)"
                       + " first_text_ms=\(firstTextMs ?? -1) total_ms=\(totalMs) output_chars=\(text.count)"
                       + " chars_per_s=\(text.count * 1000 / streamMs) other_events=\(otherEvents)"
                       + " prompt_chars=\(system.count + messages.reduce(0) { $0 + $1.text.count })")
            return text
        } catch {
            traceError = error.localizedDescription
            throw error
        }
    }
}

/// Laid out alone, then moved as one piece into free space right of (or below) existing drawings. Nothing already there moves.
public struct NewAreaLayout: LayoutEngine {
    private let inner: any LayoutEngine

    public init(inner: any LayoutEngine = LayeredLayout()) {
        self.inner = inner
    }

    public func place(unplaced: [CanvasObject], placed: [CanvasObject],
                      edges: [CanvasObject.EdgePayload]) -> [String: BoardRect] {
        let fresh = Set(unplaced.map(\.id))
        let own = edges.filter { fresh.contains($0.from) && fresh.contains($0.to) }
        let frames = inner.place(unplaced: unplaced, placed: [], edges: own)
        let taken = placed.map(\.frame).filter { $0 != .zero }
        guard let first = taken.first, let area = frames.values.first.map({ frames.values.reduce($0) { $0.union($1) } })
        else { return frames }
        let existing = taken.dropFirst().reduce(first) { $0.union($1) }
        let origin = existing.width > existing.height * 2
            ? BoardPoint(x: existing.minX, y: existing.maxY + LayoutMetrics.vGap)
            : BoardPoint(x: existing.maxX + LayoutMetrics.hGap * 3, y: existing.minY)
        let (dx, dy) = (origin.x - area.minX, origin.y - area.minY)
        Trace.line("collaboration: new diagram placed at x=\(Int(origin.x)) y=\(Int(origin.y)) "
                             + "beside existing=\(Int(existing.minX)),\(Int(existing.minY)),"
                             + "\(Int(existing.width))x\(Int(existing.height))")
        return frames.mapValues { $0.offsetBy(dx: dx, dy: dy) }
    }
}
