import Base
import Foundation

/// An exchange record compiled to the pack island's walk with no author call; exchanges go on the island.
/// The record is checked by X1–X5 first, so the walk shows only what it proves: one message and one frame per step.
enum ExchangeCompile {
    struct Compiled: Equatable {
        /// The statements, one per line, all ids prefixed.
        var statements: [String]
        /// The `Part` that holds the walk, for `root`.
        var partID: String
        var frames: Int
        var lost: Int
        /// The record it was compiled from, kept for the island's what-ifs.
        var record: ExampleRecord
    }

    /// The section's statements, or `nil` when the record is not an
    /// exchange or a step names no message.
    static func compile(_ record: ExampleRecord, anchor: String, steps given: [ExampleRecord.Step]? = nil,
                        title: String? = nil, prefix: String = "ex", framesFrom: Int = 0) -> Compiled? {
        let steps = given ?? record.steps
        guard record.kind == .exchange, !record.parties.isEmpty, !steps.isEmpty else { return nil }
        let label = Dictionary(record.parties.map { ($0.id, $0.label) }, uniquingKeysWith: { a, _ in a })
        let byID = Dictionary(record.messages.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let q = OpenUILang.string
        let lanes = record.parties.map(\.label)
        let knowledge = record.knowledge(steps: steps)
        var messageIDs: [String] = []
        var frameIDs: [String] = []
        var statements: [String] = []
        var frames: [String] = []
        var lost = 0
        var failsAt = 0
        for (index, step) in steps.enumerated() {
            guard let send = step.send, let message = byID[send],
                  let from = label[message.from], let to = label[message.to] else { return nil }
            let number = index + 1
            let isLost = step.outcome == "lost"
            if isLost {
                lost += 1
                if failsAt == 0 { failsAt = max(1, number - framesFrom) }
            }
            let messageID = "\(prefix)_m\(number)"
            messageIDs.append(messageID)
            statements.append(OpenUILang.statement(
                messageID, "SequenceMessage(\(q(from)), \(q(to)), \(q(message.chip)), \"\"\(isLost ? ", true" : ""))"))
            // A what-if plays from where it diverges; earlier steps are drawn, not walked.
            guard index >= framesFrom else { continue }
            var caption = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if let proves = step.proves?.trimmingCharacters(in: .whitespacesAndNewlines), !proves.isEmpty {
                if let last = caption.last, !".!?".contains(last) { caption += "." }
                caption += (caption.isEmpty ? "" : " ") + proves
            }
            if isLost { caption += (caption.isEmpty ? "" : " ") + "The \(message.label) is lost." }
            // The last frame of an exchange with a lost message says what each party believes afterwards.
            if index == steps.count - 1, lost > 0 || isLost {
                caption += " " + Self.beliefs(record: record, steps: steps, knowledge: knowledge)
            }
            let carries = ([message.label] + message.facts).joined(separator: " ")
            // A lane shows a short state name, never the facts; the numbers travel on the message chip.
            let states = record.parties.map { party -> String in
                Self.stateName(party: party.id, steps: steps, upTo: index, from: message.from, to: message.to,
                               lost: isLost, label: message.label)
            }
            _ = knowledge
            let frameID = "\(prefix)_f\(number)"
            frameIDs.append(frameID)
            frames.append(OpenUILang.statement(
                frameID, "Frame(\(q(caption)), [\(q(from)), \(q(to))], [\(q(from + ">" + to + "#\(number)"))], \"\", \(q(carries)), "
                    + "null, [\(states.map(q).joined(separator: ", "))])"))
        }
        let sequenceID = "\(prefix)_sq"
        statements.append(OpenUILang.statement(
            sequenceID, "Sequence([\(lanes.map(q).joined(separator: ", "))], \(OpenUILang.list(messageIDs)))"))
        statements += frames
        // `opening` is the walk's spoken intro, often several sentences, so it is never the eyebrow.
        let loopTitle = title ?? "The exchange, step by step"
        // The outro: the record's reason, or on a lost message what each party believes.
        let failure = failsAt > 0
            ? "The message is lost, so nothing it carries arrives. "
                + Self.beliefs(record: record, steps: steps, knowledge: knowledge)
            : (record.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        let loopID = "\(prefix)_lp"
        statements.append(OpenUILang.statement(
            loopID, "Loop(\(q(loopTitle)), [\(sequenceID)], \(OpenUILang.list(frameIDs)), \(failsAt), \(q(failure)))"))
        var children = [loopID]
        if given == nil, let takeaway = record.takeaway, !takeaway.isEmpty {
            statements.append(OpenUILang.statement("\(prefix)_take", "Prose(\(q(takeaway)))"))
            children.append("\(prefix)_take")
        }
        let partID = "\(prefix)_part"
        statements.append(OpenUILang.statement(partID, "Part(\(q(anchor)), \(OpenUILang.list(children)))"))
        return Compiled(statements: statements, partID: partID, frames: frameIDs.count, lost: lost, record: record)
    }

    /// "Afterwards, Client is ESTABLISHED and knows server_seq=700; Server is
    /// waiting and knows client_seq=100."
    static func beliefs(record: ExampleRecord, steps: [ExampleRecord.Step],
                        knowledge: [[String: [String]]]) -> String {
        guard let last = steps.indices.last, let step = steps.last else { return "" }
        let byID = Dictionary(record.messages.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let message = step.send.flatMap { byID[$0] }
        let parts = record.parties.map { party -> String in
            let state = stateName(party: party.id, steps: steps, upTo: last, from: message?.from ?? "",
                                  to: message?.to ?? "", lost: step.outcome == "lost", label: message?.label ?? "")
            let facts = (last < knowledge.count ? knowledge[last][party.id] : nil) ?? []
            return "\(party.label) is \(state)" + (facts.isEmpty ? "" : " and knows " + facts.joined(separator: ", "))
        }
        return "Afterwards, " + parts.joined(separator: "; ") + "."
    }

    /// The first step of `alternative` that differs from `main` (another
    /// message, or one lost), clamped to its last step.
    static func divergence(main: [ExampleRecord.Step], alternative: [ExampleRecord.Step]) -> Int {
        for (index, step) in alternative.enumerated() {
            guard index < main.count else { return index }
            if step.send != main[index].send || (step.outcome ?? "delivered") != (main[index].outcome ?? "delivered") {
                return index
            }
        }
        return max(0, alternative.count - 1)
    }

    /// The party's state after step `upTo`: the writer's own state name (`labels[party]`, the newest given),
    /// else what the step did to it ("sent SYN", "got SYN", "waiting"), at most 18 characters.
    static func stateName(party: String, steps: [ExampleRecord.Step], upTo index: Int, from: String, to: String,
                          lost: Bool, label: String) -> String {
        for step in steps[0...index].reversed() {
            if let name = step.labels[party]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                return String(name.prefix(18))
            }
        }
        let made: String
        if party == from { made = "sent " + label }
        else if party == to { made = lost ? "waiting" : "got " + label }
        else { made = "–" }
        return String(made.prefix(18))
    }

    /// The author's `#anchor` section (and every `Loop`/`Flow` it drew) replaced by the compiled one. nil when the result would not render.
    static func spliced(_ text: String, compiled: Compiled, anchor: String) -> String? {
        let ours = Set(compiled.statements.compactMap(OpenUILang.statementID(of:)))
        let theirs = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            .filter { line in OpenUILang.statementID(of: line).map { !ours.contains($0) } ?? true }
            .joined(separator: "\n")
        let (filtered, _) = AuthorInstructions.companionFiltered(theirs, walkAnchor: anchor)
        var lines = filtered.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let rootIndex = lines.firstIndex(where: { OpenUILang.statementID(of: $0) == "root" }),
              let open = lines[rootIndex].range(of: "Card([") else { return nil }
        let line = lines[rootIndex]
        let rest = line[open.upperBound...]
        if rest.hasPrefix("header,") || rest.hasPrefix("header]") {
            let afterHeader = rest.index(rest.startIndex, offsetBy: "header".count)
            lines[rootIndex] = String(line[..<afterHeader]) + ", " + compiled.partID + String(line[afterHeader...])
        } else {
            let separator = rest.trimmingCharacters(in: .whitespaces).hasPrefix("]") ? "" : ", "
            lines[rootIndex] = String(line[..<open.upperBound]) + compiled.partID + separator + rest
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        let result = (lines + compiled.statements).joined(separator: "\n")
        return AuthoringCoordinator.structuralErrors(in: result).isEmpty ? result : nil
    }

    /// `previous` with what-if `id` added as section `what-if-<id>`, last in `root`. nil when it does not compile.
    static func whatIf(_ id: String, record: ExampleRecord, previous: String) -> (text: String, compiled: Compiled)? {
        guard let alternative = record.alternatives.first(where: { $0.id == id }), !alternative.steps.isEmpty else {
            return nil
        }
        let safe = String(id.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        let diverges = divergence(main: record.steps, alternative: alternative.steps)
        Trace.line("exchange what-if id=\(id) diverges_at=\(diverges + 1) of=\(alternative.steps.count)")
        guard let compiled = compile(record, anchor: "what-if-" + id, steps: alternative.steps,
                                     title: alternative.asks.isEmpty ? nil : alternative.asks, prefix: "wi_" + safe,
                                     framesFrom: diverges),
              let part = compiled.statements.last else { return nil }
        let ours = Set(compiled.statements.compactMap(OpenUILang.statementID(of:)))
        var text = previous.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            .filter { line in OpenUILang.statementID(of: line).map { !ours.contains($0) } ?? true }
            .joined(separator: "\n")
        text = OpenUILang.upsertingRootChild(compiled.partID, statement: part, in: text)
        text += "\n" + compiled.statements.dropLast().joined(separator: "\n")
        return (text, compiled)
    }
}
