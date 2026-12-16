import Foundation
import Synchronization

// Answer now, go deeper: a question turn answers at once while a background agent checks what the context lacks.
// The agent's ```plan-field``` blocks merge into the same plan (deep wins) and rewrite only their section.

public struct GeneralPlan: Sendable, Equatable {
    /// A deep value is never replaced by a quick one.
    public enum Origin: String, Sendable, Equatable {
        case quick
        case deep
    }

    public enum Mode: String, Sendable, Equatable {
        /// A new island whose `Part` sections are rewritten in place as fields land.
        case island
        /// Added to an existing island; the agent's full answer amends it when the run ends.
        case amend
    }

    public enum Status: String, Sendable, CaseIterable {
        case checking
        case answered
        case unknown
        case notChecked = "not checked"
    }

    /// Shared by the turn plan, the island and the run.
    public var subject: String
    public var board: UUID
    public var islandID: String?
    public var mode: Mode
    /// JSON text (`general/contract.json`).
    public var json: String
    public var origins: [String: Origin]
    public var openedAt: Date
    public var runID: UUID?
    /// `general` unless a pack that fills its own island opened it.
    public var skillID: String = PresentationSkill.generalID
    public var fields: [String] = GeneralPlanStore.fields
    /// Pack plans only: checking until the deep run writes the field. Empty on a `general` plan.
    public var fieldStatus: [String: Status] = [:]

    public var isGeneral: Bool { skillID == PresentationSkill.generalID }
}

/// By subject. A subject naming an island that already has a plan uses that plan.
public final class GeneralPlanStore: Sendable {
    public static let shared = GeneralPlanStore()

    public static let fields = ["gist", "sections", "open_questions", "sources"]
    /// In order (`general/island.md`).
    public static let anchors = ["answer", "checking", "sources"]

    private struct State: Sendable {
        var plans: [String: GeneralPlan] = [:]
        var aliases: [String: String] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    // MARK: Opening

    /// Or adds the question to the subject's existing plan. Returns whether it was there before.
    @discardableResult
    public func open(subject: String, board: UUID, question: String, gist: String, mode: GeneralPlan.Mode,
                     now: Date = Date()) -> (plan: GeneralPlan, reused: Bool) {
        state.withLock { state in
            let key = state.aliases[subject] ?? subject
            if var held = state.plans[key], held.board == board {
                var object = Self.object(held.json)
                Self.addQuick(question: question, gist: gist, to: &object, origins: held.origins)
                held.json = Self.text(object) ?? held.json
                state.plans[key] = held
                return (held, true)
            }
            var object: [String: Any] = ["gist": gist, "sections": [[String: Any]](),
                                         "open_questions": [[String: Any]](), "sources": [[String: Any]]()]
            Self.addQuick(question: question, gist: gist, to: &object, origins: [:])
            object["gist"] = gist
            let plan = GeneralPlan(subject: key, board: board, islandID: nil, mode: mode,
                                   json: Self.text(object) ?? "{}",
                                   origins: Dictionary(uniqueKeysWithValues: Self.fields.map { ($0, .quick) }),
                                   openedAt: now, runID: nil)
            state.plans[key] = plan
            return (plan, false)
        }
    }

    /// The open question as checking, and the gist unless an agent already wrote it.
    static func addQuick(question: String, gist: String, to object: inout [String: Any], origins: [String: GeneralPlan.Origin]) {
        let asked = question.trimmingCharacters(in: .whitespacesAndNewlines)
        var questions = (object["open_questions"] as? [[String: Any]]) ?? []
        if !asked.isEmpty, !questions.contains(where: { same($0["question"] as? String, asked) }) {
            questions.append(["question": asked, "status": GeneralPlan.Status.checking.rawValue])
        }
        object["open_questions"] = questions
        if origins["gist"] != .deep, !gist.isEmpty { object["gist"] = gist }
    }

