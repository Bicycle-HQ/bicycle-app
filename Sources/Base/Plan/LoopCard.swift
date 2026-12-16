import Foundation

// The loop card's form and the words its buttons send, shared by every loop pack's island. A press
// is a click turn read by `LoopClick` with no Jev call; the answer goes through `LoopPack.record`.

/// `DecideRules.loopClick()` reads them.
public enum LoopClick: Sendable, Equatable {
    case answer(question: String, value: String)
    /// Typed fields take their text, the rest their recommendation.
    case go
    case approach(id: String)
    case approve
    case build
    /// In any phase of either pack. Open questions take Bicycle's picks.
    case send

    public static let goWords = "Go with these."
    public static let sendWords = "Send the brief now."
    public static let approveWords = "Approve the design doc."
    public static let buildWords = "Build the approved design."

    public static func answerWords(question: String, value: String) -> String { "Answer \(question): \(value)" }
    public static func approachWords(id: String, title: String) -> String { "Pick approach \(id): \(title)" }

    /// `nil` for any other words.
    public init?(_ text: String) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch words {
        case Self.goWords: self = .go; return
        case Self.approveWords: self = .approve; return
        case Self.buildWords: self = .build; return
        case Self.sendWords: self = .send; return
        default: break
        }
        func split(after prefix: String) -> (String, String)? {
            guard words.hasPrefix(prefix), let colon = words.firstIndex(of: ":") else { return nil }
            let id = words[words.index(words.startIndex, offsetBy: prefix.count)..<colon]
                .trimmingCharacters(in: .whitespaces)
            let value = words[words.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            return id.isEmpty ? nil : (id, value)
        }
        if let (id, _) = split(after: "Pick approach ") { self = .approach(id: id); return }
        guard let (id, value) = split(after: "Answer ") else { return nil }
        self = .answer(question: id, value: value == "{\(LoopCard.ownField)}" ? "" : value)
    }
}

public enum LoopCard {

    /// The island page fills `{own}` in the button's words from it (main.jsx).
    public static let ownField = "own"

    /// Typing in an answer box arrives as an action, never a turn. Params: `{"question": id, "text": typed}`.
    public static let draftActionType = "agentRunDraft"
    public static let formPrefix = "agentrun-"

