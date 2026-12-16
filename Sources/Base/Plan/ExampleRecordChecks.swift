import Foundation

// The record's what-ifs, terms, readouts, done rule, size, exchange checks, the mechanical repair
// of the deciding case, and the code line map. Every check is about shape, never a subject.

extension ExampleRecord {
    // MARK: What-ifs (A1–A3)

    /// Replayed from the record's start.
    public func alternativeStates(_ alternative: Alternative) -> (states: [State], problems: [String]) {
        var copy = self
        copy.steps = alternative.steps
        return copy.replayed()
    }

    /// A3: the first 1-based step whose state differs from the real walk's; the last step when all
    /// shared steps match; nil when it cannot be replayed.
    public func divergesAt(_ alternative: Alternative) -> Int? {
        let alt = alternativeStates(alternative)
        guard alt.problems.isEmpty, !alt.states.isEmpty else { return nil }
        let real = replayed().states
        for index in alt.states.indices {
            guard real.indices.contains(index) else { return index + 1 }
            if !Self.same(alt.states[index], real[index]) { return index + 1 }
        }
        return alt.states.count
    }

    /// A1: replays without problems. A2: ends in a different state. Exchanges are checked by X2.
    public func alternativeFindings() -> [Finding] {
        var out: [Finding] = []
        let realFinal = replayed().states.last ?? startState
        for alt in alternatives {
            if kind == .exchange {
                for finding in exchangeFindings(steps: alt.steps, distinct: false) {
                    out.append(Finding(check: .alternative, step: finding.step,
                                       message: "What-if \"\(alt.id)\": " + finding.message))
                }
                continue
            }
            let replay = alternativeStates(alt)
            for problem in replay.problems {
                out.append(Finding(check: .alternative, message: "What-if \"\(alt.id)\": \(problem)"))
            }
            if alt.steps.isEmpty {
                out.append(Finding(check: .alternative,
                                   message: "What-if \"\(alt.id)\" has no steps. Give its steps from the same start, "
                                    + "with moves and states, so the other way can be drawn."))
            } else if replay.problems.isEmpty, let final = replay.states.last, Self.same(final, realFinal) {
                out.append(Finding(check: .alternative, got: flattened(final),
                                   message: "What-if \"\(alt.id)\" ends with \(labels(flattened(final))), the same "
                                    + "result as the real walk, so it shows no difference. Give a what-if whose "
                                    + "result differs."))
            }
        }
        return out
    }

    /// Matched by shared words; nil when none matches (the naive state is the contrast then).
    public func contrast(for asked: String) -> (alternative: Alternative?, matchedBy: String) {
        let words = Self.contentWords(asked)
        guard !words.isEmpty, !alternatives.isEmpty else { return (nil, "naive") }
        let scored = alternatives.map { alt in
            (alt, Self.contentWords(alt.asks + " " + alt.change).intersection(words).count)
        }
        guard let best = scored.max(by: { $0.1 < $1.1 }), best.1 >= 2 || (best.1 >= 1 && alternatives.count == 1)
        else { return (nil, "naive") }
        return (best.0, "lexical")
    }

    static let stopWords: Set<String> = [
        "the", "and", "you", "why", "what", "how", "does", "did", "not", "this", "that", "with", "for", "are", "was",
        "can", "its", "it's", "then", "than", "from", "into", "instead", "would", "will", "there", "they", "them",
        "first", "about", "when", "which", "who", "have", "has", "our", "your", "but", "doesn't", "isn't", "dont",
        "don't", "just", "only", "some", "any", "each", "all", "one", "two", "way", "happen", "happens", "if",
    ]

    static func contentWords(_ text: String) -> Set<String> {
        Set(words(in: text.lowercased()).map(\.text).filter { $0.count >= 3 && !stopWords.contains($0) })
    }

    // MARK: Terms (T1)

    /// T1: a record with a reason defines its terms, and every term is used somewhere.
    public func termFindings() -> [Finding] {
        let said = ([reason, takeaway, decisive?.property].compactMap { $0 }
            + steps.flatMap { $0.moves.compactMap(\.clause) } + steps.compactMap(\.proves)).joined(separator: " ")
            .lowercased()
        var out: [Finding] = []
        if reason != nil, terms.isEmpty {
            out.append(Finding(check: .term,
                               message: "`terms` is empty. List each technical word the reason, the takeaway or a "
                                + "clause uses, with its meaning in plain everyday words."))
        }
        for term in terms where !said.contains(term.term.lowercased()) {
            out.append(Finding(check: .term, got: [term.term],
                               message: "The term \"\(term.term)\" is defined but never used; keep only the terms the "
                                + "sentences use."))
        }
        return out
    }

