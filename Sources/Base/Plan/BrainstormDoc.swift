import Foundation

// The design doc, written by Bicycle from the session, not by a model. A section the person edited is never written over.

public enum BrainstormDoc {

    /// A section with nothing to say is left out, except the intent.
    public static func sections(_ session: BrainstormSession) -> [(heading: String, body: String)] {
        session.docSections.compactMap { heading in
            let body = self.body(heading, session).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty, heading != session.docSections.first { return nil }
            return (heading, body)
        }
    }

    static func list(_ items: [String]) -> String {
        items.map { "- " + $0 }.joined(separator: "\n")
    }

    static func body(_ heading: String, _ session: BrainstormSession) -> String {
        switch heading {
        case "Intent":
            var lines = ["\"\(session.request)\" (your words)"]
            if !session.whySaid.isEmpty { lines.append("Why: \"\(session.whySaid)\" (your words)") }
            if !session.saidBack.isEmpty { lines.append("Said back: " + session.saidBack) }
            if !session.actualHuman.isEmpty { lines.append("Who has the problem: " + session.actualHuman) }
            return lines.joined(separator: "\n\n")
        case "What we found":
            // Only found facts; left out with none. The premises are assumptions to check.
            return list(session.found.map { fact in
                fact.fact + (fact.ref.isEmpty ? "" : " (\(fact.ref))")
            })
        case "Decisions":
            return list(session.decisions.map { decision in
                let mark = switch decision.by {
                case "recommended": "(your yes to my recommendation)"
                case "stated": "(my call, correct me)"
                case "picked": "(my pick, correct me)"
                default: "(you)"
                }
                return decision.what + " " + mark
            })
        case "Approaches":
            let ordered = session.approaches.sorted { first, _ in first.id == session.pickedApproach }
            return list(ordered.map { approach in
                var line = "\(approach.title) (\(approach.kind)): \(approach.summary)"
                if !approach.givesUp.isEmpty { line += " Gives up: \(approach.givesUp)" }
                if !approach.effort.isEmpty { line += " Effort: \(approach.effort)." }
                if approach.id == session.pickedApproach { line += " Picked." }
                else if approach.id == session.recommendedApproach, session.pickedApproach == nil { line += " Recommended." }
                return line
            })
        case "Shape":
            // Tables and words only (a schema is a table, a flow one line per arrow); the card draws the picture.
            guard let figure = session.shownDesignFigure else { return "" }
            let kind = switch figure.kind {
            case "user_flow": "The user flow, step by step:"
            case "data_flow": "How the data moves:"
            case "states": "The states, and what moves between them:"
            case "schema": "The data, as a table:"
            default: "How the parts connect:"
            }
            return kind + "\n\n" + figure.markdown
        case "Not doing":
            return list(session.nonGoals)
        case "Assumptions to check":
            return list(session.premises.map { "Premise: " + $0.premise + ($0.check.isEmpty ? "" : " Check: " + $0.check) }
                        + session.assumptions + session.notVerified.map { "Not verified: " + $0 })
        case "Kill or continue":
            guard !session.killTest.isEmpty else { return "" }
            return session.killTest + (session.killBy.isEmpty ? "" : " By: \(session.killBy).")
        case "Left to the builder":
            return list(leftToBuilder(session))
        case "Open forks":
            return list(session.openForks.map { "\($0.fork) (needs \($0.needs))" })
        case "Open questions":
            return list(session.openQuestions.map { $0.ask + " Recommended: " + $0.recommended }
                        + session.parked.map { $0.ask + " (parked)" })
        default:
            return ""
        }
    }

    /// Details the answers decide, then open questions that do not change the build.
    public static func leftToBuilder(_ session: BrainstormSession) -> [String] {
        session.leftToBuilder.map { $0.detail + " Suggested: " + $0.choice }
            + session.questions.filter { $0.isPersons && !$0.changesBuild && $0.isOpen }
                .map { $0.ask + " Suggested: " + $0.recommended }
    }

    public static func markdown(_ sections: [(heading: String, body: String)]) -> String {
        sections.map { section in
            "## \(section.heading)" + (section.body.isEmpty ? "" : "\n\n" + section.body)
        }.joined(separator: "\n\n")
    }

    /// Without the `## heading` section; everything else stays as written.
    public static func removing(_ heading: String, from markdown: String) -> String {
        var inside = false
        return markdown.components(separatedBy: "\n").filter { line in
            if line.hasPrefix("## ") { inside = line.dropFirst(3).trimmingCharacters(in: .whitespaces) == heading }
            return !inside
        }.joined(separator: "\n")
    }