    /// The island id becomes another name of the subject, so a later amend finds the plan.
    public func bind(subject: String, island: String) {
        state.withLock { state in
            let key = state.aliases[subject] ?? subject
            guard state.plans[key] != nil else { return }
            state.plans[key]?.islandID = island
            state.aliases[island] = key
        }
    }

    public func claim(subject: String, run: UUID) {
        state.withLock { state in
            let key = state.aliases[subject] ?? subject
            state.plans[key]?.runID = run
        }
    }

    /// Fields start empty and checking. A plan of the same pack is kept; another skill's is replaced.
    @discardableResult
    public func open(subject: String, board: UUID, skill: PresentationSkill, mode: GeneralPlan.Mode,
                     now: Date = Date()) -> (plan: GeneralPlan, reused: Bool) {
        state.withLock { state in
            let key = state.aliases[subject] ?? subject
            if let held = state.plans[key], held.board == board, held.skillID == skill.id {
                return (held, true)
            }
            let fields = skill.planFieldNames
            var plan = GeneralPlan(subject: key, board: board, islandID: nil, mode: mode, json: "{}",
                                   origins: Dictionary(uniqueKeysWithValues: fields.map { ($0, .quick) }),
                                   openedAt: now, runID: nil)
            plan.skillID = skill.id
            plan.fields = fields
            plan.fieldStatus = Dictionary(uniqueKeysWithValues: fields.map { ($0, .checking) })
            state.plans[key] = plan
            return (plan, false)
        }
    }

    /// Which fields are still checking or were not checked. `nil` on a `general` plan.
    public func statusLine(subject: String) -> String? {
        guard let plan = plan(subject: subject), !plan.isGeneral else { return nil }
        func names(_ status: GeneralPlan.Status) -> [String] {
            plan.fields.filter { plan.fieldStatus[$0] == status }
        }
        var parts: [String] = []
        let checking = names(.checking)
        if !checking.isEmpty {
            parts.append("still checking: " + checking.joined(separator: ", ")
                         + ". In each section these fields feed, write only what the context states and one short "
                         + "line that says it is being checked; a background agent fills it later")
        }
        let notChecked = names(.notChecked) + names(.unknown)
        if !notChecked.isEmpty {
            parts.append("not checked: " + notChecked.joined(separator: ", ")
                         + ". In each section these fields feed, keep what is there and say in one short line that "
                         + "it was not checked")
        }
        let answered = names(.answered)
        if !answered.isEmpty { parts.append("checked: " + answered.joined(separator: ", ")) }
        return parts.isEmpty ? nil : "Plan field status: " + parts.joined(separator: ". ") + "."
    }

    // MARK: Reading

    public func plan(subject: String) -> GeneralPlan? {
        state.withLock { $0.plans[$0.aliases[subject] ?? subject] }
    }

    /// Also forgets the island aliases. Returns how many plans went.
    @discardableResult
    public func remove(board: UUID) -> Int {
        state.withLock { state in
            let keys = Set(state.plans.filter { $0.value.board == board }.map(\.key))
            for key in keys { state.plans[key] = nil }
            state.aliases = state.aliases.filter { !keys.contains($0.value) }
            return keys.count
        }
    }

    public func plan(island: String) -> GeneralPlan? {
        state.withLock { state in
            state.aliases[island].flatMap { state.plans[$0] }
        }
    }

    public func presentationPlan(subject: String, skill: PresentationSkill) -> PresentationPlan? {
        plan(subject: subject).map { PresentationPlan(skill: skill, json: $0.json) }
    }