    // MARK: Done rule (R11)

    /// R11: an "already in" clause matches the state or marks before that step.
    public func doneRuleFindings() -> [Finding] {
        let states = replayed().states
        var marked: [String: Set<String>] = [:]
        var out: [Finding] = []
        for (index, step) in steps.enumerated() {
            let before = index == 0 ? startState : states[index - 1]
            for move in step.moves {
                guard let clause = move.clause?.lowercased(), clause.contains("already") else { continue }
                for place in places {
                    let name = place.label.lowercased()
                    guard clause.contains("already in \(name)") || clause.contains("already in the \(name)") else {
                        continue
                    }
                    if !(before[place.id] ?? []).contains(move.item) {
                        out.append(Finding(check: .doneRule, step: index + 1, place: place.id,
                                           message: "Step \(index + 1) says \(label(move.item)) is already in "
                                            + "\(place.label), but before that step \(place.label) holds "
                                            + "\(labels(before[place.id] ?? [])). The picture shows the state the rule "
                                            + "reads, at the moment the rule reads it."))
                    }
                }
                for style in ["visited", "queued", "current"] where clause.contains("already \(style)") {
                    if !(marked[move.item] ?? []).contains(style) {
                        out.append(Finding(check: .doneRule, step: index + 1,
                                           message: "Step \(index + 1) says \(label(move.item)) is already \(style), but "
                                            + "no step before it marks it \(style). Mark it on the step that makes it so."))
                    }
                }
            }
            for mark in step.marks { marked[mark.item, default: []].insert(mark.style) }
        }
        return out
    }

    // MARK: Size (R12, soft)

    /// R12 (soft): 5–8 values in a row, 5–7 graph nodes, 3–6 messages in an exchange.
    public func sizeFinding() -> Finding? {
        let (count, low, high, what): (Int, Int, Int, String) = kind == .exchange
            ? (messages.count, 3, 6, "messages")
            : connections.isEmpty ? (items.count, 5, 8, "items") : (items.count, 5, 7, "nodes")
        guard count < low || count > high else { return nil }
        return Finding(check: .size, got: ["\(count)"],
                       message: "The example has \(count) \(what); use \(low) to \(high), so the behaviour happens "
                        + "more than once without making the walk long.")
    }

    // MARK: Readouts (R13)

    /// R13: every item a step moves or marks has a value; only touched items change value.
    public func valueFindings() -> [Finding] {
        guard let readout, !readout.isEmpty else { return [] }
        var out: [Finding] = []
        for (index, step) in steps.enumerated() {
            let touched = Set(step.moves.map(\.item) + step.marks.map(\.item))
            let missing = touched.filter { step.values[$0] == nil }.sorted()
            if !missing.isEmpty {
                out.append(Finding(check: .values, step: index + 1, got: missing,
                                   message: "Step \(index + 1) moves or marks \(labels(missing)) but gives no "
                                    + "\(readout) for them in `values`."))
            }
            let stray = step.values.keys.filter { !touched.contains($0) }.sorted()
            if !stray.isEmpty {
                out.append(Finding(check: .values, step: index + 1, got: stray,
                                   message: "Step \(index + 1) changes the \(readout) of \(labels(stray)), which it "
                                    + "neither moves nor marks."))
            }
        }
        return out
    }

    /// 0 is the start: no values yet.
    public func values(after number: Int) -> [String: String] {
        var out: [String: String] = [:]
        for step in steps.prefix(max(0, number)) { out.merge(step.values) { _, new in new } }
        return out
    }

    // MARK: Exchange (X1–X5)

    /// Index 0 is after step 1; carried forward when a step gives no `knows`.
    public func knowledge(steps list: [Step]? = nil) -> [[String: [String]]] {
        var current = own
        var out: [[String: [String]]] = []
        for step in list ?? steps {
            if let knows = step.knows { for (party, facts) in knows { current[party] = facts } }
            out.append(current)
        }
        return out
    }

    public func exchangeFindings() -> [Finding] {
        exchangeFindings(steps: steps, distinct: true) + alternativeFindings()
    }

