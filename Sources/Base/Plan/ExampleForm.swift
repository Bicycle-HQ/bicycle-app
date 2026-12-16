import Foundation

// One worked example as shared parts the writer fills per question. The writer writes only the first state and the
// steps; code computes later states. Lowered to `ExampleRecord`.

/// `CANVAS_EXAMPLE_FORM=moulds` keeps the three-mould record and its checks.
public enum ExampleFormMode: String, Sendable {
    case primitives, moulds

    public static let current: ExampleFormMode =
        ProcessInfo.processInfo.environment["CANVAS_EXAMPLE_FORM"]?.lowercased() == "moulds" ? .moulds : .primitives
}

public struct ExampleForm: Equatable, Sendable, Codable {
    /// Walk style values: current, queued, visited, normal.
    public static let mark = "mark"
    public static let maxThingsPerState = 12
    public static let maxFocus = 4
    public static let maxCurvePoints = 12

    // MARK: Parts

    /// `values` show beside the label ("B · dist=4").
    public struct Thing: Equatable, Sendable, Codable {
        public var id: String
        public var label: String
        public var values: [String: String]
        /// Nil keeps the default labels; full values stay authoritative for state and narration.
        public var display: [String]?
        public init(id: String, label: String, values: [String: String] = [:], display: [String]? = nil) {
            self.id = id
            self.label = label
            self.values = values
            self.display = display
        }
    }

    /// `holds` is front first. `party` marks one side of an exchange; `input` the holder
    /// where the problem gives its items (see `openedFromInput`).
    public struct Holder: Equatable, Sendable, Codable {
        public var id: String
        public var label: String
        public var holds: [String]
        public var party: Bool
        public var input: Bool
        public init(id: String, label: String, holds: [String] = [], party: Bool = false, input: Bool = false) {
            self.id = id
            self.label = label
            self.holds = holds
            self.party = party
            self.input = input
        }
    }

    /// An undirected link matches either way round.
    public struct Link: Equatable, Sendable, Codable {
        public var from: String
        public var to: String
        public var label: String?
        public var directed: Bool
        public init(from: String, to: String, label: String? = nil, directed: Bool = false) {
            self.from = from
            self.to = to
            self.label = label
            self.directed = directed
        }

        func joins(_ from: String, _ to: String) -> Bool {
            (self.from == from && self.to == to) || (!directed && self.from == to && self.to == from)
        }
    }

    public struct Table: Equatable, Sendable, Codable {
        public struct Row: Equatable, Sendable, Codable {
            public var id: String
            public var cells: [String]
            public init(id: String, cells: [String]) {
                self.id = id
                self.cells = cells
            }
        }
        public var id: String
        public var label: String
        public var columns: [String]
        public var rows: [Row]
        public init(id: String, label: String, columns: [String], rows: [Row] = []) {
            self.id = id
            self.label = label
            self.columns = columns
            self.rows = rows
        }
    }

    public struct Plot: Equatable, Sendable, Codable {
        public struct Point: Equatable, Sendable, Codable {
            public var x: Double
            public var y: Double
            public init(x: Double, y: Double) {
                self.x = x
                self.y = y
            }
        }
        public struct Marker: Equatable, Sendable, Codable {
            public var id: String
            public var label: String
            public var at: Point
            public var note: String?
            public init(id: String, label: String, at: Point, note: String? = nil) {
                self.id = id
                self.label = label
                self.at = at
                self.note = note
            }
        }
        public var id: String
        public var label: String
        public var x: String
        public var y: String
        public var curve: [Point]
        public var points: [Marker]
        public init(id: String, label: String, x: String, y: String, curve: [Point] = [], points: [Marker] = []) {
            self.id = id
            self.label = label
            self.x = x
            self.y = y
            self.curve = curve
            self.points = points
        }
    }

    public enum Place: Equatable, Sendable, Codable {
        case back, front
        case before(String)
    }

    public enum Op: Equatable, Sendable, Codable {
        /// `nil` clears it.
        case set(thing: String, name: String, value: String?)
        case mark(thing: String, style: String)
        /// Taken out of the holder it was in.
        case put(thing: String, into: String, at: Place)
        case take(thing: String)
        /// Each holder's things in order, front first, put at the back of `into`.
        case collect(from: [String], into: String)
        /// A new link, or a new label for an existing one.
        case link(Link)
        case unlink(from: String, to: String)
        case cell(table: String, row: String, column: String, value: String)
        case addRow(table: String, row: Table.Row)
        case point(id: String, at: Plot.Point, note: String?)
    }

    public struct Claim: Equatable, Sendable, Codable {
        public var purpose: String
        public var reason: String
        public init(purpose: String, reason: String) {
            self.purpose = purpose
            self.reason = reason
        }
    }

    public struct Step: Equatable, Sendable, Codable {
        public var title: String
        public var ops: [Op]
        public var cause: String
        /// Thing, holder, row (`row` or `row:column`) or point ids.
        public var focus: [String]
        /// The sentence the voice says for this step.
        public var say: String
        /// Kept so malformed operations never become an observation beat.
        public var operationProblems: [String] = []
        public init(title: String, ops: [Op], cause: String = "", focus: [String] = [], say: String = "") {
            self.title = title
            self.ops = ops
            self.cause = cause
            self.focus = focus
            self.say = say
        }
    }

    public struct Witness: Equatable, Sendable, Codable {
        /// 1-based.
        public var step: Int
        public var things: [String]
        public var shows: String
        public var naive: String
        public var whyDifferent: String
        public init(step: Int, things: [String] = [], shows: String, naive: String, whyDifferent: String = "") {
            self.step = step
            self.things = things
            self.shows = shows
            self.naive = naive
            self.whyDifferent = whyDifferent
        }
    }

    public var claim: Claim?
    public var witness: Witness?
    public var things: [Thing]
    public var holders: [Holder]
    public var links: [Link]
    public var tables: [Table]
    public var plots: [Plot]
    public var opening: String?
    public var steps: [Step]
    public var takeaway: String?
    public var experiment: ExampleExperiment?

    public init(claim: Claim? = nil, witness: Witness? = nil, things: [Thing] = [], holders: [Holder] = [],
                links: [Link] = [], tables: [Table] = [], plots: [Plot] = [], opening: String? = nil,
                steps: [Step] = [], takeaway: String? = nil) {
        self.claim = claim
        self.witness = witness
        self.things = things
        self.holders = holders
        self.links = links
        self.tables = tables
        self.plots = plots
        self.opening = opening
        self.steps = steps
        self.takeaway = takeaway
    }

    // MARK: Reading

