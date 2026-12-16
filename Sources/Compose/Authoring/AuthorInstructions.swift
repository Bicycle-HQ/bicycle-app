import Base
import Foundation

/// The per-turn instruction block atop an island's material: Jev's read of what askers want and code-counted facts. A Jev line is left out when Jev did not answer it.
public struct AuthorInstructions: Sendable, Equatable {
    /// Jev's presentation answers for the turn, or `nil`.
    public var presentation: JevAnswers.Presentation?
    /// Which piece of the explanation way this island is: the walk or a support.
    public var explanation: Decide.Explanation?
    public var explainPiece: Decide.ExplainWay?
    /// The walk's example JSON, when the walk is on this island.
    public var example: String?
    /// The research run's plan; set, the author gets the skill's `island.md` recipe and its `Mandatory:` anchors are mandatory.
    public var plan: PresentationPlan?
    /// A recipe followed with no plan, written from what was already read. Read only when `plan` is `nil`.
    public var recipeSkill: PresentationSkill?
    /// The PR's diff from the host; the PR's own text arrives in the turn's context.
    public var recipeMaterial: String?
    /// The recipe's `#map` section points at it.
    public var changeMapIsland: String?
    /// Two-pass writing so the island lands early: this pass writes and requires only these sections. `nil` writes all.
    public var sections: [String]?
    /// The second pass: its sections go after the ones already there.
    public var addsSections = false
    /// Written whole in one pass, holds no walk, docked beside the whiteboard, never takes the camera.
    public var companionOf: String?
    /// The island copies the record's facts directly, with no second model rewriting them.
    public var exampleRecord: ExampleRecord?
    public var isCompanion: Bool { companionOf != nil }
    /// The section whose example the whiteboard walks beside it, written as one pointer Prose.
    public var whiteboardSection: String?
    /// Compiled from a checked exchange record and spliced in when the document lands; the author does not write it.
    var exchangeExample: ExchangeCompile.Compiled?

    /// Set when this island writes the walk itself.
    public var mandatoryFigure: Decide.ExplainWay? {
        if explanation == nil, let carried = carriedWay, Self.figureLine(carried) != nil { return carried }
        guard explanation != nil, exchangeExample == nil, let piece = explainPiece,
              Self.figureLine(piece) != nil else { return nil }
        return piece
    }

    /// The picture carried from the turn that sent the agent. Only on an island with no explanation of its own, for a whole-read way, and not under a non-general pack recipe.
    var carriedWay: Decide.ExplainWay? {
        guard explanation == nil, explainPiece == nil, let way = presentation?.picture?.main, !way.walked else { return nil }
        if let recipe, !recipe.isGeneral { return nil }
        return way
    }

    /// The picture kind named on the sending turn at `namedPictureCut`, spelled as the Mandatory line says it.
    var carriedNamedPicture: String? {
        guard explanation == nil, let picture = presentation?.picture, picture.namedAsked,
              let kind = picture.namedKind else { return nil }
        switch JevAnswers.NamedPicture(rawValue: kind) {
        case .otherPicture?, .none?, nil: return nil
        case .dataFlow?: return "data flow diagram"
        case .schema?: return "database schema"
        case .pipeline?: return "pipeline diagram"
        case .sequence?: return "sequence diagram"
        case .some(let named): return named.rawValue.replacingOccurrences(of: "_", with: " ")
        }
    }
    /// Compiled with no author call.
    public var whatIf: String?
    /// The agent's full plan rewrites the paste-plan island's sections in place; nothing new is added.
    public var replacesSections = false
    /// Only `sections` are rewritten in place from the agent's partial plan.
    public var rewritesOnlySections = false
    /// Which plan fields are still checking or unchecked (`GeneralPlanStore.statusLine`).
    public var fieldStatus: String?

    /// The skill's deep-dive island: its recipe is `deep_dive_island`, its sections the contract's deep-dive ones.
    public var deepDive = false
    /// The queued questions and the resumed session's answers to them, for the deep-dive island.
    public var deepDiveAnswers: String?

    /// The skill whose recipe applies: the plan's, else `recipeSkill`.
    var recipe: PresentationSkill? { plan?.skill ?? recipeSkill }

    public init(presentation: JevAnswers.Presentation? = nil, explanation: Decide.Explanation? = nil,
                explainPiece: Decide.ExplainWay? = nil, example: String? = nil) {
        self.presentation = presentation
        // Pack parity: the sections Decide asked for (a companion island).
        self.sections = presentation?.sections
        self.companionOf = presentation?.companionOf
        self.exampleRecord = presentation?.exampleRecord
        self.whatIf = presentation?.whatIf
        self.whiteboardSection = presentation?.whiteboardSection
        self.explanation = explanation
        self.explainPiece = explainPiece
        self.example = example
    }

