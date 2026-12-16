import Foundation

// What the voice is told on a loop turn, for every loop pack. A loop turn's reply follows only
// these lines (`TurnPlan.loopSpeaks`).

public enum LoopVoice {

    public static func ask(_ question: LoopQuestion) -> String {
        if let later = question.later {
            return "Bicycle noted that " + laterChange(question, later)
                + " Ask in one sentence: use the later words, or keep the card answer?"
        }
        return "Ask the person this question in one sentence, in your own words, with your recommended answer in the same"
            + " breath, so that \"yes\" is enough. Do not read out the options: they are on the card."
            + " \(question.ask) Recommended: \(question.recommended)"
            + (question.why.isEmpty ? "" : " (Why: \(question.why))")
    }

    /// Said once per loop, before the first question.
    public static func opening(questions: Int, briefBeside: Bool) -> String {
        "Before the first question, tell the person in two short sentences, in your own words, how they can go on:"
            + " you have \(questions) question\(questions == 1 ? "" : "s"), and they are on the card, so the person can"
            + " scroll through and answer them there; "
            + (briefBeside
               ? "the brief is on the right, and they can edit it, or send it as it is if it looks right; "
               : "the working brief is on the card below the questions, and they can send it as it is if it looks right; ")
            + "or you can go through the questions together by voice. Then go on."
    }

    /// An agent-run card holds its brief itself; with `briefBeside`, a brief doc sits beside the card
    /// (`AgentRunDoc`). The brainstorm keeps `opening` for its design doc.
    public static func agentRunOpening(questions: Int, briefBeside: Bool) -> String {
        let count = "\(questions) question\(questions == 1 ? "" : "s")"
        if briefBeside {
            return "Before the first question, tell the person in one short sentence, in your own words: the card has"
                + " \(count), and the brief is in a document beside the card, where they can edit it; they can answer"
                + " on the card and press Send the brief, or answer by voice with you. Then go on."
        }
        return "Before the first question, tell the person in one short sentence, in your own words: the card has"
            + " \(count) and the working brief, both on this one card; they can"
            + " answer on the card and press Send the brief, or answer by voice with you. There is no separate document."
            + " Then go on."
    }

    public static let selfFillWait = "The person fills in the questions on the card: ask no question. They press Go"
        + " with these when they are done."

    /// `lead` says how, e.g. "The person answered \"…\" on the card".
    public static func selfFillStart(_ lead: String) -> String {
        lead + ", so they fill in the questions on the card themselves now. Say one short line, such as \"Okay, it's"
            + " on the card.\" Ask no question. Nothing moves on before they press Go with these."
    }

    /// `otherwise` is the pack's next phase.
    public static func next<P: LoopPack>(_ pack: P, otherwise: String) -> String {
        if pack.waiting { return waitLine }
        if pack.selfFill, pack.isAsking { return selfFillWait }
        if let next = pack.nextQuestion { return "Then " + ask(next) }
        return otherwise
    }

    /// `then` is usually `next(_:otherwise:)`, in the same reply.
    public static func answered(_ question: LoopQuestion, taken: String, recommended: Bool, then: String) -> String {
        "The person answered \"\(question.ask)\" with: \(taken)"
            + (recommended ? " (your recommendation)." : " (their own answer).")
            + " Confirm the last answer in a few words, then go straight on in the same reply. " + then
    }

    public static let waitLine = "The person asked to stop or wait for now. Ask no question and say nothing about what"
        + " comes next; the loop waits until they speak or click again."

    public static func waiting(_ question: LoopQuestion?, taken: String?) -> String {
        let said = question.flatMap { question in
            taken.map { "The person answered \"\(question.ask)\" with: \($0). " }
        } ?? ""
        return said + "They asked to stop or wait for now. Confirm what they said in one short line, in your own words."
            + " Ask no question, and do not say what comes next: the loop waits until they speak or click again."
    }

    /// The change, its size and the brief are on the card, so the voice only asks whether to send.
    public static let askToSend = "Ask in one short question whether to send the brief to a background agent now."
        + " The change and the brief are on the card: do not read them out. Nothing is sent yet."

    /// The person did not ask to send, so nothing is sent; the offer is held, so a yes sends.
    public static let sendHeld = "The person did not ask to send. Answer what they said from what this turn did, in a"
        + " few words, such as \"Almost. Three questions are still open.\" Then ask in one short question whether to"
        + " send it anyway; anything still open takes your recommendation. Do not read the card out."

    /// A card press closed the last open question: say so and offer the send (`OfferKind.sendLoopBrief`).
    /// `typed`: typed in the field's box, else picked.
    public static func closedOnCard(_ question: LoopQuestion, taken: String, typed: Bool) -> String {
        "The person \(typed ? "typed" : "picked") the answer to the last open question on the card, \"\(question.ask)\":"
            + " \(taken). Do not repeat the answer. Every question is answered now: say so in a few words, then "
            + askToSend
    }

