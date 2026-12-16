import Foundation

// One worked example, written once, that every later layer reads. Items are what the process acts on; places hold
// state; steps move items between places.

public struct ExampleRecord: Equatable, Sendable, Codable {
    /// Keyed by place id, front first.
    public typealias State = [String: [String]]

    public struct Item: Equatable, Sendable, Codable {
        public var id: String
        public var label: String
        public var value: String?
        public init(id: String, label: String, value: String? = nil) {
            self.id = id
            self.label = label
            self.value = value
        }
    }

    public struct Connection: Equatable, Sendable, Codable {
        public var from: String
        public var to: String
        public var label: String?
        public init(from: String, to: String, label: String? = nil) {
            self.from = from
            self.to = to
            self.label = label
        }
    }

    public struct Place: Equatable, Sendable, Codable {
        public var id: String
        public var label: String
        /// At the start, front first.
        public var holds: [String]
        /// Places sharing a group are drawn as one row inside a box with this name.
        public var group: String?
        public init(id: String, label: String, holds: [String] = [], group: String? = nil) {
            self.id = id
            self.label = label
            self.holds = holds
            self.group = group
        }
    }

    /// To the back of a place, or before another item in it.
    public struct Move: Equatable, Sendable, Codable {
        public var item: String
        public var to: String
        public var before: String?
        /// One short clause for the voice.
        public var clause: String?
        public init(item: String, to: String, before: String? = nil, clause: String? = nil) {
            self.item = item
            self.to = to
            self.before = before
            self.clause = clause
        }
    }

    /// Walk states: `current`, `queued`, `visited`, `normal`.
    public struct Mark: Equatable, Sendable, Codable {
        public var item: String
        public var style: String
        public init(item: String, style: String) {
            self.item = item
            self.style = style
        }
    }

    public struct Step: Equatable, Sendable, Codable {
        public var title: String
        public var moves: [Move]
        public var marks: [Mark]
        /// What the author says each place holds after the step; a place left out is not checked.
        public var state: State?
        /// Per item id ("d=1"); items left out keep their value.
        public var values: [String: String]
        /// Keyed by place id or group name.
        public var labels: [String: String]
        public var send: String?
        /// `delivered` or `lost`.
        public var outcome: String?
        /// "name=value" facts per party.
        public var knows: [String: [String]]?
        public var proves: String?
        public init(title: String, moves: [Move] = [], marks: [Mark] = [], state: State? = nil,
                    values: [String: String] = [:], labels: [String: String] = [:], send: String? = nil,
                    outcome: String? = nil, knows: [String: [String]]? = nil, proves: String? = nil) {
            self.title = title
            self.moves = moves
            self.marks = marks
            self.state = state
            self.values = values
            self.labels = labels
            self.send = send
            self.outcome = outcome
            self.knows = knows
            self.proves = proves
        }
    }

    /// A what-if worked out as its own steps from the same start.
    public struct Alternative: Equatable, Sendable, Codable {
        public var id: String
        public var asks: String
        public var change: String
        public var steps: [Step]
        public var wrongBecause: String
        public init(id: String, asks: String, change: String = "", steps: [Step] = [], wrongBecause: String = "") {
            self.id = id
            self.asks = asks
            self.change = change
            self.steps = steps
            self.wrongBecause = wrongBecause
        }
    }

    public struct Term: Equatable, Sendable, Codable {
        public var term: String
        public var plain: String
        public init(term: String, plain: String) {
            self.term = term
            self.plain = plain
        }
    }

    /// A state example (items move between places) or an exchange (parties send messages).
    public enum Kind: String, Sendable, Codable {
        case state, exchange
    }

    public struct Party: Equatable, Sendable, Codable {
        public var id: String
        public var label: String
        public init(id: String, label: String) {
            self.id = id
            self.label = label
        }
    }

    public struct Message: Equatable, Sendable, Codable {
        public var id: String
        public var from: String
        public var to: String
        public var label: String
        public var fields: [(name: String, value: String)]
        public init(id: String, from: String, to: String, label: String, fields: [(name: String, value: String)] = []) {
            self.id = id
            self.from = from
            self.to = to
            self.label = label
            self.fields = fields
        }
        public static func == (lhs: Message, rhs: Message) -> Bool {
            lhs.id == rhs.id && lhs.from == rhs.from && lhs.to == rhs.to && lhs.label == rhs.label
                && lhs.fields.map { "\($0.name)=\($0.value)" } == rhs.fields.map { "\($0.name)=\($0.value)" }
        }
        /// "SYN · seq=100".
        public var chip: String {
            fields.isEmpty ? label : label + " · " + fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ")
        }
        /// "name=value".
        public var facts: [String] { fields.map { "\($0.name)=\($0.value)" } }
    }

    /// The step where the naive way would fail.
    public struct Decisive: Equatable, Sendable, Codable {
        public enum Kind: String, Sendable, CaseIterable, Codable {
            /// Items land in one place and the order they keep decides the result.
            case tie
            case revisit
            case differs
        }
        public var kind: Kind
        /// 1-based.
        public var step: Int
        public var items: [String]
        public var property: String
        /// What the places would hold after this step without the property.
        public var naiveState: State
        public init(kind: Kind, step: Int, items: [String], property: String, naiveState: State) {
            self.kind = kind
            self.step = step
            self.items = items
            self.property = property
            self.naiveState = naiveState
        }
    }

    public var items: [Item]
    public var connections: [Connection]
    public var places: [Place]
    public var start: String
    public var steps: [Step]
    public var decisive: Decisive?
    public var reason: String?
    public var takeaway: String?
    /// Derived from the example's size.
    public var cost: String?
    public var failsWhen: String?
    public var kind: Kind = .state
    /// Checked by A1–A3.
    public var alternatives: [Alternative] = []
    public var terms: [Term] = []
    /// The walk's intro sentence.
    public var opening: String?
    /// The name of the per-item value the idea keeps.
    public var readout: String?
    /// Keyed by mark style.
    public var legend: [String: String] = [:]
    public var parties: [Party] = []
    public var messages: [Message] = []
    /// Before the first message, "name=value".
    public var own: [String: [String]] = [:]
    /// The form this was lowered from, or nil for a mould record. Ids before any drawing prefix.
    public var primitives: ExampleForm?