    /// X1: `send` names a message between two parties. X2: a known fact was known before, is own, or
    /// came in a message delivered on that step. X3: knowledge never shrinks. X4: the final knowledge
    /// is not reached early. X5: every step proves something distinct.
    public func exchangeFindings(steps list: [Step], distinct: Bool) -> [Finding] {
        var out: [Finding] = []
        let partyIDs = Set(parties.map(\.id))
        let byID = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for message in messages where !partyIDs.contains(message.from) || !partyIDs.contains(message.to) {
            out.append(Finding(check: .exchange, got: [message.id],
                               message: "Message \"\(message.id)\" goes from \(message.from) to \(message.to); both "
                                + "must be parties."))
        }
        var previous = own
        let knowledge = knowledge(steps: list)
        var proved: [String] = []
        let carried = messageFieldNames
        for (index, step) in list.enumerated() {
            let number = index + 1
            guard let send = step.send, let message = byID[send] else {
                out.append(Finding(check: .exchange, step: number,
                                   message: "Step \(number) sends \"\(step.send ?? "nothing")\", which is not one of "
                                    + "the messages. Each step sends one message by its id."))
                previous = knowledge[index]
                continue
            }
            let lost = step.outcome == "lost"
            for (party, facts) in knowledge[index] {
                let had = Set(previous[party] ?? []).union(own[party] ?? [])
                var allowed = had
                if party == message.from { allowed.formUnion(message.facts) }
                if party == message.to, !lost { allowed.formUnion(message.facts) }
                // A party's own state ("state=SYN_SENT") after it takes part is its own fact.
                let tookPart = party == message.from || (party == message.to && !lost)
                let unexplained = facts.filter { fact in
                    !allowed.contains(fact) && !Self.derived(fact, from: allowed)
                        && !(tookPart && Self.isOwnState(fact, carried: carried))
                }
                if !unexplained.isEmpty {
                    out.append(Finding(check: .exchange, step: number, place: party, got: unexplained,
                                       message: "After step \(number), \(party) knows \(unexplained.joined(separator: ", ")), "
                                        + "but it did not know it before, it is not its own, and "
                                        + (lost && party == message.to ? "the message was lost, so it delivered nothing."
                                           : "no message delivered to it on this step carries it.")))
                }
                // A party's own state moving on is not forgetting.
                let names = Set(facts.compactMap(Self.factName))
                let dropped = (previous[party] ?? []).filter { fact in
                    !facts.contains(fact)
                        && !(Self.isOwnState(fact, carried: carried) && Self.factName(fact).map(names.contains) == true)
                }
                if !dropped.isEmpty {
                    out.append(Finding(check: .exchange, step: number, place: party, got: dropped,
                                       message: "After step \(number), \(party) no longer knows "
                                        + "\(dropped.joined(separator: ", ")); what a party knows never shrinks."))
                }
            }
            let proves = (step.proves ?? "").trimmingCharacters(in: .whitespaces)
            if distinct {
                if proves.isEmpty {
                    out.append(Finding(check: .exchange, step: number,
                                       message: "Step \(number) proves nothing; say in `proves` what this message lets "
                                        + "a party be sure of."))
                } else if proved.contains(proves.lowercased()) {
                    out.append(Finding(check: .exchange, step: number,
                                       message: "Step \(number) proves the same as an earlier step; each step proves "
                                        + "something new."))
                }
            }
            proved.append(proves.lowercased())
            previous = knowledge[index]
        }
        if distinct, knowledge.count >= 2, let final = knowledge.last,
           let early = knowledge.dropLast().firstIndex(where: { Self.sameKnowledge($0, final) }),
           !Self.sameKnowledge(final, own) {
            out.append(Finding(check: .exchange, step: early + 1,
                               message: "After step \(early + 1) every party already knows what it knows at the end, "
                                + "so the later steps teach nothing."))
        }
        return out
    }