    /// `nil` when the object has no `steps` and no part. Also reads the `states[0].facts` / `changes` shape.
    public static func parse(_ object: [String: Any]) -> ExampleForm? {
        let partKeys = ["things", "holders", "links", "tables", "plots", "states"]
        guard object["steps"] != nil || partKeys.contains(where: { object[$0] != nil }) else { return nil }
        let claimFields = object["claim"] as? [String: Any] ?? [:]
        let purpose = text(claimFields["purpose"]) ?? text(object["purpose"])
        let reason = text(claimFields["reason"]) ?? text(object["reason"])
        var form = ExampleForm()
        form.claim = purpose != nil || reason != nil ? Claim(purpose: purpose ?? "", reason: reason ?? "") : nil
        form.takeaway = text(object["takeaway"])
        form.experiment = (object["experiment"] as? [String: Any]).flatMap(ExampleExperiment.parse)
        let start = object["start"] as? [String: Any]
        form.opening = text(object["say"]) ?? text(object["opening"]) ?? text(start?["say"])
            ?? text(object["start"])
        func part(_ key: String) -> [[String: Any]] { list(object[key] ?? start?[key]) }
        for fields in part("things") {
            guard let id = text(fields["id"]) else { continue }
            let label = text(fields["label"]) ?? id
            if fields["holds"] != nil {
                form.holders.append(Holder(id: id, label: label, holds: ids(fields["holds"]),
                                           party: bool(fields["party"]) || text(fields["role"]) == "party",
                                           input: bool(fields["input"])))
                continue
            }
            var values = stringMap(fields["values"])
            if let value = text(fields["value"]), values["value"] == nil { values["value"] = value }
            if let mark = text(fields["mark"]) { values[Self.mark] = mark.lowercased() }
            form.things.append(Thing(id: id, label: label, values: values,
                                     display: (fields["display"] as? [Any]).map { $0.compactMap { $0 as? String } }))
        }
        for fields in part("holders") {
            guard let id = text(fields["id"]) else { continue }
            form.holders.append(Holder(id: id, label: text(fields["label"]) ?? id, holds: ids(fields["holds"]),
                                       party: bool(fields["party"]) || text(fields["role"]) == "party",
                                       input: bool(fields["input"])))
        }
        form.links = part("links").compactMap(linkIn)
        form.tables = part("tables").compactMap(tableIn)
        form.plots = part("plots").compactMap(plotIn)
        if let states = object["states"] as? [Any], let first = states.first as? [String: Any] {
            form.readLegacyStart(first["facts"] as? [Any] ?? [])
            if form.opening == nil { form.opening = text(first["say"]) }
        }
        form.steps = list(object["steps"]).enumerated().map { index, fields in
            let raw = fields["do"] ?? fields["ops"]
            let entries = raw as? [Any] ?? []
            var ops = entries.compactMap { ($0 as? [String: Any]).flatMap(opIn) }
            var malformed = entries.count - ops.count
            if ops.isEmpty, let changes = fields["changes"] as? [Any] {
                ops = changes.compactMap(legacyChange)
                malformed += changes.count - ops.count
            }
            var step = Step(title: text(fields["title"]) ?? "Step \(index + 1)", ops: ops,
                            cause: text(fields["cause"]) ?? "", focus: (fields["focus"] as? [Any] ?? []).compactMap(text),
                            say: text(fields["say"]) ?? "")
            if malformed > 0 || (raw != nil && !(raw is [Any])) {
                step.operationProblems = ["it contains an unreadable operation"]
            }
            return step
        }
        if let fields = object["witness"] as? [String: Any] {
            let step = (fields["step"] as? NSNumber)?.intValue
                ?? text(fields["step"]).flatMap { Int($0.filter(\.isNumber)) } ?? 0
            form.witness = Witness(step: step, things: ids(fields["things"]), shows: text(fields["shows"]) ?? "",
                                   naive: text(fields["naive"]) ?? "", whyDifferent: text(fields["why_different"]) ?? "")
        }
        return form
    }