    /// On an island walk, supports are written into the same island.
    var explanationLines: [String] {
        if let way = carriedWay {
            // The same figure lines a voice-turn island gets for a whole-read way.
            var lines = ["Explanation way: \(way.rawValue), chosen on the turn that sent the agent. This picture is "
                         + "read as a whole, not walked step by step: draw the one figure below from the report's "
                         + "material and explain it in a few short sentences around it. Write no `Loop`.",
                         way.instruction]
            if let figure = Self.figureLine(way) { lines.append(figure) }
            return lines
        }
        guard let explanation, let piece = explainPiece else { return [] }
        switch piece {
        case .code, .comparison, .analogy:
            return ["Explanation piece: " + Self.supportLine(piece)]
        case _ where exchangeExample != nil:
            let anchor = recipe?.walkAnchor ?? "example"
            var lines = ["The section #\(anchor) is already written by Bicycle: the walk over the exchange below, "
                         + "compiled from the recorded example. Do not write #\(anchor), and write no `Loop`, `Flow` or "
                         + "`Sequence`. Write the other sections the recipe asks for, and use the example's parties, "
                         + "messages and values in them."]
            if let example, !example.isEmpty { lines.append("Example (JSON): " + example) }
            return lines
        case _ where !piece.walked:
            // A whole-read figure is not played frame by frame.
            var lines = ["Explanation way: \(piece.rawValue). This picture is read as a whole, not walked step by "
                         + "step: draw the one figure below and explain it in a few short sentences around it. Write "
                         + "no `Loop`.",
                         explanation.instructions]
            if let figure = Self.figureLine(piece) { lines.append(figure) }
            for support in explanation.supports {
                lines.append("Also on this island: " + Self.supportLine(support))
            }
            return lines
        default:
            var lines = ["Explanation way: \(piece.rawValue). Build the walk as one `Loop` over one concrete example "
                         + "(\(explanation.exampleSize)); use a `World` instead when the person learns by changing an "
                         + "input. Choose the example first: its items, the connections between them, the places that "
                         + "hold state and the start state. Each `Frame` is one step and lights the example's items "
                         + "that change in it. If the material has no process to walk (it is facts, a list, or "
                         + "something to look at), skip the walk and write a plain answer instead.",
                         explanation.instructions,
                         Self.loopFramesLine]
            if let figure = Self.figureLine(piece) { lines.append(figure) }
            if piece == .flowchart { lines.append(Self.flowchartChartLine) }
            for support in explanation.supports {
                lines.append("Also on this island: " + Self.supportLine(support))
            }
            if explanation.supports.contains(.code) {
                lines.append("Give each `Frame` its `line`: the number of the pseudocode line the step runs.")
            }
            if let example, !example.isEmpty {
                lines.append("Example (JSON): " + example)
                lines.append("You may use this example or choose a better one.")
                if piece == .flowchart { lines.append(Self.flowchartExampleLine) }
            }
            return lines
        }
    }

    /// A flowchart is the chart the case runs through: checks as decisions with labelled branches and back edges; captions are spoken sentences, not "X: value" pairs.
    static let flowchartChartLine = "A flowchart is the chart that the case runs through, not a list of what "
        + "happened to the case. Draw each step and each check once. When the case passes a step or a check again "
        + "(a repeat, a loop, a count that goes up), draw one `FlowEdge` back to that node, and let a later "
        + "`Frame` light it again; never draw one node for each pass (\"pass 1\", \"pass 2\"). Each check is a "
        + "`FlowNode` with shape \"decision\" and a question for its label. It has one `FlowEdge` out for each "
        + "answer that the idea has (the way on, the way back round, the way to stop), and each of these edges "
        + "carries its answer (\"yes\", \"no\", or the value that picks it). Put the values that change on each "
        + "pass in the `Frame` readout, for the island to show. The caption is spoken: follow the one case through "
        + "with the example's own numbers, say each check as a question and its answer as the consequence, in "
        + "short spoken sentences, and never read out a label or an \"X: value\" pair. For example, from a "
        + "greenhouse heater: \"It reads 16 °C. Is that below 18? Yes, so the heater comes on.\""

    /// The example writer's record can be a straight path with no check; the author takes its values and draws the chart.
    static let flowchartExampleLine = "When the example above is a straight path with no check, take its values "
        + "for the walk, but draw the steps and the checks of the idea as the flowchart lines above say. Do not "
        + "copy a straight path as the `Flow`."

    /// The island refuses a one-`Frame` `Loop`; the repair pass asks again when it happens.
    static let loopFramesLine = "A `Loop` has at least two `Frame`s, one per step, in the order the steps happen. "
        + "If the example has only one step, it is not a walk: write the figure on its own, with no `Loop`."