    /// "ack=101" from "seq=100": a known value plus or minus a small number.
    static func derived(_ fact: String, from known: Set<String>) -> Bool {
        let parts = fact.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return false }
        let values = known.compactMap { $0.split(separator: "=", maxSplits: 1).last.map(String.init) }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if values.contains(parts[1]) { return true }
        if values.contains(where: { parts[1].hasPrefix($0) && parts[1].count <= $0.count + 3 }) { return true }
        if let number = Int(parts[1]) { return values.compactMap { Int($0) }.contains { abs($0 - number) <= 1 } }
        return false
    }

    var messageFieldNames: Set<String> {
        Set(messages.flatMap { $0.fields.map { $0.name.lowercased().trimmingCharacters(in: .whitespaces) } })
    }

    /// Lowercased; nil for a fact with no `=`.
    static func factName(_ fact: String) -> String? {
        let parts = fact.split(separator: "=", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        return parts[0].lowercased().trimmingCharacters(in: .whitespaces)
    }

    /// A name no message carries: the party's own state.
    static func isOwnState(_ fact: String, carried: Set<String>) -> Bool {
        guard let name = factName(fact), !name.isEmpty else { return false }
        return !carried.contains(name)
    }

    /// Drops facts X2 objects to (on steps and what-ifs); a forgotten fact (X3) is kept on.
    /// X1 and X4 still decide whether the record is usable.
    public func withKnowsRepaired() -> (record: ExampleRecord, dropped: [String]) {
        var dropped: [String] = []
        let carried = messageFieldNames
        let byID = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func repaired(_ list: [Step], tag: String) -> [Step] {
            var current = own
            var out: [Step] = []
            for (index, step) in list.enumerated() {
                var step = step
                guard let knows = step.knows else { out.append(step); continue }
                let message = step.send.flatMap { byID[$0] }
                let lost = step.outcome == "lost"
                var fixed: [String: [String]] = [:]
                for (party, facts) in knows {
                    var allowed = Set(current[party] ?? []).union(own[party] ?? [])
                    var tookPart = false
                    if let message {
                        if party == message.from { allowed.formUnion(message.facts); tookPart = true }
                        if party == message.to, !lost { allowed.formUnion(message.facts); tookPart = true }
                    }
                    var kept: [String] = []
                    for fact in facts {
                        if allowed.contains(fact) || Self.derived(fact, from: allowed)
                            || (tookPart && Self.isOwnState(fact, carried: carried)) {
                            kept.append(fact)
                        } else {
                            dropped.append("\(tag)step \(index + 1) \(party): \(fact)")
                        }
                    }
                    let names = Set(kept.compactMap(Self.factName))
                    for fact in current[party] ?? [] where !kept.contains(fact) {
                        let moved = Self.isOwnState(fact, carried: carried) && Self.factName(fact).map(names.contains) == true
                        if !moved { kept.append(fact) }
                    }
                    fixed[party] = kept
                }
                step.knows = fixed
                for (party, facts) in fixed { current[party] = facts }
                out.append(step)
            }
            return out
        }
        var copy = self
        copy.steps = repaired(steps, tag: "")
        copy.alternatives = alternatives.map { alt in
            var alt = alt
            alt.steps = repaired(alt.steps, tag: "what-if \(alt.id) ")
            return alt
        }
        return (copy, dropped)
    }

    /// `place` is the party.
    public static func isKnowsFinding(_ finding: Finding) -> Bool {
        finding.check == .exchange && finding.place != nil
    }

    static func sameKnowledge(_ lhs: [String: [String]], _ rhs: [String: [String]]) -> Bool {
        lhs.mapValues { Set($0) }.filter { !$0.value.isEmpty } == rhs.mapValues { Set($0) }.filter { !$0.value.isEmpty }
    }

    // MARK: Mechanical repair of the deciding case (W10)

    /// A place receiving two or more items while the step spreads items over two or more places.
    func tieGroup(onStep number: Int) -> (place: String, items: [String])? {
        guard steps.indices.contains(number - 1) else { return nil }
        let step = steps[number - 1]
        let targets = Dictionary(grouping: step.moves, by: \.to)
        guard targets.count >= 2 else { return nil }
        let after = state(after: number) ?? [:]
        for place in places {
            guard let moves = targets[place.id], moves.count >= 2 else { continue }
            let moved = Set(moves.map(\.item))
            return (place.id, (after[place.id] ?? []).filter(moved.contains))
        }
        return nil
    }

    /// W10: repairs a wrong tie with no model call; accepted only when R1–R3 then pass.
    public func repairedDecisive() -> (record: ExampleRecord, note: String)? {
        guard kind == .state, let decisive, decisive.kind == .tie else { return nil }
        // Look on the named step, then on the first step that has a tie (a collect step has none).
        let named = tieGroup(onStep: decisive.step).map { $0.items.count >= 2 } == true
        guard let step = named ? decisive.step
                : steps.indices.map({ $0 + 1 }).first(where: { tieGroup(onStep: $0).map { $0.items.count >= 2 } == true }),
              let group = tieGroup(onStep: step), group.items.count >= 2 else { return nil }
        var copy = self
        var note: [String] = []
        if step != decisive.step {
            copy.decisive?.step = step
            note.append("step=\(decisive.step)>\(step)")
        }
        if Set(decisive.items) != Set(group.items) {
            copy.decisive?.items = group.items
            note.append("items=\(group.items.joined(separator: ","))")
        }
        func passes(_ record: ExampleRecord) -> Bool {
            record.selfConsistent().isEmpty && record.earlyResult() == nil && record.decisiveFindings().isEmpty
        }
        if passes(copy) { return note.isEmpty ? nil : (copy, note.joined(separator: " ")) }
        let (first, second) = (group.items[0], group.items[1])
        copy.places = copy.places.map { place in
            var out = place
            out.holds = place.holds.map { $0 == first ? second : $0 == second ? first : $0 }
            return out
        }
        // Moves taking items out of one place follow that place's current order.
        var current = copy.startState
        for index in copy.steps.indices {
            var moves = copy.steps[index].moves
            var position = 0
            while position < moves.count {
                guard let source = current.first(where: { $0.value.contains(moves[position].item) })?.key else {
                    position += 1
                    continue
                }
                var end = position
                while end + 1 < moves.count, (current[source] ?? []).contains(moves[end + 1].item) { end += 1 }
                if end > position {
                    let order = current[source] ?? []
                    let run = moves[position...end].sorted {
                        (order.firstIndex(of: $0.item) ?? 0) < (order.firstIndex(of: $1.item) ?? 0)
                    }
                    moves.replaceSubrange(position...end, with: run)
                }
                position = end + 1
            }
            copy.steps[index].moves = moves
            var replay = copy
            replay.steps = Array(copy.steps.prefix(index + 1))
            current = replay.replayed().states.last ?? current
        }
        let states = copy.replayed().states
        for index in copy.steps.indices where copy.steps[index].state != nil {
            copy.steps[index].state = states[index]
        }
        if states.indices.contains(step - 1) {
            let after = states[step - 1]
            if let landed = copy.tieGroup(onStep: step) {
                var naive = after
                let reversed = landed.items.reversed()
                var iterator = reversed.makeIterator()
                naive[landed.place] = (after[landed.place] ?? []).map {
                    landed.items.contains($0) ? (iterator.next() ?? $0) : $0
                }
                copy.decisive?.naiveState = [landed.place: naive[landed.place] ?? []]
                copy.decisive?.items = landed.items
            }
        }
        guard passes(copy) else { return nil }
        note.append("swap=\(first),\(second)")
        return (copy, note.joined(separator: " "))
    }

    /// When the mechanical repair does not apply: name the swap with the record's labels.
    public func concreteDecisiveAsk() -> String? {
        concreteSwapAsk() ?? concreteTieAsk()
    }

    /// When the record names an order-keeping property that no step tests, ask for that tie.
    public func concreteTieAsk() -> String? {
        let words = ([reason, takeaway, decisive?.property].compactMap { $0 }
            + terms.flatMap { [$0.term, $0.plain] }).joined(separator: " ").lowercased()
        let keeps = ["stable", "keep", "order", "tie", "same key", "same bucket", "same place", "relative"]
        guard kind == .state, connections.isEmpty, keeps.contains(where: words.contains) else { return nil }
        let spreading = steps.indices.filter { Set(steps[$0].moves.map(\.to)).count >= 2 }.map { $0 + 1 }
        guard spreading.count >= 2 else { return nil }
        if spreading.dropFirst().contains(where: { tieGroup(onStep: $0) != nil }) { return nil }
        let k = spreading[1]
        let earlier = spreading[0]
        return "No step after \"\(steps[earlier - 1].title)\" puts two items in the same place, so the order-keeping "
            + "property is never shown. Make two of the items share the same key at step \(k) "
            + "(\"\(steps[k - 1].title)\") and differ at an earlier key (step \(earlier), \"\(steps[earlier - 1].title)\"), "
            + "keep the other items as they are, and write every step's moves and states again."
    }

    public func concreteSwapAsk() -> String? {
        guard let decisive, decisive.kind == .tie, let group = tieGroup(onStep: decisive.step),
              group.items.count >= 2,
              let source = places.first(where: { $0.holds.contains(group.items[0]) }) else { return nil }
        let order = source.holds.map(label).joined(separator: ", ")
        return "Put \(label(group.items[1])) before \(label(group.items[0])) in \(source.label)'s start (now \(order)) "
            + "and write every step's moves and states again from that start."
    }

    // MARK: Trace

    public var round3Summary: String {
        let alt = alternativeFindings().first.map { finding -> String in
            let id = alternatives.first { finding.message.contains("\"\($0.id)\"") }?.id ?? "?"
            return "fail(id=\(id))"
        } ?? "ok"
        return "kind=\(kind.rawValue) alternatives=\(alternatives.count) alt_check=\(alt) terms=\(terms.count) "
            + "items=\(kind == .exchange ? messages.count : items.count) opening=\(opening == nil ? "no" : "yes") "
            + "readout=\(readout.map { "\"\($0)\"" } ?? "none") legend=\(legend.keys.sorted().joined(separator: ","))"
            + " r11=\(doneRuleFindings().isEmpty ? "ok" : "fail") r12=\(sizeFinding() == nil ? "ok" : "soft")"
            + " r13=\(valueFindings().isEmpty ? "ok" : "fail")"
            + (kind == .exchange ? " provenance=\(exchangeFindings().isEmpty ? "ok" : "fail")" : "")
    }

    // MARK: Walk end (W3)

    /// The reason unless spent, then the takeaway.
    public func outroLines(spent: Set<String>) -> [String] {
        var lines: [String] = []
        if let reason, !spent.contains("reason") { lines.append(reason) }
        if let takeaway, takeaway != reason { lines.append(takeaway) }
        return lines
    }

    public func unspentAsks(_ spent: Set<String>) -> [(id: String, asks: String)] {
        alternatives.filter { !spent.contains("alt:\($0.id)") && !$0.asks.isEmpty }.map { ($0.id, $0.asks) }
    }
}

