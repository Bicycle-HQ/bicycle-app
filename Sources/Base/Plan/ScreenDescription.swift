import Foundation

/// The screen being changed, written once by the first run; every sketch and page is made from it and checked against it.
public struct ScreenDescription: Equatable, Sendable {
    public struct Part: Equatable, Sendable {
        public var id: String
        public var kind: String
        public var label: String
        /// Words of each button or card in a row, or a button beside a field ("Choose…").
        public var labels: [String]
        /// As the code names them ("PillField", "Typography.label").
        public var style: String
        public var note: String?
        /// When the code shows it ("tour paused"); empty: always.
        public var when: String

        public init(id: String, kind: String, label: String, labels: [String] = [], style: String = "",
                    note: String? = nil, when: String = "") {
            self.id = id
            self.kind = kind
            self.label = label
            self.labels = labels
            self.style = style
            self.note = note
            self.when = when
        }

        public var always: Bool { when.isEmpty }
    }

    public struct Edit: Equatable, Sendable {
        public enum Op: String, Sendable {
            case add, remove, edit
        }

        public var op: Op
        /// `remove`: the part removed. `add`: the part the new one follows (`nil`: first). `edit`: the part changed.
        public var target: String?
        /// `add` and `edit`: the part after the edit.
        public var part: Part?

        public init(op: Op, target: String?, part: Part?) {
            self.op = op
            self.target = target
            self.part = part
        }
    }

    /// The screen they start from, its parts, the control they use and what they do.
    public struct Reach: Equatable, Sendable {
        public var title: String
        public var parts: [Part]
        public var control: String?
        public var action: String

        public init(title: String, parts: [Part], control: String?, action: String) {
            self.title = title
            self.parts = parts
            self.control = control
            self.action = action
        }
    }

    public enum Mark: String, Sendable {
        case same, added, edited
    }

    /// As Ada says it ("New Board sheet").
    public var screen: String
    /// When the code was read.
    public var view: String
    /// Relative to the project.
    public var file: String
    /// In a few words ("a Git URL field").
    public var change: String
    /// The state the person sees now ("listening, no tour"); the HTML opens in it.
    public var state: String
    public var reach: Reach?
    public var parts: [Part]
    public var edits: [Edit]

    public init(screen: String, view: String = "", file: String = "", change: String = "", state: String = "",
                reach: Reach? = nil, parts: [Part], edits: [Edit] = []) {
        self.screen = screen
        self.view = view
        self.file = file
        self.change = change
        self.state = state
        self.reach = reach
        self.parts = parts
        self.edits = edits
    }

    public static let kinds = ["title", "text", "field", "area", "button", "buttons", "cards", "image", "checkbox",
                               "toggle", "list"]
    public static let maxParts = 18

    public var spokenName: String {
        let name = screen.lowercased().hasPrefix("the ") ? screen : "the " + screen
        return name + (change.isEmpty ? "" : " with " + change)
    }

    /// In order; removed parts are left out.
    public var withChange: [(part: Part, mark: Mark)] {
        var out: [(part: Part, mark: Mark)] = parts.map { ($0, .same) }
        for edit in edits {
            switch edit.op {
            case .remove:
                out.removeAll { $0.part.id == edit.target }
            case .edit:
                guard let index = out.firstIndex(where: { $0.part.id == (edit.target ?? edit.part?.id) }),
                      var part = edit.part else { continue }
                part.id = out[index].part.id
                out[index] = (part, out[index].mark == .added ? .added : .edited)
            case .add:
                guard let part = edit.part else { continue }
                let index = edit.target.flatMap { target in out.firstIndex { $0.part.id == target } }
                    .map { $0 + 1 } ?? (edit.target == nil ? 0 : out.count)
                out.insert((part, .added), at: index)
            }
        }
        return out
    }

    public var removed: Set<String> {
        Set(edits.filter { $0.op == .remove }.compactMap(\.target))
    }

    /// The sketch and the check see only what shows in the current state.
    public var current: ScreenDescription {
        let shown = parts.filter(\.always)
        guard !shown.isEmpty else { return self }
        var out = self
        let ids = Set(shown.map(\.id))
        out.parts = shown
        out.edits = edits.filter { edit in
            (edit.part?.always ?? true) && (edit.op == .add || edit.target.map(ids.contains) ?? true)
        }
        return out
    }

