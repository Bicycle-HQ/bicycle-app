import Foundation
import Synchronization

// One answer record owns a source follow-up: the voice speaks it and the island inserts it.

/// (system, message) → text. Set by the app on the board's stronger route at its lowest effort.
public final class SourceAnswerWriterHook: Sendable {
    public static let shared = SourceAnswerWriterHook()
    public typealias Call = @Sendable (_ system: String, _ message: String) async throws -> (model: String, text: String)
    private let call = Mutex<Call?>(nil)
    public init() {}
    public func set(_ call: @escaping Call) { self.call.withLock { $0 = call } }
    public var current: Call? { call.withLock { $0 } }
}

public struct SourceAnswerText: Sendable, Equatable {
    /// `off`: written with `SourceAnswerChecks.strict` off, used as written.
    public enum Checks: String, Sendable { case ok, rebuilt, refused, off }
    /// A topic with its location.
    public var title: String
    /// Labels in brackets.
    public var answer: String
    /// For apply questions: steps for the person and what the source does not give.
    public var steps: [String]
    public var missing: String?
    public var labels: [String]
    public var checks: Checks
    public var model: String
    public var ms: Int
    public var failures: [String]
    // An equation question shows the equation as math; the voice says the plain sentence, never the symbols.
    public var equation: EquationBlock? = nil
    /// A stored first-layer answer ends with one "Go deeper" button; none when either is `nil`.
    public var actionLabel: String? = nil
    public var actionMessage: String? = nil

    /// From completed content, without another writer call.
    public init(title: String, answer: String, steps: [String], missing: String? = nil,
                labels: [String], checks: Checks, model: String, ms: Int, failures: [String],
                equation: EquationBlock? = nil) {
        self.title = title
        self.answer = answer
        self.steps = steps
        self.missing = missing
        self.labels = labels
        self.checks = checks
        self.model = model
        self.ms = ms
        self.failures = failures
        self.equation = equation
    }

    public struct EquationBlock: Sendable, Equatable {
        public var label: String
        public var latex: String
        /// `"<symbol in LaTeX>: <what it is>"`, in the order the equation uses them.
        public var symbols: [String]
        public var plain: String
        public init(label: String, latex: String, symbols: [String], plain: String) {
            self.label = label
            self.latex = latex
            self.symbols = symbols
            self.plain = plain
        }
    }

    /// Labels in brackets (said in words downstream).
    public var spoken: String {
        if steps.isEmpty {
            guard let plain = equation?.plain, !plain.isEmpty else { return answer }
            return plain + " " + answer
        }
        var lines = steps.enumerated().map { "Step \($0.offset + 1): \($0.element)" }
        if let missing, !missing.isEmpty { lines.append(missing) }
        return lines.joined(separator: " ")
    }

    // MARK: Writing

    public static func instructions(verdict: Bool, code: Bool, applies: Bool, short: Bool = false) -> String {
        // Citations are data, not speech. Labels come back on their own line as Evidence.
        var text = "You answer one question about a source, using ONLY the SOURCE material given. Never add a fact,"
            + " a number, a name, a method or a place that is not in it. Write plain sentences that are said aloud: no"
            + " brackets and no labels in them; name a place in words (" + (code ? "\"in Foo.swift\"" : "\"in section 4.2\"")
            + ") only where it helps. When the material does not answer the question, say what it does say and that this"
            + " material does not establish the rest. Plain words, no markdown.\n"
            + "Reply in exactly this format:\nTITLE: <the topic in three to seven words, then its main location in"
            + " parentheses, for example \"Converting Qwen3 to diffusion (§4.2.2)\"; never the question itself>\n"
        if applies {
            text += "STEP: <one step the person takes, tied to the source's recipe, with its label>\n(three to five"
                + " STEP lines, in order)\nMISSING: <one sentence on what the source does not give them: data,"
                + " compute, licence or code, only as far as the passages show it>\n"
        } else {
            text += short
                ? "ANSWER: <one or two sentences; the first answers the question itself>\n"
                : "ANSWER: <two to four sentences; the first answers the question itself>\n"
        }
        // The answer is spoken, so it explains rather than reading the source back.
        text += "Write every sentence in your own words, as you would explain it to a person beside you. Do not copy the"
            + " source's sentences and do not read them back. You may quote one short phrase of at most eight words,"
            + " and say where it is.\n"
        text += "SOURCES: <the labels of the parts the answer rests on, exactly as the material labels them,"
            + " comma-separated, for example " + (code ? "Sources/App/Foo.swift:L12–L40, PR body: Verification" : "§4.2.2, Fig. 5")
            + ">\n"
        if verdict {
            text += "This asks for a verdict. Say what the source says was checked and what was not (name every"
                + " failed CI check by name; say when the PR body says a suite was not run), then end on one clear"
                + " recommendation: merge, wait for a named check, or fix a named thing first.\n"
        }
        return text
    }

