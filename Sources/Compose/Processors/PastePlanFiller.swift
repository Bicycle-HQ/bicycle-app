import Base
import Foundation

// Whoever has the facts fills the plan: one tool-free call on the author route fills the code-change contract from a pasted PR's material.
// One call, no retry; the contract check's findings are traced and the plan is used as it came.

/// Fills a presentation skill's explanation plan from a pasted pull request.
public struct PastePlanFiller: Sendable {

    public typealias ModelCall = DocumentDrafter.ModelCall

    public static let diffBudget = 40_000
    /// The route's reasoning shares this budget; a complete plan is about 2,000 tokens and 8,000 cut it off.
    public static let maxOutputTokens = 16_000

    /// Thrown when the reply stopped at the output limit.
    public struct CutOff: Error, CustomStringConvertible {
        public var reason: String
        public var partial: String
        public init(reason: String, partial: String) {
            self.reason = reason
            self.partial = partial
        }
        public var description: String { "cut off at the output limit (\(reason))" }

        public static func isCutOff(_ stopReason: String?) -> Bool {
            guard let stopReason else { return false }
            return ["length", "max_tokens", "max_output_tokens"].contains(stopReason)
        }
    }
    public static let timeout: TimeInterval = 90

    public struct Material: Sendable {
        public var pr: PullRequestRef
        /// The pull request's title, description, files and comments, as
        /// the host gave them.
        public var prose: String
        public var pick: DiffPick
        /// Stage A's changed functions and types by file, for the quick blast radius.
        public var cards: [ChangeMapCard]

        public init(pr: PullRequestRef, prose: String, pick: DiffPick, cards: [ChangeMapCard] = []) {
            self.pr = pr
            self.prose = prose
            self.pick = pick
            self.cards = cards
        }

        var changedSymbols: String {
            var order: [String] = []
            var byFile: [String: [String]] = [:]
            for card in cards where card.changed && !card.function.isEmpty {
                if byFile[card.path] == nil { order.append(card.path) }
                if !(byFile[card.path]?.contains(card.function) ?? false) { byFile[card.path, default: []].append(card.function) }
            }
            return order.prefix(30).map { path in
                let names = byFile[path] ?? []
                return "- \(path): " + names.prefix(12).joined(separator: ", ") + (names.count > 12 ? ", …" : "")
            }.joined(separator: "\n")
        }
    }

    public struct Outcome: Sendable {
        public var plan: PresentationPlan?
        public var missing: [String]
        public var retries: Int
        public var ms: Int
        /// `cut_off(<stop reason>)`, `parse(<error>)` or `call(<error>)`; `nil` when a plan came back.
        public var failure: String?

        /// With no plan, `missing` names why.
        public func traceLine(pr: PullRequestRef) -> String {
            "presentation-skills: paste plan pr=\(pr.shortName) ok=\(plan != nil && missing.isEmpty)"
                + " missing=\(plan == nil ? (failure ?? "all") : missing.isEmpty ? "none" : missing.joined(separator: ","))"
                + " retries=\(retries) ms=\(ms)"
        }
    }

    private let call: ModelCall
    private let trace: @Sendable (String) -> Void

