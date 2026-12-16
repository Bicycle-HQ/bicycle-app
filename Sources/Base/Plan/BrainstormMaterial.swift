import Foundation

// Everything the person did on this brainstorm, in labelled parts, for the fill and refill calls.
// The cap cuts `cutOrder` first; the person's answers and words are never cut.

public enum BrainstormMaterial {

    public struct Part: Sendable, Equatable {
        public var name: String
        public var text: String
        public var kept: Bool

        public init(name: String, text: String, kept: Bool = false) {
            self.name = name
            self.text = text
            self.kept = kept
        }
    }

    public struct Turn: Sendable, Equatable {
        public var at: Date
        public var text: String

        public init(at: Date, text: String) {
            self.at = at
            self.text = text
        }
    }

    public struct Inputs: Sendable {
        public var folder: String?
        /// Oldest first.
        public var turns: [Turn]
        /// As it is now, the person's edits included.
        public var doc: String?
        public var git: String?
        public var kbNotes: String?
        /// File paths of pasted images.
        public var images: [String]
        /// False: a pasted image is named, not shown.
        public var readsImages: Bool

        public init(folder: String? = nil, turns: [Turn] = [], images: [String] = [], doc: String? = nil,
                    git: String? = nil, kbNotes: String? = nil, readsImages: Bool = false) {
            self.folder = folder
            self.turns = turns
            self.images = images
            self.doc = doc
            self.git = git
            self.kbNotes = kbNotes
            self.readsImages = readsImages
        }
    }

    public struct Built: Sendable, Equatable {
        public var message: String
        /// Characters as sent, in order.
        public var sizes: [(name: String, chars: Int)]
        /// Characters cut per part.
        public var cut: [(name: String, chars: Int)]

        public static func == (lhs: Built, rhs: Built) -> Bool {
            lhs.message == rhs.message && lhs.sizes.map(\.name) == rhs.sizes.map(\.name)
                && lhs.sizes.map(\.chars) == rhs.sizes.map(\.chars)
        }

        /// `request:120,questions:900,…`.
        public var sizesLine: String {
            sizes.map { "\($0.name):\($0.chars)" }.joined(separator: ",")
        }

        public var cutLine: String {
            cut.isEmpty ? "none" : cut.map { "\($0.name):\($0.chars)" }.joined(separator: ",")
        }
    }

    /// First cut first.
    public static let cutOrder = ["kb", "git", "found", "doc", "plan", "approaches"]

    public static func build(_ session: BrainstormSession, inputs: Inputs, refill: Bool, cap: Int) -> Built {
        let parts = self.parts(session, inputs: inputs, refill: refill)
        return fit(parts, cap: cap)
    }