    /// The one figure the walk's `Loop` plays for a main way Bicycle chose. `nil` where either figure may do.
    static func figureLine(_ way: Decide.ExplainWay) -> String? {
        switch way {
        case .sequence:
            "Figure: the `Loop` plays one `Sequence` (one participant per party, one `SequenceMessage` per message, "
                + "top to bottom). Do not draw a `Flow` for this walk."
        case .swimlane:
            "Figure: the `Loop` plays one `Sequence` whose participants are the roles (one lane each); a hand-off "
                + "is a `SequenceMessage` from one role to the next. Do not draw a `Flow` for this walk."
        case .structure, .pipeline, .causeChain, .stateMachine:
            "Figure: the `Loop` plays one `Flow`. Do not draw a `Sequence` for this walk."
        // Every way the chooser can pick has its figure.
        case .flowchart:
            "Figure: the `Loop` plays one `Flow` drawn as a flowchart: a `FlowNode` with shape \"start\" where it "
                + "begins and shape \"end\" where it stops, shape \"decision\" for each question (a diamond), and "
                + "each `FlowEdge` out of a decision has its answer (\"yes\", \"no\") as its `carries`; a `FlowEdge` "
                + "has no label of its own. Skip detail and tone with \"\" and null: "
                + "`FlowNode(\"q\", \"Cached?\", \"\", null, \"decision\")`. Each "
                + "`Frame` lights one step and the answer taken. Do not draw a `Sequence` for this walk."
        case .timeline:
            "Figure: one `Timeline(items, lanes, unit, title)`, not a `Loop`: one lane per actor (for a log, trace "
                + "or session: each person, service, process or agent; never one lane for "
                + "everything), `unit` the clock's unit, a `TimelineSpan(lane, label, start, end, kind)` for each "
                + "stretch of time and a `TimelineEvent(lane, label, at, kind)` for each moment, both listed in "
                + "`items`. Times read from a log or trace are clock strings exactly as the log gives them "
                + "(\"15:56:37\"), and then `unit` names the time zone; never pack a clock time into a number such "
                + "as 155637. `kind` (deploy, config, alert, call, wait, error or neutral) says what the mark is, "
                + "not who did it; leave it neutral when none fits. With clock times, a span with end null is still running. "
                + "Place only times the material states; where a time is not stated, leave the item out and say "
                + "so in a `Callout(\"warning\", ...)`."
        case .schema:
            "Figure: one `Flow` as an entity diagram, not a `Loop`: one `FlowNode` with shape \"store\" per table "
                + "or record type (`FlowNode(id, label, detail, null, \"store\")`), its `detail` the key fields, and "
                + "one `FlowEdge` per reference whose `carries` is "
                + "the cardinality and the key, such as \"one to many, by customer_id\". Draw only tables and "
                + "references the material names."
        case .dataFlow:
            "Figure: the `Loop` plays one `Flow` of where the data goes: one `FlowNode` per part that reads, changes "
                + "or stores it (shape \"store\" where it is kept), and each `FlowEdge`'s `carries` names what "
                + "travels at that hop (\"the password, hashed\"). When input from outside the system (a person's "
                + "input, an upload, a webhook) crosses into parts that trust it, put those parts in one `FlowGroup` "
                + "with kind \"trust\". Each `Frame` follows the data one hop. Do not draw a `Sequence` for this walk."
        case .saidVsBuilt:
            "Figure: one `Variants` with names [\"Plan\", \"Built\"] holding two `Flow`s that use the same ids, not "
                + "a `Loop`. Mark every node and edge with `change`: the Plan `Flow` uses same or removed, the Built "
                + "`Flow` uses same, added or changed. Take the plan from what the material says was planned or said, "
                + "and the built figure from what it shows was built."
        case .chart:
            "Figure: one `Chart(kind, x, y, series, marks, title)`, not a `Loop`: kind line, bar, scatter or area; "
                + "x and y are {label, unit}, and both are numbers; each series is `ChartSeries(name, [[x, y], ...])`; "
                + "a `ChartMark(axis, value, label)` marks a stated limit or target. Plot only numbers the material "
                + "states, with what varied on one axis and what was measured on the other. When what varied is a "
                + "list of names, draw a `BarChart` in place of the `Chart`, with each name's sample size in its "
                + "`counts`, never in the name. Say what is measured and where the numbers come from, and the time they "
                + "cover when the material states it (\"from the clinic's intake log, 1-7 March\"); name only a "
                + "source or a time the material has. Never "
                + "call a value over fewer than about 20 samples a percentile or a mean: show the largest value or "
                + "each value, with n. If the material holds no "
                + "measured numbers, write no chart and say so in a `Callout(\"warning\", ...)`."
        default:
            nil
        }
    }

    /// What one support piece is, beside the walk of the same process.
    static func supportLine(_ way: Decide.ExplainWay) -> String {
        switch way {
        case .code:
            "code, beside a step-by-step walk of the same process. Write one `CodeBlock` with the process as "
                + "pseudocode, one statement per line, so a walk step can name its line number (line 1 is the "
                + "first line)."
        case .comparison:
            "comparison, beside a step-by-step walk of the same process. Write one `Variants` that runs every "
                + "variant over the same concrete example, one figure per variant."
        case .analogy:
            "analogy, beside a step-by-step walk of the same process. Write one short everyday analogy that maps "
                + "each part of the process to a familiar thing, and say where the analogy stops fitting."
        default:
            ""
        }
    }

    /// A purpose below this share is left out of the `Purposes` line.
    static let purposeFloor = 0.05
    /// A named format counts only as Jev's top answer at this confidence.
    static let namedFormatFloor = 0.5

    public func block(facts: ContentFacts) -> String {
        var lines: [String] = []
        let purposes = (presentation?.purposes ?? []).filter { $0.share >= Self.purposeFloor }
        if !purposes.isEmpty {
            lines.append("Purposes (from Jev, share of people asking this): "
                         + purposes.map { "\(Self.label($0.purpose)) \(Self.decimal($0.share))" }
                             .joined(separator: " · "))
        }
        let format = namedFormat
        if presentation?.namedFormat != nil {
            lines.append("Named format: \(format?.rawValue ?? JevAnswers.NamedFormat.none.rawValue)")
        }
        if format == nil, let suggested = presentation?.suggestedFormat {
            lines.append("Suggested picture (not asked for; use it if it fits): \(suggested.rawValue)")
        }
        if let need = presentation?.explanationNeed {
            lines.append("Explanation need: \(Int(min(max(need, 0), 4).rounded())) of 4")
        }
        if let exact = presentation?.exactValues {
            lines.append("Exact values needed: \(Self.decimal(exact))")
        }
        if let images = presentation?.needsImages {
            lines.append("Images wanted: \(Self.decimal(images))")
        }
        lines.append("Facts (counted by code): items \(facts.items) · links \(facts.links.count)"
                     + " · numbers with units \(facts.numbersWithUnits)"
                     + " · ordered steps \(facts.orderedSteps ? "yes" : "no")")
        var mandatory: [String] = []
        if let format {
            mandatory.append(format == .links ? "the person asked for links" : "the person asked for a \(format.rawValue)")
        }
        if let named = carriedNamedPicture, named != format?.rawValue {
            mandatory.append("the person asked for a \(named)")
        }
        if !facts.links.isEmpty { mandatory.append("each item with a link carries its link") }
        if recipe != nil, !mandatoryAnchors.isEmpty {
            mandatory.append("the sections " + mandatoryAnchors.map { "Part(\"\($0)\", [...])" }
                .joined(separator: ", "))
        }
        lines.append("Mandatory: " + (mandatory.isEmpty ? "none" : mandatory.joined(separator: "; ")))
        lines += explanationLines.filter { !$0.isEmpty }
        lines += planLines
        return lines.joined(separator: "\n")
    }