    static func equationInstructions(_ unit: SourceUnit) -> String {
        var text = "The question is about \(unit.label). The island draws that equation as math, with its symbols"
            + " named, so your ANSWER never writes out a formula, a symbol or LaTeX: it explains in words what each"
            + " part of the equation does, step by step, and does not repeat PLAIN. Also reply with:\n"
            + "PLAIN: <one sentence in everyday words that says what the equation computes or claims; no symbols>\n"
            + "SYMBOL: <one symbol of the equation, in LaTeX>: <what it is, in a few plain words>\n"
            + "(one SYMBOL line for each symbol a newcomer would not know, in the order the equation uses them)\n"
        if unit.latex == nil {
            text += "LATEX: <the equation in LaTeX on one line, written from the material as exactly as it allows>\n"
        }
        return text
    }

    static let equationKeys = ["PLAIN", "SYMBOL", "LATEX"]

    static func parseEquation(_ reply: String) -> (plain: String?, symbols: [String], latex: String?) {
        var plain: String?
        var symbols: [String] = []
        var latex: String?
        for raw in reply.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "**", with: "")
            func value(_ key: String) -> String? {
                guard line.uppercased().hasPrefix(key + ":") else { return nil }
                let rest = String(line.dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces)
                return rest.isEmpty ? nil : rest
            }
            if let v = value("PLAIN") { plain = v }
            else if let v = value("SYMBOL") { symbols.append(v.replacingOccurrences(of: "$", with: "")) }
            else if let v = value("LATEX") { latex = v }
        }
        return (plain, symbols, latex)
    }

    /// A hit its words named.
    static func locatedEquation(_ hits: [SourceRecord.Hit]) -> SourceUnit? {
        hits.first { $0.by == .locator && $0.unit.kind == .equation }?.unit
    }

    static func equationBlock(_ unit: SourceUnit?, reply: String) -> EquationBlock? {
        guard let unit else { return nil }
        let parsed = parseEquation(reply)
        guard let latex = unit.latex ?? parsed.latex, !latex.isEmpty else { return nil }
        return EquationBlock(label: unit.label, latex: latex, symbols: parsed.symbols, plain: parsed.plain ?? "")
    }

    public static func message(question: String, passages: String, failures: [String],
                               equation: SourceUnit? = nil) -> String {
        var text = "QUESTION: \(question)\n\n\(passages)"
        if let equation, let latex = equation.latex {
            text += "\n\nTHE EQUATION (\(equation.label)), in LaTeX: " + latex
        }
        if !failures.isEmpty {
            text += "\n\nYOUR LAST ANSWER FAILED THESE CHECKS; write it again without them:\n- "
                + failures.joined(separator: "\n- ")
        }
        return text
    }

    /// `nil` when it holds no answer.
    public static func parse(_ reply: String) -> (title: String, answer: String, steps: [String], missing: String?)? {
        parseWithSources(reply).map { ($0.title, $0.answer, $0.steps, $0.missing) }
    }

    public static func parseWithSources(_ reply: String)
        -> (title: String, answer: String, steps: [String], missing: String?, sources: [String])? {
        var sources: [String] = []
        var title = ""
        var answer: [String] = []
        var steps: [String] = []
        var missing: String?
        var inAnswer = false
        for raw in reply.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "**", with: "")
            func value(_ key: String) -> String? {
                guard line.uppercased().hasPrefix(key + ":") else { return nil }
                return String(line.dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces)
            }
            if let v = value("TITLE") { title = v; inAnswer = false }
            else if let v = value("ANSWER") { answer.append(v); inAnswer = true }
            else if let v = value("STEP") { steps.append(v); inAnswer = false }
            else if let v = value("MISSING") { missing = v; inAnswer = false }
            else if let v = value("SOURCES") {
                sources = v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                inAnswer = false
            }
            else if equationKeys.contains(where: { value($0) != nil }) { inAnswer = false }
            else if inAnswer, !line.isEmpty { answer.append(line) }
        }
        let joined = answer.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !joined.isEmpty || !steps.isEmpty else { return nil }
        return (title, joined, steps, missing, sources)
    }

    /// `SOURCES:` labels the record holds, else the bracketed labels it still wrote.
    static func labels(_ sources: [String], spoken: String, record: SourceRecord) -> [String] {
        let known = Set(record.units.map(\.label))
        let given = sources.filter { known.contains($0) || !record.locatorUnits(in: $0).isEmpty }
        return given.isEmpty ? citedLabels(spoken) : given
    }

    /// Strips recognised citation markers (a guard; the writer is asked for none).
    public func speakable(record: SourceRecord) -> String {
        CitationMarkers.strip(spoken, labels: record.units.map(\.label))
    }

    /// C2, C3 and named entities against the cited passages.
    public static func failures(_ text: String, record: SourceRecord, hits: [SourceRecord.Hit],
                                question: String) -> [String] {
        var out: [String] = []
        // No C1: the answer is spoken prose. The whole source is the cited material when it was given.
        let hits = record.fitsWhole(.voice) ? hits + record.units.map { unit in
            SourceRecord.Hit(unit: unit, chunk: SourceChunk(unit: unit.id, text: "", offset: 0), score: 0, by: .locator)
        } : hits
        let wholeText = record.fitsWhole(.voice) ? record.locatedText : ""
        let bad = record.badLocators(text)
        if !bad.isEmpty { out.append("C2: these locations do not exist in the source: " + bad.joined(separator: ", ")) }
        let numbers = record.numbersNotInCited(text, hits: hits).filter { !wholeText.contains($0) }
        if !numbers.isEmpty { out.append("C3: these numbers are in no passage: " + numbers.joined(separator: ", ")) }
        let cited = (hits.map { $0.chunk.text + " " + ($0.unit.caption ?? "") + " " + $0.unit.title + " " + $0.unit.label }
                     + [question, record.data.title, wholeText]).joined(separator: " ").lowercased()
        let bracketless = text.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
        let entities = SourceRecord.namedEntities(in: bracketless).filter { entity in
            !cited.contains(entity.lowercased()) && !["Step", "The", "This", "It", "They", "Bicycle"].contains(entity)
        }
        if !entities.isEmpty { out.append("C3: these names are in no passage: " + entities.joined(separator: ", ")) }
        return out
    }

    /// When the rebuild fails too: what the source does say, and that it does not say the rest.
    public static func refusal(record: SourceRecord, hits: [SourceRecord.Hit], verdict: Bool) -> (String, [String]) {
        guard let top = hits.first else {
            return ("This material does not establish an answer to this.", [])
        }
        let first = SourceRecord.sentences(top.chunk.text).first?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? String(top.chunk.text.prefix(200))
        var text = "This material does not establish it directly. What it does say, in \(spokenPlace(top.unit)), is: "
            + String(first.prefix(260)).trimmingCharacters(in: CharacterSet(charactersIn: ". ")) + "."
        var labels = [top.unit.label]
        if verdict {
            let checked = record.data.units.filter { $0.kind == .verified }
            let unchecked = record.data.units.filter { $0.kind == .notVerified }
            if !checked.isEmpty {
                text += " It says this was checked: " + checked.map { $0.caption ?? $0.title }
                    .joined(separator: "; ") + "."
            }
            if !unchecked.isEmpty {
                text += " It says this was not checked: " + unchecked.map { $0.caption ?? $0.title }
                    .joined(separator: "; ") + "."
                text += " Wait until those are run before merging."
            }
            labels += (checked + unchecked).map(\.label)
        }
        return (text, labels)
    }

    /// Names only where the answer is, never content.
    public static func leadIn(hits: [SourceRecord.Hit], verdict: Bool, applies: Bool, code: Bool,
                              layer: String? = nil) -> String {
        if let layer, let top = hits.first {
            return "The next layer is \(layer.replacingOccurrences(of: " (\(top.unit.label))", with: "")), in \(spokenPlace(top.unit))."
        }
        if verdict { return code ? "Here is what the pull request says was and was not checked." : "Here is what the source rests on." }
        guard let top = hits.first(where: { $0.unit.kind != .verified && $0.unit.kind != .notVerified }) else {
            return "Let me see what the source says."
        }
        let place = spokenPlace(top.unit)
        if applies { return "The recipe is in \(place)." }
        return "That is in \(place)."
    }

    static func spokenPlace(_ unit: SourceUnit) -> String {
        let label = unit.label
        if let path = unit.path { return (path as NSString).lastPathComponent }
        if label.hasPrefix("§") { return "section " + label.dropFirst() }
        if label.hasPrefix("Eq.") { return "equation" + label.dropFirst(3) }
        if label.hasPrefix("Fig.") { return "figure" + label.dropFirst(4) }
        if label.hasPrefix("Table") { return "table" + label.dropFirst(5) }
        return "the " + label.lowercased()
    }

    /// In order, each once.
    public static func citedLabels(_ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"\[([^\]]{1,80})\]"#) else { return [] }
        var out: [String] = []
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range(at: 1), in: text) else { continue }
            let label = String(text[range])
            if !out.contains(label) { out.append(label) }
        }
        return out
    }

    /// Writes, checks, rebuilds once, else refuses. `nil` means fall back to the voice.
    public static func write(question: String, passages: String, hits: [SourceRecord.Hit], record: SourceRecord,
                             verdict: Bool, applies: Bool, short: Bool = false,
                             trace: (String) -> Void) async -> SourceAnswerText? {
        guard let call = SourceAnswerWriterHook.shared.current else { return nil }
        let started = Date()
        let equation = applies ? nil : locatedEquation(hits)
        let system = instructions(verdict: verdict, code: record.isCode, applies: applies, short: short)
            + (equation.map(equationInstructions) ?? "")
        var failures: [String] = []
        var model = "none"
        for attempt in 0..<2 {
            guard !Task.isCancelled else { return nil }
            guard let reply = try? await call(system, message(question: question, passages: passages,
                                                                failures: failures, equation: equation)),
                  let parsed = parseWithSources(reply.text) else {
                trace("source answer writer reply unusable attempt=\(attempt + 1)")
                continue
            }
            model = reply.model
            var made = SourceAnswerText(title: parsed.title, answer: parsed.answer, steps: parsed.steps,
                                        missing: parsed.missing, labels: [], checks: attempt == 0 ? .ok : .rebuilt,
                                        model: model, ms: 0, failures: [])
            made.equation = equationBlock(equation, reply: reply.text)
            let found = Self.failures(made.spoken, record: record, hits: hits, question: question)
            if found.isEmpty {
                var done = made
                done.labels = labels(parsed.sources, spoken: made.spoken, record: record)
                done.answer = CitationMarkers.strip(done.answer, labels: record.units.map(\.label))
                done.steps = done.steps.map { CitationMarkers.strip($0, labels: record.units.map(\.label)) }
                done.ms = Int(Date().timeIntervalSince(started) * 1000)
                return done
            }
            trace("source answer checks failed attempt=\(attempt + 1) " + found.joined(separator: " | "))
            failures = found
        }
        guard model != "none" else { return nil }
        let (text, labels) = refusal(record: record, hits: hits, verdict: verdict)
        let topLabel = hits.first?.unit.label
        return SourceAnswerText(title: "What the source says" + (topLabel.map { " (\($0))" } ?? ""), answer: text,
                                steps: [], missing: nil, labels: labels, checks: .refused, model: model,
                                ms: Int(Date().timeIntervalSince(started) * 1000), failures: failures)
    }

    /// One writer call, used as written. `nil` when no writer is set or the reply cannot be parsed.
    public static func writeUnchecked(question: String, passages: String, hits: [SourceRecord.Hit],
                                      record: SourceRecord, verdict: Bool, applies: Bool, short: Bool = false,
                                      trace: (String) -> Void,
                                      call: SourceAnswerWriterHook.Call? = SourceAnswerWriterHook.shared.current) async -> SourceAnswerText? {
        guard let call, !Task.isCancelled else { return nil }
        let started = Date()
        let equation = applies ? nil : locatedEquation(hits)
        let system = instructions(verdict: verdict, code: record.isCode, applies: applies, short: short)
            + (equation.map(equationInstructions) ?? "")
        guard let reply = try? await call(system, message(question: question, passages: passages, failures: [],
                                                          equation: equation)),
              !Task.isCancelled, let parsed = parseWithSources(reply.text) else {
            trace("source answer writer reply unusable attempt=1 checks=off")
            return nil
        }
        var made = SourceAnswerText(title: parsed.title, answer: parsed.answer, steps: parsed.steps,
                                    missing: parsed.missing, labels: [], checks: .off, model: reply.model,
                                    ms: Int(Date().timeIntervalSince(started) * 1000), failures: [])
        made.equation = equationBlock(equation, reply: reply.text)
        if equation != nil {
            trace("source answer equation unit=\(equation?.label ?? "none") latex=\(made.equation != nil ? "yes" : "no")"
                  + " symbols=\(made.equation?.symbols.count ?? 0) plain=\(made.equation?.plain.isEmpty == false ? "yes" : "no")")
        }
        made.labels = labels(parsed.sources, spoken: made.spoken, record: record)
        made.answer = CitationMarkers.strip(made.answer, labels: record.units.map(\.label))
        made.steps = made.steps.map { CitationMarkers.strip($0, labels: record.units.map(\.label)) }
        return made
    }

    // MARK: Island

    /// All owned by `section`.
    public func statements(section: String) -> (part: String, children: [String]) {
        let base = "sa" + section.filter { $0.isLetter || $0.isNumber }.capitalized
        var ids: [String] = []
        var lines: [String] = []
        func add(_ suffix: String, _ expr: String) {
            ids.append(base + suffix)
            lines.append(OpenUILang.statement(base + suffix, expr))
        }
        add("Head", "CardHeader(\(OpenUILang.string(title.isEmpty ? "From the source" : title)))")
        if steps.isEmpty, let equation {
            add("Eq", "Equation(\(OpenUILang.string(equation.latex)), [\(equation.symbols.map(OpenUILang.string).joined(separator: ", "))],"
                + " \(OpenUILang.string(equation.plain)), \(OpenUILang.string(equation.label)))")
        }
        if steps.isEmpty {
            add("Prose", "Prose(\(OpenUILang.string(answer)))")
        } else {
            var rows: [String] = []
            for (offset, step) in steps.enumerated() {
                let id = base + "Step\(offset + 1)"
                rows.append(id)
                lines.append(OpenUILang.statement(id, "TaggedItem(\(OpenUILang.string("Step \(offset + 1)")), \(OpenUILang.string(step)), \"accent\")"))
            }
            add("Steps", "ListBlock(\(OpenUILang.list(rows)), \"number\")")
            if let missing, !missing.isEmpty {
                add("Missing", "Callout(\"warning\", \"What the source does not give\", \(OpenUILang.string(missing)))")
            }
        }
        if !labels.isEmpty {
            add("Evidence", "Evidence([\(labels.map(OpenUILang.string).joined(separator: ", "))])")
        }
        if let actionLabel, let actionMessage {
            add("Deeper", "Button(\(OpenUILang.string(actionLabel)), Action([@ToAssistant(\(OpenUILang.string(actionMessage)))]),"
                + " \"secondary\")")
        }
        let part = OpenUILang.statement(base, "Part(\(OpenUILang.string(section)), \(OpenUILang.list(ids)))")
        return (part, lines)
    }

    /// Before `#questions` (last when there is none). A section already there is replaced.
    public func inserting(section: String, into document: String) -> String {
        let (part, children) = statements(section: section)
        let partID = OpenUILang.statementID(of: part) ?? section
        let owned = Set([partID] + children.compactMap(OpenUILang.statementID(of:)))
        var text = OpenUILang.upsertingRootChild(partID, statement: part, in: document)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        lines.removeAll { line in
            guard let id = OpenUILang.statementID(of: line) else { return false }
            return owned.contains(id) && id != partID
        }
        if let questions = lines.first(where: { $0.contains("Part(\"questions\"") }).flatMap(OpenUILang.statementID(of:)),
           let root = lines.firstIndex(where: { OpenUILang.statementID(of: $0) == "root" }) {
            var line = lines[root]
            line = line.replacingOccurrences(of: ", \(partID)]", with: "]")
                .replacingOccurrences(of: ", \(partID),", with: ",")
                .replacingOccurrences(of: "[\(partID), ", with: "[")
            if let range = line.range(of: questions + ",") ?? line.range(of: questions + "]") {
                line.replaceSubrange(range.lowerBound..<range.lowerBound, with: partID + ", ")
                lines[root] = line
            }
        }
        lines += children
        text = lines.joined(separator: "\n")
        return text
    }
}