    public init(trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }, call: @escaping ModelCall) {
        self.call = call
        self.trace = trace
    }

    public static func instructions(for skill: PresentationSkill) -> String {
        // Every word of the quick fill comes from the skill pack.
        (skill.presentation.prompt("quick_fill") ?? "") + "\n" + skill.planSchemaJSON
    }

    public static func message(for material: Material) -> String {
        let ranking = material.pick.ranking.prefix(40).enumerated().map { index, file in
            "\(index + 1). \(file.path): \(file.lines) changed lines, \(file.functions) changed functions"
                + (file.named ? ", named in the subject text" : "")
        }.joined(separator: "\n")
        return """
        Subject kind: \(material.pr.kind.rawValue)
        Subject: \(material.pr.url)

        Subject text (title, description, files, commits and comments, as Bicycle read them):
        \(PastedContent.clipped(material.prose, to: 12_000))

        Changed files, most important first (from the change map):
        \(ranking.isEmpty ? "none" : ranking)

        Changed functions and types, by file (from the change map):
        \(material.changedSymbols.isEmpty ? "none" : material.changedSymbols)

        Diff: the top ranked hunks, \(material.pick.files) of \(material.pick.totalFiles) files. A "hunk_ref:" line above each hunk gives its ref:
        \(material.pick.labelled.isEmpty ? material.pick.text : material.pick.labelled)
        """
    }

    /// The cut reply is not quoted: it is what was too long.
    static func briefRetryMessage(_ message: String, skill: PresentationSkill) -> String {
        [message, skill.presentation.prompt("quick_fill_cut_off")].compactMap { $0 }.joined(separator: "\n\n")
    }

    static func parseError(_ text: String) -> String {
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close else {
            return "no JSON object in \(text.count) chars"
        }
        do {
            _ = try JSONSerialization.jsonObject(with: Data(String(text[open...close]).utf8))
            return "not a JSON object"
        } catch {
            let info = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String
            return (info ?? error.localizedDescription).replacingOccurrences(of: "\n", with: " ")
        }
    }

    static func retryMessage(_ message: String, previous: String?, missing: [String],
                             skill: PresentationSkill) -> String {
        let prompt = previous == nil ? skill.presentation.prompt("quick_fill_not_json")
            : skill.presentation.prompt("quick_fill_retry")
        let lack = prompt.map {
            $0.replacingOccurrences(of: "{previous}", with: previous ?? "")
                .replacingOccurrences(of: "{missing}", with: missing.joined(separator: ", "))
        }
        return [message, lack].compactMap { $0 }.joined(separator: "\n\n")
    }

    /// Names in the old-flow fields that only the change adds (new files, or names defined only on `+` lines).
    static func oldFlowNamesAdded(_ plan: [String: Any]?, diff: String,
                                  check: PresentationSkill.Presentation.OldFlowCheck) -> [String] {
        guard let plan else { return [] }
        let added = addedNames(in: diff)
        guard !added.isEmpty else { return [] }
        var text: [String] = []
        func collect(_ value: Any?) {
            switch value {
            case let object as [String: Any]:
                for (key, inner) in object {
                    if let string = inner as? String { if check.textKeys.contains(key) { text.append(string) } }
                    else { collect(inner) }
                }
            case let array as [Any]:
                array.forEach(collect)
            default:
                break
            }
        }
        for path in check.fields { collect(PresentationSkill.Presentation.value(at: path, in: plan)) }
        let words = Set(text.joined(separator: " ").split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init))
        return added.filter(words.contains).sorted()
    }

    /// Names under four characters are ignored.
    static func addedNames(in diff: String) -> Set<String> {
        let keywords: Set<String> = ["struct", "class", "enum", "protocol", "actor", "func", "function", "def",
                                     "interface", "type", "typealias", "extension"]
        var added: Set<String> = []
        var kept = ""
        var lastMinusFile: String?
        for raw in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("--- ") { lastMinusFile = String(line.dropFirst(4)); continue }
            if line.hasPrefix("+++ ") {
                if lastMinusFile == "/dev/null" {
                    let path = String(line.dropFirst(4))
                    let base = (path as NSString).lastPathComponent
                    let name = (base as NSString).deletingPathExtension
                    if name.count >= 4 { added.insert(name) }
                }
                continue
            }
            if line.hasPrefix("+") {
                let tokens = line.dropFirst().split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init)
                for (index, token) in tokens.enumerated() where keywords.contains(token) && index + 1 < tokens.count {
                    let name = tokens[index + 1]
                    if name.count >= 4, name.first?.isLetter == true { added.insert(name) }
                }
            } else if line.hasPrefix("-") || line.hasPrefix(" ") {
                kept += line + "\n"
            }
        }
        let keptWords = Set(kept.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init))
        return added.subtracting(keptWords)
    }

    static func jsonObjectText(_ text: String) -> String? {
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close else { return nil }
        let candidate = String(text[open...close])
        guard (try? JSONSerialization.jsonObject(with: Data(candidate.utf8))) is [String: Any] else { return nil }
        return candidate
    }

    /// One call, no retry; the check's findings are traced and the plan kept with its missing fields.
    public func fill(skill: PresentationSkill, material: Material) async -> Outcome {
        let started = Date()
        let instructions = Self.instructions(for: skill)
        let message = Self.message(for: material)
        func ask(_ text: String) async -> (json: String?, missing: [String], failure: String?) {
            do {
                let reply = try await withTimeout { try await call(instructions, text) }
                guard let json = Self.jsonObjectText(reply) else {
                    let error = Self.parseError(reply)
                    trace("presentation-skills: paste plan parse failed pr=\(material.pr.shortName) error=\(error)")
                    return (nil, skill.contractRequired, "parse(\(error))")
                }
                let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
                var missing = skill.missingPlanFields(object)
                // Old-flow names the change adds are traced, not asked again.
                if let check = skill.presentation.oldFlowCheck {
                    let added = Self.oldFlowNamesAdded(object, diff: material.pick.text, check: check)
                    if !added.isEmpty {
                        trace("presentation-skills: paste plan old flow names added parts pr=\(material.pr.shortName)"
                              + " names=\(added.joined(separator: ","))")
                        missing.append(check.problem(added))
                    }
                }
                return (json, missing, nil)
            } catch let cut as CutOff {
                trace("presentation-skills: paste plan cut off pr=\(material.pr.shortName) reason=\(cut.reason)"
                      + " chars=\(cut.partial.count) max_tokens=\(Self.maxOutputTokens)")
                return (nil, skill.contractRequired, "cut_off(\(cut.reason))")
            } catch {
                trace("presentation-skills: paste plan call failed pr=\(material.pr.shortName) error=\(error)")
                return (nil, skill.contractRequired, "call(\(error))")
            }
        }
        let best = await ask(message)
        let retries = 0
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        // An old-flow problem is not a missing field.
        let required = Set(skill.contractRequired)
        let fields = best.missing.filter { required.contains(String($0.split(separator: ".").first ?? "")) }
        let plan = best.json.map { PresentationPlan(skill: skill, json: $0, missing: fields) }
        return Outcome(plan: plan, missing: best.missing, retries: retries, ms: ms,
                       failure: plan == nil ? best.failure : nil)
    }

    private struct TimedOut: Error, CustomStringConvertible {
        var description: String { "timed out" }
    }

    private func withTimeout(_ work: @escaping @Sendable () async throws -> String) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await sleepWithoutStalling(for: .seconds(Self.timeout))
                throw TimedOut()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw TimedOut() }
            return first
        }
    }
}