// MARK: Code line map (W5, L1)

/// The code lines and where each record step and move happens in them.
public struct CodeLineMap: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        /// 1-based.
        public var step: Int
        /// 1-based; nil for the step's own line.
        public var move: Int?
        public var line: Int
        public var quote: String
        /// Spoken.
        public var shows: String?
        public init(step: Int, move: Int? = nil, line: Int, quote: String, shows: String? = nil) {
            self.step = step
            self.move = move
            self.line = line
            self.quote = quote
            self.shows = shows
        }
    }

    public var lines: [String]
    public var map: [Entry]
    public init(lines: [String], map: [Entry]) {
        self.lines = lines
        self.map = map
    }

    /// `{"lines":[…], "map":[{"step":k,"line":L,"quote":"…"}, {"move":"k.m","line":L,"quote":"…","shows":"…"}]}`.
    public static func parse(_ object: [String: Any]) -> CodeLineMap? {
        guard let lines = object["lines"] as? [Any] else { return nil }
        let text = lines.compactMap { $0 as? String }
        guard !text.isEmpty else { return nil }
        func int(_ value: Any?) -> Int? {
            (value as? NSNumber)?.intValue ?? (value as? String).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        }
        let entries = ((object["map"] as? [Any]) ?? []).compactMap { $0 as? [String: Any] }.compactMap { fields -> Entry? in
            guard let line = int(fields["line"]) else { return nil }
            let quote = (fields["quote"] as? String) ?? ""
            let shows = fields["shows"] as? String
            if let move = fields["move"] {
                let parts = "\(move)".split(separator: ".").compactMap { Int($0) }
                guard parts.count == 2 else { return nil }
                return Entry(step: parts[0], move: parts[1], line: line, quote: quote, shows: shows)
            }
            guard let step = int(fields["step"]) else { return nil }
            return Entry(step: step, line: line, quote: quote, shows: shows)
        }
        return CodeLineMap(lines: text, map: entries)
    }

    static func indent(_ line: String) -> Int { line.prefix { $0 == " " || $0 == "\t" }.count }

    /// L1: quotes match lines, lines in range, moves indented deeper than their step, every step has
    /// a line.
    public func findings(record: ExampleRecord) -> [ExampleRecord.Finding] {
        var out: [ExampleRecord.Finding] = []
        func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespaces) }
        for entry in map {
            let name = entry.move.map { "Move \(entry.step).\($0)" } ?? "Step \(entry.step)"
            guard lines.indices.contains(entry.line - 1) else {
                out.append(.init(check: .lineMap, step: entry.step,
                                 message: "\(name) names line \(entry.line), but the code has \(lines.count) lines."))
                continue
            }
            let actual = trimmed(lines[entry.line - 1])
            if trimmed(entry.quote) != actual {
                out.append(.init(check: .lineMap, step: entry.step, want: [actual], got: [entry.quote],
                                 message: "\(name) quotes \"\(entry.quote)\" for line \(entry.line), but line "
                                    + "\(entry.line) is \"\(actual)\". Quote the line exactly, or name the right line."))
            }
            if entry.move != nil,
               let stepLine = map.first(where: { $0.step == entry.step && $0.move == nil })?.line,
               lines.indices.contains(stepLine - 1),
               Self.indent(lines[entry.line - 1]) <= Self.indent(lines[stepLine - 1]), entry.line != stepLine {
                out.append(.init(check: .lineMap, step: entry.step,
                                 message: "\(name) is on line \(entry.line), which is not inside the loop of step "
                                    + "\(entry.step)'s line \(stepLine)."))
            }
        }
        for number in 1...max(1, record.steps.count) where !map.contains(where: { $0.step == number && $0.move == nil }) {
            out.append(.init(check: .lineMap, step: number,
                             message: "Record step \(number) has no line in `map`; give one entry {\"step\":\(number),…}."))
        }
        // Long lines are wrapped by the drawing; only an unreadable one is sent back.
        for (index, line) in lines.enumerated() where line.count > 88 {
            out.append(.init(check: .lineMap, step: nil,
                             message: "Line \(index + 1) has \(line.count) characters; split it into plain statements, one per line."))
        }
        return out
    }
}