/// Off (default): one writer attempt, used directly. `CANVAS_SOURCE_CHECKS_STRICT=1`: local checks and one rebuild.
public enum SourceAnswerChecks {
    public static let strict: Bool = ProcessInfo.processInfo.environment["CANVAS_SOURCE_CHECKS_STRICT"] == "1"
}

/// By asking turn, so the island write and the voice use one text.
public final class SourceAnswerStore: Sendable {
    public static let shared = SourceAnswerStore()
    private struct State {
        var answers: [String: SourceAnswerText] = [:]
        var failed: Set<String> = []
        var byQuestion: [String: String] = [:]
        var questionByTurn: [String: String] = [:]
        var ownerByQuestion: [String: String] = [:]

        mutating func begin(key: String, questionKey: String) {
            guard questionByTurn[key] == nil else { return }
            questionByTurn[key] = questionKey
            ownerByQuestion[questionKey] = key
            byQuestion.removeValue(forKey: questionKey)
        }
    }
    private let state = Mutex(State())
    public init() {}

    /// An earlier request finishing later completes its own waiter but cannot change which answer is replayed.
    public func begin(key: String, question: String, recordID: String) {
        state.withLock { $0.begin(key: key, questionKey: Self.questionKey(question, recordID: recordID)) }
    }

    public func set(_ answer: SourceAnswerText?, key: String, question: String, recordID: String) {
        state.withLock { state in
            guard state.answers[key] == nil, !state.failed.contains(key) else { return }
            let questionKey = Self.questionKey(question, recordID: recordID)
            state.begin(key: key, questionKey: questionKey)
            if let answer {
                state.answers[key] = answer
                if state.ownerByQuestion[questionKey] == key { state.byQuestion[questionKey] = key }
            } else {
                state.failed.insert(key)
                if state.ownerByQuestion[questionKey] == key { state.byQuestion.removeValue(forKey: questionKey) }
            }
        }
    }

