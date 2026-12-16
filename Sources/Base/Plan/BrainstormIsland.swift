import Foundation

// Written by Bicycle from the session, not by a model. A click sends fixed words (`LoopClick`) read with no Jev call.

public enum BrainstormIsland {

    public static func title(_ session: BrainstormSession) -> String {
        "Brainstorm: " + session.topic
    }

    static func subtitle(_ session: BrainstormSession) -> String {
        let label = session.phaseLabels[session.phase.rawValue] ?? session.phase.rawValue.capitalized
        return session.paused ? "Paused · " + label : label
    }

    /// Each only when it has material.
    public static func sections(_ session: BrainstormSession) -> [String] {
        let fallback: [String] = switch session.phase {
        case .look: ["intent"]
        // The questions show during the why, so the opening line's "on the card" is true.
        case .why: ["intent", "why", "questions"]
        case .frontier: ["intent", "decisions", "questions", "shape"]
        case .playback: ["intent", "decisions", "shape"]
        case .approaches: ["intent", "decisions", "approaches", "shape"]
        case .draft, .approval, .check: ["intent", "decisions", "shape", "questions", "status"]
        case .approved, .handedOff: ["intent", "shape", "status"]
        }
        return (session.phaseSections[session.phase.rawValue] ?? fallback).filter { anchor in
            switch anchor {
            case "intent", "status": true
            case "why": !session.whyAsked.isEmpty
            // `now` is the contract's older name for questions.
            case "questions", "now": LoopCard.showsQuestions(session) || session.nextQuestion != nil
            case "found": !session.found.isEmpty
            case "decisions": LoopCard.showsWorkingBrief(session)
            case "approaches": !session.approaches.isEmpty
            case "shape": session.shownDesignFigure != nil
            default: false
            }
        }
    }

    /// `voiceWalk`: the field the voice asks is held lit.
    public static func text(_ session: BrainstormSession, labels: [String: String] = [:],
                            voiceWalk: Bool = false) -> String {
        var statements: [String] = []
        var root = ["header"]
        func s(_ text: String) -> String { OpenUILang.string(text) }
        func add(_ id: String, _ expr: String) { statements.append(OpenUILang.statement(id, expr)) }
        func heading(_ anchor: String, _ fallback: String) -> String {
            let id = "h_" + anchor
            add(id, "TextContent(\(s(labels[anchor] ?? fallback)), \(s("small-heavy")))")
            return id
        }
        add("header", "CardHeader(\(s(title(session))), \(s(subtitle(session))))")
        for anchor in sections(session) {
            var children: [String] = []
            var following: [String] = []
            switch anchor {
            case "intent":
                add("intent_text", "Prose(\(s(session.saidBack.isEmpty ? session.request : session.saidBack)))")
                children = ["intent_text"]
                if session.paused {
                    add("intent_paused", "Callout(\(s("info")), \(s("Paused")), "
                        + "\(s("Say \"back to the brainstorm\" to go on. Nothing was built.")))")
                    children.append("intent_paused")
                }
            case "why":
                children = [heading(anchor, "Why")]
                add("why_text", "Prose(\(s(session.whySaid.isEmpty ? session.whyAsked : "\"\(session.whySaid)\"")))")
                children.append("why_text")
            case "questions", "now":
                children = [heading(anchor, "Questions")]
                let form = LoopCard.questions(session, voiceWalk: voiceWalk, add: add)
                children += form.children
                // Side questions and ideas, parked and never asked.
                if !session.parked.isEmpty {
                    var rows: [String] = []
                    for (index, question) in session.parked.enumerated() {
                        let id = "k_\(index + 1)"
                        add(id, "TaggedItem(\(s("Parked")), \(s(question.ask)), \(s("neutral")))")
                        rows.append(id)
                    }
                    add("k_list", "ListBlock(\(OpenUILang.list(rows)))")
                    children.append("k_list")
                }
                following = form.following
            case "found":
                children = [heading(anchor, "What we found")]
                var rows: [String] = []
                for (index, fact) in session.found.enumerated() {
                    let id = "f_\(index + 1)"
                    add(id, "TaggedItem(\(s("Found")), \(s(fact.fact)), \(s("neutral")))")
                    rows.append(id)
                }
                add("f_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("f_list")
            case "decisions":
                children = [heading(anchor, "Working brief")] + LoopCard.workingBrief(session, add: add)
            case "approaches":
                children = [heading(anchor, "Approaches")]
                var rows: [String] = []
                let ordered = session.approaches.sorted { first, _ in first.id == session.recommendedApproach }
                for (index, approach) in ordered.enumerated() {
                    let id = "a_\(index + 1)"
                    let mark = approach.id == session.pickedApproach ? "Picked. "
                        : approach.id == session.recommendedApproach ? "Recommended. " : ""
                    let detail = mark + approach.summary + (approach.givesUp.isEmpty ? "" : " Gives up: " + approach.givesUp)
                    let words = LoopClick.approachWords(id: approach.id, title: approach.title)
                    add(id, "ListItem(\(s(approach.title + " (" + approach.kind + ")")), \(s(detail)), null, \(s("Pick")), "
                        + "Action([@ToAssistant(\(s(words)))]))")
                    rows.append(id)
                }
                add("a_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("a_list")
            case "shape":
                children = [heading(anchor, "The design's shape")]
                if let figure = session.shownDesignFigure {
                    children.append(figure.write("shape_fig", framed: true, add: add))
                }
            case "status":
                children = [heading(anchor, "Status")]
                add("status_text", "Prose(\(s(statusLine(session))))")
                children.append("status_text")
            default:
                continue
            }
            let part = "p_" + anchor
            add(part, "Part(\(s(anchor)), \(OpenUILang.list(children)))")
            root.append(part)
            root.append(contentsOf: following)
        }
        if session.isLive, session.planReady {
            root.append(LoopCard.sendButton(ask: LoopCard.sendAsk(board: session.board, island: session.islandID), add: add))
        }
        return ([OpenUILang.statement("root", "Card(\(OpenUILang.list(root)))")] + statements).joined(separator: "\n")
    }

    public static func statusLine(_ session: BrainstormSession) -> String {
        switch session.phase {
        case .draft: return "The design doc is on the board. You can edit it."
        case .check:
            switch session.builderCheck.status {
            case .running: return "A builder check is reading the doc."
            case .failed: return "The builder check did not finish. The doc is still yours to approve."
            default: return session.openBuilderQuestions.isEmpty ? "The builder check is done."
                : "The builder check has \(session.openBuilderQuestions.count) question(s)."
            }
        case .approval: return "Waiting for your approval. Say approve, or press Approve on the doc."
        case .approved:
            if session.writeFailed { return "Approved v\(session.approvedVersion ?? 1). It stays on the board; it was not saved to a file." }
            return "Approved v\(session.approvedVersion ?? 1)" + (session.designPath.map { " · saved to \($0)" } ?? "")
        case .handedOff: return "Handed to the agent run."
        default: return ""
        }
    }

    public static let droppedLine = "Dropped — say what you want to start again"

    public static func droppedText(title: String) -> String {
        [OpenUILang.statement("root", "Card(\(OpenUILang.list(["header"])))"),
         OpenUILang.statement("header", "CardHeader(\(OpenUILang.string(title)), \(OpenUILang.string(droppedLine)))")]
            .joined(separator: "\n")
    }
}