    static func text(_ value: Any?) -> String? {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }
    static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue.isFinite ? number.doubleValue : nil }
        if let string = value as? String, let number = Double(string.trimmingCharacters(in: .whitespaces)), number.isFinite { return number }
        return nil
    }
    static func bool(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        if let string = value as? String { return ["true", "yes", "1"].contains(string.lowercased()) }
        return false
    }
    static func list(_ value: Any?) -> [[String: Any]] { (value as? [Any] ?? []).compactMap { $0 as? [String: Any] } }
    static func ids(_ value: Any?) -> [String] { (value as? [Any] ?? []).compactMap(text) }
    static func stringMap(_ value: Any?) -> [String: String] {
        guard let map = value as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (key, value) in map { if let value = text(value) { out[key] = value } }
        return out
    }
    static func point(_ value: Any?) -> Plot.Point? {
        if let pair = value as? [Any], pair.count >= 2, let x = number(pair[0]), let y = number(pair[1]) {
            return Plot.Point(x: x, y: y)
        }
        if let fields = value as? [String: Any], let x = number(fields["x"]), let y = number(fields["y"]) {
            return Plot.Point(x: x, y: y)
        }
        return nil
    }

    static func linkIn(_ fields: [String: Any]) -> Link? {
        guard let from = text(fields["from"]), let to = text(fields["to"]) else { return nil }
        return Link(from: from, to: to, label: text(fields["label"] ?? fields["weight"]), directed: bool(fields["directed"]))
    }

    static func rowIn(_ fields: [String: Any], index: Int) -> Table.Row? {
        let cells = (fields["cells"] as? [Any] ?? []).map { text($0) ?? "" }
        guard !cells.isEmpty else { return nil }
        return Table.Row(id: text(fields["id"]) ?? "r\(index + 1)", cells: cells)
    }

    static func tableIn(_ fields: [String: Any]) -> Table? {
        guard let id = text(fields["id"]) else { return nil }
        let rows = list(fields["rows"]).enumerated().compactMap { rowIn($0.element, index: $0.offset) }
        return Table(id: id, label: text(fields["label"]) ?? id,
                     columns: (fields["columns"] as? [Any] ?? []).map { text($0) ?? "" }, rows: rows)
    }

    static func plotIn(_ fields: [String: Any]) -> Plot? {
        guard let id = text(fields["id"]) else { return nil }
        let curve = (fields["curve"] as? [Any] ?? []).compactMap(point)
        let points = list(fields["points"]).compactMap { entry -> Plot.Marker? in
            guard let pid = text(entry["id"]), let at = point(entry["at"]) ?? point(entry) else { return nil }
            return Plot.Marker(id: pid, label: text(entry["label"]) ?? pid, at: at, note: text(entry["note"]))
        }
        return Plot(id: id, label: text(fields["label"]) ?? id, x: text(fields["x"]) ?? "x", y: text(fields["y"]) ?? "y",
                    curve: curve, points: points)
    }

    static func opIn(_ fields: [String: Any]) -> Op? {
        let names = ["set", "mark", "put", "take", "collect", "link", "unlink", "cell", "add_row", "point"]
        let name = text(fields["op"])?.lowercased() ?? names.first { fields[$0] != nil }
        // The op's name may carry its subject: `{"put":"B","into":"q"}`.
        func subject(_ keys: String...) -> String? {
            for key in keys { if let value = text(fields[key]) { return value } }
            return name.flatMap { text(fields[$0]) }
        }
        switch name {
        case "set":
            guard let thing = subject("thing", "id"),
                  let attribute = text(fields["name"] ?? fields["attribute"] ?? fields["is"]) else { return nil }
            return .set(thing: thing, name: attribute, value: text(fields["value"] ?? fields["to"]))
        case "mark":
            guard let thing = subject("thing", "id") else { return nil }
            return .mark(thing: thing, style: (text(fields["as"] ?? fields["style"] ?? fields["value"]) ?? "current")
                .lowercased())
        case "put":
            guard let thing = subject("thing", "id"), let into = text(fields["into"] ?? fields["to"]) else { return nil }
            let place: Place
            if let before = text(fields["before"]) {
                place = .before(before)
            } else {
                place = text(fields["at"])?.lowercased() == "front" ? .front : .back
            }
            return .put(thing: thing, into: into, at: place)
        case "take":
            guard let thing = subject("thing", "id") else { return nil }
            return .take(thing: thing)
        case "collect":
            let from = ids(fields["from"] ?? fields["collect"])
            guard !from.isEmpty, let into = text(fields["into"] ?? fields["to"]) else { return nil }
            return .collect(from: from, into: into)
        case "link":
            guard let link = linkIn(fields) else { return nil }
            return .link(link)
        case "unlink":
            guard let from = text(fields["from"]), let to = text(fields["to"]) else { return nil }
            return .unlink(from: from, to: to)
        case "cell":
            guard let table = subject("table"), let row = text(fields["row"]), let column = text(fields["column"]),
                  let value = text(fields["value"] ?? fields["to"]) else { return nil }
            return .cell(table: table, row: row, column: column, value: value)
        case "add_row":
            guard let table = subject("table") else { return nil }
            let fieldsOfRow = fields["row"] as? [String: Any] ?? fields
            guard let row = rowIn(fieldsOfRow, index: 0) else { return nil }
            return .addRow(table: table, row: Table.Row(id: text(fieldsOfRow["id"]) ?? "r_new", cells: row.cells))
        case "point":
            guard let id = subject("id", "point"), let at = point(fields["to"] ?? fields["at"]) ?? point(fields) else {
                return nil
            }
            return .point(id: id, at: at, note: text(fields["note"] ?? fields["label"]))
        default:
            return nil
        }
    }

    /// `in` facts fill holders in fact order, `links` facts are links, others are values.
    mutating func readLegacyStart(_ facts: [Any]) {
        var known = Set(things.map(\.id))
        for raw in facts {
            guard let fact = Self.legacyFact(raw) else { continue }
            switch fact.attribute.lowercased() {
            case "in":
                guard let holder = fact.value else { continue }
                if let index = holders.firstIndex(where: { $0.id == holder }) {
                    if !holders[index].holds.contains(fact.thing) { holders[index].holds.append(fact.thing) }
                } else {
                    let label = things.first { $0.id == holder }?.label ?? holder
                    things.removeAll { $0.id == holder }
                    holders.append(Holder(id: holder, label: label, holds: [fact.thing]))
                }
            case "links", "link":
                if let to = fact.value { links.append(Link(from: fact.thing, to: to)) }
            default:
                guard let value = fact.value else { continue }
                if let index = things.firstIndex(where: { $0.id == fact.thing }) {
                    things[index].values[fact.attribute.lowercased() == Self.mark ? Self.mark : fact.attribute] = value
                } else if !known.contains(fact.thing), !holders.contains(where: { $0.id == fact.thing }) {
                    things.append(Thing(id: fact.thing, label: fact.thing, values: [fact.attribute: value]))
                    known.insert(fact.thing)
                }
            }
        }
        let holderIDs = Set(holders.map(\.id))
        things.removeAll { holderIDs.contains($0.id) }
    }

    static func legacyFact(_ value: Any) -> (thing: String, attribute: String, value: String?, before: String?)? {
        if let array = value as? [Any], array.count >= 2, let thing = text(array[0]), let name = text(array[1]) {
            return (thing, name, array.count >= 3 ? text(array[2]) : nil, array.count >= 4 ? text(array[3]) : nil)
        }
        if let fields = value as? [String: Any], let thing = text(fields["thing"]),
           let name = text(fields["is"] ?? fields["attribute"]) {
            return (thing, name, text(fields["value"] ?? fields["to"]), text(fields["before"]))
        }
        return nil
    }

    static func legacyChange(_ value: Any) -> Op? {
        guard let fact = legacyFact(value) else { return nil }
        switch fact.attribute.lowercased() {
        case "in":
            guard let holder = fact.value else { return .take(thing: fact.thing) }
            var before = fact.before
            if let raw = before, raw.lowercased().hasPrefix("before:") {
                before = String(raw.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            }
            return .put(thing: fact.thing, into: holder, at: before.map { .before($0) } ?? .back)
        case "links", "link":
            guard let to = fact.value else { return nil }
            return .link(Link(from: fact.thing, to: to))
        case mark:
            return .mark(thing: fact.thing, style: (fact.value ?? "normal").lowercased())
        default:
            return .set(thing: fact.thing, name: fact.attribute, value: fact.value)
        }
    }

    public var jsonObject: [String: Any] {
        func linkObject(_ link: Link) -> [String: Any] {
            var out: [String: Any] = ["from": link.from, "to": link.to, "directed": link.directed]
            if let label = link.label { out["label"] = label }
            return out
        }
        func rowObject(_ row: Table.Row) -> [String: Any] { ["id": row.id, "cells": row.cells] }
        func pointArray(_ point: Plot.Point) -> [Any] { [point.x, point.y] }
        func opObject(_ op: Op) -> [String: Any] {
            switch op {
            case let .set(thing, name, value):
                return ["op": "set", "thing": thing, "name": name, "value": value.map { $0 as Any } ?? NSNull()]
            case let .mark(thing, style): return ["op": "mark", "thing": thing, "as": style]
            case let .put(thing, into, place):
                var out: [String: Any] = ["op": "put", "thing": thing, "into": into]
                switch place {
                case .back: out["at"] = "back"
                case .front: out["at"] = "front"
                case let .before(other): out["before"] = other
                }
                return out
            case let .take(thing): return ["op": "take", "thing": thing]
            case let .collect(from, into): return ["op": "collect", "from": from, "into": into]
            case let .link(link): return linkObject(link).merging(["op": "link"]) { _, new in new }
            case let .unlink(from, to): return ["op": "unlink", "from": from, "to": to]
            case let .cell(table, row, column, value):
                return ["op": "cell", "table": table, "row": row, "column": column, "value": value]
            case let .addRow(table, row): return ["op": "add_row", "table": table, "row": rowObject(row)]
            case let .point(id, at, note):
                var out: [String: Any] = ["op": "point", "id": id, "to": pointArray(at)]
                if let note { out["note"] = note }
                return out
            }
        }
        var object: [String: Any] = [
            "things": things.map { thing -> [String: Any] in
                var fields: [String: Any] = ["id": thing.id, "label": thing.label, "values": thing.values]
                if let display = thing.display { fields["display"] = display }
                return fields
            },
            "holders": holders.map { holder -> [String: Any] in
                ["id": holder.id, "label": holder.label, "holds": holder.holds, "party": holder.party,
                 "input": holder.input]
            },
            "links": links.map(linkObject),
            "tables": tables.map { table -> [String: Any] in
                ["id": table.id, "label": table.label, "columns": table.columns, "rows": table.rows.map(rowObject)]
            },
            "plots": plots.map { plot -> [String: Any] in
                ["id": plot.id, "label": plot.label, "x": plot.x, "y": plot.y, "curve": plot.curve.map(pointArray),
                 "points": plot.points.map { marker -> [String: Any] in
                     var out: [String: Any] = ["id": marker.id, "label": marker.label, "at": pointArray(marker.at)]
                     if let note = marker.note { out["note"] = note }
                     return out
                 }]
            },
            "steps": steps.map { step -> [String: Any] in
                ["title": step.title, "do": step.ops.map(opObject), "cause": step.cause, "focus": step.focus,
                 "say": step.say]
            },
        ]
        if let opening { object["say"] = opening }
        if let claim { object["claim"] = ["purpose": claim.purpose, "reason": claim.reason] }
        if let witness {
            object["witness"] = ["step": witness.step, "things": witness.things, "shows": witness.shows,
                                 "naive": witness.naive, "why_different": witness.whyDifferent] as [String: Any]
        }
        if let takeaway { object["takeaway"] = takeaway }
        if let experiment { object["experiment"] = experiment.jsonObject }
        return object
    }

    // MARK: States as data

    public struct Snapshot: Equatable, Sendable {
        /// The mark among them.
        public var values: [String: [String: String]] = [:]
        /// Front first.
        public var holders: [String: [String]] = [:]
        public var links: [Link] = []
        public var tables: [String: Table] = [:]
        public var points: [String: Plot.Marker] = [:]
        public init() {}

        public func holder(of thing: String) -> String? { holders.first { $0.value.contains(thing) }?.key }
        public func link(_ from: String, _ to: String) -> Link? { links.first { $0.joins(from, to) } }
    }

    var holderIDs: Set<String> { Set(holders.map(\.id)) }
    var thingIDs: Set<String> { Set(things.map(\.id)) }

    public func label(_ id: String) -> String {
        things.first { $0.id == id }?.label ?? holders.first { $0.id == id }?.label
            ?? tables.first { $0.id == id }?.label ?? plots.first { $0.id == id }?.label
            ?? plots.lazy.flatMap(\.points).first { $0.id == id }?.label ?? id
    }

    public func startSnapshot() -> (snapshot: Snapshot, problems: [String]) {
        var out = Snapshot()
        var problems: [String] = []
        for thing in things where !thing.values.isEmpty { out.values[thing.id] = thing.values }
        let known = thingIDs
        var placed = Set<String>()
        for holder in holders {
            var held: [String] = []
            for id in holder.holds {
                guard known.contains(id) else { problems.append("\(holder.label) holds \"\(id)\", which is not a thing"); continue }
                guard placed.insert(id).inserted else {
                    problems.append("\(label(id)) is in two holders; kept in the first"); continue
                }
                held.append(id)
            }
            out.holders[holder.id] = held
        }
        for link in links {
            guard known.contains(link.from), known.contains(link.to) else {
                problems.append("the link \(link.from)–\(link.to) names a thing that does not exist"); continue
            }
            if out.link(link.from, link.to) == nil { out.links.append(link) }
        }
        for table in tables { out.tables[table.id] = table }
        for plot in plots { for marker in plot.points { out.points[marker.id] = marker } }
        return (out, problems)
    }

    public func expanded(_ op: Op, in snapshot: Snapshot) -> (ops: [Op], problem: String?) {
        guard case let .collect(from, into) = op else { return ([op], nil) }
        var out: [Op] = []
        for source in from {
            guard let held = snapshot.holders[source] else { return ([], "collects from \"\(source)\", which is not a holder") }
            out += held.map { .put(thing: $0, into: into, at: .back) }
        }
        return (out, nil)
    }

    public func applying(_ op: Op, to snapshot: Snapshot) -> (snapshot: Snapshot, problem: String?) {
        var out = snapshot
        let known = thingIDs
        let holderIDs = self.holderIDs
        switch op {
        case let .set(thing, name, value):
            guard known.contains(thing) || holderIDs.contains(thing) else { return (snapshot, "\"\(thing)\" is not a thing") }
            out.values[thing, default: [:]][name] = value
            if out.values[thing]?.isEmpty == true { out.values[thing] = nil }
        case let .mark(thing, style):
            guard known.contains(thing) || holderIDs.contains(thing) else { return (snapshot, "\"\(thing)\" is not a thing") }
            out.values[thing, default: [:]][Self.mark] = style
        case let .put(thing, into, place):
            guard known.contains(thing) else {
                return (snapshot, holderIDs.contains(thing) ? "\(label(thing)) is a holder and goes in no holder"
                            : "\"\(thing)\" is not a thing")
            }
            guard holderIDs.contains(into) else { return (snapshot, "\"\(into)\" is not a holder") }
            for key in out.holders.keys { out.holders[key]?.removeAll { $0 == thing } }
            switch place {
            case .back: out.holders[into, default: []].append(thing)
            case .front: out.holders[into, default: []].insert(thing, at: 0)
            case let .before(other):
                guard let at = out.holders[into]?.firstIndex(of: other) else {
                    return (snapshot, "puts \(label(thing)) before \(label(other)), which is not in \(label(into))")
                }
                out.holders[into]?.insert(thing, at: at)
            }
        case let .take(thing):
            guard known.contains(thing) else { return (snapshot, "\"\(thing)\" is not a thing") }
            for key in out.holders.keys { out.holders[key]?.removeAll { $0 == thing } }
        case .collect:
            let expansion = expanded(op, in: snapshot)
            if let problem = expansion.problem { return (snapshot, problem) }
            for put in expansion.ops {
                let next = applying(put, to: out)
                if let problem = next.problem { return (snapshot, problem) }
                out = next.snapshot
            }
        case let .link(link):
            guard known.contains(link.from), known.contains(link.to) else {
                return (snapshot, "links \"\(link.from)\" and \"\(link.to)\", one of which is not a thing")
            }
            if let index = out.links.firstIndex(where: { $0.joins(link.from, link.to) }) {
                out.links[index].label = link.label ?? out.links[index].label
            } else {
                out.links.append(link)
            }
        case let .unlink(from, to):
            out.links.removeAll { $0.joins(from, to) }
        case let .cell(table, row, column, value):
            guard var found = out.tables[table] else { return (snapshot, "\"\(table)\" is not a table") }
            guard let r = found.rows.firstIndex(where: { $0.id == row }) else {
                return (snapshot, "\(found.label) has no row \"\(row)\"")
            }
            guard let c = Self.columnIndex(column, in: found) else {
                return (snapshot, "\(found.label) has no column \"\(column)\"")
            }
            while found.rows[r].cells.count <= c { found.rows[r].cells.append("") }
            found.rows[r].cells[c] = value
            out.tables[table] = found
        case let .addRow(table, row):
            guard var found = out.tables[table] else { return (snapshot, "\"\(table)\" is not a table") }
            var added = row
            if found.rows.contains(where: { $0.id == added.id }) { added.id += "_\(found.rows.count + 1)" }
            found.rows.append(added)
            out.tables[table] = found
        case let .point(id, at, note):
            guard var marker = out.points[id] else { return (snapshot, "\"\(id)\" is not a point of a plot") }
            marker.at = at
            marker.note = note ?? marker.note
            out.points[id] = marker
        }
        return (out, nil)
    }

    /// By name, or by 1-based number.
    static func columnIndex(_ column: String, in table: Table) -> Int? {
        if let index = table.columns.firstIndex(of: column) { return index }
        if let index = table.columns.firstIndex(where: { $0.lowercased() == column.lowercased() }) { return index }
        if let number = Int(column), number >= 1, number <= max(table.columns.count, 1) { return number - 1 }
        return nil
    }

    public struct Skip: Equatable, Sendable {
        /// 1-based, in the form as written.
        public var step: Int
        public var title: String
        public var reason: String
    }

    /// Steps that cannot be applied are taken out. Opened from its input first; if step 1 then fails, played as written.
    public func played() -> (form: ExampleForm, skipped: [Skip], startProblems: [String]) {
        let opened = openedFromInput()
        guard !opened.moved.isEmpty else { return playedAsWritten() }
        let result = opened.form.playedAsWritten()
        let names = opened.moved.map(\.holder).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let input = holders.first(where: \.input)?.id ?? "none"
        if result.skipped.contains(where: { $0.step == 1 }) {
            Trace.line("example opening kept as written reason=step 1 cannot be applied with the moved items "
                       + "count=\(opened.moved.count) holders=\(names.joined(separator: ","))")
            return playedAsWritten()
        }
        Trace.line("example opening holders emptied into step 1 count=\(opened.moved.count) "
                   + "holders=\(names.joined(separator: ",")) input=\(input)")
        return result
    }

    /// A holder starts empty; a thing enters one only on a step. The first `input` holder and parties keep their things.
    public func openedFromInput() -> (form: ExampleForm, moved: [(thing: String, holder: String)]) {
        guard !steps.isEmpty else { return (self, []) }
        let input = holders.first(where: \.input)?.id
        let start = startSnapshot().snapshot
        var out = self
        var puts: [Op] = []
        var moved: [(thing: String, holder: String)] = []
        for index in out.holders.indices {
            let holder = out.holders[index]
            guard !holder.party, holder.id != input, !holder.holds.isEmpty else { continue }
            for thing in start.holders[holder.id] ?? [] {
                puts.append(.put(thing: thing, into: holder.id, at: .back))
                moved.append((thing, holder.id))
            }
            out.holders[index].holds = []
        }
        guard !moved.isEmpty else { return (self, []) }
        out.steps[0].ops = puts + out.steps[0].ops
        return (out, moved)
    }

    func playedAsWritten() -> (form: ExampleForm, skipped: [Skip], startProblems: [String]) {
        let start = startSnapshot()
        var current = start.snapshot
        var kept: [Step] = []
        var skipped: [Skip] = []
        var renumber: [Int: Int] = [:]
        for (index, step) in steps.enumerated() {
            var next = current
            var problem: String? = step.operationProblems.first
            var focusList: [String] = things.map(\.id)
            focusList += holders.map(\.id)
            focusList += plots.map(\.id)
            focusList += tables.map(\.id)
            focusList += plots.flatMap { $0.points.map(\.id) }
            focusList += current.tables.values.flatMap { $0.rows.map(\.id) }
            let focusIDs = Set(focusList)
            if step.ops.isEmpty, problem == nil,
               step.say.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || step.focus.isEmpty
                    || step.focus.contains(where: { !focusIDs.contains(String($0.split(separator: ":").first ?? "")) }) {
                problem = "an observation needs a sentence and focus on an existing part"
            }
            for op in step.ops where problem == nil {
                let applied = applying(op, to: next)
                problem = applied.problem
                next = applied.snapshot
            }
            if let problem {
                skipped.append(Skip(step: index + 1, title: step.title, reason: problem))
                continue
            }
            var spoken = step
            let say = resolved(step.say, before: current, after: next)
            let cause = resolved(step.cause, before: current, after: next)
            if !say.missing.isEmpty || !cause.missing.isEmpty {
                skipped.append(Skip(step: index + 1, title: step.title,
                                    reason: "unknown state reference: " + (say.missing + cause.missing).joined(separator: ", ")))
                continue
            }
            spoken.say = say.text
            spoken.cause = cause.text
            kept.append(spoken)
            renumber[index + 1] = kept.count
            current = next
        }
        var out = self
        out.steps = kept
        if let witness {
            if let number = renumber[witness.step] {
                out.witness?.step = number
            } else {
                out.witness = nil
            }
        }
        return (out, skipped, start.problems)
    }

    /// `{{ball.slope}}` names the after-state; `{{before:ball.slope}}` the input state.
    public func resolved(_ text: String, before: Snapshot, after: Snapshot) -> (text: String, missing: [String]) {
        guard let regex = try? NSRegularExpression(pattern: #"\{\{([^{}]+)\}\}"#) else { return (text, []) }
        var out = text
        var missing: [String] = []
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let bodyRange = Range(match.range(at: 1), in: text), let full = Range(match.range, in: out) else { continue }
            var key = String(text[bodyRange])
            let snapshot: Snapshot
            if key.hasPrefix("before:") { key = String(key.dropFirst(7)); snapshot = before }
            else { snapshot = after }
            let parts = key.split(separator: ".", maxSplits: 1).map(String.init)
            var value: String?
            if parts.count == 2 {
                value = snapshot.values[parts[0]]?[parts[1]]
                if let point = snapshot.points[parts[0]] {
                    if parts[1] == "x" { value = Self.format(point.at.x) }
                    if parts[1] == "y" { value = Self.format(point.at.y) }
                }
            }
            if let value { out.replaceSubrange(full, with: value) }
            else { missing.append(key) }
        }
        return (out, missing.reversed())
    }

    /// Steps that cannot be applied leave the state as it was.
    public var snapshots: [Snapshot] {
        var current = startSnapshot().snapshot
        var out = [current]
        for step in steps {
            var next = current
            var failed = false
            for op in step.ops where !failed {
                let applied = applying(op, to: next)
                failed = applied.problem != nil
                next = applied.snapshot
            }
            if !failed { current = next }
            out.append(current)
        }
        return out
    }

    /// `index` is 0-based; against the state before it.
    public func expandedOps(ofStep index: Int, before: Snapshot) -> [Op] {
        var current = before
        var out: [Op] = []
        for op in steps[index].ops {
            let ops = expanded(op, in: current).ops
            for each in ops {
                current = applying(each, to: current).snapshot
                out.append(each)
            }
        }
        return out
    }

    /// Two or more `party` holders and a step that sends a thing to another party.
    public var isExchange: Bool {
        let states = snapshots
        return steps.indices.contains { !exchangeSends(ofStep: $0, before: states[$0]).isEmpty }
    }

    // MARK: Trace-only findings

    public struct Report: Equatable, Sendable {
        public var witness: [String] = []
        public var support: [String] = []
        public var readable: [String] = []
        public init() {}

        public var all: [String] { witness + support + readable }

        /// "witness:ok,support:fail,readable:ok".
        public var summary: String {
            [("witness", witness), ("support", support), ("readable", readable)]
                .map { "\($0.0):\($0.1.isEmpty ? "ok" : "fail")" }.joined(separator: ",")
        }
    }

    public func checks() -> Report {
        var report = Report()
        report.witness = witnessFindings()
        report.support = supportFindings()
        report.readable = readableFindings()
        return report
    }

    public func witnessFindings() -> [String] {
        guard let witness else { return ["The form has no `witness`."] }
        guard witness.step >= 1, witness.step <= steps.count else {
            return ["`witness.step` is \(witness.step), but the form has \(steps.count) steps."]
        }
        var out: [String] = []
        let missing = witness.things.filter { !thingIDs.contains($0) && !holderIDs.contains($0) }
        if !missing.isEmpty { out.append("`witness.things` names \(missing.joined(separator: ", ")), which are not things.") }
        if witness.naive.isEmpty || Self.normalized(witness.naive) == Self.normalized(witness.shows) {
            out.append("`witness.naive` does not say what the naive way gives, or says the same as `witness.shows`.")
        }
        return out
    }

    /// Each Statement names only things in the states around it (or its focus), and only their numbers.
    public func supportFindings() -> [String] {
        let states = snapshots
        var out: [String] = []
        if let say = opening {
            out += supportProblems(say, in: [states[0]], focus: [], name: "The start's `say`")
        } else {
            out.append("The start has no `say`.")
        }
        for (index, step) in steps.enumerated() {
            guard !step.say.isEmpty else { out.append("Step \(index + 1) (\(step.title)) has no `say`."); continue }
            out += supportProblems(step.say, in: [states[index], states[index + 1]], focus: step.focus,
                                   name: "Step \(index + 1)'s `say`")
        }
        return out
    }

    func present(in snapshot: Snapshot) -> (ids: Set<String>, numbers: Set<String>) {
        var ids = holderIDs.union(tables.map(\.id)).union(plots.map(\.id))
        var texts: [String] = []
        for (id, values) in snapshot.values { ids.insert(id); texts += values.values }
        for (holder, held) in snapshot.holders { ids.insert(holder); ids.formUnion(held) }
        for link in snapshot.links { ids.formUnion([link.from, link.to]); texts.append(link.label ?? "") }
        for table in snapshot.tables.values {
            texts += table.columns
            for row in table.rows { ids.insert(row.id); texts += row.cells }
        }
        for marker in snapshot.points.values {
            ids.insert(marker.id)
            texts += [Self.format(marker.at.x), Self.format(marker.at.y), marker.note ?? ""]
        }
        texts += ids.map(label)
        var numbers = Set<String>()
        for text in texts {
            for number in Self.numbers(in: text) {
                numbers.insert(number)
                numbers.insert(number.hasPrefix("-") ? String(number.dropFirst()) : number)
            }
        }
        return (ids, numbers)
    }

    func supportProblems(_ say: String, in around: [Snapshot], focus: [String], name: String) -> [String] {
        var ids = Set(focus)
        var numbers = Set<String>()
        for snapshot in around {
            let found = present(in: snapshot)
            ids.formUnion(found.ids)
            numbers.formUnion(found.numbers)
        }
        var out: [String] = []
        let absent = things.filter { !ids.contains($0.id) && Self.mentions($0.label, in: say) }.map(\.label)
        if !absent.isEmpty {
            out.append("\(name) names \(absent.joined(separator: ", ")), which is not in the state before or after it.")
        }
        let unsupported = Array(Set(Self.numbers(in: say).filter { !numbers.contains($0) })).sorted()
        if !unsupported.isEmpty {
            out.append("\(name) gives \(unsupported.joined(separator: ", ")), which no state before or after it holds.")
        }
        return out
    }

    public func readableFindings() -> [String] {
        var out: [String] = []
        for (index, snapshot) in snapshots.enumerated() {
            let count = Set(snapshot.values.keys).union(snapshot.holders.values.joined()).count
            if count > Self.maxThingsPerState {
                out.append("State \(index) has \(count) things; at most \(Self.maxThingsPerState) stay readable.")
            }
        }
        for (index, step) in steps.enumerated() where step.focus.count > Self.maxFocus {
            out.append("Step \(index + 1) (\(step.title)) has \(step.focus.count) entries in focus.")
        }
        return out
    }

    /// "holders:2,links:5,tables:0,plots:1".
    public var partsSummary: String {
        // Links added by steps count too.
        let linked = snapshots.map(\.links.count).max() ?? links.count
        return "holders:\(holders.count),links:\(linked),tables:\(tables.count),plots:\(plots.count)"
    }

    /// `example form=primitives claim=yes witness=step 4 steps=5 skipped=0
    /// parts=holders:2,links:0,tables:1,plots:0 checks=witness:ok,…`.
    public func traceLine(_ report: Report, skipped: Int) -> String {
        let hasClaim = claim.map { !$0.purpose.isEmpty && !$0.reason.isEmpty } == true
        return "example form=primitives claim=\(hasClaim ? "yes" : "no") "
            + "witness=\(witness.map { "step \($0.step)" } ?? "none") steps=\(steps.count) skipped=\(skipped) "
            + "parts=\(partsSummary) checks=\(report.summary)"
    }

    static func normalized(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "−", with: "-")
        if let number = Double(trimmed), number.isFinite {
            if number == number.rounded(), abs(number) < 1e15 { return String(Int(number)) }
            return String(format: "%.6g", number)
        }
        return trimmed.lowercased()
    }

    public static func format(_ value: Double) -> String { normalized(String(value)) }

    /// Digits inside a word ("x2") are not numbers.
    static func numbers(in text: String) -> [String] {
        let characters = Array(text.replacingOccurrences(of: "−", with: "-"))
        var out: [String] = []
        var index = 0
        while index < characters.count {
            let char = characters[index]
            guard char.isASCII, char.isNumber else { index += 1; continue }
            if index > 0, characters[index - 1].isLetter || characters[index - 1] == "_" {
                while index < characters.count, characters[index].isASCII, characters[index].isNumber { index += 1 }
                continue
            }
            var end = index
            while end < characters.count, characters[end].isASCII, characters[end].isNumber { end += 1 }
            if end + 1 < characters.count, characters[end] == ".", characters[end + 1].isASCII, characters[end + 1].isNumber {
                end += 1
                while end < characters.count, characters[end].isASCII, characters[end].isNumber { end += 1 }
            }
            let negative = index > 0 && characters[index - 1] == "-"
                && (index < 2 || !(characters[index - 2].isLetter || characters[index - 2].isNumber))
            out.append(normalized((negative ? "-" : "") + String(characters[index..<end])))
            index = end
        }
        return out
    }

    static func mentions(_ label: String, in text: String) -> Bool {
        guard !label.isEmpty else { return false }
        var search = text.startIndex..<text.endIndex
        while let found = text.range(of: label, range: search) {
            search = found.upperBound..<text.endIndex
            let before = found.lowerBound > text.startIndex ? text[text.index(before: found.lowerBound)] : " "
            let after = found.upperBound < text.endIndex ? text[found.upperBound] : " "
            if !(before.isLetter || before.isNumber || before == "_") && !(after.isLetter || after.isNumber || after == "_") {
                return true
            }
        }
        return false
    }

    // MARK: Words for the later layers

    public var valueAttributes: [String] {
        var seen: [String] = []
        for thing in things { for name in thing.values.keys.sorted() where name != Self.mark && !seen.contains(name) {
            seen.append(name)
        } }
        for step in steps {
            for op in step.ops {
                if case let .set(_, name, _) = op, name != Self.mark, !seen.contains(name) { seen.append(name) }
            }
        }
        return seen
    }

    /// "4, slope=8": the value named `value` is bare.
    public func readout(_ id: String, in snapshot: Snapshot) -> String? {
        guard let values = snapshot.values[id], !values.isEmpty else { return nil }
        let parts = valueAttributes.compactMap { name -> String? in
            guard let value = values[name] else { return nil }
            return name.lowercased() == "value" ? value : "\(name)=\(value)"
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// An explicit empty list shows the name alone; unknown names fall back to full state.
    /// With no `display` list, at most one value: the first one a step changes on `id`.
    public func displayReadout(_ id: String, in snapshot: Snapshot) -> String? {
        guard let display = things.first(where: { $0.id == id })?.display else {
            guard let name = changedAttribute(id), let value = snapshot.values[id]?[name], !value.isEmpty else {
                return nil
            }
            return name.lowercased() == "value" ? value : "\(name)=\(value)"
        }
        guard !display.isEmpty else { return nil }
        let selected = display.compactMap { key in snapshot.values[id]?[key].map { (key, $0) } }
        guard !selected.isEmpty else { return readout(id, in: snapshot) }
        return selected.count == 1 ? selected[0].1
            : selected.map { "\($0.0)=\($0.1)" }.joined(separator: ", ")
    }

    public func changedAttribute(_ id: String) -> String? {
        for step in steps {
            for op in step.ops {
                if case let .set(thing, name, _) = op, thing == id, name != Self.mark { return name }
            }
        }
        return nil
    }

    public func changes(_ id: String) -> Bool { changedAttribute(id) != nil }

    /// The label alone when the value is empty or equals it ("4", not "4 · 4").
    public static func labelled(_ label: String, _ value: String?) -> String {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return label }
        let bare = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.caseInsensitiveCompare(bare) == .orderedSame { return label }
        if let equals = value.firstIndex(of: "="),
           value[value.index(after: equals)...].trimmingCharacters(in: .whitespaces)
               .caseInsensitiveCompare(bare) == .orderedSame {
            return label
        }
        return label + " · " + value
    }

    func names(_ ids: [String]) -> String { ids.isEmpty ? "nothing" : ids.map(label).joined(separator: ", ") }

    /// The facts of state `index` in plain words: "Queue: A, B; B: dist=4; links: A–B (4); Balance: 0 | 100".
    public func describe(state index: Int) -> String {
        let states = snapshots
        guard states.indices.contains(index) else { return "" }
        let snap = states[index]
        var parts: [String] = []
        for holder in holders {
            var text = "\(holder.label): \(names(snap.holders[holder.id] ?? []))"
            if let readout = readout(holder.id, in: snap) { text += " (\(readout))" }
            parts.append(text)
        }
        for thing in things {
            if let readout = readout(thing.id, in: snap) { parts.append("\(thing.label): \(readout)") }
            if let mark = snap.values[thing.id]?[Self.mark] { parts.append("\(thing.label) is \(mark)") }
        }
        let links = snap.links.map { link in
            "\(label(link.from))\(link.directed ? "→" : "–")\(label(link.to))" + (link.label.map { " (\($0))" } ?? "")
        }
        if !links.isEmpty { parts.append("links: " + links.joined(separator: ", ")) }
        for table in tables {
            guard let now = snap.tables[table.id] else { continue }
            let rows = now.rows.map { $0.cells.joined(separator: " | ") }.joined(separator: "; ")
            parts.append("\(now.label) [\(now.columns.joined(separator: " | "))]: \(rows)")
        }
        for plot in plots {
            for marker in plot.points {
                guard let now = snap.points[marker.id] else { continue }
                parts.append("\(now.label) at \(plot.x)=\(Self.format(now.at.x)), \(plot.y)=\(Self.format(now.at.y))"
                             + (now.note.map { " (\($0))" } ?? ""))
            }
        }
        return parts.joined(separator: "; ")
    }

    // MARK: Lowering to the record the layers read

    /// Call on the `played()` form. Items are things, table rows and plot points; places are
    /// holders. `state` is set only when no thing is a node of links (graph tokens are not settled).
    public func lowered() -> (record: ExampleRecord?, reason: String) {
        guard !steps.isEmpty else { return (nil, "no step can be applied") }
        let states = snapshots
        let start = states[0]
        var items = things.map { ExampleRecord.Item(id: $0.id, label: $0.label, value: readout($0.id, in: start)) }
        for table in tables {
            items += table.rows.map { ExampleRecord.Item(id: $0.id, label: $0.cells.first ?? $0.id) }
        }
        for plot in plots { items += plot.points.map { ExampleRecord.Item(id: $0.id, label: $0.label) } }
        guard !items.isEmpty else { return (nil, "no thing to draw") }
        let places = holders.map { ExampleRecord.Place(id: $0.id, label: $0.label, holds: start.holders[$0.id] ?? []) }
        let linked = states.contains { !$0.links.isEmpty }
        var recordSteps: [ExampleRecord.Step] = []
        for index in steps.indices {
            let before = states[index]
            let after = states[index + 1]
            var moves: [ExampleRecord.Move] = []
            var marks: [ExampleRecord.Mark] = []
            var values: [String: String] = [:]
            var labels: [String: String] = [:]
            var current = before
            for op in expandedOps(ofStep: index, before: before) {
                switch op {
                case let .put(thing, into, place):
                    switch place {
                    case .back: moves.append(.init(item: thing, to: into))
                    case .front:
                        let first = current.holders[into]?.first { $0 != thing }
                        moves.append(.init(item: thing, to: into, before: first))
                    case let .before(other): moves.append(.init(item: thing, to: into, before: other))
                    }
                case let .mark(thing, style):
                    if !holderIDs.contains(thing) { marks.append(.init(item: thing, style: style)) }
                case let .set(thing, _, _):
                    let shown = displayReadout(thing, in: after) ?? ""
                    if holderIDs.contains(thing) {
                        labels[thing] = Self.labelled(label(thing), shown)
                    } else {
                        values[thing] = shown
                    }
                default:
                    break
                }
                current = applying(op, to: current).snapshot
            }
            var step = ExampleRecord.Step(title: steps[index].title, moves: moves, marks: marks, values: values,
                                          labels: labels)
            if !linked, !holders.isEmpty { step.state = after.holders }
            recordSteps.append(step)
        }
        var decisive: ExampleRecord.Decisive?
        if let witness, witness.step >= 1, witness.step <= steps.count {
            let drawn = Set(items.map(\.id) + places.map(\.id))
            decisive = ExampleRecord.Decisive(kind: .differs, step: witness.step,
                                              items: witness.things.filter(drawn.contains),
                                              property: witness.shows, naiveState: [:])
        }
        var record = ExampleRecord(items: items,
                                   connections: start.links.map { .init(from: $0.from, to: $0.to, label: $0.label) },
                                   places: places, start: opening ?? "", steps: recordSteps, decisive: decisive,
                                   reason: claim?.reason.isEmpty == false ? claim?.reason : nil,
                                   takeaway: takeaway ?? (claim?.purpose.isEmpty == false ? claim?.purpose : nil))
        record.opening = opening
        record.readout = valueAttributes.isEmpty ? nil : "values"
        record.primitives = self
        return (record, "")
    }
}

