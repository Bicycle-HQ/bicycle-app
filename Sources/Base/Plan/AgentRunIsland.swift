import Foundation

// Written by Bicycle from the session (`agent-run/island.md`), not by an author model.

public enum AgentRunIsland {

    /// The "What it found" section's part id, where the view moves to show the result.
    public static let foundPart = "p_found"

    /// The goal once the plan gave one, else the request.
    public static func title(_ run: AgentRunSession) -> String {
        let goal = run.goal.isEmpty ? run.request : run.goal
        return goal.count > 80 ? String(goal.prefix(79)) + "…" : goal
    }

    /// The contract's phase key: the phase before the send, then `running` or `back` from the run record.
    public static func view(_ run: AgentRunSession, work: WorkRun?) -> String {
        run.phase != .sent ? run.phase.rawValue : run.isDone(work) ? "back" : "running"
    }

    /// The phase's sections (`x-bicycle.phases`), each only when it has material. The goal always shows.
    /// `work` is the run record for `run.workRunID`.
    public static func sections(_ run: AgentRunSession, work: WorkRun?) -> [String] {
        let view = view(run, work: work)
        let done = view == "back"
        let fallback: [String] = switch view {
        case "understand": ["goal"]
        case "sharpen": ["goal", "decisions", "questions", "parked"]
        case "shape": ["goal", "decisions", "questions", "assumptions", "before-after", "parts", "out-of-scope", "steps",
                       "done-when", "builder-check", "parked"]
        case "dispatch": ["goal", "decisions", "questions", "assumptions", "before-after", "parts", "out-of-scope",
                          "steps", "builder-check", "brief"]
        case "running": ["goal", "helpers", "brief"]
        default: ["goal", "found", "status", "verdicts", "flags", "check", "asked-did", "next", "helpers"]
        }
        let wanted = run.phaseSections[view] ?? fallback
        return wanted.filter { anchor in
            switch anchor {
            case "goal": true
            // A run the person fills on the card keeps its form until Go.
            case "questions": LoopCard.showsQuestions(run)
            case "decisions": LoopCard.showsWorkingBrief(run)
            case "parked": !run.parked.isEmpty
            case "before-after": !run.knownBefore.isEmpty || !run.after.isEmpty
            case "parts": !run.shownParts.isEmpty
            case "out-of-scope": !run.outOfScope.isEmpty
            case "steps": !run.steps.isEmpty
            case "assumptions": !run.assumptions.isEmpty
            case "done-when": !run.doneWhen.isEmpty
            case "builder-check": run.builderCheck.status != .none
            case "verdicts": done && run.back != nil
            case "brief": true
            case "found": done && work != nil
            case "helpers": run.phase == .sent
            // The Back sections wait for git to be read.
            case "status", "asked-did", "next": done
            case "check": done && run.back?.adversary != nil
            case "flags": done && !(run.back.map { AgentRunBack.flags(run, back: $0, rows: run.runRows) } ?? []).isEmpty
            default: false
            }
        }
    }