    /// Its presence means a recipe is given, so house rule 9 is not sent in full.
    static let recipeLead = "Presentation skill: "

    /// The recipe decides the sections; the plan holds the facts.
    var planLines: [String] {
        guard let skill = recipe else { return [] }
        // "Answer now, go deeper": the general plan has its own lines.
        if let lines = twoWayPlanLines { return lines }
        var lines = ["\(Self.recipeLead)\(skill.tag). Follow its island recipe below. It replaces house rule 9 "
                     + "and decides the sections, and which of them come first. The house rules still hold for "
                     + "everything the recipe does not cover."]
        let anchors = deepDive ? skill.presentation.deepDiveSections : skill.sectionAnchors
        if !anchors.isEmpty {
            lines.append("Wrap each top-level section as `Part(\"<anchor>\", [...])`: the first argument is the "
                         + "anchor string exactly as the recipe writes it, the second is the array of the section's "
                         + "blocks. Put the Part statements in `root` in the order the recipe gives. Anchors: "
                         + anchors.joined(separator: ", ") + ".")
        }
        if !skill.components.isEmpty {
            lines.append("Components this skill uses: " + skill.components.joined(separator: ", ") + ".")
        }
        if let visuals = Self.visualsLines(skill, plan: plan) { lines.append(visuals) }
        if deepDive {
            lines.append("Island recipe (deep-dive island):\n" + (skill.presentation.prompt("deep_dive_island") ?? ""))
            if let deepDiveAnswers, !deepDiveAnswers.isEmpty {
                lines.append("The queued questions and the answers of the deep run:\n" + deepDiveAnswers)
            }
        } else {
            lines.append("Island recipe (island.md):\n" + skill.islandRecipe.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // With no plan yet, the recipe sizes the island by Decide's depth.
        if plan == nil, let depth = presentation?.depth {
            lines.append("Depth: \(depth). Write the island at this depth, as the recipe says for it.")
        }
        if let whiteboardSection, !isCompanion {
            lines.append("The example of #" + whiteboardSection + " is drawn and walked on the whiteboard beside this "
                         + "island this turn. Write #" + whiteboardSection + " as one Prose that points at the "
                         + "whiteboard in a sentence or two; write no Loop, Variants, Flow or walk for it. Write "
                         + "every other section the recipe asks for as usual.")
        }
        if rewritesOnlySections, replacesSections, let sections, !sections.isEmpty {
            // The end of a pack's deep run that fills its island.
            let named = sections.map { "#" + $0 }.joined(separator: ", ")
            lines.append("The background agent has finished. Rewrite the sections " + named + " IN PLACE from the "
                         + "plan below and the agent's report: keep each Part anchor and the statement ids of the "
                         + "blocks you keep, and replace their content. Keep every other statement as it is. Add no "
                         + "section and no answer at the end.")
        } else if rewritesOnlySections, let sections, !sections.isEmpty {
            let named = sections.map { "#" + $0 }.joined(separator: ", ")
            lines.append("The background agent is still working and has filled part of its plan. Rewrite ONLY the "
                         + "sections " + named + " IN PLACE from the plan below: keep each Part anchor and the "
                         + "statement ids of the blocks you keep, and replace their content. Keep every other "
                         + "section and every other statement exactly as it is. Add no section and no answer at "
                         + "the end.")
        } else if let sections, !sections.isEmpty {
            let named = sections.map { "#" + $0 }.joined(separator: ", ")
            if isCompanion {
                // A companion is written once; a promised second pass made the author write every section.
                lines.append(Self.companionLead + "write the header and only the sections " + named + ", in the "
                             + "recipe's order. This is the whole island: no other pass adds to it. The example and "
                             + "its walk are on the whiteboard beside this island: write no Loop, no Flow and no "
                             + "walk of the example here; such a block is dropped.")
                // With no record the author must not be told to copy facts Bicycle never gave.
                if exampleRecord == nil {
                    let layers = sections.filter { $0 != "questions" }.map { "#" + $0 }.joined(separator: ", ")
                    lines.append("Bicycle has no recorded facts of this example. Write " + layers + " anyway, from "
                                 + "what you know, over the example the conversation describes: use its values and "
                                 + "labels, and give every part the recipe asks for in each section. Never leave a "
                                 + "requested section out, and never write #example.")
                }
            } else if addsSections {
                lines.append(Self.passLead + "this is the second pass. The island already has its header and its "
                             + "first sections. Add only the sections " + named + ", in the recipe's order, after "
                             + "the sections already there. Do not change, repeat or remove what is already there. "
                             + "Omit a section the plan gives no material for.")
            } else {
                lines.append(Self.passLead + "this is the first pass. Write the header and only the sections "
                             + named + ", in the recipe's order. Do not write any other section: a second pass "
                             + "adds them to the end of this island.")
            }
        }
        // The companion copies the record's facts so its figure cannot contradict the walk.
        if let exampleRecord {
            lines.append(exampleRecord.factsBlock + "\nUse only these states; never recompute them. Name a step by its "
                         + "title, and the items by their labels.")
        }
        if let plan {
            lines.append("Explanation plan (JSON, from the research run; the facts come only from it and the report):\n"
                         + plan.json)
            if !plan.missing.isEmpty {
                lines.append("The plan lacks: " + plan.missing.joined(separator: ", ")
                             + ". Omit those sections; do not invent their content.")
            }
        } else {
            if let withoutPlan = skill.presentation.prompt("island_without_plan") { lines.append(withoutPlan) }
            if let material = recipeMaterial?.trimmingCharacters(in: .whitespacesAndNewlines), !material.isEmpty {
                lines.append("Diff (from the host's API):\n" + Self.capped(material))
            }
        }
        if let fieldStatus, !fieldStatus.isEmpty {
            if plan == nil {
                lines.append("This is the quick answer, written now from the context and the voice's reply. A "
                             + "background agent checks the plan's fields, and each one it writes fills its section "
                             + "of this island later.")
            }
            lines.append(fieldStatus)
        }
        if let changeMapIsland, let section = skill.presentation.map?.section {
            lines.append("The \(skill.presentation.map?.data ?? "map") island for this subject: `\(changeMapIsland)`. "
                         + "Write the `#\(section)` section and point the reader to it.")
        }
        return lines
    }

    /// The most diff text the author is given.
    public static let materialLimit = 60_000

    static func capped(_ text: String) -> String {
        text.count > materialLimit ? String(text.prefix(materialLimit)) + "\n… (the diff goes on)" : text
    }

    /// The section anchors the island must carry, from the recipe's skill.
    var mandatoryAnchors: [String] {
        if deepDive { return [] }
        let all = recipe?.mandatoryAnchors ?? []
        guard let sections else { return all }
        return all.filter(sections.contains)
    }

    static let passLead = "Two-pass island: "
    static let companionLead = "Companion island, one pass: "

    /// Strips every block that redraws the example (each `Loop`, `Flow`, the walk anchor's `Part`) and their ids from lists. Returns the text and the dropped ids.
    public static func companionFiltered(_ text: String, walkAnchor: String?,
                                         keepOnly: Set<String>? = nil) -> (text: String, dropped: [String]) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var byID: [String: String] = [:]
        for line in lines { if let id = OpenUILang.statementID(of: line), byID[id] == nil { byID[id] = line } }
        func call(_ line: String) -> String {
            guard let equals = line.firstIndex(of: "=") else { return "" }
            return line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        }
        var roots = Set<String>()
        for (id, line) in byID where id != "root" {
            let expression = call(line)
            if expression.hasPrefix("Loop(") || expression.hasPrefix("Flow(") { roots.insert(id) }
            if let walkAnchor, expression.hasPrefix("Part(\"\(walkAnchor)\"") { roots.insert(id) }
            // Sections the plan did not ask for go too.
            if let keepOnly, expression.hasPrefix("Part(\""),
               let anchor = expression.dropFirst(6).split(separator: "\"").first.map(String.init),
               !keepOnly.contains(anchor) { roots.insert(id) }
        }
        guard !roots.isEmpty else { return (text, []) }
        // What the dropped blocks hold, unless a kept block names it too.
        func references(_ id: String) -> Set<String> {
            OpenUILang.referencedIDs(in: byID[id] ?? "").filter { byID[$0] != nil }
        }
        var dropped = roots
        var frontier = Array(roots)
        while let next = frontier.popLast() {
            for child in references(next) where !dropped.contains(child) {
                let keptParents = byID.keys.filter { !dropped.contains($0) && references($0).contains(child) }
                if keptParents.isEmpty, child != "root" {
                    dropped.insert(child)
                    frontier.append(child)
                }
            }
        }
        let kept = lines.compactMap { line -> String? in
            if let id = OpenUILang.statementID(of: line), dropped.contains(id) { return nil }
            return removingListReferences(dropped, from: line)
        }
        return (kept.joined(separator: "\n"), dropped.sorted())
    }

    /// Text in string literals is never touched.
    static func removingListReferences(_ ids: Set<String>, from line: String) -> String {
        guard OpenUILang.statementID(of: line) != nil,
              !OpenUILang.referencedIDs(in: line).isDisjoint(with: ids) else { return line }
        var out = ""
        var token = ""
        var quoted = false
        var escaped = false
        var droppedLast = false
        func flush() {
            guard !token.isEmpty else { return }
            if ids.contains(token) {
                // Drop the identifier and the comma (and spaces) before it.
                while let last = out.last, last == " " { out.removeLast() }
                if out.last == "," { out.removeLast() } else { droppedLast = true }
            } else {
                if droppedLast {
                    // The dropped id led its list: drop the separator after it.
                    while let last = out.last, last == " " { out.removeLast() }
                    if out.last == "," { out.removeLast() }
                }
                droppedLast = false
                out += token
            }
            token = ""
        }
        for character in line {
            if quoted {
                out.append(character)
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { quoted = false }
                continue
            }
            if character.isLetter || character.isNumber || character == "_" {
                token.append(character)
                continue
            }
            flush()
            if character == "\"" { quoted = true; droppedLast = false }
            if droppedLast, character == "," { droppedLast = false; continue }
            if character == "]" || character == ")" { droppedLast = false }
            out.append(character)
        }
        flush()
        return out
    }


    /// Jev's top answer at the floor, and not `none`.
    var namedFormat: JevAnswers.NamedFormat? {
        guard let choice = presentation?.namedFormat, choice.confidence >= Self.namedFormatFloor,
              choice.value != .none else { return nil }
        return choice.value
    }

    /// `[canvas island-plan] author instructions id=<island> Purposes (…): … | Named format: … | …`.
    public static func traceLine(_ block: String, islandID: String, source: String) -> String {
        "[canvas island-plan] author instructions id=\(islandID) source=\(source) "
            + block.split(separator: "\n").joined(separator: " | ")
    }

    static func label(_ purpose: JevAnswers.Purpose) -> String {
        switch purpose {
        case .getOneFact: "get one fact"
        case .openOrAct: "open or act on items"
        case .followProcess: "follow a process"
        case .compareSelect: "compare and select"
        case .understandConcept: "understand a concept"
        case .seeThing: "see the thing itself"
        case .findOnBoard: "find something on the board"
        case .changeBoard: "change the board"
        }
    }

    static func decimal(_ value: Double) -> String {
        String(format: "%.2f", value)
    }
}

/// The `Mandatory` parts code can check on a finished document: the named format, item links, recipe anchors and the walk's figure.
public struct MandatoryParts: Sendable, Equatable {
    public var format: JevAnswers.NamedFormat?
    /// The agent's full records and its facts rows.
    public var links: [String]
    /// Each written as `Part("<anchor>", [...])`.
    public var anchors: [String] = []
    /// The main way whose figure the walk must use.
    public var figure: Decide.ExplainWay?