// MARK: Redraw on the whiteboard

extension ExampleForm {
    /// Holders whose things are all nodes of links (e.g. "Current step" in a flowchart). Not a party
    /// or the input. On a whiteboard each node would be a token, so the redraw drops them.
    public var nodePointerHolders: [String] {
        let states = snapshots
        let nodes = Set(states.flatMap { $0.links.flatMap { [$0.from, $0.to] } })
        guard !nodes.isEmpty else { return [] }
        var given: [String: Set<String>] = [:]
        for step in steps {
            for op in step.ops {
                if case let .put(thing, into, _) = op { given[into, default: []].insert(thing) }
            }
        }
        return holders.filter { holder in
            guard !holder.party, !holder.input else { return false }
            var held = given[holder.id] ?? []
            for state in states { held.formUnion(state.holders[holder.id] ?? []) }
            return !held.isEmpty && held.isSubset(of: nodes)
        }.map(\.id)
    }

    /// A put into a pointer becomes a mark: the node is `current`, the previous one `visited`.
    /// No step is added or removed, so the walk keeps one frame per island step.
    public func withoutHolders(_ pointers: Set<String>) -> ExampleForm {
        guard !pointers.isEmpty else { return self }
        let states = snapshots
        var out = self
        out.holders = holders.filter { !pointers.contains($0.id) }
        var current: String?
        for index in steps.indices {
            var running = states[index]
            var ops: [Op] = []
            var touched = false
            func pointerHolds(_ thing: String) -> Bool { running.holder(of: thing).map(pointers.contains) ?? false }
            for op in expandedOps(ofStep: index, before: states[index]) {
                defer { running = applying(op, to: running).snapshot }
                switch op {
                case let .put(thing, into, _) where pointers.contains(into):
                    touched = true
                    if let from = running.holder(of: thing), !pointers.contains(from) { ops.append(.take(thing: thing)) }
                    if let was = current, was != thing { ops.append(.mark(thing: was, style: "visited")) }
                    ops.append(.mark(thing: thing, style: "current"))
                    current = thing
                case let .put(thing, into, .before(other)) where pointerHolds(other):
                    touched = true
                    ops.append(.put(thing: thing, into: into, at: .back))
                case let .take(thing) where pointerHolds(thing):
                    touched = true
                    if current == thing {
                        ops.append(.mark(thing: thing, style: "visited"))
                        current = nil
                    }
                case let .mark(thing, _) where pointers.contains(thing):
                    touched = true
                case let .set(thing, _, _) where pointers.contains(thing):
                    touched = true
                default:
                    ops.append(op)
                }
            }
            if touched { out.steps[index].ops = ops }
            out.steps[index].focus = steps[index].focus.filter { !pointers.contains($0) }
        }
        out.witness?.things.removeAll { pointers.contains($0) }
        return out
    }
}

extension ExampleRecord {
    /// Drops `nodePointerHolders`. `record` is `nil` when nothing is left to walk: write a new example.
    public func forWhiteboardRedraw() -> (record: ExampleRecord?, pointers: [String]) {
        guard let form = primitives else { return (self, []) }
        let pointers = form.nodePointerHolders
        guard !pointers.isEmpty else { return (self, []) }
        let stripped = form.withoutHolders(Set(pointers))
        guard stripped.steps.contains(where: { !$0.ops.isEmpty || !$0.focus.isEmpty }),
              var record = stripped.lowered().record else { return (nil, pointers) }
        record.alternatives = alternatives
        record.terms = terms
        record.legend = legend
        record.cost = cost
        record.failsWhen = failsWhen
        return (record, pointers)
    }
}