    // MARK: JSON

    /// A fenced block or bare JSON; `nil` when it has no part.
    public static func parse(_ reply: String) -> ScreenDescription? {
        guard let open = reply.firstIndex(of: "{"), let close = reply.lastIndex(of: "}"), open < close,
              let object = (try? JSONSerialization.jsonObject(with: Data(reply[open...close].utf8))) as? [String: Any]
        else { return nil }
        func text(_ value: Any?) -> String {
            (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        var seen = Set<String>()
        func part(_ raw: Any?, _ index: Int) -> Part? {
            guard let raw = raw as? [String: Any] else { return nil }
            var kind = text(raw["kind"]).lowercased()
            if !kinds.contains(kind) { kind = "text" }
            let labels = ((raw["labels"] as? [Any]) ?? []).map(text).filter { !$0.isEmpty }
            let label = text(raw["label"]).isEmpty ? labels.first ?? "" : text(raw["label"])
            guard kind == "image" || !label.isEmpty else { return nil }
            var id = text(raw["id"])
            if id.isEmpty || seen.contains(id) { id = "p\(index + 1)_\(seen.count)" }
            seen.insert(id)
            let note = text(raw["note"])
            return Part(id: id, kind: kind, label: label,
                        labels: kind == "buttons" || kind == "cards" ? (labels.isEmpty ? [label] : labels)
                            : labels.filter { $0 != label },
                        style: text(raw["style"]), note: note.isEmpty ? nil : note, when: text(raw["when"]))
        }
        let parts = ((object["parts"] as? [Any]) ?? []).enumerated().compactMap { part($1, $0) }
            .prefix(maxParts).map { $0 }
        guard !parts.isEmpty else { return nil }
        let ids = Set(parts.map(\.id))
        var edits: [Edit] = []
        for (index, raw) in ((object["edits"] as? [[String: Any]]) ?? []).enumerated() {
            guard let op = Edit.Op(rawValue: text(raw["op"]).lowercased()) else { continue }
            let target = text(raw["target"]).isEmpty ? nil : text(raw["target"])
            switch op {
            case .remove:
                guard let target, ids.contains(target) else { continue }
                edits.append(Edit(op: op, target: target, part: nil))
            case .edit:
                guard let target, ids.contains(target), let new = part(raw["part"], 100 + index) else { continue }
                edits.append(Edit(op: op, target: target, part: new))
            case .add:
                // Left out, it goes last.
                let after = text(raw["after"]).isEmpty ? target : text(raw["after"])
                guard let new = part(raw["part"], 100 + index) else { continue }
                edits.append(Edit(op: op, target: after.flatMap { seen.contains($0) && $0 != new.id ? $0 : nil }
                                      ?? parts.last?.id, part: new))
            }
        }
        var reach: Reach?
        if let raw = object["reach"] as? [String: Any] {
            let reachParts = ((raw["parts"] as? [Any]) ?? []).enumerated().compactMap { part($1, 200 + $0) }
            let control = text(raw["control"])
            if !reachParts.isEmpty {
                reach = Reach(title: text(raw["title"]).isEmpty ? "Start" : text(raw["title"]),
                              parts: Array(reachParts.prefix(6)), control: control.isEmpty ? nil : control,
                              action: text(raw["action"]))
            }
        }
        let screen = text(object["screen"])
        return ScreenDescription(screen: screen.isEmpty ? "screen" : screen, view: text(object["view"]),
                                 file: text(object["file"]), change: text(object["change"]),
                                 state: text(object["state"]), reach: reach,
                                 parts: parts, edits: edits)
    }

    /// For the real-screen run and a repair call.
    public var json: String {
        func part(_ p: Part) -> [String: Any] {
            var out: [String: Any] = ["id": p.id, "kind": p.kind, "label": p.label]
            if !p.labels.isEmpty { out["labels"] = p.labels }
            if !p.style.isEmpty { out["style"] = p.style }
            if let note = p.note { out["note"] = note }
            if !p.when.isEmpty { out["when"] = p.when }
            return out
        }
        var object: [String: Any] = ["screen": screen, "parts": parts.map(part)]
        if !view.isEmpty { object["view"] = view }
        if !file.isEmpty { object["file"] = file }
        if !change.isEmpty { object["change"] = change }
        if !state.isEmpty { object["state"] = state }
        object["edits"] = edits.map { edit -> [String: Any] in
            var out: [String: Any] = ["op": edit.op.rawValue]
            if let target = edit.target { out["target"] = target }
            if let p = edit.part { out["part"] = part(p) }
            return out
        }
        if let reach {
            var out: [String: Any] = ["title": reach.title, "parts": reach.parts.map(part), "action": reach.action]
            if let control = reach.control { out["control"] = control }
            object["reach"] = out
        }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]))
            ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// For a web run and the trace.
    public var summary: String {
        func line(_ p: Part) -> String {
            let words = ([p.label] + p.labels).filter { !$0.isEmpty }.joined(separator: " | ")
            return "- \(p.id) \(p.kind) \"\(words)\"" + (p.style.isEmpty ? "" : " [\(p.style)]")
                + (p.when.isEmpty ? "" : " (when \(p.when))")
        }
        var lines = ["Screen: \(screen)" + (view.isEmpty ? "" : " (\(view) in \(file))")]
        if !state.isEmpty { lines.append("Now: \(state)") }
        if let reach { lines.append("Reached from \(reach.title): \(reach.action)") }
        lines += parts.map(line)
        for edit in edits {
            lines.append("Edit: \(edit.op.rawValue) \(edit.target ?? "-")" + (edit.part.map { " -> " + line($0) } ?? ""))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: The check

    /// Every part of the current state in order in `now`; every kept or added one in order in `withChange`.
    /// A part is found by `data-part` and its words must be in the page. Parts of other states may be absent.
    public func mismatches(now: String, withChange: String) -> [String] {
        var out: [String] = []
        func check(_ html: String, _ expected: [Part], _ state: String) {
            let found = Self.partIDs(html)
            let text = Self.normalized(Self.visibleText(html))
            var missing: [String] = []
            var cursor = found.startIndex
            var ordered = true
            for part in expected {
                guard let at = found[cursor...].firstIndex(of: part.id) else {
                    if found.contains(part.id) { ordered = false } else { missing.append(Self.name(part)) }
                    continue
                }
                cursor = found.index(after: at)
                let words = ([part.label] + part.labels).map(Self.normalized).filter { !$0.isEmpty }
                if let absent = words.first(where: { !text.contains($0) }), !absent.isEmpty {
                    out.append("\(state) does not show the words of \(Self.name(part))")
                }
            }
            if !missing.isEmpty { out.append("\(state) is missing " + missing.joined(separator: ", ")) }
            if !ordered { out.append("\(state) has the parts out of order") }
        }
        let current = self.current
        check(now, current.parts, "Now")
        check(withChange, current.withChange.map(\.part), "With the change")
        return out
    }

    static func name(_ part: Part) -> String {
        "\(part.id) (\(part.kind) \"\(part.label)\")"
    }

    static func partIDs(_ html: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"data-part\s*=\s*["']([^"']+)["']"#) else { return [] }
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { match in
            Range(match.range(at: 1), in: html).map { String(html[$0]) }
        }
    }

    /// Text and attribute values a person reads (placeholders, values), tags and styles taken out.
    static func visibleText(_ html: String) -> String {
        var text = html.replacingOccurrences(of: #"(?s)<style.*?</style>"#, with: " ", options: .regularExpression)
        var attributes: [String] = []
        if let regex = try? NSRegularExpression(pattern: #"(?:placeholder|value|aria-label|title)\s*=\s*"([^"]*)""#) {
            attributes = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
                Range(match.range(at: 1), in: text).map { String(text[$0]) }
            }
        }
        text = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        for (entity, value) in [("&hellip;", "…"), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
                                ("&#39;", "'"), ("&rsquo;", "'"), ("&nbsp;", " "), ("&#8230;", "…")] {
            text = text.replacingOccurrences(of: entity, with: value)
        }
        return text + " " + attributes.joined(separator: " ")
    }

    /// So "Choose…" matches "Choose...".
    static func normalized(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }
}