    public func checkingQuestions(subject: String) -> [String] {
        guard let plan = plan(subject: subject) else { return [] }
        return ((Self.object(plan.json)["open_questions"] as? [[String: Any]]) ?? []).compactMap { item in
            guard (item["status"] as? String) == GeneralPlan.Status.checking.rawValue else { return nil }
            return (item["question"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    // MARK: Merging

    /// Deep over quick. `open_questions` merge by question; unnamed ones stay. `nil` with no plan, a
    /// field outside the contract, or when a source's claims all lack a location.
    @discardableResult
    public func mergeDeep(subject: String, field: String, value: Any) -> GeneralPlan? {
        state.withLock { state -> GeneralPlan? in
            let key = state.aliases[subject] ?? subject
            guard var held = state.plans[key], held.fields.contains(field) else { return nil }
            guard let value = Self.shown(field: field, value: value, skillID: held.skillID) else { return nil }
            var object = Self.object(held.json)
            object[field] = held.isGeneral ? Self.merged(field, old: object[field], new: value) : value
            guard let json = Self.text(object) else { return nil }
            held.json = json
            held.origins[field] = .deep
            if !held.isGeneral { held.fieldStatus[field] = .answered }
            state.plans[key] = held
            return held
        }
    }

    @discardableResult
    public func mergeFinal(subject: String, json: String) -> [String] {
        let object = Self.object(json)
        var merged: [String] = []
        for field in plan(subject: subject)?.fields ?? [] where object[field] != nil {
            if mergeDeep(subject: subject, field: field, value: object[field] as Any) != nil { merged.append(field) }
        }
        return merged
    }

    /// A source claim with no location is dropped; `nil` when none is left, so nothing is merged.
    public static func shown(field: String, value: Any, skillID: String) -> Any? {
        guard field == "claims", let items = value as? [Any],
              PresentationSkillRegistry.shared.skill(skillID)?.subjects.contains(PresentationSkill.documentSubject) == true
        else { return value }
        let located = items.filter { item in
            !(((item as? [String: Any])?["location"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if located.count != items.count {
            Trace.line("read claims without location dropped=\(items.count - located.count) kept=\(located.count)")
        }
        return located.isEmpty ? nil : located
    }

    static func merged(_ field: String, old: Any?, new: Any) -> Any {
        guard field == "open_questions", let incoming = new as? [[String: Any]] else { return new }
        var items = (old as? [[String: Any]]) ?? []
        for item in incoming {
            let question = item["question"] as? String
            if let index = items.firstIndex(where: { same($0["question"] as? String, question) }) {
                items[index] = item
            } else {
                items.append(item)
            }
        }
        return items
    }

    /// Questions still checking get `status` ("not checked" on failure, "unknown" otherwise).
    @discardableResult
    public func markUnchecked(subject: String, as status: GeneralPlan.Status = .notChecked) -> [String] {
        state.withLock { state -> [String] in
            let key = state.aliases[subject] ?? subject
            guard var held = state.plans[key] else { return [] }
            // A pack's plan marks its fields, not questions.
            if !held.isGeneral {
                let unchecked = held.fields.filter { held.fieldStatus[$0] == .checking }
                for field in unchecked { held.fieldStatus[field] = status }
                state.plans[key] = held
                return unchecked
            }
            var object = Self.object(held.json)
            var questions = (object["open_questions"] as? [[String: Any]]) ?? []
            var unchecked: [String] = []
            for index in questions.indices
            where (questions[index]["status"] as? String) == GeneralPlan.Status.checking.rawValue {
                questions[index]["status"] = status.rawValue
                if let question = questions[index]["question"] as? String { unchecked.append(question) }
            }
            object["open_questions"] = questions
            held.json = Self.text(object) ?? held.json
            state.plans[key] = held
            return unchecked
        }
    }

    // MARK: The voice

    /// Goals and facts only; the voice phrases its own words. `nil` with no plan.
    public func voiceBlock(board: UUID, limit: Int = 1_500) -> String? {
        let plans = state.withLock { state in state.plans.values.filter { $0.board == board } }
            .sorted { $0.openedAt < $1.openedAt }.suffix(2)
        guard !plans.isEmpty else { return nil }
        var lines = ["ANSWER NOW, GO DEEPER. You answered from the context, and a background agent checks the rest. "
                     + "Goals for you, not lines to read out: when the person asks about this, or the person is "
                     + "quiet and a question is now answered, say in one or two short sentences what the agent "
                     + "found. Say only what the plan below states. Do not talk over the person."]
        for plan in plans {
            let object = Self.object(plan.json)
            let questions = ((object["open_questions"] as? [[String: Any]]) ?? []).compactMap { item -> String? in
                guard let question = PresentationPlan.oneLine(item["question"]) else { return nil }
                let status = (item["status"] as? String) ?? GeneralPlan.Status.checking.rawValue
                let answer = PresentationPlan.oneLine(item["answer"]).map { " Found: " + $0 } ?? ""
                return "- \(question) [\(status)]" + answer
            }
            let found = ((object["sections"] as? [[String: Any]]) ?? []).compactMap { item -> String? in
                guard let title = PresentationPlan.oneLine(item["title"]) else { return nil }
                return PresentationPlan.oneLine(item["body"]).map { "- \(title): \($0)" } ?? "- \(title)"
            }
            let deep = plan.fields.filter { plan.origins[$0] == .deep }
            lines.append("Plan on island \(plan.islandID ?? "not drawn yet"); fields from the agent: "
                         + (deep.isEmpty ? "none yet" : deep.joined(separator: ", ")) + ".")
            if !questions.isEmpty { lines.append("Open questions:\n" + questions.joined(separator: "\n")) }
            if plan.origins["sections"] == .deep, !found.isEmpty {
                lines.append("What the agent found:\n" + found.joined(separator: "\n"))
            }
        }
        let text = lines.joined(separator: "\n")
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    // MARK: JSON

    static func object(_ json: String) -> [String: Any] {
        ((try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]) ?? [:]
    }

    static func text(_ object: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Case and marks ignored.
    static func same(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        func words(_ text: String) -> String {
            text.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " }
                .reduce(into: "") { $0.append($1) }.split(separator: " ").joined(separator: " ")
        }
        return !words(a).isEmpty && words(a) == words(b)
    }
}

// MARK: - The agent's brief

extension PresentationSkillBrief {
    /// `unchecked` holds the open questions.
    public var twoWayBlock: String {
        var lines = [
            "ANSWER NOW, GO DEEPER (presentation skill \(skill.tag)). Bicycle already answered the person from the "
                + "board and the chat, on an island. That quick answer did not hold everything. Your job is to check "
                + "the rest and to fill the same island. Return the plan in `plan`; it must match the plan schema. "
                + "Keep filling every other field as you do today.",
            "Write every text of the plan in ASD-STE100 Simplified Technical English: one idea in each sentence, "
                + "20 words or fewer in a sentence, active voice, simple tenses, one term for each thing.",
            "The plan fields: `gist` is the answer in two or three sentences. `sections` is a list of "
                + "{\"title\", \"body\"}, one for each part of the answer, with the facts you found. "
                + "`open_questions` is a list of {\"question\", \"status\", \"answer\"}: give each question below "
                + "the status `answered` with its answer in one or two sentences, or `unknown` when you could not "
                + "find it. `sources` is a list of {\"kind\", \"ref\", \"says\"} for each source you read.",
            "Write the plan as you go. As soon as you know one field, write it in a message of its own, before you "
                + "go on: a line ```plan-field <field name>, then the field's JSON value, then a line ```. For "
                + "example:\n```plan-field open_questions\n[{\"question\": \"...\", \"status\": \"answered\", "
                + "\"answer\": \"...\"}]\n```\nWrite `open_questions` again each time you answer one more question. "
                + "Bicycle updates the island from each field while you work. Still return the whole plan in "
                + "`plan` at the end.",
            "If you write or run scripts, write them only in a scratch folder under your working directory, such as "
                + "`.bicycle-scratch/` or a temporary folder. Never write them into the project's own files.",
        ]
        if !unchecked.isEmpty {
            lines.append("The open questions to check:\n" + unchecked.map { "- " + $0 }.joined(separator: "\n"))
        }
        if !skill.body.isEmpty { lines.append("Skill method:\n" + skill.body) }
        return lines.joined(separator: "\n\n")
    }
}