    public static func draft(paramsJSON: String) -> (question: String, text: String)? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(paramsJSON.utf8)) as? [String: Any],
              let question = object["question"] as? String, !question.isEmpty else { return nil }
        return (question, object["text"] as? String ?? "")
    }

    /// The recommendation is an option even when the plan did not list it. Later words offer only themselves and the card answer.
    public static func options(_ question: LoopQuestion) -> [String] {
        question.later.map { [$0.words, $0.cardAnswer] } ?? question.cardOptions.map(\.title)
    }

    public static let useLaterLabel = "Use later words"
    public static let keepCardLabel = "Keep card answer"

    /// The card answer, the later words as a note on it, and the ask: "Use your later words?". Returns the parts' ids.
    static func later(_ later: LoopLater, question: LoopQuestion, n: Int, add: (String, String) -> Void) -> [String] {
        func s(_ text: String) -> String { OpenUILang.string(text) }
        add("qk_\(n)", "TaggedItem(\(s("Card")), \(s(later.cardAnswer)), \(s("neutral")))")
        add("qy_\(n)", "TaggedItem(\(s("You later said")), \(s(later.words)), \(s("warning")))")
        add("qz_\(n)", "ListBlock([qk_\(n), qy_\(n)])")
        add("qx_\(n)", "TextContent(\(s("Use your later words?")), \(s("small")))")
        let presses = [(useLaterLabel, later.words, "primary"), (keepCardLabel, later.cardAnswer, "secondary")]
        for (o, press) in presses.enumerated() {
            add("qo_\(n)_\(o + 1)", "Button(\(s(press.0)), "
                + "Action([@ToAssistant(\(s(LoopClick.answerWords(question: question.id, value: press.1))))]), "
                + "\(s(press.2)), \(s("normal")), \(s("small")))")
        }
        add("qb_\(n)", "Buttons([qo_\(n)_1, qo_\(n)_2], \(s("row")))")
        return ["qz_\(n)", "qx_\(n)", "qb_\(n)"]
    }

    /// Options as one `Variants` under `id` (a `Flow` or HTML per option). "Choose" answers with the
    /// title. `nil` when the question shows as text.
    static func variants(_ question: LoopQuestion, id: String, add: (String, String) -> Void) -> String? {
        guard let options = question.visualOptions else { return nil }
        func s(_ text: String) -> String { OpenUILang.string(text) }
        var figures: [String] = []
        for (k, option) in options.enumerated() {
            if question.show == .mockup, let html = option.html {
                figures.append(s(html))
                continue
            }
            guard let figure = option.figure else { return nil }
            figures.append(figure.write("\(id)_\(k + 1)", add: add))
        }
        let names = options.map(\.title)
        let chosen = question.answer.flatMap { answer in names.first { QuestionLoop.fold($0) == QuestionLoop.fold(answer) } }
        add(id, "Variants(\(s(question.ask)), [\(names.map(s).joined(separator: ", "))], [\(figures.joined(separator: ", "))], "
            + s(LoopClick.answerWords(question: question.id, value: "{label}"))
            + (chosen.map { ", " + s($0) } ?? "") + ")")
        return id
    }

    public static func fieldBlockID(index: Int) -> String { "p_qf_\(index + 1)" }

    /// With a voice session open, the question the voice asks. None while the person fills the card.
    public static func litField<P: LoopPack>(_ pack: P, voiceWalk: Bool) -> String? {
        guard voiceWalk, !pack.selfFill, pack.isAsking else { return nil }
        return pack.askedID ?? pack.nextQuestion?.id
    }

    /// `children` go inside the section's `Part`; `following` are the per-question `Part`s, then Go.
    public static func questions<P: LoopPack>(_ pack: P, voiceWalk: Bool,
                                              add: (String, String) -> Void) -> (children: [String], following: [String]) {
        func s(_ text: String) -> String { OpenUILang.string(text) }
        var children: [String] = []
        var following: [String] = []
        guard pack.planReady else {
            add("q_wait", "Prose(\(s(pack.planFailed ? "The questions could not be prepared." : "Preparing the questions…")))")
            return (["q_wait"], [])
        }
        if pack.planFailed {
            add("q_failed", "Prose(\(s("The questions could not be prepared.")))")
            children.append("q_failed")
        }
        let answered = pack.askable.filter { $0.answer != nil }.count
        add("q_progress", "TextContent(\(s("\(answered) of \(pack.askable.count) answered")), \(s("small")))")
        children.append("q_progress")
        let current = litField(pack, voiceWalk: voiceWalk)
        // Only the asked question (or every open one in self-fill) is a full field; others fold to one line.
        let asking = pack.askedID.flatMap { pack.question($0)?.isOpen == true ? $0 : nil } ?? pack.nextQuestion?.id
        for (index, question) in pack.askable.enumerated() {
            let n = index + 1
            let field = fieldBlockID(index: index)
            if let answer = question.answer {
                let mine = !(question.answeredBy == "person" || question.answeredBy == "recommended")
                add("qa_\(n)", "TaggedItem(\(s(mine ? "My call" : "You")), \(s("\(question.ask) → \(answer)")), "
                    + "\(s(mine ? "neutral" : "good")))")
                add("ql_\(n)", "ListBlock([qa_\(n)])")
                add(field, "Part(\(s("q-" + question.id)), [ql_\(n)])")
                following.append(field)
                continue
            }
            guard pack.selfFill || question.id == asking else {
                add("qa_\(n)", "TaggedItem(\(s("Next")), \(s(question.ask)), \(s("neutral")))")
                add("ql_\(n)", "ListBlock([qa_\(n)])")
                add(field, "Part(\(s("q-" + question.id)), [ql_\(n)])")
                following.append(field)
                continue
            }
            add("qa_\(n)", "TextContent(\(s(question.ask)), \(s("large-heavy")))")
            if let later = question.later {
                let parts = ["qa_\(n)"] + Self.later(later, question: question, n: n, add: add)
                add(field, "Part(\(s("q-" + question.id)), [\(parts.joined(separator: ", "))]"
                    + (question.id == current ? ", true)" : ")"))
                following.append(field)
                continue
            }
            var head = ["qa_\(n)"]
            if !question.why.isEmpty {
                add("qn_\(n)", "TextContent(\(s(question.why)), \(s("small")))")
                head.append("qn_\(n)")
            }
            let choices: String
            if let shown = variants(question, id: "qv_\(n)", add: add) {
                choices = shown
            } else {
                var buttons: [String] = []
                for (o, option) in options(question).enumerated() {
                    let id = "qo_\(n)_\(o + 1)"
                    let chosen = question.answer.map { QuestionLoop.fold($0) == QuestionLoop.fold(option) } ?? (o == 0)
                    add(id, "Button(\(s(o == 0 ? option + " (recommended)" : option)), "
                        + "Action([@ToAssistant(\(s(LoopClick.answerWords(question: question.id, value: option))))]), "
                        + "\(s(chosen ? "primary" : "secondary")), \(s("normal")), \(s("small")))")
                    buttons.append(id)
                }
                add("qb_\(n)", "Buttons(\(OpenUILang.list(buttons)), \(s("row")))")
                choices = "qb_\(n)"
            }
            add("qi_\(n)", "Input(\(s(ownField)), \(s("An answer not in the list")))")
            add("qc_\(n)", "FormControl(\(s("Your own answer")), qi_\(n))")
            add("qu_\(n)", "Button(\(s("Use my answer")), "
                + "Action([@ToAssistant(\(s(LoopClick.answerWords(question: question.id, value: "{" + ownField + "}"))))]), "
                + "\(s("secondary")), \(s("normal")), \(s("small")))")
            add("qub_\(n)", "Buttons([qu_\(n)])")
            add("qf_\(n)", "Form(\(s(formPrefix + question.id)), qub_\(n), [qc_\(n)])")
            add(field, "Part(\(s("q-" + question.id)), [\((head + [choices, "qf_\(n)"]).joined(separator: ", "))]"
                + (question.id == current ? ", true)" : ")"))
            following.append(field)
        }
        if pack.isAsking {
            add("q_go_b", "Button(\(s("Go with these")), Action([@ToAssistant(\(s(LoopClick.goWords)))]), \(s("primary")))")
            add("q_go", "Buttons([q_go_b])")
            add("p_q_go", "Part(\(s("questions-go")), [q_go])")
            following.append("p_q_go")
        }
        return (children, following)
    }

    /// Each decision marked "You" or "My call", then open questions with the recommendation.
    /// Returns the rows' ids.
    public static func workingBrief<P: LoopPack>(_ pack: P, add: (String, String) -> Void) -> [String] {
        func s(_ text: String) -> String { OpenUILang.string(text) }
        var rows: [String] = []
        for (index, decision) in pack.decisions.enumerated() {
            let id = "wb_d\(index + 1)"
            let tag = decision.source == "design" ? "Design" : decision.isMine ? "My call" : "You"
            let why = decision.isMine && !decision.why.isEmpty ? " " + decision.why : ""
            add(id, "TaggedItem(\(s(tag)), \(s(decision.what + why)), \(s(decision.isMine ? "neutral" : "good")))")
            rows.append(id)
        }
        for (index, question) in pack.openQuestions.enumerated() where question.id != QuestionLoop.projectFolderID {
            let id = "wb_o\(index + 1)"
            let pick = question.later.map { " You later said: " + $0.words } ?? " My pick: " + question.recommended
            add(id, "TaggedItem(\(s("Open")), \(s(question.ask + pick)), \(s("warning")))")
            rows.append(id)
        }
        guard !rows.isEmpty else { return [] }
        add("wb_list", "ListBlock(\(OpenUILang.list(rows)))")
        return ["wb_list"]
    }

    public static func showsWorkingBrief<P: LoopPack>(_ pack: P) -> Bool {
        pack.planReady && (!pack.decisions.isEmpty || pack.openQuestions.contains { $0.id != QuestionLoop.projectFolderID })
    }

    /// The card's open ask, when one waits on it.
    public static func sendAsk(board: UUID, island: String?) -> OpenAsk? {
        guard let island else { return nil }
        return TurnRecords.openAsks(board: board).last { $0.place == island }
    }

    /// The card's last part. With the card's open ask, Send answers it; else it sends `LoopClick.send` as a turn.
    /// Returns the part's id.
    public static func sendButton(ask: OpenAsk?, add: (String, String) -> Void) -> String {
        func s(_ text: String) -> String { OpenUILang.string(text) }
        let words = ask.flatMap { ask in
            ask.actions.first(where: \.primary).map { AskPress(askID: ask.id, actionID: $0.id).wire }
        } ?? LoopClick.sendWords
        add("send_b", "Button(\(s("Send the brief")), Action([@ToAssistant(\(s(words)))]), \(s("primary")))")
        add("send_note", "TextContent(\(s("Open questions take my picks.")), \(s("small")))")
        add("send_bs", "Buttons([send_b])")
        add("p_send", "Part(\(s("send")), [send_bs, send_note])")
        return "p_send"
    }

    /// While any question is open, the plan is being written, or the person fills the card.
    public static func showsQuestions<P: LoopPack>(_ pack: P) -> Bool {
        !pack.planReady || !pack.openQuestions.isEmpty || (pack.selfFill && pack.isAsking)
    }
}