    /// By `## ` heading, in order. Text before the first heading is left out.
    public static func parse(_ markdown: String) -> [(heading: String, body: String)] {
        var result: [(heading: String, body: String)] = []
        var heading: String?
        var body: [String] = []
        func flush() {
            if let heading {
                result.append((heading, body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)))
            }
        }
        for line in markdown.components(separatedBy: "\n") {
            if line.hasPrefix("## ") {
                flush()
                heading = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                body = []
            } else {
                body.append(line)
            }
        }
        flush()
        return result
    }

    /// Returns the Markdown, what Bicycle wrote, and the person's sections.
    public static func merged(_ session: BrainstormSession, current: String?)
        -> (markdown: String, written: [String: String], person: [String: String]) {
        merge(fresh: sections(session), current: current, written: session.docWritten, person: session.personSections)
    }

    /// The merge rule for every doc Bicycle writes and the person can edit: a section the person changed keeps their text;
    /// one they added stays after the others.
    public static func merge(fresh: [(heading: String, body: String)], current: String?,
                             written lastWritten: [String: String], person kept: [String: String])
        -> (markdown: String, written: [String: String], person: [String: String]) {
        let now = current.map(parse) ?? []
        let nowBodies = Dictionary(now.map { ($0.heading, $0.body) }, uniquingKeysWith: { first, _ in first })
        var person = kept
        var written: [String: String] = [:]
        var out: [(heading: String, body: String)] = []
        for section in fresh {
            written[section.heading] = section.body
            if let body = nowBodies[section.heading], let last = lastWritten[section.heading], body != last {
                person[section.heading] = body
            } else if let body = nowBodies[section.heading], lastWritten[section.heading] == nil,
                      !body.isEmpty, body != section.body {
                person[section.heading] = body
            }
            if let kept = person[section.heading] { out.append((section.heading, kept)) }
            else { out.append(section) }
        }
        let known = Set(fresh.map(\.heading))
        for section in now where !known.contains(section.heading) {
            // A section Bicycle now leaves out goes, unless the person changed it.
            if person[section.heading] == nil, let last = lastWritten[section.heading], last == section.body {
                continue
            }
            person[section.heading] = section.body
            out.append(section)
        }
        return (markdown(out), written, person)
    }

    /// Lower case words joined by `-`, at most six.
    public static func slug(_ topic: String) -> String {
        let words = BrainstormSession.fold(topic).split(separator: " ").prefix(6)
        let slug = words.joined(separator: "-")
        return slug.isEmpty ? "design" : slug
    }

    public static func relativePath(topic: String, date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return "docs/designs/\(formatter.string(from: date))-\(slug(topic)).md"
    }

    public static func fileText(title: String, markdown: String, approvedAt: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        return "# \(title)\n\nApproved: \(formatter.string(from: approvedAt))\n\n" + markdown + "\n"
    }
}

public struct BrainstormHandoff: Sendable, Equatable, Codable {
    public var request: String
    public var goal: String
    public var designPath: String?
    /// Cut to `markdownLimit` characters.
    public var markdown: String
    public var decisions: [BrainstormSession.Decision]
    /// Folded, so the agent run does not ask them again.
    public var settledAsks: [String]
    public var nonGoals: [String]
    public var assumptions: [String]
    public var leftToBuilder: [String]
    public var openQuestions: [String]
    public var openForks: [String]
    /// `false` for a one-shot midway.
    public var fromApproved: Bool

    public static let markdownLimit = 8_000

    public init(request: String, goal: String, designPath: String?, markdown: String,
                decisions: [BrainstormSession.Decision], settledAsks: [String], nonGoals: [String],
                assumptions: [String], leftToBuilder: [String], openQuestions: [String], openForks: [String],
                fromApproved: Bool) {
        self.request = request
        self.goal = goal
        self.designPath = designPath
        self.markdown = String(markdown.prefix(Self.markdownLimit))
        self.decisions = decisions
        self.settledAsks = settledAsks
        self.nonGoals = nonGoals
        self.assumptions = assumptions
        self.leftToBuilder = leftToBuilder
        self.openQuestions = openQuestions
        self.openForks = openForks
        self.fromApproved = fromApproved
    }

    /// The open forks reach the agent run once, under the brief's Open section; every other copy leaves them out.
    public static func withoutForks(_ markdown: String) -> String {
        BrainstormDoc.removing("Open forks", from: markdown)
    }

    /// With the doc's Markdown as the person sees it.
    public static func from(_ session: BrainstormSession, markdown: String) -> BrainstormHandoff {
        let goal = session.picked.map { "\(session.saidBack.isEmpty ? session.request : session.saidBack) Approach: \($0.title). \($0.summary)" }
            ?? (session.saidBack.isEmpty ? session.request : session.saidBack)
        return BrainstormHandoff(
            request: session.request, goal: goal, designPath: session.designPath,
            markdown: session.approvedMarkdown.isEmpty ? markdown : session.approvedMarkdown,
            decisions: session.decisions,
            settledAsks: session.questions.filter { !$0.isOpen }.map { BrainstormSession.fold($0.ask) },
            nonGoals: session.nonGoals, assumptions: session.assumptions,
            leftToBuilder: BrainstormDoc.leftToBuilder(session),
            openQuestions: session.openQuestions.map(\.ask) + session.parked.map(\.ask),
            openForks: session.openForks.map(\.fork),
            fromApproved: session.approvedVersion != nil)
    }
}