    /// `labels` from `x-bicycle.sections`. `voiceWalk`: the field the voice asks is held lit. `work` alone says whether
    /// the work is running or done.
    public static func text(_ run: AgentRunSession, work: WorkRun?, labels: [String: String] = [:], now: Date = Date(),
                            voiceWalk: Bool = false) -> String {
        let done = run.isDone(work)
        var statements: [String] = []
        var root = ["header"]
        func s(_ text: String) -> String { OpenUILang.string(text) }
        func add(_ id: String, _ expr: String) { statements.append(OpenUILang.statement(id, expr)) }
        func heading(_ anchor: String, _ fallback: String) -> String {
            let id = "h_" + anchor.replacingOccurrences(of: "-", with: "_")
            add(id, "TextContent(\(s(labels[anchor] ?? fallback)), \(s("small-heavy")))")
            return id
        }
        add("header", "CardHeader(\(s(title(run))), \(s(subtitle(run, work: work))))")
        for anchor in sections(run, work: work) {
            let part = "p_" + anchor.replacingOccurrences(of: "-", with: "_")
            var children: [String] = []
            // Parts that follow this section's Part in root (one per question field, then Go).
            var following: [String] = []
            switch anchor {
            case "goal":
                add("goal_text", "Prose(\(s(run.goal.isEmpty ? run.request : run.goal)))")
                children = ["goal_text"]
                if run.interrogates, !run.risk.isEmpty || run.size == "large" {
                    add("goal_risk", "Callout(\(s("warning")), \(s("Large or risky work")), "
                        + "\(s(run.risk.isEmpty ? "Bicycle asks every question that changes the build." : run.risk)))")
                    children.append("goal_risk")
                }
                if run.paused {
                    add("goal_paused", "Callout(\(s("info")), \(s("Paused")), "
                        + "\(s("Say \"back to the run\" to go on with the questions. Nothing was sent.")))")
                    children.append("goal_paused")
                }
            case "questions":
                children = [heading(anchor, "Open questions")]
                let form = LoopCard.questions(run, voiceWalk: voiceWalk, add: add)
                children += form.children
                following = form.following
            case "decisions":
                children = [heading(anchor, "Working brief")] + LoopCard.workingBrief(run, add: add)
            case "parked":
                children = [heading(anchor, "Parked for later")]
                var rows: [String] = []
                for (index, question) in run.parked.enumerated() {
                    let id = "k_\(index + 1)"
                    add(id, "TaggedItem(\(s("Later")), \(s(question.ask)), \(s("neutral")))")
                    rows.append(id)
                }
                add("k_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("k_list")
            case "before-after":
                children = [heading(anchor, "What you will see")]
                var rows: [String] = []
                if !run.knownBefore.isEmpty {
                    add("ba_before", "TaggedItem(\(s("Now")), \(s(run.knownBefore)), \(s("neutral")))")
                    rows.append("ba_before")
                }
                if !run.after.isEmpty {
                    add("ba_after", "TaggedItem(\(s("After")), \(s(run.after)), \(s("good")))")
                    rows.append("ba_after")
                }
                add("ba_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("ba_list")
            case "parts":
                children = [heading(anchor, "Parts it touches")]
                // Drawn from the plan's links, above the list.
                if let figure = AgentRunFigure.parts(run) {
                    children.append(figure.write("t_fig", add: add))
                }
                var rows: [String] = []
                for (index, part) in run.shownParts.prefix(8).enumerated() {
                    let id = "t_\(index + 1)"
                    let name = (part.path as NSString).lastPathComponent
                    let text = name + (part.symbol.isEmpty ? "" : " · " + part.symbol) + (part.why.isEmpty ? "" : ": " + part.why)
                    add(id, "TaggedItem(\(s(index < run.graphParts.count ? "Found" : "Likely")), \(s(text)), \(s("neutral")))")
                    rows.append(id)
                }
                add("t_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("t_list")
            case "out-of-scope":
                children = [heading(anchor, "Out of scope")]
                var rows: [String] = []
                for (index, item) in run.outOfScope.enumerated() {
                    let id = "o_\(index + 1)"
                    add(id, "TaggedItem(\(s("Not now")), \(s(item)), \(s("neutral")))")
                    rows.append(id)
                }
                add("o_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("o_list")
            case "steps":
                if run.sliced {
                    add("h_steps", "TextContent(\(s(labels["slices"] ?? "Slices")), \(s("small-heavy")))")
                    children = ["h_steps"]
                } else {
                    children = [heading(anchor, "Steps")]
                }
                // Drawn from the plan by code, above the list.
                if let figure = AgentRunFigure.slices(run) {
                    children.append(figure.write("st_fig", add: add))
                }
                var rows: [String] = []
                for (index, step) in run.steps.enumerated() {
                    let id = "st_\(index + 1)"
                    let tag = run.sliced ? (index == 0 ? "Slice 0 · tracer" : "Slice \(index)") : "Step \(index + 1)"
                    add(id, "TaggedItem(\(s(tag)), \(s(step.action + (step.check.isEmpty ? "" : " Check: " + step.check))), \(s("neutral")))")
                    rows.append(id)
                }
                add("st_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("st_list")
            case "assumptions":
                children = [heading(anchor, "Assumptions")]
                add("as_note", "Prose(\(s("The plan takes these as true. Say so if one is wrong.")))")
                children.append("as_note")
                var rows: [String] = []
                for (index, item) in run.assumptions.enumerated() {
                    let id = "as_\(index + 1)"
                    add(id, "TaggedItem(\(s("Assumed")), \(s(item)), \(s("neutral")))")
                    rows.append(id)
                }
                add("as_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("as_list")
            case "done-when":
                children = [heading(anchor, "Done when")]
                var rows: [String] = []
                for (index, check) in run.doneWhen.enumerated() {
                    let id = "dw_\(index + 1)"
                    add(id, "TaggedItem(\(s("Check \(index + 1)")), \(s(check)), \(s("good")))")
                    rows.append(id)
                }
                for (index, mode) in run.failureModes.enumerated() {
                    let id = "fm_\(index + 1)"
                    add(id, "TaggedItem(\(s("Could fail")), \(s(mode.failure + (mode.check.isEmpty ? "" : " Check: " + mode.check))), \(s("warning")))")
                    rows.append(id)
                }
                add("dw_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("dw_list")
            case "builder-check":
                children = [heading(anchor, "Builder check")]
                let check = run.builderCheck
                let line: String
                switch check.status {
                case .none: line = ""
                case .running: line = run.isPreparing
                    ? "A builder reads the brief for places it would have to guess. Sending does not wait for it."
                    : "A builder reads the brief. What it finds goes to the agent as notes."
                case .failed, .timedOut: line = "The builder check did not finish. Go sends the brief as it is."
                case .landed:
                    line = check.theirs + check.minor + check.answered == 0
                        ? "The builder check found nothing it would have to guess."
                        : "The builder check found \(check.theirs) question(s) for you and \(check.minor) small call(s)"
                            + " Bicycle states in the brief. \(check.answered) more the brief already answers."
                }
                add("bc_state", "Prose(\(s(line)))")
                children.append("bc_state")
            case "found":
                children = [heading(anchor, "What it found")] + found(work, add: add)
            case "verdicts":
                // The report read against the brief's done-when checks.
                children = [heading(anchor, "Done-when checks")]
                add("v_note", "Prose(\(s("The agent's own verdicts, with the evidence it named. A check it does not name is not verified.")))")
                children.append("v_note")
                var rows: [String] = []
                for (index, verdict) in run.verdicts().enumerated() {
                    let id = "v_\(index + 1)"
                    let tone = verdict.kind == .verified ? "good" : verdict.kind == .inconclusive ? "neutral" : "warning"
                    let tag = verdict.kind == .verified ? "Verified" : verdict.kind == .inconclusive ? "Inconclusive" : "Not verified"
                    add(id, "TaggedItem(\(s(tag)), \(s(verdict.check + (verdict.evidence.isEmpty ? "" : " Evidence: " + verdict.evidence))), \(s(tone)))")
                    rows.append(id)
                }
                add("v_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("v_list")
            case "helpers":
                // One card per helper, the main agent first, fed from the work agent's stream.
                children = [heading(anchor, "Helpers")]
                guard let helpers = run.helpers else {
                    add("hw_wait", "Prose(\(s(done ? "The agent did not start." : "Waiting for the agent to start.")))")
                    children.append("hw_wait")
                    break
                }
                for helper in helpers.helpers {
                    let n = helper.number
                    let chip = "hs_\(n)"
                    add(chip, "StatusChip(\(s("")), \(s(helper.state.rawValue)), \(s(helper.proof)))")
                    var next = ""
                    if helper.isMain {
                        let open = helpers.started.filter { $0.endedAt == nil }.count
                        if open > 0 { next = open == 1 ? "Waiting on 1 helper" : "Waiting on \(open) helpers" }
                    }
                    var parts = [chip]
                    // Stop is on the main agent only: it ends the whole run.
                    var controls = done ? [] : ["tell"]
                    if !done, helper.isMain { controls.append("stop") }
                    if !done, helper.state == .needsYou { controls.append("approve") }
                    // Show is on the main agent, running or done: the person can always watch the run.
                    if helper.isMain { controls.append("show") }
                    if !controls.isEmpty {
                        let control = "hk_\(n)"
                        add(control, "CardControls(\(s(helperKey(helper))), \(s(helper.task)), "
                            + "[\(controls.map(s).joined(separator: ", "))])")
                        parts.append(control)
                    }
                    let card = "hc_\(n)"
                    add(card, "HelperCard(\(s(helperKey(helper))), \(s(helper.task)), "
                        + "\(s(helper.state.rawValue)), \(s(helper.now)), \(s(next)), \(s(helper.fileLine)), "
                        + "\(s(helper.time(now: now))), \(s(helper.decision)), \(OpenUILang.list(parts)))")
                    children.append(card)
                }
                if !done {
                    add("hw_limit", "Prose(\(s(controlsNote)))")
                    children.append("hw_limit")
                }
            case "status":
                // Read from git and the folder, never from the agent.
                children = [heading(anchor, "Status")]
                guard let back = run.back else {
                    add("st_wait", "Prose(\(s("Checking git…")))")
                    children.append("st_wait")
                    break
                }
                for (index, chip) in back.chips.enumerated() {
                    let id = "sc_\(index + 1)"
                    let answer = chip.yes.map { $0 ? "yes" : "no" } ?? "unknown"
                    let label = chip.name + ": " + answer + (chip.yes == true ? "" : " · " + chip.detail)
                    let state = chip.yes.map { $0 ? "done" : "needs_you" } ?? "working"
                    add(id, "StatusChip(\(s(label)), \(s(state)), \(s(chip.yes == true ? chip.detail : "")))")
                    children.append(id)
                }
            case "flags":
                children = [heading(anchor, "Flags")]
                guard let back = run.back else { break }
                var rows: [String] = []
                for (index, flag) in AgentRunBack.flags(run, back: back, rows: run.runRows).enumerated() {
                    let id = "f_\(index + 1)"
                    add(id, "TaggedItem(\(s(flagTag(flag.kind))), \(s(flag.line)), \(s("warning")))")
                    rows.append(id)
                }
                add("f_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("f_list")
            case "check":
                children = [heading(anchor, "Trying to break it")]
                guard let check = run.back?.adversary else { break }
                let state: String
                switch check.status {
                case .running: state = "Check \(check.current) of \(check.count) runs the change to find a failure."
                case .waiting: state = "Check \(check.current + 1) of \(check.count) starts when the work is back."
                case .failed: state = "The check failed before it finished. " + check.failure
                case .stopped: state = "The check was stopped before it finished."
                case .finished:
                    state = check.proved.isEmpty ? "No failure that a run shows." : "\(check.proved.count) failure(s) that a run shows."
                }
                let dropped = check.unproved > 0
                    ? " \(check.unproved) reported failure(s) dropped: no command it ran shows them." : ""
                add("ck_state", "Prose(\(s(state + dropped)))")
                children.append("ck_state")
                var rows: [String] = []
                for (index, finding) in check.proved.enumerated() {
                    let id = "ck_\(index + 1)"
                    let output = finding.output.isEmpty ? "" : " Output: " + finding.output
                    add(id, "TaggedItem(\(s("Broke")), \(s(finding.what + " Command: " + finding.command + output)), \(s("warning")))")
                    rows.append(id)
                }
                if !rows.isEmpty {
                    add("ck_list", "ListBlock(\(OpenUILang.list(rows)))")
                    children.append("ck_list")
                }
            case "asked-did":
                children = [heading(anchor, "Asked and did")]
                guard let back = run.back else { break }
                // Said versus built: the plan's parts next to what git shows changed.
                if let pair = AgentRunFigure.writeSaidVersusBuilt(run, back: back, id: "ad_fig", add: add) {
                    children.append(pair)
                }
                var rows: [String] = []
                for (index, row) in AgentRunBack.askedVersusDid(run, back: back, rows: run.runRows).enumerated() {
                    let id = "ad_\(index + 1)"
                    add(id, "TaggedItem(\(s(row.tag)), \(s(row.text)), \(s(row.tone)))")
                    rows.append(id)
                }
                add("ad_list", "ListBlock(\(OpenUILang.list(rows)))")
                children.append("ad_list")
            case "next":
                children = [heading(anchor, "Next")]
                guard let back = run.back else { break }
                let items = AgentRunBack.next(run, back: back)
                if items.isEmpty {
                    add("n_none", "Prose(\(s("Nothing waits for your yes.")))")
                    children.append("n_none")
                }
                for (index, item) in items.enumerated() {
                    let row = "n_\(index + 1)"
                    add(row, "TaggedItem(\(s(item.approved ? "Approved" : "Needs yes")), \(s(item.text)), "
                        + "\(s(item.approved ? "good" : "accent")))")
                    add(row + "_l", "ListBlock(\(OpenUILang.list([row])))")
                    children.append(row + "_l")
                    if !item.approved {
                        add(row + "_k", "CardControls(\(s(nextKey(item.id))), \(s(item.text)), [\(s("approve"))])")
                        children.append(row + "_k")
                    }
                }
            case "brief":
                children = [heading(anchor, "The brief")]
                // The agent gets the person's words, not Bicycle's task line.
                add("b_task", "Prose(\(s(run.request)))")
                children.append("b_task")
                if !run.agent.isEmpty {
                    add("b_agent", "TaggedItem(\(s("Agent")), \(s(run.agent)), \(s("accent")))")
                    children.append("b_agent")
                }
                if !run.explainBack.isEmpty {
                    add("b_said", "TaggedItem(\(s("You said")), \(s(run.explainBack)), \(s("good")))")
                    children.append("b_said")
                }
                if run.phase == .dispatch {
                    add("b_go", "Callout(\(s("info")), \(s("Nothing is sent yet")), "
                        + "\(s("Say back in one sentence what the agent will do, or say send it. The dispatch sheet sends it.")))")
                    children.append("b_go")
                }
            default:
                continue
            }
            add(part, "Part(\(s(anchor)), \(OpenUILang.list(children)))")
            root.append(part)
            root.append(contentsOf: following)
        }
        if run.isLive, run.planReady {
            root.append(LoopCard.sendButton(ask: LoopCard.sendAsk(board: run.board, island: run.islandID), add: add))
        }
        return ([OpenUILang.statement("root", "Card(\(OpenUILang.list(root)))")] + statements)
            .joined(separator: "\n")
    }

    /// What the run found, read from its record and written as done: the agent's own summary first, then its
    /// report in order. A flow or an exchange is drawn with the card's `Flow` and `Sequence`.
    static func found(_ work: WorkRun?, add: (String, String) -> Void) -> [String] {
        func s(_ text: String) -> String { OpenUILang.string(text) }
        switch work?.state {
        case let .answered(answer):
            var ids: [String] = []
            func put(_ id: String, _ expr: String) {
                add(id, expr)
                ids.append(id)
            }
            let lead = answer.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !lead.isEmpty { put("fd_lead", "Prose(\(s(lead)))") }
            for (index, unit) in answer.units.enumerated() {
                let id = "fd_\(index + 1)"
                let title = unit.title.isEmpty ? "" : "**\(unit.title)**"
                switch unit.kind {
                case .structure where !unit.nodes.isEmpty:
                    let known = Set(unit.nodes.map(\.id))
                    let figure = LoopFigure(
                        nodes: unit.nodes.map { LoopFigure.Node(id: $0.id, label: $0.label, detail: $0.detail ?? "", tone: "") },
                        edges: unit.edges.filter { known.contains($0.from) && known.contains($0.to) && !$0.carries.isEmpty }
                            .map { LoopFigure.Edge(from: $0.from, to: $0.to, carries: $0.carries) },
                        title: unit.title)
                    ids.append(figure.write(id, framed: true, add: add))
                case .sequence where !unit.participants.isEmpty:
                    let known = Set(unit.participants)
                    var messages: [String] = []
                    for (m, message) in unit.messages.enumerated() where known.contains(message.from) && known.contains(message.to) {
                        let mid = "\(id)_m\(m + 1)"
                        add(mid, "SequenceMessage(\(s(message.from)), \(s(message.to)), \(s(message.label)), \(s(message.duration)))")
                        messages.append(mid)
                    }
                    if !title.isEmpty { put(id + "_t", "Prose(\(s(title)))") }
                    put(id, "Sequence([\(unit.participants.map(s).joined(separator: ", "))], \(OpenUILang.list(messages)))")
                case .table where unit.columns.count >= 2 && !unit.rows.isEmpty:
                    if !title.isEmpty { put(id + "_t", "Prose(\(s(title)))") }
                    let width = unit.columns.count
                    let rows = unit.rows.map { Array(($0 + Array(repeating: "", count: width)).prefix(width)) }
                    ids.append(LoopFigure(nodes: [], edges: [], kind: "schema", columns: unit.columns, rows: rows)
                        .write(id, add: add))
                case .steps where !unit.items.isEmpty:
                    if !title.isEmpty { put(id + "_t", "Prose(\(s(title)))") }
                    var rows: [String] = []
                    for (n, item) in unit.items.enumerated() {
                        let row = "\(id)_\(n + 1)"
                        add(row, "TaggedItem(\(s("Step \(n + 1)")), \(s(item)), \(s("neutral")))")
                        rows.append(row)
                    }
                    put(id, "ListBlock(\(OpenUILang.list(rows)))")
                case .caveat:
                    put(id, "Callout(\(s("warning")), \(s(unit.title.isEmpty ? "Not verified" : unit.title)), \(s(unit.body)))")
                default:
                    let text = [title, unit.body, unit.items.map { "- " + $0 }.joined(separator: "\n")]
                        .filter { !$0.isEmpty }.joined(separator: "\n\n")
                    if !text.isEmpty { put(id, "Prose(\(s(text)))") }
                }
            }
            if answer.units.isEmpty, !answer.detail.isEmpty { put("fd_detail", "Prose(\(s(answer.detail)))") }
            return ids
        case let .failed(reason):
            add("fd_failed", "Callout(\(s("error")), \(s("The run failed")), \(s(reason)))")
            return ["fd_failed"]
        case .cancelled:
            add("fd_stopped", "Callout(\(s("info")), \(s("Stopped")), \(s("Stopped before it finished.")))")
            return ["fd_stopped"]
        case .queued, .running, nil:
            return []
        }
    }

    public static func nextKey(_ id: String) -> String { "next-" + id }

    public static func nextID(key: String) -> String? {
        key.hasPrefix("next-") ? String(key.dropFirst("next-".count)) : nil
    }

    static func flagTag(_ kind: AgentRunBack.Flag.Kind) -> String {
        switch kind {
        case .reversedRuling: "Ruling"
        case .unaskedTests: "Tests"
        case .oversized: "Size"
        case .extraWork: "Extra"
        case .stuck: "Stuck"
        case .broke: "Broke"
        case .checkChanged: "Check"
        }
    }

    public static let controlsNote = "Stop ends the whole run. One helper cannot be stopped alone. "
        + "Tell it sends your words to the main agent, which passes them on to the helper."

    /// `main` or `helper-<n>`.
    public static func helperKey(_ helper: AgentRunHelpers.Helper) -> String {
        helper.isMain ? "main" : "helper-\(helper.number)"
    }

    /// 0 is the main agent.
    public static func helperNumber(key: String) -> Int? {
        if key == "main" { return 0 }
        guard key.hasPrefix("helper-") else { return nil }
        return Int(key.dropFirst("helper-".count))
    }

    /// The session is gone (app quit or board closed): nothing on it is live.
    public static let droppedLine = "Dropped — say what you want to start again"

    public static func droppedText(title: String) -> String {
        [OpenUILang.statement("root", "Card(\(OpenUILang.list(["header"])))"),
         OpenUILang.statement("header", "CardHeader(\(OpenUILang.string(title)), \(OpenUILang.string(droppedLine)))")]
            .joined(separator: "\n")
    }

    /// E.g. "Sharpen · small task".
    static func subtitle(_ run: AgentRunSession, work: WorkRun?) -> String {
        let view = view(run, work: work)
        var phase: String = switch view {
        case "understand": "Understand"
        case "sharpen": "Sharpen"
        case "shape": "Shape"
        case "dispatch": "Go"
        case "running": "Running"
        default: "Back"
        }
        if let label = run.phaseLabels[view], !label.isEmpty { phase = label }
        if run.paused { phase = "Paused · " + phase }
        guard run.planReady, !run.planFailed else { return phase }
        return phase + " · " + run.size + " task" + (run.risky ? " · risky" : "")
    }
}