    public func answer(key: String) -> SourceAnswerText? { state.withLock { $0.answers[key] } }

    public func answer(question: String, recordID: String) -> SourceAnswerText? {
        state.withLock { state in state.byQuestion[Self.questionKey(question, recordID: recordID)].flatMap { state.answers[$0] } }
    }

    /// `nil` on failure or timeout. Each key is terminal: a late completion cannot replace it.
    public func wait(key: String, atMost seconds: Double) async -> SourceAnswerText? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !Task.isCancelled {
            let (found, failed) = state.withLock { ($0.answers[key], $0.failed.contains(key)) }
            if let found { return found }
            if failed { return nil }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return nil
    }

    private static func questionKey(_ question: String, recordID: String) -> String {
        recordID + "\u{0}" + question.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// By island and zero-based frame, so a resumed walk does not say a caption twice.
public final class WalkCaptionLedger: Sendable {
    public static let shared = WalkCaptionLedger()
    private let heard = Mutex(Set<String>())
    public init() {}
    public func noteHeard(owner: String, frame: Int) { _ = heard.withLock { $0.insert("\(owner)#\(frame)") } }
    public func wasHeard(owner: String, frame: Int) -> Bool { heard.withLock { $0.contains("\(owner)#\(frame)") } }
    public func forget(owner: String) { heard.withLock { $0 = $0.filter { !$0.hasPrefix(owner + "#") } } }

    /// When each caption's first audio played, and ms from hand-off to then (`walk frame synced` trace).
    private let starts = Mutex([String: (at: Date, waitMs: Int)]())
    public func noteStarted(owner: String, frame: Int, waitMs: Int, at: Date = Date()) {
        starts.withLock { $0["\(owner)#\(frame)"] = (at, waitMs) }
    }
    /// Taken once.
    public func takeStart(owner: String, frame: Int) -> (at: Date, waitMs: Int)? {
        starts.withLock { $0.removeValue(forKey: "\(owner)#\(frame)") }
    }
}

// MARK: Landing flags

extension SourceRecord {
    /// Where an island contradicts its source: abstract-only locations, a false "no limits", figure
    /// text unrelated to its caption, code identifiers the source never uses.
    public struct LandingFlags: Sendable, Equatable {
        public var abstractOnly: [String] = []
        public var limitsContradicted: [String] = []
        public var captionMismatch: [String] = []
        public var identifiers: [String] = []
        public var count: Int { abstractOnly.count + limitsContradicted.count + captionMismatch.count + identifiers.count }
        public var line: String {
            "abstract_only=\(abstractOnly.count) limits_contradicted=\(limitsContradicted.count)"
                + " caption_mismatch=[\(captionMismatch.joined(separator: ","))]"
                + " identifiers=[\(identifiers.prefix(8).joined(separator: ","))]"
        }
        public var problems: [String] {
            var out: [String] = []
            if !abstractOnly.isEmpty {
                out.append("These statements locate claims only at \"Abstract\" though the body has sections; give each"
                           + " claim its body location from the MATERIAL: " + abstractOnly.joined(separator: ", "))
            }
            if !limitsContradicted.isEmpty {
                out.append("These statements say the source states no limits, but it does; write the limits it states,"
                           + " each with its location: " + limitsContradicted.joined(separator: ", "))
            }
            if !captionMismatch.isEmpty {
                out.append("These figure or table descriptions do not match the caption in the MATERIAL; describe them"
                           + " from their captions: " + captionMismatch.joined(separator: ", "))
            }
            if !identifiers.isEmpty {
                out.append("The code uses identifiers that never occur in the source: "
                           + identifiers.joined(separator: ", ") + ". Use only names the source text uses, or write"
                           + " pseudocode that names the source's own steps.")
            }
            return out
        }
    }

    public func landingFlags(_ document: String) -> LandingFlags {
        var flags = LandingFlags()
        guard !isCode else { return flags }
        let lines = document.split(separator: "\n").map(String.init)
        let bodySections = data.units.contains { $0.kind == .section && $0.label.hasPrefix("§") }
        let whole = data.chunks.map(\.text).joined(separator: "\n")
        let lowerWhole = whole.lowercased()
        for line in lines {
            guard let id = OpenUILang.statementID(of: line) else { continue }
            let lower = line.lowercased()
            if bodySections, line.contains("Abstract"),
               line.contains("Evidence(") || line.contains("TaggedItem(") {
                let others = Self.locators(in: line).filter { $0.kind == .section }
                if others.isEmpty { flags.abstractOnly.append(id) }
            }
            if lower.contains("does not state") && lower.contains("limit")
                || lower.contains("no stated limit") || lower.contains("absence of stated limit") {
                if lowerWhole.contains("limitation") || lowerWhole.contains("future work")
                    || lowerWhole.contains("we leave") || lowerWhole.contains("does not yet") {
                    flags.limitsContradicted.append(id)
                }
            }
            for locator in Self.locators(in: line) where locator.kind == .figure || locator.kind == .table {
                guard let unit = resolve(locator), let caption = unit.caption, !caption.isEmpty else { continue }
                let captionWords = Set(BM25Index.tokens(caption).filter { $0.count >= 4 })
                let lineWords = Set(BM25Index.tokens(line).filter { $0.count >= 4 })
                if !captionWords.isEmpty, captionWords.isDisjoint(with: lineWords), !flags.captionMismatch.contains(id) {
                    flags.captionMismatch.append(id)
                }
            }
            if line.contains("CodeBlock(") {
                for name in Self.codeIdentifiers(line) where !whole.contains(name) && !flags.identifiers.contains(name) {
                    flags.identifiers.append(name)
                }
            }
        }
        return flags
    }

    /// CamelCase, dotted calls' last part and snake_case names, four letters or more, keywords left out.
    static func codeIdentifiers(_ line: String) -> [String] {
        let skip: Set<String> = ["import", "from", "return", "print", "self", "None", "True", "False", "range", "len",
                                 "torch", "numpy", "append", "items", "keys", "values", "lambda", "class", "def",
                                 "string", "String", "Array", "List", "Dict", "Optional", "Tensor", "float", "int"]
        guard let regex = try? NSRegularExpression(pattern: #"\b(?:[A-Z][a-z0-9]+[A-Z][A-Za-z0-9]*|[a-z]+_[a-z0-9_]+|[A-Z][A-Za-z0-9]{3,})\b"#)
        else { return [] }
        var out: [String] = []
        for match in regex.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
            guard let range = Range(match.range, in: line) else { continue }
            let name = String(line[range])
            if name.count >= 4, !skip.contains(name), !out.contains(name), name != "CodeBlock" { out.append(name) }
        }
        return out
    }

    /// Each returned `id = Expr(...)` line replaces that statement; unknown ids are dropped.
    public static func mergeRepair(_ reply: String, into document: String) -> (text: String, replaced: [String]) {
        var lines = document.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var replaced: [String] = []
        for raw in reply.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let id = OpenUILang.statementID(of: line), id != "root",
                  let index = lines.firstIndex(where: { OpenUILang.statementID(of: $0) == id }) else { continue }
            lines[index] = line
            replaced.append(id)
        }
        return (lines.joined(separator: "\n"), replaced)
    }
}

/// Units already on the board, so "go deeper" adds the next layer, never the same one.
public final class SourceLayerLedger: Sendable {
    public static let shared = SourceLayerLedger()
    private let used = Mutex([String: Set<String>]())
    public init() {}
    public func mark(_ units: [String], record: String) {
        used.withLock { $0[record, default: []].formUnion(units) }
    }
    public func used(record: String) -> Set<String> { used.withLock { $0[record] ?? [] } }
    public func forget(record: String) { _ = used.withLock { $0.removeValue(forKey: record) } }

    /// Unused method units, then sections in order, at most `limit`.
    public func nextLayer(_ record: SourceRecord, limit: Int = 3) -> (name: String, hits: [SourceRecord.Hit])? {
        let spent = used(record: record.id)
        let method = record.data.method.compactMap(record.unit)
        let sections = record.data.units.filter { $0.kind == .section && $0.label.hasPrefix("§") }
        let order = method + sections.filter { unit in !method.contains { $0.id == unit.id } }
        let fresh = order.filter { !spent.contains($0.id) }.prefix(limit)
        guard let first = fresh.first else { return nil }
        let hits = fresh.map { unit in
            SourceRecord.Hit(unit: unit, chunk: record.data.chunks.first { $0.unit == unit.id }
                                 ?? SourceChunk(unit: unit.id, text: unit.caption ?? unit.title, offset: unit.start),
                             score: 60, by: .locator)
        }
        let name = first.title.isEmpty ? first.label : "\(first.title) (\(first.label))"
        return (name, hits)
    }
}