// MARK: Contrast on the picture (W1)

extension ExampleRecord {
    /// The "d1a2b_" prefix of a drawn record's ids, or "".
    static func drawPrefix(_ id: String) -> String {
        let parts = id.split(separator: "_", maxSplits: 1)
        guard parts.count == 2, parts[0].count == 5, parts[0].first == "d",
              parts[0].dropFirst().allSatisfy(\.isHexDigit) else { return "" }
        return String(parts[0]) + "_"
    }

    /// Key for the facts-spent ledger.
    public var fingerprint: String {
        (items.map(\.label) + steps.map(\.title) + [start]).joined(separator: "|")
    }

    /// The what-if's first differing state as a ghost box (ids `alt_…`, role `contrast`), and its
    /// deletes. With no what-if, the naive state at the deciding step.
    public func contrastOperations(_ alternative: Alternative?) -> (id: String, divergesAt: Int,
                                                                     draw: [DrawOperation], undo: [DrawOperation])? {
        let prefix = items.first.map { Self.drawPrefix($0.id) } ?? ""
        let key: String
        let title: String
        let step: Int
        let state: State
        if let alternative {
            guard let at = divergesAt(alternative) else { return nil }
            let states = alternativeStates(alternative).states
            key = alternative.id
            title = alternative.asks.isEmpty ? alternative.change : alternative.asks
            step = at
            state = states[min(at, states.count) - 1]
        } else {
            guard let decisive, !decisive.naiveState.isEmpty, let after = self.state(after: decisive.step) else {
                return nil
            }
            var merged = after
            for (place, held) in decisive.naiveState { merged[place] = held }
            key = "naive"
            title = "Without it"
            step = decisive.step
            state = merged
        }
        let safe = key.filter { $0.isLetter || $0.isNumber || $0 == "_" }
        let box = prefix + "alt_" + safe
        var draw = [DrawOperation(op: DrawOperation.createNode, id: box, label: String(("✗ " + title).prefix(60)),
                                  kind: "container")]
        let shown = places.filter { !(state[$0.id] ?? []).isEmpty }
        for place in shown {
            var parent = box
            if shown.count > 1 {
                parent = box + "_" + Self.bare(place.id, prefix: prefix)
                draw.append(DrawOperation(op: DrawOperation.createNode, id: parent, label: place.label,
                                          kind: "container", parent: box))
            }
            for item in state[place.id] ?? [] {
                draw.append(DrawOperation(op: DrawOperation.createNode, id: box + "_" + Self.bare(item, prefix: prefix),
                                          label: label(item), kind: "item", parent: parent))
            }
        }
        let undo = draw.reversed().compactMap { $0.id }.map { DrawOperation(op: DrawOperation.delete, id: $0) }
        return (key, step, draw, undo)
    }