    public init(format: JevAnswers.NamedFormat?, links: [String], anchors: [String] = [],
                figure: Decide.ExplainWay? = nil) {
        self.figure = figure
        self.format = format
        self.links = links
        self.anchors = anchors
    }

    public var isEmpty: Bool { format == nil && links.isEmpty && anchors.isEmpty && figure == nil }

    /// The repair when the island drew the chosen way with the wrong block. `nil` when right or when there is no figure to judge.
    static func wrongFigure(_ piece: Decide.ExplainWay, components: Set<String>, document: String) -> Missing? {
        func missing(_ repair: String, _ spoken: String) -> Missing {
            Missing(repair: repair, spoken: spoken, trace: "figure:\(piece.rawValue)")
        }
        switch piece {
        case .flowchart where components.contains("Flow") && !document.contains("\"decision\""):
            return missing("This walk is a flowchart: give each question its `FlowNode` shape \"decision\" "
                           + "(`FlowNode(id, label, \"\", null, \"decision\")`), and set the `carries` of each "
                           + "`FlowEdge` out of it to its answer (\"yes\", \"no\").", "the flowchart's decisions")
        case .timeline where components.contains("Loop") && !components.contains("Timeline"):
            return missing("This picture is a timeline: draw one `Timeline(items, lanes, unit, title)` of "
                           + "`TimelineSpan(lane, label, start, end, kind)` and `TimelineEvent(lane, label, at, kind)` "
                           + "on one clock with its unit (clock strings and the time zone for times from a log), "
                           + "one lane per actor, not a `Loop`.", "the timeline")
        case .saidVsBuilt where components.contains("Flow") && !components.contains("Variants"):
            return missing("This picture compares what was planned with what was built: put the two `Flow`s in one "
                           + "`Variants` named [\"Plan\", \"Built\"], each node and edge marked with `change`.",
                           "the plan beside what was built")
        case .structure, .pipeline, .causeChain, .stateMachine, .schema, .dataFlow, .flowchart:
            guard components.contains("Sequence"), !components.contains("Flow") else { return nil }
            return missing("This picture is a \(piece.rawValue): draw it as one `Flow`, not a `Sequence`.",
                           "the diagram")
        default:
            return nil
        }
    }