    // When questions stop early, confirm the answer, then offer the send.
    public static let enoughToSend = "That is enough to start the work: ask no more questions. "
        + "Ask in one short question whether to send the work to a background agent now; any question still open"
        + " on the card takes your recommendation. Do not read the card out. Nothing is sent yet."

    /// The last answer refills the brief, which can add a question; nothing is offered until it lands.
    public static func lastAnsweredRefilling(_ question: LoopQuestion, taken: String, spoken: Bool) -> String {
        "The person \(spoken ? "answered" : "picked the answer to") the last open question, \"\(question.ask)\": \(taken)."
            + " Do not repeat the answer. In a few words, say you are adding it to the brief. Ask no question and"
            + " offer nothing: nothing is sent."
    }

    public static let questionsDoneWait = "The questions are done and nothing more is asked. In one short line, say"
        + " the person can change any answer on the card, ask what you have so far, or say to send the work to a"
        + " background agent. Ask no question."

    /// Nothing is sent and the card stays.
    public static let sendDeclined = "The person does not want the brief sent yet. Say in one short line, in your own"
        + " words, that nothing is sent and the card stays as it is, so they can change it or send it from there."
        + " Ask nothing."

    // After a no to send, ask the next question under the cap, else wait.
    public static func sendDeclined(then next: LoopQuestion?) -> String {
        guard let next else { return sendDeclined }
        return "The person does not want the brief sent yet. Say in a few words that nothing is sent, then " + ask(next)
    }

    // A press that stops the questions early speaks and offers the send.
    public static func enoughOnCard(_ question: LoopQuestion, taken: String, typed: Bool) -> String {
        "The person \(typed ? "typed" : "picked") the answer to \"\(question.ask)\" on the card: \(taken). Do not repeat"
            + " the answer. " + enoughToSend
    }

    /// What was sent, to whom and with which picks comes only from the turn's outcomes.
    public static let sent = "The person asked to send the work. Say in one sentence, in your own words, what this turn"
        + " did: where the work went and the picks you made for anything left open. Ask nothing."

    /// The one question the work cannot start without; the brief goes once it is answered.
    /// For the project folder the chooser is open, and picking a folder sends the brief.
    public static func asksFirst(_ question: LoopQuestion) -> String {
        if question.id == QuestionLoop.projectFolderID {
            return "The person asked to send the brief, but this board has no project folder yet. The folder chooser is"
                + " open now. Say in one short line that you need the project folder first, and that the brief goes once"
                + " they pick it. Ask nothing else."
        }
        if let later = question.later {
            return "The person asked to send the brief, but " + laterChange(question, later)
                + " Ask exactly this: use the later words, or keep the card answer? Say the brief goes once they"
                + " choose. Ask nothing else."
        }
        return "The person asked to send the brief, but the work cannot start until they answer one question: \""
            + question.ask + "\" Your recommendation: \"" + question.recommended + "\". Ask exactly this one question"
            + " with your recommendation, and say the brief goes once they answer. Ask nothing else."
    }

    /// Later words changed a card answer: the card shows both and asks which one stands.
    public static func later(_ question: LoopQuestion, words: String) -> String {
        "Bicycle noted that " + laterChange(question, LoopLater(words: words, cardAnswer: question.answer ?? ""))
            + " The card now shows both."
            + " Say so in one short line and ask: use the later words, or keep the card answer? Nothing is sent yet."
    }

    static func laterChange(_ question: LoopQuestion, _ later: LoopLater) -> String {
        "the person's later words change the card's answer to \"" + question.ask + "\": the card says \""
            + later.cardAnswer + "\", and they later said \"" + later.words + "\"."
    }

    public static let sendWhenReady = "The person asked to send the brief, but the plan is still being written. Say in"
        + " one short line that it goes as soon as the plan is ready, with your picks for anything open. Ask nothing."

    /// Jev read a send under its cut: nothing is sent.
    public static func sendUnsure(_ current: LoopQuestion?) -> String {
        "Nothing is sent. If the person meant to send the brief now, say in one short line that saying \"send it\" or"
            + " pressing Send the brief sends it with your picks." + (current.map { " Then " + ask($0) } ?? "")
    }

    /// Builder-check questions join the end of the card; nothing moves back.
    public static func builderFound(_ count: Int) -> String {
        "A builder check read the brief and found \(count) question(s) only the person can answer. They are at the end"
            + " of the questions on the card. Nothing is sent yet. Say so in a few words, and that they can answer them"
            + " or say to send it with your picks. Ask nothing else."
    }

    public static func parked(_ question: LoopQuestion, then: String) -> String {
        "The person cannot answer \"\(question.ask)\" now. Say in a few words that it is parked on the card for later,"
            + " and do not ask it again. " + then
    }

    /// Answer briefly, say it is parked, then ask `current` again.
    public static func parkedIdea(_ idea: String, current: LoopQuestion?) -> String {
        "The person raised a side point instead of answering: \"\(idea)\". Answer it briefly, in one sentence."
            + " Then say in a few words that you parked it on the card, such as \"I've parked that.\""
            + (current.map { " Then " + ask($0) } ?? "")
    }