    static func bare(_ id: String, prefix: String) -> String {
        prefix.isEmpty || !id.hasPrefix(prefix) ? id : String(id.dropFirst(prefix.count))
    }
}

/// Keyed by record fingerprint, so a new example starts with none spent.
public final class ExampleSpentLedger: @unchecked Sendable {
    public static let shared = ExampleSpentLedger()
    private let lock = Lock()
    private var spent: [String: Set<String>] = [:]

    public init() {}

    public func mark(_ facts: [String], record: ExampleRecord) {
        guard !facts.isEmpty else { return }
        lock.withLock { spent[record.fingerprint, default: []].formUnion(facts) }
    }

    public func mark(_ facts: [String], key: String) {
        guard !facts.isEmpty else { return }
        lock.withLock { spent[key, default: []].formUnion(facts) }
    }

    public func spent(_ record: ExampleRecord) -> Set<String> {
        lock.withLock { spent[record.fingerprint] ?? [] }
    }
}

// MARK: Example checks

/// Trust the example writer: retry only when the record does not replay, cannot be parsed, or is empty.
/// `CANVAS_EXAMPLE_CHECKS_STRICT=1` retries on any hard finding plus `ExampleVerifier`.
public enum ExampleChecks {
    public static let strict: Bool = ProcessInfo.processInfo.environment["CANVAS_EXAMPLE_CHECKS_STRICT"] == "1"