    /// Counts statement and inline calls.
    static func calls(of name: String, in document: String) -> Int {
        var count = 0
        var rest = Substring(document)
        while let range = rest.range(of: name + "(") {
            let before = rest[..<range.lowerBound].last
            rest = rest[range.upperBound...]
            if let before, before.isLetter || before.isNumber || before == "_" { continue }
            count += 1
        }
        return count
    }

    static func partAnchors(in document: String) -> Set<String> {
        var found = Set<String>()
        var rest = Substring(document)
        while let range = rest.range(of: "Part(") {
            let before = rest[..<range.lowerBound].last
            rest = rest[range.upperBound...]
            if let before, before.isLetter || before.isNumber || before == "_" { continue }
            let trimmed = rest.drop { $0 == " " }
            guard trimmed.first == "\"" else { continue }
            let anchor = trimmed.dropFirst().prefix { $0 != "\"" }
            found.insert(String(anchor))
        }
        return found
    }

    public struct Missing: Sendable, Equatable {
        public var repair: String
        public var spoken: String
        public var trace: String
        /// The person named this part; only such a part is ever said aloud.
        public var asked = false
    }

    /// Island components that draw a diagram.
    static let figures: Set<String> = ["Flow", "Sequence", "Loop", "Variants", "ChangeMap", "Timeline"]

    static func satisfies(_ format: JevAnswers.NamedFormat, components: Set<String>, document: String) -> Bool {
        switch format {
        case .chart: components.contains { $0.hasSuffix("Chart") }
        case .diagram: !components.isDisjoint(with: figures)
        case .table: components.contains("Table")
        case .preview: !components.isDisjoint(with: ["Image", "ImageBlock", "ImageGallery", "Video"])
        case .links: !openedURLs(in: document).isEmpty
        case .none: true
        }
    }