    // Where a show move's drawing goes.
    public enum ShowPlace: String, Sendable {
        /// A flow, steps or a structure.
        case whiteboard
        /// How a screen looks: a mockup on the card.
        case card
    }

    /// A show request or "where is X on the card": the voice explains over it, then asks `current` again.
    public static func found(_ current: LoopQuestion?) -> String {
        "The person asked where something is. Say in one short line that the questions are on the card in front of"
            + " them, with the one being asked lit, and the brief beside it."
            + (current.map { " Then " + ask($0) } ?? "")
    }

    /// A screen's look takes the mockup path (`Decide.MockupRender`), not this line.
    public static func shownOnWhiteboard(_ words: String, current: LoopQuestion?) -> String {
        let then = current.map { " Then " + ask($0) } ?? ""
        return "The person asked to see: \"\(words)\". A flow of it is being drawn on the whiteboard now, from the"
            + " decisions so far. Explain over it in two or three short sentences, in plain words: what the person"
            + " sees, in order. Name at most three steps aloud; the rest are in the drawing. Do not park anything."
            + (current == nil ? " Then ask whether it matches what they had in mind." : then)
    }

    /// "Do you understand?": one line, then `current` again. Nothing is parked.
    public static func checkIn(_ current: LoopQuestion?) -> String {
        "The person checked that you follow them. Confirm in one short line, in your own words, what you understood"
            + " they want. Do not park anything."
            + (current.map { " Then " + ask($0) } ?? "")
    }

    // No move option cleared its floor: one short question; nothing recorded.
    public static func unsure(_ current: LoopQuestion?) -> String {
        "You are not sure what the person wants in this turn. Ask them one short question to find out, such as whether"
            + " they are answering" + (current.map { " \"\($0.ask)\"" } ?? " the question")
            + " or want something else. Do not record, draw, park or send anything."
    }

    public static let aboutAQuestion = "If the person asks about a question or an option, answer briefly, then ask the"
        + " question asked last again in one sentence."

    public static let closed = "That question is no longer open on the card. Say so in one short line."
    public static let emptyBox = "The answer box on the card was empty. Say in one short line that they can type an"
        + " answer there or press one of the options."

    /// `pressed`: the card's button, else a spoken go.
    public static func go<P: LoopPack>(_ pack: P, pressed: Bool) -> String {
        var after = pack
        after.takeDrafts()
        let typed = pack.openQuestions.count - after.openQuestions.count
        let taken = after.openQuestions.count
        let who = pressed ? "The person pressed Go with these" : "The person said go"
        return (taken > 0 ? who + " with \(taken) question(s) still open: each takes your recommendation. "
                    : pressed ? who + ". " : "")
            + (typed > 0 ? "\(typed) question(s) take the answer the person typed on the card. " : "")
    }

    public static func context<P: LoopPack>(_ pack: P) -> [String] {
        var lines: [String] = []
        let decided = pack.decisions
        if !decided.isEmpty {
            lines.append("Decisions so far:\n" + decided.map {
                "- \($0.what)" + ($0.isMine ? " (your call, the person can correct it)" : "")
            }.joined(separator: "\n"))
        }
        let open = pack.openQuestions
        if pack.selfFill {
            if !open.isEmpty { lines.append("Open on the card: " + open.map(\.ask).joined(separator: " ")) }
            let typed = open.compactMap { question in pack.drafts[question.id].map { "- \(question.ask) \($0)" } }
            if !typed.isEmpty {
                lines.append("Typed on the card, not sent yet (Go takes these as the answers):\n"
                             + typed.joined(separator: "\n"))
            }
            lines.append("The person fills the questions in on the card themselves. Do not ask them. Answer what the"
                         + " person asks about one, briefly. They press Go with these to go on.")
        } else {
            if let asked = pack.askedID.flatMap({ pack.question($0) }), asked.isOpen {
                lines.append("Question asked last: \(asked.ask) Recommended: \(asked.recommended)")
            }
            let rest = open.filter { $0.id != pack.askedID }
            if !rest.isEmpty {
                lines.append("Questions still to ask, one at a time:\n"
                             + rest.map { "- \($0.ask) Recommended: \($0.recommended)" }.joined(separator: "\n"))
            }
            if pack.planReady, !open.isEmpty {
                lines.append("The questions are a form on the card, with each option as a button. " + aboutAQuestion)
            }
        }
        if !pack.parked.isEmpty {
            lines.append("Parked for later (do not ask again): " + pack.parked.map(\.ask).joined(separator: " "))
        }
        if pack.waiting { lines.append(waitLine) }
        lines.append("The card has a Send the brief button: open questions take your picks and the brief goes.")
        return lines
    }

    /// Replaces the generic reply-plan lines on a loop turn.
    public static let ownsTurnLine = "- This turn is a step of the question loop on the card. Say only what the loop"
        + " task below asks, in its order and at its length. Do not say where anything is on the board, and ask no"
        + " question the loop task does not ask."
}