    public init(items: [Item], connections: [Connection] = [], places: [Place] = [], start: String = "",
                steps: [Step] = [], decisive: Decisive? = nil, reason: String? = nil, takeaway: String? = nil,
                cost: String? = nil, failsWhen: String? = nil) {
        self.items = items
        self.connections = connections
        self.places = places
        self.start = start
        self.steps = steps
        self.decisive = decisive
        self.reason = reason
        self.takeaway = takeaway
        self.cost = cost
        self.failsWhen = failsWhen
    }

    // MARK: Reading

    /// `nil` when it has no items. Numbers where text is expected are read as text.
    public static func parse(_ object: [String: Any]) -> ExampleRecord? {
        func text(_ value: Any?) -> String? {
            if let string = value as? String {
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            if let number = value as? NSNumber { return number.stringValue }
            return nil
        }
        func list(_ value: Any?) -> [[String: Any]] { (value as? [Any] ?? []).compactMap { $0 as? [String: Any] } }
        func ids(_ value: Any?) -> [String] { (value as? [Any] ?? []).compactMap(text) }
        func state(_ value: Any?) -> State? {
            guard let map = value as? [String: Any] else { return nil }
            var out: State = [:]
            for (key, items) in map { out[key] = ids(items) }
            return out
        }
        func stringMap(_ value: Any?) -> [String: String] {
            guard let map = value as? [String: Any] else { return [:] }
            var out: [String: String] = [:]
            for (key, value) in map { if let value = text(value) { out[key] = value } }
            return out
        }
        let isExchange = text(object["kind"])?.lowercased() == "exchange"
        let parties = list(object["parties"]).compactMap { fields -> Party? in
            guard let id = text(fields["id"]) else { return nil }
            return Party(id: id, label: text(fields["label"]) ?? id)
        }
        var items = list(object["items"]).compactMap { fields -> Item? in
            guard let id = text(fields["id"]) else { return nil }
            return Item(id: id, label: text(fields["label"]) ?? id, value: text(fields["value"]))
        }
        if items.isEmpty, isExchange { items = parties.map { Item(id: $0.id, label: $0.label) } }
        guard !items.isEmpty else { return nil }
        func parseSteps(_ value: Any?) -> [Step] {
            list(value).enumerated().map { index, fields -> Step in
                let moves = list(fields["moves"]).compactMap { move -> Move? in
                    guard let item = text(move["item"]), let to = text(move["to"]) else { return nil }
                    return Move(item: item, to: to, before: text(move["before"]), clause: text(move["clause"]))
                }
                let marks = list(fields["marks"]).compactMap { mark -> Mark? in
                    guard let item = text(mark["item"]) else { return nil }
                    return Mark(item: item, style: text(mark["style"])?.lowercased() ?? "current")
                }
                return Step(title: text(fields["title"]) ?? "Step \(index + 1)", moves: moves, marks: marks,
                            state: state(fields["state"]), values: stringMap(fields["values"]),
                            labels: stringMap(fields["labels"]), send: text(fields["send"]),
                            outcome: text(fields["outcome"])?.lowercased(), knows: state(fields["knows"]),
                            proves: text(fields["proves"]))
            }
        }
        let connections = list(object["connections"]).compactMap { fields -> Connection? in
            guard let from = text(fields["from"]), let to = text(fields["to"]) else { return nil }
            return Connection(from: from, to: to, label: text(fields["label"]))
        }
        let places = list(object["places"]).compactMap { fields -> Place? in
            guard let id = text(fields["id"]) else { return nil }
            return Place(id: id, label: text(fields["label"]) ?? id, holds: ids(fields["holds"]),
                         group: text(fields["group"]))
        }
        let steps = parseSteps(object["steps"])
        var decisive: Decisive?
        if let fields = object["decisive"] as? [String: Any],
           let kind = text(fields["kind"]).flatMap({ Decisive.Kind(rawValue: $0.lowercased()) }) {
            let step = (fields["step"] as? NSNumber)?.intValue ?? text(fields["step"]).flatMap { Int($0) } ?? 0
            decisive = Decisive(kind: kind, step: step, items: ids(fields["items"]),
                                property: text(fields["property"]) ?? "",
                                naiveState: state(fields["naive_state"]) ?? [:])
        }
        var record = ExampleRecord(items: items, connections: connections, places: places,
                                   start: text(object["start"]) ?? "", steps: steps, decisive: decisive,
                                   reason: text(object["reason"]), takeaway: text(object["takeaway"]),
                                   cost: text(object["cost"]), failsWhen: text(object["fails_when"]))
        record.kind = isExchange ? .exchange : .state
        record.alternatives = list(object["alternatives"]).compactMap { fields -> Alternative? in
            guard let id = text(fields["id"]) else { return nil }
            return Alternative(id: id, asks: text(fields["asks"]) ?? "", change: text(fields["change"]) ?? "",
                               steps: parseSteps(fields["steps"]), wrongBecause: text(fields["wrong_because"]) ?? "")
        }
        record.terms = list(object["terms"]).compactMap { fields -> Term? in
            guard let term = text(fields["term"]), let plain = text(fields["plain"]) else { return nil }
            return Term(term: term, plain: plain)
        }
        record.opening = text(object["opening"])
        record.readout = text(object["readout"])
        record.legend = stringMap(object["legend"])
        record.parties = parties
        record.messages = list(object["messages"]).compactMap { fields -> Message? in
            guard let id = text(fields["id"]), let from = text(fields["from"]), let to = text(fields["to"]) else {
                return nil
            }
            var pairs: [(name: String, value: String)] = []
            if let map = fields["fields"] as? [String: Any] {
                for key in map.keys.sorted() { if let value = text(map[key]) { pairs.append((key, value)) } }
            } else {
                for entry in list(fields["fields"]) {
                    if let name = text(entry["name"]), let value = text(entry["value"]) { pairs.append((name, value)) }
                }
            }
            return Message(id: id, from: from, to: to, label: text(fields["label"]) ?? id, fields: pairs)
        }
        record.own = state(object["own"]) ?? [:]
        if let form = object["form"] as? [String: Any] { record.primitives = ExampleForm.parse(form) }
        return record
    }

    public var jsonObject: [String: Any] {
        func stateObject(_ state: State) -> [String: Any] { state.mapValues { $0 as Any } }
        var object: [String: Any] = [
            "items": items.map { item -> [String: Any] in
                var entry: [String: Any] = ["id": item.id, "label": item.label]
                if let value = item.value { entry["value"] = value }
                return entry
            },
            "connections": connections.map { connection -> [String: Any] in
                var entry: [String: Any] = ["from": connection.from, "to": connection.to]
                if let label = connection.label { entry["label"] = label }
                return entry
            },
            "places": places.map { place -> [String: Any] in
                var entry: [String: Any] = ["id": place.id, "label": place.label, "holds": place.holds]
                if let group = place.group { entry["group"] = group }
                return entry
            },
            "start": start,
            "steps": steps.map { step -> [String: Any] in
                var entry: [String: Any] = [
                    "title": step.title,
                    "moves": step.moves.map { move -> [String: Any] in
                        var entry: [String: Any] = ["item": move.item, "to": move.to]
                        if let before = move.before { entry["before"] = before }
                        if let clause = move.clause { entry["clause"] = clause }
                        return entry
                    },
                ]
                if !step.marks.isEmpty {
                    entry["marks"] = step.marks.map { ["item": $0.item, "style": $0.style] }
                }
                if let state = step.state { entry["state"] = stateObject(state) }
                Self.addRound3(step, to: &entry)
                return entry
            },
        ]
        addRound3(to: &object)
        if let decisive {
            object["decisive"] = ["kind": decisive.kind.rawValue, "step": decisive.step, "items": decisive.items,
                                  "property": decisive.property,
                                  "naive_state": stateObject(decisive.naiveState)] as [String: Any]
        }
        if let reason { object["reason"] = reason }
        if let takeaway { object["takeaway"] = takeaway }
        if let cost { object["cost"] = cost }
        if let failsWhen { object["fails_when"] = failsWhen }
        if let primitives { object["form"] = primitives.jsonObject }
        return object
    }

    static func addRound3(_ step: Step, to entry: inout [String: Any]) {
        if !step.values.isEmpty { entry["values"] = step.values }
        if !step.labels.isEmpty { entry["labels"] = step.labels }
        if let send = step.send { entry["send"] = send }
        if let outcome = step.outcome { entry["outcome"] = outcome }
        if let knows = step.knows { entry["knows"] = knows.mapValues { $0 as Any } }
        if let proves = step.proves { entry["proves"] = proves }
    }

    func addRound3(to object: inout [String: Any]) {
        if kind == .exchange { object["kind"] = kind.rawValue }
        if !alternatives.isEmpty {
            object["alternatives"] = alternatives.map { alt -> [String: Any] in
                ["id": alt.id, "asks": alt.asks, "change": alt.change, "wrong_because": alt.wrongBecause,
                 "steps": alt.steps.map { step -> [String: Any] in
                     var entry: [String: Any] = [
                         "title": step.title,
                         "moves": step.moves.map { move -> [String: Any] in
                             var entry: [String: Any] = ["item": move.item, "to": move.to]
                             if let before = move.before { entry["before"] = before }
                             if let clause = move.clause { entry["clause"] = clause }
                             return entry
                         },
                     ]
                     if let state = step.state { entry["state"] = state.mapValues { $0 as Any } }
                     Self.addRound3(step, to: &entry)
                     return entry
                 }]
            }
        }
        if !terms.isEmpty { object["terms"] = terms.map { ["term": $0.term, "plain": $0.plain] } }
        if let opening { object["opening"] = opening }
        if let readout { object["readout"] = readout }
        if !legend.isEmpty { object["legend"] = legend }
        if !parties.isEmpty { object["parties"] = parties.map { ["id": $0.id, "label": $0.label] } }
        if !messages.isEmpty {
            object["messages"] = messages.map { message -> [String: Any] in
                ["id": message.id, "from": message.from, "to": message.to, "label": message.label,
                 "fields": Dictionary(message.fields.map { ($0.name, $0.value) }, uniquingKeysWith: { a, _ in a })]
            }
        }
        if !own.isEmpty { object["own"] = own.mapValues { $0 as Any } }
    }

    /// Ids under `prefix`, to match a drawing whose ids carry it.
    public func prefixed(_ prefix: String) -> ExampleRecord {
        guard !prefix.isEmpty else { return self }
        func id(_ value: String) -> String { value.hasPrefix(prefix) ? value : prefix + value }
        func state(_ value: State) -> State {
            Dictionary(value.map { (id($0.key), $0.value.map(id)) }, uniquingKeysWith: { first, _ in first })
        }
        var copy = self
        copy.items = items.map { Item(id: id($0.id), label: $0.label, value: $0.value) }
        copy.connections = connections.map { Connection(from: id($0.from), to: id($0.to), label: $0.label) }
        copy.places = places.map { Place(id: id($0.id), label: $0.label, holds: $0.holds.map(id), group: $0.group) }
        func stepped(_ step: Step) -> Step {
            var out = step
            out.moves = step.moves.map { Move(item: id($0.item), to: id($0.to), before: $0.before.map(id),
                                              clause: $0.clause) }
            out.marks = step.marks.map { Mark(item: id($0.item), style: $0.style) }
            out.state = step.state.map(state)
            out.values = Dictionary(step.values.map { (id($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
            let placeIDs = Set(places.map(\.id))
            out.labels = Dictionary(step.labels.map { (placeIDs.contains($0.key) ? id($0.key) : $0.key, $0.value) },
                                    uniquingKeysWith: { a, _ in a })
            return out
        }
        copy.steps = steps.map(stepped)
        copy.alternatives = alternatives.map { alt in
            var out = alt
            out.steps = alt.steps.map(stepped)
            return out
        }
        copy.decisive = decisive.map {
            Decisive(kind: $0.kind, step: $0.step, items: $0.items.map(id), property: $0.property,
                     naiveState: state($0.naiveState))
        }
        return copy
    }

    // MARK: Derived state

    public var startState: State {
        Dictionary(places.map { ($0.id, $0.holds) }, uniquingKeysWith: { first, _ in first })
    }

    public func label(_ id: String) -> String {
        items.first { $0.id == id }?.label ?? places.first { $0.id == id }?.label ?? id
    }

    /// Index 0 is after step 1. A move puts the item at the back of `to`, or just before `before`.
    public func replayed() -> (states: [State], problems: [String]) {
        var current = startState
        let itemIDs = Set(items.map(\.id))
        var states: [State] = []
        var problems: [String] = []
        for (index, step) in steps.enumerated() {
            for move in step.moves {
                guard itemIDs.contains(move.item) else {
                    problems.append("Step \(index + 1) moves \"\(move.item)\", which is not an item.")
                    continue
                }
                guard current[move.to] != nil else {
                    problems.append("Step \(index + 1) moves \(label(move.item)) to \"\(move.to)\", which is not a place.")
                    continue
                }
                for key in current.keys { current[key]?.removeAll { $0 == move.item } }
                if let before = move.before, let at = current[move.to]?.firstIndex(of: before) {
                    current[move.to]?.insert(move.item, at: at)
                } else {
                    if let before = move.before {
                        problems.append("Step \(index + 1) puts \(label(move.item)) before \(label(before)), which "
                                        + "is not in \(label(move.to)) by then.")
                    }
                    current[move.to]?.append(move.item)
                }
            }
            states.append(current)
        }
        return (states, problems)
    }

    /// Place order, front first.
    func flattened(_ state: State) -> [String] {
        places.flatMap { state[$0.id] ?? [] }
    }

    /// Empty places are ignored.
    static func same(_ lhs: State, _ rhs: State) -> Bool {
        lhs.filter { !$0.value.isEmpty } == rhs.filter { !$0.value.isEmpty }
    }

    /// 0 is the start.
    public func state(after number: Int) -> State? {
        if number == 0 { return startState }
        let states = replayed().states
        return states.indices.contains(number - 1) ? states[number - 1] : nil
    }

    // MARK: Checks

    /// `message` is written to be sent back to the model that wrote the record.
    public struct Finding: Equatable, Sendable {
        public enum Check: String, Sendable {
            case selfConsistent = "self_check"
            case earlyResult = "early_result"
            case decisive
            case conformance
            case codeConformance = "code_conformance"
            case contradiction
            case listPlace = "list_place"
            case uninformativeStep = "uninformative_step"
            /// A1–A3, T1, R11, R12, R13, X1–X5, L1.
            case alternative
            case term
            case doneRule = "done_rule"
            case size
            case values
            case exchange
            case lineMap = "line_map"
        }
        public var check: Check
        public var step: Int?
        public var place: String?
        public var want: [String]
        public var got: [String]
        public var message: String
        public init(check: Check, step: Int? = nil, place: String? = nil, want: [String] = [], got: [String] = [],
                    message: String) {
            self.check = check
            self.step = step
            self.place = place
            self.want = want
            self.got = got
            self.message = message
        }

        /// "step=3 place=b1 want=a,b got=b,a".
        public var traceDetail: String {
            var parts: [String] = []
            if let step { parts.append("step=\(step)") }
            if let place { parts.append("place=\(place)") }
            if !want.isEmpty || !got.isEmpty {
                parts.append("want=\(want.joined(separator: ","))")
                parts.append("got=\(got.joined(separator: ","))")
            }
            return parts.joined(separator: " ")
        }
    }

    func labels(_ ids: [String]) -> String {
        ids.isEmpty ? "nothing" : ids.map(label).joined(separator: ", ")
    }

    /// R1: replaying the moves gives each step's written `state`.
    public func selfConsistent() -> [Finding] {
        let (states, problems) = replayed()
        var findings = problems.map { Finding(check: .selfConsistent, message: $0) }
        let placeIDs = Set(places.map(\.id))
        for (index, step) in steps.enumerated() {
            guard let written = step.state else { continue }
            for place in written.keys.sorted() {
                let want = written[place] ?? []
                guard placeIDs.contains(place) else {
                    findings.append(Finding(check: .selfConsistent, step: index + 1, place: place,
                                            message: "Step \(index + 1)'s state names \"\(place)\", which is not a place."))
                    continue
                }
                let got = states[index][place] ?? []
                guard want != got else { continue }
                findings.append(Finding(
                    check: .selfConsistent, step: index + 1, place: place, want: want, got: got,
                    message: "Step \(index + 1) (\(step.title)) says \(label(place)) holds \(labels(want)), but "
                        + "replaying the moves from the start gives \(labels(got)). Make the moves and the state agree."))
            }
        }
        return findings
    }

    /// R1–R3 and R8: what the retry sends back. A step that changes no place is a finding.
    public func findings() -> [Finding] {
        if kind == .exchange { return exchangeFindings() + termFindings() }
        var out = selfConsistent()
        let states = replayed().states
        for (index, state) in states.enumerated() {
            let before = index == 0 ? startState : states[index - 1]
            // A deliberate no-op step informs when it is decisive or changes a mark or readout.
            let informs = !steps[index].marks.isEmpty || !steps[index].values.isEmpty
                || decisive?.step == index + 1
            if Self.same(state, before), !informs {
                out.append(Finding(check: .earlyResult, step: index + 1, got: flattened(state),
                                   message: "Step \(index + 1) (\(steps[index].title)) leaves every place as it was "
                                    + "(\(labels(flattened(state)))). Choose items so that every step changes something."))
            }
        }
        if let early = earlyResult() { out.append(early) }
        out += decisiveFindings()
        if let list = listPlace() { out.append(list) }
        out += uninformativeSteps()
        out += alternativeFindings() + termFindings() + doneRuleFindings() + valueFindings()
        return out
    }

    /// R9: a step moving every item from one place to one other, order kept, shows nothing
    /// (places drawn one per phase instead of one per value the step tells apart).
    public func uninformativeSteps() -> [Finding] {
        let states = replayed().states
        var out: [Finding] = []
        for (index, step) in steps.enumerated() where step.moves.count >= 2 && states.indices.contains(index) {
            let before = index == 0 ? startState : states[index - 1]
            let targets = Set(step.moves.map(\.to))
            guard targets.count == 1, let target = targets.first else { continue }
            let moved = step.moves.map(\.item)
            let all = flattened(before)
            guard Set(moved) == Set(all) else { continue }
            let sources = Set(moved.compactMap { item in before.first { $0.value.contains(item) }?.key })
            guard sources.count == 1, sources.first != target else { continue }
            let order = all.filter(Set(moved).contains)
            let landed = (states[index][target] ?? []).filter(Set(moved).contains)
            guard order == landed else { continue }
            out.append(Finding(
                check: .uninformativeStep, step: index + 1, place: target, want: [], got: landed,
                message: "Step \(index + 1) (\(step.title)) moves every item into \(label(target)) in the order they "
                    + "already had, so the picture shows nothing happening. Places are the real containers the "
                    + "mechanism sorts or groups items into, one place per distinct value the step tells apart, "
                    + "never one place per phase; a phase is a step title. Give the places again so each step "
                    + "spreads the items over them."))
        }
        return out
    }

    /// R2: the final state does not appear before the last step (unless nothing moves).
    public func earlyResult() -> Finding? {
        let states = replayed().states
        guard states.count >= 2, let final = states.last, !Self.same(final, startState),
              let early = states.dropLast().firstIndex(where: { Self.same($0, final) }) else { return nil }
        return Finding(
            check: .earlyResult, step: early + 1, want: flattened(final), got: flattened(states[early]),
            message: "After step \(early + 1) the places already hold the final result (\(labels(flattened(final)))), "
                + "so the steps after it change nothing the person can see. Choose other items so that the final "
                + "result appears only at the last step.")
    }

    /// R3: the decisive step touches every decisive item, `naive_state` differs there, and a tie
    /// lands two or more decisive items in one place in an order that differs from the start.
    public func decisiveFindings() -> [Finding] {
        let ask = " Choose items so that one step contains the case where the naive way fails, and give `decisive` "
            + "with that step, its items, the property that decides it, and `naive_state`: what the places would "
            + "hold after that step if the property did not hold."
        guard let decisive else {
            return [Finding(check: .decisive, message: "The example has no `decisive` step." + ask)]
        }
        guard steps.indices.contains(decisive.step - 1) else {
            return [Finding(check: .decisive, step: decisive.step,
                            message: "`decisive.step` is \(decisive.step), but the example has \(steps.count) steps." + ask)]
        }
        var findings: [Finding] = []
        let step = steps[decisive.step - 1]
        let touched = Set(step.moves.map(\.item) + step.marks.map(\.item))
        let untouched = decisive.items.filter { !touched.contains($0) }
        if decisive.items.isEmpty {
            findings.append(Finding(check: .decisive, step: decisive.step,
                                    message: "`decisive.items` is empty; name the items the deciding case is about."))
        } else if !untouched.isEmpty {
            findings.append(Finding(check: .decisive, step: decisive.step, got: untouched,
                                    message: "Step \(decisive.step) does not move or mark \(labels(untouched)), which "
                                        + "`decisive.items` names; the deciding case must happen on that step."))
        }
        let states = replayed().states
        let after = states[decisive.step - 1]
        if decisive.naiveState.isEmpty {
            findings.append(Finding(check: .decisive, step: decisive.step,
                                    message: "`decisive.naive_state` is empty." + ask))
        } else if decisive.naiveState.allSatisfy({ (after[$0.key] ?? []) == $0.value }) {
            findings.append(Finding(check: .decisive, step: decisive.step,
                                    message: "`decisive.naive_state` is the same as the state after step "
                                        + "\(decisive.step), so the naive way gives the same result there." + ask))
        }
        if decisive.kind == .tie {
            let chosen = Set(decisive.items)
            let before = decisive.step >= 2 ? states[decisive.step - 2] : startState
            func order(_ state: State) -> [String] { flattened(state).filter(chosen.contains) }
            let shared = places.first { place in (after[place.id] ?? []).filter(chosen.contains).count >= 2 }
            if let shared {
                let landed = (after[shared.id] ?? []).filter(chosen.contains)
                let previous = order(before).filter(landed.contains)
                let initial = order(startState).filter(landed.contains)
                if landed != previous {
                    findings.append(Finding(
                        check: .decisive, step: decisive.step, place: shared.id, want: previous, got: landed,
                        message: "In the tie on step \(decisive.step), \(labels(landed)) land in \(label(shared.id)) "
                            + "in a different order from the one the step before left them in (\(labels(previous)))."))
                } else if landed == initial {
                    findings.append(Finding(
                        check: .decisive, step: decisive.step, place: shared.id, got: landed,
                        message: "The tied items \(labels(landed)) are in the same order as at the start, so keeping "
                            + "their order shows nothing. Choose tied items that an earlier step put in a different "
                            + "order from the start."))
                }
            } else {
                findings.append(Finding(check: .decisive, step: decisive.step,
                                        message: "`decisive.kind` is tie, but on step \(decisive.step) no place holds "
                                            + "two or more of \(labels(decisive.items))." + ask))
            }
        }
        // A `differs` that rests on keeping an order no step tests should be a `tie`.
        if decisive.kind == .differs {
            let said = (decisive.property + " " + (reason ?? "")).lowercased()
            let rests = ["order", "stable", "stability", "preserv", "keeps", "relative"].contains { said.contains($0) }
            let exercised = steps.contains { step in
                let targets = Dictionary(grouping: step.moves, by: \.to)
                return targets.count >= 2 && targets.values.contains { $0.count >= 2 }
            }
            if rests, !exercised {
                findings.append(Finding(
                    check: .decisive, step: decisive.step,
                    message: "The reason rests on keeping an order, but no step lands two items in one place where "
                        + "their order decides the result. Make the deciding case a `tie`: choose values so that, in "
                        + "a step that spreads the items over several places, two items land in one place, in an "
                        + "order an earlier step gave them."))
            }
        }
        return findings
    }

    /// R4: steps that change no place are left out on both sides; only record places compared.
    public func conformance(walk: [State]) -> [Finding] {
        let placeIDs = places.map(\.id)
        func projected(_ state: State) -> State {
            Dictionary(placeIDs.map { ($0, state[$0] ?? []) }, uniquingKeysWith: { first, _ in first })
        }
        func changes(_ states: [State]) -> [State] {
            var out: [State] = []
            var last = projected(startState)
            for state in states.map(projected) where state != last {
                out.append(state)
                last = state
            }
            return out
        }
        let want = changes(replayed().states)
        let got = changes(walk)
        var findings: [Finding] = []
        for index in 0..<min(want.count, got.count) where want[index] != got[index] {
            let place = placeIDs.first { (want[index][$0] ?? []) != (got[index][$0] ?? []) } ?? ""
            findings.append(Finding(
                check: .conformance, step: index + 1, place: place, want: want[index][place] ?? [],
                got: got[index][place] ?? [],
                message: "Step \(index + 1) leaves \(label(place)) holding \(labels(got[index][place] ?? [])), but the "
                    + "example says \(labels(want[index][place] ?? [])) at that point. Use only the example's "
                    + "states; never recompute them."))
        }
        if want.count != got.count {
            findings.append(Finding(
                check: .conformance, want: ["\(want.count)"], got: ["\(got.count)"],
                message: "The walk changes the places \(got.count) times, but the example changes them "
                    + "\(want.count) times. Walk exactly the example's steps."))
        }
        return findings
    }

    /// The record state a code step says it reaches (0 start, k after step k) and the one it leaves.
    public struct CodeStep: Equatable, Sendable {
        public var stateRef: Int?
        public var state: State
        public init(stateRef: Int?, state: State) {
            self.stateRef = stateRef
            self.state = state
        }
    }

    /// R5: a tagged code step reaches that state; none reaches the final state early.
    public func codeConformance(_ code: [CodeStep]) -> [Finding] {
        let placeIDs = places.map(\.id)
        func projected(_ state: State) -> State {
            Dictionary(placeIDs.map { ($0, state[$0] ?? []) }, uniquingKeysWith: { first, _ in first })
        }
        var findings: [Finding] = []
        for (index, step) in code.enumerated() {
            guard let ref = step.stateRef else { continue }
            guard let want = state(after: ref) else {
                findings.append(Finding(check: .codeConformance, step: index + 1,
                                        message: "Code step \(index + 1) names state \(ref), but the example has "
                                            + "\(steps.count) steps."))
                continue
            }
            let (lhs, rhs) = (projected(want), projected(step.state))
            guard lhs != rhs else { continue }
            let place = placeIDs.first { (lhs[$0] ?? []) != (rhs[$0] ?? []) } ?? ""
            findings.append(Finding(
                check: .codeConformance, step: index + 1, place: place, want: lhs[place] ?? [], got: rhs[place] ?? [],
                message: "Code step \(index + 1) should reach the example's state after step \(ref), where "
                    + "\(label(place)) holds \(labels(lhs[place] ?? [])); it gives \(labels(rhs[place] ?? []))."))
        }
        if let final = replayed().states.last, !Self.same(final, startState), code.count >= 2,
           let early = code.dropLast().firstIndex(where: { projected($0.state) == projected(final) }) {
            findings.append(Finding(check: .codeConformance, step: early + 1,
                                    message: "Code step \(early + 1) already reaches the final result; the code "
                                        + "runs more passes than the example has."))
        }
        return findings
    }

    /// R8: input and result in separate places reads worse than one list place.
    /// Never asked of a record with connections (a traversal moves items through places by design).
    public func listPlace() -> Finding? {
        guard connections.isEmpty, places.count >= 2, let final = replayed().states.last else { return nil }
        let start = startState
        let startPlaces = places.filter { !($0.holds.isEmpty) }
        guard !startPlaces.isEmpty else { return nil }
        func place(of item: String, in state: State) -> String? { state.first { $0.value.contains(item) }?.key }
        let allMoved = items.allSatisfy { item in
            guard let from = place(of: item.id, in: start) else { return false }
            return place(of: item.id, in: final).map { $0 != from } ?? false
        }
        let emptied = startPlaces.allSatisfy { (final[$0.id] ?? []).isEmpty }
        guard allMoved, emptied else { return nil }
        let names = startPlaces.map { label($0.id) }.joined(separator: ", ")
        return Finding(check: .listPlace,
                       message: "Every item leaves \(names) and ends in another place, so the start and the result "
                        + "sit in separate places. Use one place for the list that the items leave and come back "
                        + "to, named for what it is (such as \"List\"), not for whether it is done.")
    }

    /// R6: label runs (3+) and "place: items" groups in `text` that match no record state.
    /// Only one-word labels are matched.
    public func contradictions(_ text: String) -> [Finding] {
        var known: [State] = [startState] + replayed().states
        if let naive = decisive?.naiveState {
            var merged = decisive.flatMap { state(after: $0.step) } ?? [:]
            for (key, value) in naive { merged[key] = value }
            known.append(merged)
        }
        let byLabel = labelMap()
        let words = Self.words(in: text)
        var findings: [Finding] = []
        for run in Self.runs(words, in: text, labels: byLabel) where run.items.count >= 3 {
            let fits = known.contains { state in
                Self.isSubsequence(run.items, of: flattened(state))
                    || state.values.contains { Self.isContiguous(run.items, in: $0) }
            }
            if !fits {
                findings.append(Finding(check: .contradiction, got: run.items,
                                        message: "\"\(run.text)\" matches no state of the example."))
            }
        }
        for place in places {
            for name in Set([place.id, place.label]) {
                for group in Self.groups(after: name, in: text, labels: byLabel) where !group.isEmpty {
                    let fits = known.contains { ($0[place.id] ?? []) == group }
                    if !fits {
                        findings.append(Finding(check: .contradiction, place: place.id, got: group,
                                                message: "\(name): \(labels(group)) matches no state of the example."))
                    }
                }
            }
        }
        findings += relationClaims(text)
        return findings
    }

    /// With no `tie` decisive step, any talk of ties or shared values is a finding.
    public func relationClaims(_ text: String) -> [Finding] {
        guard decisive?.kind != .tie, primitives == nil else { return [] }
        let lower = text.lowercased()
        let patterns = [#"\bti(e|es|ed|ing)\b"#, #"\bshares?\b"#, #"\bsame [a-z]+ (digit|letter|key|value|part)\b"#]
        var out: [Finding] = []
        for pattern in patterns {
            guard let range = lower.range(of: pattern, options: .regularExpression) else { continue }
            let start = lower.index(range.lowerBound, offsetBy: -40, limitedBy: lower.startIndex) ?? lower.startIndex
            let end = lower.index(range.upperBound, offsetBy: 40, limitedBy: lower.endIndex) ?? lower.endIndex
            out.append(Finding(check: .contradiction,
                               message: "\"\(lower[start..<end])\" claims items tie or share a value, but the example "
                                + "has no tie. Say only relations the facts give."))
        }
        return out
    }

    /// A letter label matches only in its own case, so the article "a" is not item "A".
    func labelMap() -> [String: String] {
        var map: [String: String] = [:]
        for item in items {
            for name in [item.label, item.value].compactMap({ $0 }) where !name.contains(" ") && !name.isEmpty {
                if map[name] == nil { map[name] = item.id }
            }
        }
        return map
    }

    struct Word { var text: String; var range: Range<String.Index> }

    static func words(in text: String) -> [Word] {
        var out: [Word] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index].isLetter || text[index].isNumber || text[index] == "_" else {
                index = text.index(after: index)
                continue
            }
            var end = index
            while end < text.endIndex, text[end].isLetter || text[end].isNumber || text[end] == "_" {
                end = text.index(after: end)
            }
            out.append(Word(text: String(text[index..<end]), range: index..<end))
            index = end
        }
        return out
    }

    static let listSeparators: Set<Character> = [",", ";", "→", "-", ">", "|", "/", "(", ")", "[", "]", " ", "\n", "\t"]
    static let listWords: Set<String> = ["and", "then"]

    struct Run { var items: [String]; var text: String }

    /// Labels separated only by list punctuation, spaces, "and" or "then".
    static func runs(_ words: [Word], in text: String, labels: [String: String]) -> [Run] {
        var out: [Run] = []
        var current: [Word] = []
        func flush() {
            if let first = current.first, let last = current.last {
                out.append(Run(items: current.compactMap { labels[$0.text] },
                               text: String(text[first.range.lowerBound..<last.range.upperBound])))
            }
            current = []
        }
        var previous: Word?
        for word in words {
            defer { previous = word }
            if listWords.contains(word.text.lowercased()), !current.isEmpty { continue }
            guard labels[word.text] != nil else { flush(); continue }
            if let previous, !current.isEmpty {
                let gap = text[previous.range.upperBound..<word.range.lowerBound]
                if !gap.allSatisfy(listSeparators.contains) { flush() }
            }
            current.append(word)
        }
        flush()
        return out
    }

    static func isSubsequence(_ needle: [String], of haystack: [String]) -> Bool {
        var index = haystack.startIndex
        for item in needle {
            guard let found = haystack[index...].firstIndex(of: item) else { return false }
            index = haystack.index(after: found)
        }
        return true
    }

    static func isContiguous(_ needle: [String], in haystack: [String]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else { return false }
        return (0...(haystack.count - needle.count)).contains { Array(haystack[$0..<($0 + needle.count)]) == needle }
    }

    static func groups(after name: String, in text: String, labels: [String: String]) -> [[String]] {
        var out: [[String]] = []
        var search = text.startIndex..<text.endIndex
        while let found = text.range(of: name, options: [.caseInsensitive], range: search) {
            search = found.upperBound..<text.endIndex
            // Whole word only.
            if found.lowerBound > text.startIndex {
                let before = text[text.index(before: found.lowerBound)]
                if before.isLetter || before.isNumber { continue }
            }
            var cursor = found.upperBound
            while cursor < text.endIndex, text[cursor] == " " { cursor = text.index(after: cursor) }
            guard cursor < text.endIndex, text[cursor] == ":" else { continue }
            cursor = text.index(after: cursor)
            var group: [String] = []
            for word in words(in: String(text[cursor...])) {
                if listWords.contains(word.text.lowercased()) { continue }
                guard let id = labels[word.text] else { break }
                group.append(id)
            }
            out.append(group)
        }
        return out
    }

    // MARK: For later layers

    public var stateLines: [String] {
        if let form = primitives {
            return ["Start: " + form.describe(state: 0)] + form.steps.indices.map { index in
                "Step \(index + 1) (\(form.steps[index].title)): " + form.describe(state: index + 1)
            }
        }
        func describe(_ state: State) -> String {
            places.map { "\($0.label): \(labels(state[$0.id] ?? []))" }.joined(separator: "; ")
        }
        var lines = ["Start: " + describe(startState)]
        for (index, state) in replayed().states.enumerated() {
            lines.append("Step \(index + 1) (\(steps[index].title)): " + describe(state))
        }
        return lines
    }

    /// Includes the rule to copy facts and never recompute them.
    public var factsBlock: String {
        var lines = ["Facts of the example on the whiteboard (copy them, never recompute them):"] + stateLines
        if let form = primitives { return primitivesFactsBlock(form, lines: lines) }
        if let decisive {
            let naive = places.compactMap { place -> String? in
                guard let held = decisive.naiveState[place.id] else { return nil }
                return "\(place.label): \(labels(held))"
            }.joined(separator: "; ")
            let title = steps.indices.contains(decisive.step - 1) ? steps[decisive.step - 1].title : ""
            lines.append("The deciding step: step \(decisive.step)" + (title.isEmpty ? "" : " (\(title))")
                         + ", about \(labels(decisive.items)): \(decisive.property)"
                         + (naive.isEmpty ? "" : ". Without it: \(naive)."))
        }
        if let reason { lines.append("Why it works: " + reason) }
        if let cost { lines.append("Cost: " + cost) }
        if let failsWhen { lines.append("When it fails: " + failsWhen) }
        lines.append("When you speak about this example, take its values, its number of steps and its results "
                     + "from these facts only. Do not state a value, a count or a result that is not in them; say it "
                     + "in general words instead.")
        lines.append("Never claim a relation between items (that they tie, are equal, share a value, or come "
                     + "before or after each other) unless these states or the deciding step show it."
                     + (decisive?.kind == .tie ? "" : " This example has no tie: do not speak of ties at all."))
        return lines.joined(separator: "\n")
    }

    func primitivesFactsBlock(_ form: ExampleForm, lines start: [String]) -> String {
        var lines = start
        if let claim = form.claim {
            if !claim.purpose.isEmpty { lines.append("What the idea makes sure of: " + claim.purpose) }
            if !claim.reason.isEmpty { lines.append("Why it works: " + claim.reason) }
        }
        if let witness = form.witness, let title = title(ofStep: witness.step) {
            lines.append("The step where the reason shows: \"\(title)\": " + witness.shows
                         + (witness.naive.isEmpty ? "" : " A naive way gives instead: " + witness.naive)
                         + (witness.whyDifferent.isEmpty ? "" : " " + witness.whyDifferent))
        }
        if let takeaway = form.takeaway { lines.append("Takeaway: " + takeaway) }
        lines.append("When you speak about this example, take its values, its number of steps and its results "
                     + "from these facts only. Do not state a value, a count or a result that is not in them; say it "
                     + "in general words instead.")
        lines.append("Never claim a relation between things that these states or the witness do not show.")
        return lines.joined(separator: "\n")
    }

    public func labelList(_ ids: [String]) -> String { labels(ids) }

    public func describe(_ state: State) -> String {
        places.map { "\($0.label): \(labels(state[$0.id] ?? []))" }.joined(separator: "; ")
    }

    /// 1-based.
    public func title(ofStep number: Int) -> String? {
        steps.indices.contains(number - 1) ? steps[number - 1].title : nil
    }

    /// For the voice on a paused walk. Steps are named by title, never by number; `shownThrough`
    /// is 1-based (0 is none). A spent fact is named as already said, never given again.
    public func frameAnswerLines(shownThrough: Int, asked: String = "", spent: Set<String> = []) -> [String] {
        if let form = primitives { return primitivesFrameLines(form, shownThrough: shownThrough, spent: spent) }
        var lines = ["The example's record (copy its facts; never recompute them). Each step is named by the title "
                     + "shown on screen:",
                     "Start: " + describe(startState)]
        for (index, state) in replayed().states.enumerated() {
            let when = index < shownThrough ? "shown" : "still to come, not shown yet"
            lines.append("\"\(steps[index].title)\" (\(when)): " + describe(state))
        }
        let contrast = contrast(for: asked)
        if let alt = contrast.alternative, let final = alternativeStates(alt).states.last {
            lines.append("The contrast for this question, drawn on the picture now: \(alt.change.isEmpty ? alt.asks : alt.change). "
                         + "That way ends with \(describe(final)), not \(describe(replayed().states.last ?? startState))."
                         + (alt.wrongBecause.isEmpty ? "" : " " + alt.wrongBecause)
                         + " Say what the other way gives, with its items, while it is drawn.")
        }
        if let decisive, let title = title(ofStep: decisive.step) {
            if !spent.contains("property") {
                lines.append("The deciding step is \"\(title)\", about \(labels(decisive.items)): \(decisive.property)")
            }
            let naive = places.compactMap { place -> String? in
                guard let held = decisive.naiveState[place.id] else { return nil }
                return "\(place.label): \(labels(held))"
            }.joined(separator: "; ")
            if !naive.isEmpty, contrast.alternative == nil, !spent.contains("naive") {
                lines.append("Without that property, after \"\(title)\" the places would hold: \(naive).")
            }
        }
        if let reason {
            lines.append(spent.contains("reason")
                         ? "Already said: \"\(reason)\" Do not repeat it; build on it."
                         : "Why it works (the example's own reason): " + reason)
        }
        if !terms.isEmpty {
            lines.append("Terms: define each the first time you use it, in these plain words; use no other technical "
                         + "term: " + terms.map { "\($0.term) = \($0.plain)" }.joined(separator: "; ") + ".")
        }
        if decisive?.kind != .tie, kind == .state {
            lines.append("This example has no tie: never say that items tie, share a value or have the same value.")
        }
        return lines
    }

    func primitivesFrameLines(_ form: ExampleForm, shownThrough: Int, spent: Set<String>) -> [String] {
        var lines = ["The example's record (copy its facts; never recompute them). Each step is named by the title "
                     + "shown on screen:", "Start: " + form.describe(state: 0)]
        for (index, step) in form.steps.enumerated() {
            let when = index < shownThrough ? "shown" : "still to come, not shown yet"
            lines.append("\"\(step.title)\" (\(when)): " + form.describe(state: index + 1)
                         + (step.cause.isEmpty ? "" : " Cause: " + step.cause))
        }
        if let witness = form.witness, let title = title(ofStep: witness.step) {
            if !spent.contains("property") {
                lines.append("The step where the reason shows is \"\(title)\": " + witness.shows)
            }
            if !witness.naive.isEmpty, !spent.contains("naive") {
                lines.append("A naive way gives there instead: " + witness.naive
                             + (witness.whyDifferent.isEmpty ? "" : " " + witness.whyDifferent))
            }
        }
        if let reason {
            lines.append(spent.contains("reason")
                         ? "Already said: \"\(reason)\" Do not repeat it; build on it."
                         : "Why it works (the example's own reason): " + reason)
        }
        if let purpose = form.claim?.purpose, !purpose.isEmpty { lines.append("What the idea makes sure of: " + purpose) }
        return lines
    }

    public var traceSummary: String {
        let selfCheck = selfConsistent().first.map { "fail(\($0.traceDetail))" } ?? "ok"
        let early = earlyResult().map { "yes(step=\($0.step ?? 0))" } ?? "no"
        let decisiveText = decisive.map { "\($0.kind.rawValue)@\($0.step)" } ?? "none"
        let decisiveCheck = decisiveFindings().isEmpty ? "ok" : "fail"
        return "steps=\(steps.count) moves=\(steps.reduce(0) { $0 + $1.moves.count }) self_check=\(selfCheck) "
            + "early_result=\(early) decisive=\(decisiveText) decisive_check=\(decisiveCheck) "
            + "items=\(decisive?.items.joined(separator: ",") ?? "")"
            + " list_place=\(listPlace() == nil ? "ok" : "separate")"
            + " r9=\(uninformativeSteps().first.map { "fail(step=\($0.step ?? 0) place=\($0.place ?? ""))" } ?? "ok")"
    }
}

// Fields are written as [[name, value], ...]: Swift cannot synthesize Codable for tuples.
extension ExampleRecord.Message {
    private enum CodingKeys: String, CodingKey { case id, from, to, label, fields }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let pairs = try c.decode([[String]].self, forKey: .fields)
        self.init(id: try c.decode(String.self, forKey: .id), from: try c.decode(String.self, forKey: .from),
                  to: try c.decode(String.self, forKey: .to), label: try c.decode(String.self, forKey: .label),
                  fields: pairs.map { (name: $0.first ?? "", value: $0.count > 1 ? $0[1] : "") })
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(from, forKey: .from)
        try c.encode(to, forKey: .to)
        try c.encode(label, forKey: .label)
        try c.encode(fields.map { [$0.name, $0.value] }, forKey: .fields)
    }
}