    public static func blocking(_ record: ExampleRecord) -> [ExampleRecord.Finding] {
        if record.kind == .exchange {
            return record.exchangeFindings(steps: record.steps, distinct: false).filter(isReplayFinding)
        }
        return record.selfConsistent()
    }

    public static func isReplayFinding(_ finding: ExampleRecord.Finding) -> Bool {
        if finding.check == .selfConsistent { return true }
        return finding.check == .exchange && finding.place == nil
            && (finding.message.contains("must be parties") || finding.message.contains("is not one of the messages"))
    }

    public static func id(_ finding: ExampleRecord.Finding) -> String {
        switch finding.check {
        case .selfConsistent: return "R1"
        case .earlyResult: return "R2"
        case .decisive: return "R3"
        case .conformance: return "conformance"
        case .codeConformance: return "code_conformance"
        case .contradiction: return "contradiction"
        case .listPlace: return "R8"
        case .uninformativeStep: return "R9"
        case .alternative: return "A"
        case .term: return "T1"
        case .doneRule: return "R11"
        case .size: return "R12"
        case .values: return "R13"
        case .exchange: return isReplayFinding(finding) ? "X1" : "X"
        case .lineMap: return "L1"
        }
    }

    /// In first-seen order.
    public static func firedIDs(_ record: ExampleRecord, extra: [String] = []) -> [String] {
        var all = record.findings().map(id)
        if let size = record.sizeFinding() { all.append(id(size)) }
        all += extra
        var seen = Set<String>()
        return all.filter { seen.insert($0).inserted }
    }

    /// Drops what-ifs with no steps or that do not replay. Nothing else changes.
    public static func droppingBrokenAlternatives(_ object: [String: Any], record: ExampleRecord)
        -> (object: [String: Any], dropped: [String]) {
        let dropped = record.alternatives.filter { alt in
            if alt.steps.isEmpty { return true }
            if record.kind == .exchange {
                return !record.exchangeFindings(steps: alt.steps, distinct: false).filter(isReplayFinding).isEmpty
            }
            return !record.alternativeStates(alt).problems.isEmpty
        }.map(\.id)
        guard !dropped.isEmpty else { return (object, []) }
        var out = object
        out["alternatives"] = (out["alternatives"] as? [Any] ?? []).filter { entry in
            let raw = (entry as? [String: Any])?["id"]
            let id = (raw as? String) ?? (raw as? NSNumber)?.stringValue
            return id.map { !dropped.contains($0) } ?? false
        }
        return (out, dropped)
    }
}