    /// Kept parts first.
    public static func parts(_ session: BrainstormSession, inputs: Inputs, refill: Bool) -> [Part] {
        var parts: [Part] = [Part(name: "request", text: requestPart(session, folder: inputs.folder), kept: true)]
        if refill {
            parts.append(Part(name: "questions", text: questionsPart(session), kept: true))
        }
        // The Questions part carries the answers; the words the form took are not repeated.
        let words = wordsPart(inputs.turns.filter { !session.formTook(spokenWords($0.text)) }, openedAt: session.openedAt)
        if !words.isEmpty { parts.append(Part(name: "words", text: words, kept: true)) }
        let images = imagesPart(inputs.images, readsImages: inputs.readsImages)
        if !images.isEmpty { parts.append(Part(name: "images", text: images, kept: true)) }
        if refill {
            let approaches = approachesPart(session)
            if !approaches.isEmpty { parts.append(Part(name: "approaches", text: approaches)) }
            let plan = planPart(session)
            if !plan.isEmpty { parts.append(Part(name: "plan", text: plan)) }
            if let doc = inputs.doc?.trimmingCharacters(in: .whitespacesAndNewlines), !doc.isEmpty {
                parts.append(Part(name: "doc", text: docPart(doc, session: session)))
            }
        }
        let found = foundPart(session)
        if !found.isEmpty { parts.append(Part(name: "found", text: found)) }
        if let git = inputs.git?.trimmingCharacters(in: .whitespacesAndNewlines), !git.isEmpty {
            parts.append(Part(name: "git", text: git))
        }
        if let notes = inputs.kbNotes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            parts.append(Part(name: "kb", text: notes))
        }
        return parts
    }

    /// Cuts `cutOrder` parts from their end until it fits; kept parts are never cut, so it can exceed `cap`.
    public static func fit(_ parts: [Part], cap: Int) -> Built {
        let separator = "\n\n"
        var texts = parts.map(\.text)
        func total() -> Int {
            texts.reduce(0) { $0 + $1.count } + separator.count * max(0, texts.filter { !$0.isEmpty }.count - 1)
        }
        var cut: [(name: String, chars: Int)] = []
        for name in cutOrder where total() > cap {
            guard let index = parts.firstIndex(where: { $0.name == name && !$0.kept }) else { continue }
            let over = total() - cap
            let before = texts[index].count
            texts[index] = over >= before ? "" : String(texts[index].prefix(before - over))
            cut.append((name, before - texts[index].count))
        }
        let sent = zip(parts, texts).filter { !$0.1.isEmpty }
        return Built(message: sent.map(\.1).joined(separator: separator),
                     sizes: zip(parts, texts).map { ($0.0.name, $0.1.count) }, cut: cut)
    }

    // MARK: The parts

    static func requestPart(_ session: BrainstormSession, folder: String?) -> String {
        var lines = ["## The request", "Request, in the person's words: " + session.request]
        if let folder { lines.append("Project folder: " + folder) }
        if !session.saidBack.isEmpty { lines.append("Said back: " + session.saidBack) }
        if !session.whyAsked.isEmpty { lines.append("Why question: " + session.whyAsked) }
        if !session.whySaid.isEmpty { lines.append("Why, in the person's words: " + session.whySaid) }
        if session.phase == .playback || session.phase == .approaches {
            lines.append("The frontier is settled. Fill approaches now.")
        }
        return lines.joined(separator: "\n")
    }

    static func questionsPart(_ session: BrainstormSession) -> String {
        var lines = ["## Questions",
                     "Each question with its answer and how it was settled. Never ask a settled or parked question"
                     + " again, and never ask a detail that a settled answer already decides."]
        let items = session.questions.filter { $0.isPersons || $0.answer != nil }
        if items.isEmpty { lines.append("(none yet)") }
        for question in items {
            var block = ["- [\(question.id)] \(question.ask)"]
            if !question.why.isEmpty { block.append("  Why it is asked: " + question.why) }
            if !question.recommended.isEmpty { block.append("  Recommended: " + question.recommended) }
            let options = question.cardOptions.map { option in
                option.title + (option.detail.isEmpty ? "" : " (\(option.detail))")
            }
            if options.count > 1 { block.append("  Options: " + options.joined(separator: "; ")) }
            if let answer = question.answer {
                block.append("  Answer: " + answer)
                block.append("  How: " + question.howSettled + ". Settled: never ask again.")
            } else if question.parked {
                block.append("  How: " + question.howSettled + ". Never ask again.")
            } else {
                block.append("  Open." + (question.changesBuild ? "" : " It does not change the build."))
            }
            if !question.dependsOn.isEmpty { block.append("  Depends on: " + question.dependsOn.joined(separator: ", ")) }
            lines.append(block.joined(separator: "\n"))
        }
        let notes = session.stated.filter { $0.by == "person" }.map(\.what)
        if !notes.isEmpty {
            lines.append("Added by the person in their own words:\n" + notes.map { "- " + $0 }.joined(separator: "\n"))
        }
        return lines.joined(separator: "\n")
    }

    static func approachesPart(_ session: BrainstormSession) -> String {
        guard !session.approaches.isEmpty else { return "" }
        var lines = ["## Approaches"]
        for approach in session.approaches {
            var line = "- [\(approach.id)] \(approach.title) (\(approach.kind)): \(approach.summary)"
            if !approach.givesUp.isEmpty { line += " Gives up: \(approach.givesUp)" }
            if !approach.effort.isEmpty { line += " Effort: \(approach.effort)." }
            if approach.id == session.recommendedApproach {
                line += " Recommended" + (session.recommendedWhy.isEmpty ? "." : ": \(session.recommendedWhy)")
            }
            if approach.id == session.pickedApproach { line += " Picked by the person." }
            lines.append(line)
        }
        if let picked = session.picked {
            let how = session.question(BrainstormSession.approachQuestionID)?.howSettled ?? "picked"
            lines.append("The person picked \(picked.title) (\(how)). Its summary decides the details it names.")
        } else {
            lines.append("No approach is picked yet.")
        }
        return lines.joined(separator: "\n")
    }

    static func planPart(_ session: BrainstormSession) -> String {
        var lines: [String] = []
        func list(_ title: String, _ items: [String]) {
            guard !items.isEmpty else { return }
            lines.append(title + ":\n" + items.map { "- " + $0 }.joined(separator: "\n"))
        }
        if !session.hypothesis.isEmpty {
            lines.append("Hypothesis: \(session.hypothesis) (confidence \(String(format: "%.2f", session.hypothesisConfidence)))")
        }
        list("Decisions, Bicycle's calls", session.stated.filter { $0.by != "person" }.map {
            $0.what + ($0.why.isEmpty ? "" : " Why: " + $0.why)
        })
        list("Left to the builder (decided, never ask)", session.leftToBuilder.map {
            $0.detail + " Choice: " + $0.choice + ($0.decidedBy.isEmpty ? "" : " Decided by: " + $0.decidedBy)
        })
        list("Not doing", session.nonGoals)
        list("Assumptions to check", session.assumptions)
        list("Premises", session.premises.map { $0.premise + ($0.check.isEmpty ? "" : " Check: " + $0.check) })
        if !session.actualHuman.isEmpty { lines.append("Who has the problem: " + session.actualHuman) }
        list("Open forks", session.openForks.map { "\($0.fork) (needs \($0.needs))" })
        if !session.killTest.isEmpty {
            lines.append("Kill test: " + session.killTest + (session.killBy.isEmpty ? "" : " By: " + session.killBy))
        }
        list("Not verified", session.notVerified)
        return lines.isEmpty ? "" : (["## The plan so far"] + lines).joined(separator: "\n")
    }

    static func docPart(_ doc: String, session: BrainstormSession) -> String {
        var lines = ["## The design doc now"]
        if !session.personSections.isEmpty {
            lines.append("The person edited these sections; their text stands: "
                         + session.personSections.keys.sorted().joined(separator: ", ") + ".")
        }
        lines.append(doc)
        return lines.joined(separator: "\n")
    }

    static func foundPart(_ session: BrainstormSession) -> String {
        guard !session.found.isEmpty else { return "" }
        return (["## Found"] + session.found.map { fact in
            "- " + fact.fact + " (source: \(fact.source.isEmpty ? "other" : fact.source)"
                + (fact.ref.isEmpty ? "" : ", \(fact.ref)") + ")"
        }).joined(separator: "\n")
    }

    /// From the opening on, word for word. A turn just before the opening is marked so. Island text a
    /// click carried is left out: the card's state is in the questions.
    static func wordsPart(_ turns: [Turn], openedAt: Date) -> String {
        let lines = turns.compactMap { turn -> String? in
            let words = spokenWords(turn.text)
            guard !words.isEmpty else { return nil }
            return "- " + (turn.at < openedAt ? "(before the brainstorm opened) " : "") + words
        }
        guard !lines.isEmpty else { return "" }
        return (["## The person's words on this board, in order, word for word"] + lines).joined(separator: "\n")
    }

    /// Without the island or block context a click folded in.
    static func spokenWords(_ text: String) -> String {
        let words = text.range(of: "\n\n(").map { String(text[..<$0.lowerBound]) } ?? text
        return words.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func imagesPart(_ paths: [String], readsImages: Bool) -> String {
        guard !paths.isEmpty else { return "" }
        var lines = ["## Pasted images"] + paths.map { "- " + $0 }
        if !readsImages {
            lines.append("This call reads text only. Nobody examined these images for this plan, and Bicycle has no"
                         + " description of them. Do not guess what they show.")
        }
        return lines.joined(separator: "\n")
    }
}