    /// What `document` lacks; empty when it has every part.
    public func missing(in document: String) -> [Missing] {
        let lines = document.components(separatedBy: "\n")
        var components = Set<String>()
        for line in lines {
            guard let component = Self.component(of: line) else { continue }
            components.insert(component)
        }
        var found: [Missing] = []
        if let format, !Self.satisfies(format, components: components, document: document) {
            found.append(format == .links
                ? Missing(repair: "The person asked for links: put each item's address on the item, a `ListItem` "
                            + "whose action opens it or a link column in the `Table`. " + Self.linkSyntax,
                          spoken: "the links", trace: "links", asked: true)
                : Missing(repair: "The person asked for a \(format.rawValue): the island must contain one.",
                          spoken: "the \(format.rawValue)", trace: format.rawValue, asked: true))
        }
        // A sequence or swimlane walk drawn as a `Flow` is repaired into a `Sequence`.
        if let piece = figure, piece == .sequence || piece == .swimlane,
           components.contains("Loop"), !components.contains("Sequence") {
            found.append(Missing(
                repair: "This walk is a \(piece.rawValue): the `Loop` must play one `Sequence` (one participant per "
                    + "party, one `SequenceMessage` per message), not a `Flow`. Rewrite the figure and its frames.",
                spoken: "the sequence diagram", trace: "figure:\(piece.rawValue)"))
        }
        // A figure drawn with the wrong block is repaired.
        if let piece = figure, let wrong = Self.wrongFigure(piece, components: components, document: document) {
            found.append(wrong)
        }
        // The island refuses a `Loop` with fewer than two `Frame`s; checked only while writing a walk.
        let loops = Self.calls(of: "Loop", in: document)
        if figure != nil, loops > 0, Self.calls(of: "Frame", in: document) < 2 * loops {
            found.append(Missing(
                repair: "Each `Loop` needs at least two `Frame`s, one per step of the walk; the island refuses a "
                    + "`Loop` with one. Write a `Frame` for every step, or, if there is only one step, write the "
                    + "figure on its own without the `Loop`.",
                spoken: "the steps of the walk", trace: "loop_frames"))
        }
        let dangling = FlowArrows.dangling(in: document)
        if !dangling.isEmpty {
            found.append(Missing(
                repair: "These `Flow` arrows name a box their own `Flow` does not list: "
                    + dangling.joined(separator: "; ")
                    + ". Point each end at a box in that `Flow`, or add the box to that `Flow`'s nodes.",
                spoken: "the diagram's arrows", trace: "flow_dangling"))
        }
        let parts = Self.partAnchors(in: document)
        let absent = anchors.filter { !parts.contains($0) }
        if !absent.isEmpty {
            found.append(Missing(
                repair: "The skill's recipe makes these sections mandatory, and the island lacks them: "
                    + absent.map { "Part(\"\($0)\", [...])" }.joined(separator: ", ")
                    + ". Write each one as a top-level `Part` with that exact anchor, in the recipe's order.",
                spoken: absent.count == 1 ? "the \(absent[0]) section" : "the \(absent.joined(separator: ", ")) sections",
                trace: "parts:\(absent.joined(separator: "+"))"))
        }
        // A link counts only where the island can open it; an action-typed Table cell opens nothing.
        let opened = Set(Self.openedURLs(in: document).map(Self.bare))
        let unlinked = links.filter { !opened.contains(Self.bare($0)) }
        if !unlinked.isEmpty {
            found.append(Missing(
                repair: "These items' addresses are not on the items (only in `Evidence`, or nowhere): "
                    + unlinked.joined(separator: ", ")
                    + ". Put each on its item: a `ListItem` whose action opens it, or a link column in the `Table`. "
                    + Self.linkSyntax,
                spoken: unlinked.count == 1 ? "the link on one item" : "the links on \(unlinked.count) items",
                trace: "links_on_items:\(unlinked.count)"))
        }
        return found
    }

    static let linkSyntax = "Write it as `ListItem(<title>, <detail>, null, \"Open\", "
        + "Action([@OpenUrl(\"<address>\")]))` or as a Table cell "
        + "`Button(\"Open\", Action([@OpenUrl(\"<address>\")]))`; any other cell opens nothing."

    /// So `…/item/` and `…/item` are the same item.
    static func bare(_ url: String) -> String {
        var url = url.trimmingCharacters(in: .whitespaces)
        while url.hasSuffix("/") { url.removeLast() }
        return url
    }

    /// Only `@OpenUrl` inside an `Action` handed to a `ListItem` or `Button` renders as a link; table cells, plain text and `Evidence` open nothing.
    static func openedURLs(in document: String) -> [String] {
        let opener: Set<String> = ["ListItem", "Button"]
        var wired: [String] = []
        // URLs in an `Action` that is a statement of its own, by statement.
        var pending: [String: [String]] = [:]
        // Statements named directly as an argument of a ListItem or Button.
        var handed: Set<String> = []
        for line in document.components(separatedBy: "\n") {
            guard let id = OpenUILang.statementID(of: line), let equals = line.firstIndex(of: "=") else { continue }
            var stack: [String] = []
            var token = ""
            func end() {
                defer { token = "" }
                guard let first = token.first, first.isLetter || first == "_",
                      token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return }
                if let callee = stack.last, opener.contains(callee) { handed.insert(token) }
            }
            var characters = line[line.index(after: equals)...].makeIterator()
            while let character = characters.next() {
                switch character {
                case "\"":
                    end()
                    var literal = ""
                    while let next = characters.next(), next != "\"" {
                        if next == "\\", let escaped = characters.next() { literal.append(escaped) }
                        else { literal.append(next) }
                    }
                    let calls = stack.filter { $0 != "[" }
                    guard calls.last == "@OpenUrl" else { continue }
                    let outer = calls.dropLast()
                    guard outer.last == "Action" else { continue }
                    let holder = outer.dropLast().last
                    if let holder {
                        if opener.contains(holder) { wired.append(literal) }
                    } else {
                        pending[id, default: []].append(literal)
                    }
                case "(":
                    stack.append(token)
                    token = ""
                case "[", "{":
                    end()
                    stack.append(String(character))
                case ")", "]", "}":
                    end()
                    _ = stack.popLast()
                case ",", " ", "\t", ":":
                    end()
                default:
                    token.append(character)
                }
            }
            end()
        }
        for (id, urls) in pending where handed.contains(id) { wired.append(contentsOf: urls) }
        return wired
    }

    /// A voice turn has neither, so only its named format is checked.
    static func itemLinks(_ source: AuthoringRunner.Request.Source, records: String) -> [String] {
        var facts = ""
        switch source {
        case let .lookup(brief: _, detail: _, facts: rows, terms: _, units: _,
                         mode: _, promise: _, usualAnswer: _, followUps: _),
             let .work(brief: _, debrief: _, units: _, detail: _, facts: rows, terms: _,
                       mode: _, promise: _, usualAnswer: _, followUps: _),
             let .amend(existingDocument: _, question: _, anchorBlockID: _,
                        material: .lookup(detail: _, facts: rows, terms: _, units: _,
                                          mode: _, promise: _, usualAnswer: _, followUps: _)),
             let .amend(existingDocument: _, question: _, anchorBlockID: _,
                        material: .work(debrief: _, units: _, detail: _, facts: rows, terms: _,
                                        mode: _, promise: _, usualAnswer: _, followUps: _)):
            facts = rows
        default:
            break
        }
        let text = (facts + "\n" + records).replacingOccurrences(of: "\\/", with: "/")
        return ContentFacts.links(in: text)
    }

    /// `[canvas island-plan] check id=<island> passed|failed missing=<parts> round=<1|2>`.
    public static func traceLine(_ missing: [Missing], islandID: String, round: Int) -> String {
        "[canvas island-plan] check id=\(islandID) \(missing.isEmpty ? "passed" : "failed")"
            + " missing=\(missing.isEmpty ? "none" : missing.map(\.trace).joined(separator: ","))"
            + " round=\(round)"
    }

    /// The parts as Canvas says them: "a chart and the links on 2 items".
    /// The parts the person asked for, named for one spoken line; `nil` when none is missing.
    public static func spoken(_ missing: [Missing]) -> String? {
        let parts = missing.filter(\.asked).map(\.spoken)
        guard !parts.isEmpty else { return nil }
        guard parts.count > 1, let last = parts.last else { return parts[0] }
        return parts.dropLast().joined(separator: ", ") + " and " + last
    }

    /// The one line Canvas speaks when a part the person asked for could not be drawn.
    public static func line(_ parts: String) -> String {
        "I couldn't draw \(parts) on the island."
    }

    /// The component a statement line calls: `Table` for `t = Table([...])`.
    static func component(of line: String) -> String? {
        guard OpenUILang.statementID(of: line) != nil, let equals = line.firstIndex(of: "=") else { return nil }
        let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        let name = value.prefix { $0.isLetter || $0.isNumber }
        guard let first = name.first, first.isUppercase, value.dropFirst(name.count).hasPrefix("(") else {
            return nil
        }
        return String(name)
    }
}

extension AuthorInstructions {
    /// Whether `plan` holds a non-empty object or array for `field`.
    static func planHolds(_ field: String, _ plan: PresentationPlan?) -> Bool {
        guard let plan, let object = (try? JSONSerialization.jsonObject(with: Data(plan.json.utf8))) as? [String: Any],
              let value = object[field] else { return false }
        if let map = value as? [String: Any] { return !map.isEmpty }
        if let list = value as? [Any] { return !list.isEmpty }
        return false
    }

    static func visualsLines(_ skill: PresentationSkill, plan: PresentationPlan? = nil) -> String? {
        let visuals = skill.presentation.visuals
        guard !visuals.isEmpty else { return nil }
        var lines = ["Draw these sections in this order of priority. Leave out an optional one with no material."]
        var index = 0
        for slot in visuals where slot.surface == .island {
            index += 1
            let anchor = slot.section ?? slot.role
            let required = switch slot.requiredAt {
            case "always": "required"
            case let depth?: "required at \(depth) depth"
            case nil: "optional"
            }
            var line = "\(index). #\(anchor): \(slot.component ?? "any component") (\(required)), from the plan field `\(slot.field)`"
            if slot.lightsSketch { line += "; its frames light the sketch nodes named by `lights`" }
            lines.append(line + ".")
        }
        for slot in visuals where slot.surface == .sketch {
            let anchor = slot.section ?? skill.presentation.sketch?.section ?? slot.role
            // The sketch is drawn from the plan's field; with no such field the island must not point at an empty sketch.
            if Self.planHolds(slot.field, plan) {
                lines.append("The section #\(anchor) is on the sketch, not the island: write one line that points to it.")
            } else {
                lines.append("The section #\(anchor) belongs on the sketch, and the sketch is not drawn yet: write one"
                             + " line that says it is still being built and comes when the background agent finishes."
                             + " Never write that it is on the sketch.")
            }
        }
        return lines.joined(separator: "\n")
    }
}
