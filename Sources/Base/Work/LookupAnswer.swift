import Foundation

/// The answer in four sizes: spoken, detail, facts (rows) and terms.
/// `facts` is the agent's JSON array as a compact, key-sorted string, to keep `Equatable` and `Sendable`.
public struct LookupAnswer: Sendable, Equatable, Codable {
    /// An absent `mode` decodes as `answer`.
    public enum Mode: String, Sendable, Equatable, CaseIterable, Codable {
        case answer, explanation
    }

    public let spoken: String
    /// The full answer, plain text; the transcript keeps it and follow-ups read it.
    public let detail: String
    public let costUSD: Double?
    /// The CLI's run id; equals `runID` when the pin took. Kept so a mismatch is visible.
    public let sessionID: String?
    /// Compact JSON array of objects. `"[]"` when none, which is normal.
    public let facts: String
    /// Compact JSON array, one full record per item the request was about, at most 50. `"[]"` otherwise.
    public let records: String
    public let terms: [LookupTerm]
    /// Present only when the question was about a specific change; its presence routes the answer to the work spine.
    public let debrief: LookupDebrief?
    /// The agent's report for the screen, in reading order.
    public let units: [LookupUnit]
    /// Optional; unsupported requests degrade to the island's text.
    public let media: LookupRunner.MediaIntent?
    /// Read only from a `preview` key, so Canvas can refuse it visibly.
    public let preview: LookupRunner.Preview?
    /// Absent unless the person asked to build, run, open or show a web artifact.
    public let recipe: ServeRecipe?
    /// `.answer` when the report did not say.
    public let mode: Mode
    /// What the reader can do after the island. Empty outside explanation mode.
    public let promise: String
    /// The common short answer and why it is not enough. Empty outside explanation mode.
    public let usualAnswer: String
    /// Two to four next questions. Empty is a valid answer.
    public let followUps: [String]
    public let memories: [BoardMemory]
    /// `.empty` for an answer written without a report.
    public let report: LookupRunner.ReportFields
    /// Main image per subject, from pages the agent read. Empty unless images were asked for and found.
    public let images: [LookupImage]
    /// "approve" or "revise" from the harness. When nil, `WorkflowVerdict.parse` reads the last `VERDICT:` line of `detail`.
    public let verdict: String?
    /// Prompt tokens including cache reads and writes, for analytics. Nil when the harness did not say.
    public var inputTokens: Int? = nil
    public var outputTokens: Int? = nil
    /// The run's `plan` object as JSON text, when the run had a presentation skill.
    public var plan: String? = nil
    /// The skill the plan was made for (`code-change@1`).
    public var planSkill: String? = nil
    public var planMissing: [String] = []
    /// The board's Markdown chat reply, written when no island or whiteboard shows the result.
    public var chatReply: String? = nil

    public init(spoken: String, detail: String, costUSD: Double? = nil, sessionID: String? = nil,
                facts: String = "[]", records: String = "[]", terms: [LookupTerm] = [], debrief: LookupDebrief? = nil,
                units: [LookupUnit] = [], media: LookupRunner.MediaIntent? = nil, preview: LookupRunner.Preview? = nil,
                recipe: ServeRecipe? = nil,
                mode: Mode = .answer, promise: String = "", usualAnswer: String = "",
                followUps: [String] = [], memories: [BoardMemory] = [],
                report: LookupRunner.ReportFields = .empty, images: [LookupImage] = [],
                verdict: String? = nil) {
        self.images = images
        self.verdict = verdict
        self.spoken = spoken
        self.detail = detail
        self.costUSD = costUSD
        self.sessionID = sessionID
        self.facts = facts
        self.records = records
        self.terms = terms
        self.debrief = debrief
        self.units = units
        self.media = media
        self.preview = preview
        self.recipe = recipe
        self.mode = mode
        self.promise = promise
        self.usualAnswer = usualAnswer
        self.followUps = followUps
        self.memories = memories
        self.report = report
    }
}

/// A real image from a page the agent read (og:image or lead image), never a made-up one.
public struct LookupImage: Codable, Sendable, Equatable {
    /// Direct https address of the image file.
    public let url: String
    public let shows: String
    public let source: String

    public init(url: String, shows: String, source: String) {
        self.url = url
        self.shows = shows
        self.source = source
    }
}

/// A word the answer used and its explanation, from the agent that knows what it meant here.
public struct LookupTerm: Codable, Sendable, Equatable {
    public let term: String
    public let explanation: String

    public init(term: String, explanation: String) {
        self.term = term
        self.explanation = explanation
    }
}

/// A change, explained in the order it has to be read; `changes` is in causal order and never re-sorted.
/// Its presence routes authoring to `.work` instead of `.lookup`.
public struct LookupDebrief: Sendable, Equatable, Codable {
    /// `hunk` is real unified-diff text (`@@` line, then ` `, `+`, `-` lines) because `Diff` renders it.
    public struct Change: Sendable, Equatable, Codable {
        public let file: String
        public let why: String
        public let hunk: String

        public init(file: String, why: String, hunk: String) {
            self.file = file
            self.why = why
            self.hunk = hunk
        }
    }

    /// Same four fields as the island's `SequenceMessage`, which it becomes.
    public struct Message: Sendable, Equatable, Codable {
        public let from: String
        public let to: String
        public let label: String
        public let duration: String

        public init(from: String, to: String, label: String, duration: String) {
            self.from = from
            self.to = to
            self.label = label
            self.duration = duration
        }
    }

    /// `detail` is the optional muted second line the island's `FlowNode` draws.
    public struct Node: Sendable, Equatable, Codable {
        public let id: String
        public let label: String
        public let detail: String?

        public init(id: String, label: String, detail: String? = nil) {
            self.id = id
            self.label = label
            self.detail = detail
        }
    }

    /// `carries` is what moves between the two `Node` ids.
    public struct Edge: Sendable, Equatable, Codable {
        public let from: String
        public let to: String
        public let carries: String

        public init(from: String, to: String, carries: String) {
            self.from = from
            self.to = to
            self.carries = carries
        }
    }

    /// Time between parties, or what moves where. Structure belongs to the sketch, never the island.
    public enum Figure: Sendable, Equatable {
        case sequence(participants: [String], messages: [Message])
        case flow(nodes: [Node], edges: [Edge])
    }

    /// One thing a review found. `line` is nil for a whole-file finding; a made-up line is worse than none.
    public struct Finding: Sendable, Equatable, Codable {
        /// Maps to `TaggedItem` tag and tone; a fifth severity would have no island colour.
        public enum Severity: String, Sendable, Equatable, Codable {
            case high, medium, low, info
        }

        public let severity: Severity
        public let file: String
        public let line: Int?
        public let finding: String

        public init(severity: Severity, file: String, line: Int? = nil, finding: String) {
            self.severity = severity
            self.file = file
            self.line = line
            self.finding = finding
        }
    }

    /// A decision and the alternatives passed over. `alternatives` may be empty; each alternative needs a `whyNot`.
    public struct Decision: Sendable, Equatable, Codable {
        public struct Alternative: Sendable, Equatable, Codable {
            public let alternative: String
            public let whyNot: String

            public init(alternative: String, whyNot: String) {
                self.alternative = alternative
                self.whyNot = whyNot
            }
        }

        public let decision: String
        public let alternatives: [Alternative]

        public init(decision: String, alternatives: [Alternative] = []) {
            self.decision = decision
            self.alternatives = alternatives
        }
    }

    public let background: String
    public let goal: String
    /// In causal order; never re-sorted downstream. Empty for a read-only run.
    public let changes: [Change]
    /// Absent when there is no time or movement to show.
    public let figure: Figure?
    public let verified: [String]
    /// Empty is an answer; the document says so instead of dropping the section.
    public let notVerified: [String]
    public let findings: [Finding]
    /// Empty for a read-only run.
    public let didDo: [String]
    /// Filled by read-only runs too: choosing where to look is a decision.
    public let decisions: [Decision]
    public let openQuestions: [String]
    /// `true` only when the agent believes the questions are fully answered. Never `false`, so older debriefs decode.
    public let complete: Bool?

    /// Filled sections in declaration order with counts, for the Debug panel's transfer record.
    public var sectionsPresent: [String] {
        var sections: [String] = []
        if !background.isEmpty { sections.append("background") }
        if !goal.isEmpty { sections.append("goal") }
        if !changes.isEmpty { sections.append("changes \(changes.count)") }
        if figure != nil { sections.append("figure") }
        if !verified.isEmpty { sections.append("verified \(verified.count)") }
        if !notVerified.isEmpty { sections.append("notVerified \(notVerified.count)") }
        if !findings.isEmpty { sections.append("findings \(findings.count)") }
        if !didDo.isEmpty { sections.append("didDo \(didDo.count)") }
        if !decisions.isEmpty { sections.append("decisions \(decisions.count)") }
        if !openQuestions.isEmpty { sections.append("openQuestions \(openQuestions.count)") }
        return sections
    }

    public init(background: String, goal: String, changes: [Change] = [],
                figure: Figure? = nil, verified: [String] = [], notVerified: [String] = [],
                findings: [Finding] = [], didDo: [String] = [], decisions: [Decision] = [],
                openQuestions: [String] = [], complete: Bool? = nil) {
        self.background = background
        self.goal = goal
        self.changes = changes
        self.figure = figure
        self.verified = verified
        self.notVerified = notVerified
        self.findings = findings
        self.didDo = didDo
        self.decisions = decisions
        self.openQuestions = openQuestions
        self.complete = complete
    }
}

/// One thing the person should see, with the data to draw it. Flat, not an enum: `kind` says which fields to read.
public struct LookupUnit: Sendable, Equatable, Codable {
    /// Each kind names an existing island component; the parser drops unknown kinds.
    public enum Kind: String, Sendable, Equatable, CaseIterable, Codable {
        case claim, structure, sequence, steps, table, chart, term, caveat, loop, world
    }

    /// One frame of a `loop`. Ids are the figure's; an id that names nothing counts as an island error.
    public struct Frame: Sendable, Equatable, Codable {
        public let caption: String
        public let litNodes: [String]
        /// `"from>to"` pairs.
        public let litEdges: [String]
        /// e.g. `"t = 48 ms"`, or `""`.
        public let readout: String
        /// What is in flight at this frame, as data, or `""`.
        public let carries: String

        public init(caption: String, litNodes: [String] = [], litEdges: [String] = [],
                    readout: String = "", carries: String = "") {
            self.caption = caption
            self.litNodes = litNodes
            self.litEdges = litEdges
            self.readout = readout
            self.carries = carries
        }
    }

    /// One named state of this unit's figure, sharing its ids so the reader can switch and compare.
    public struct Variant: Sendable, Equatable, Codable {
        /// The switch label, in the reader's words.
        public let name: String
        public let nodes: [LookupDebrief.Node]
        public let edges: [LookupDebrief.Edge]
        public let participants: [String]
        public let messages: [LookupDebrief.Message]
        public let frames: [Frame]

        public init(name: String, nodes: [LookupDebrief.Node] = [], edges: [LookupDebrief.Edge] = [],
                    participants: [String] = [], messages: [LookupDebrief.Message] = [],
                    frames: [Frame] = []) {
            self.name = name
            self.nodes = nodes
            self.edges = edges
            self.participants = participants
            self.messages = messages
            self.frames = frames
        }
    }

    /// What kind of information the unit is, as against `Kind`. An unknown string costs the unit its shape only.
    public enum Shape: String, Codable, Sendable, Equatable, CaseIterable {
        case stages, parameter, alternatives, elapsed, structure, exchange, properties, removal
    }

    /// What licenses a scenario relationship: evidence, not subject matter.
    public enum ScenarioBasis: String, Codable, Sendable, Equatable, CaseIterable {
        case observed, sourced, illustrative
    }

    /// Optional chart for a scenario; the renderer decides how to draw it.
    public struct WorldChart: Sendable, Equatable, Codable {
        public let inputID: String
        public let readoutIDs: [String]

        public init(inputID: String, readoutIDs: [String]) {
            self.inputID = inputID
            self.readoutIDs = readoutIDs
        }
    }

    public let kind: Kind
    /// For `term`, the word itself.
    public let title: String
    /// Text of `claim`, `caveat` and `term`. Empty for array-based kinds.
    public let body: String
    /// `path:line`, or `path` for a whole file.
    public let evidence: [String]
    public let whyShown: String
    public let nodes: [LookupDebrief.Node]
    public let edges: [LookupDebrief.Edge]
    public let participants: [String]
    public let messages: [LookupDebrief.Message]
    public let items: [String]
    /// For a chart: the label column and the series name.
    public let columns: [String]
    /// For a chart each row is `[label, number]`, the number already a string.
    public let rows: [[String]]
    /// `nil` when not said or not one of the eight.
    public let shape: Shape?
    /// One concrete run in prose: the request, where its trace is, and the real values read. `nil` if none.
    public let instance: String?
    /// What this unit's picture simplifies away.
    public let leavesOut: String?
    /// `loop` only: the title (not index) of the `structure` or `sequence` unit whose figure the frames play over.
    public let figure: String?
    public let frames: [Frame]
    /// Two to four named states of this figure. Empty for a one-state figure.
    public let variants: [Variant]

    /// One knob of a `world` unit. `id` is the key the function reads; a world whose ids and function disagree is dropped.
    public struct WorldInput: Sendable, Equatable, Codable {
        public let id: String
        public let label: String
        public let min: Double
        public let max: Double
        public let step: Double
        /// Observed or declared illustrative baseline.
        public let value: Double
        /// `""` when unitless.
        public let unit: String

        public init(id: String, label: String, min: Double, max: Double,
                    step: Double, value: Double, unit: String = "") {
            self.id = id
            self.label = label
            self.min = min
            self.max = max
            self.step = step
            self.value = value
            self.unit = unit
        }
    }

    /// A number a `world` reports back. `{id}` in the figure's text is substituted live.
    public struct WorldReadout: Sendable, Equatable, Codable {
        public let id: String
        public let label: String
        public let unit: String

        public init(id: String, label: String, unit: String = "") {
            self.id = id
            self.label = label
            self.unit = unit
        }
    }

    /// A question asked before this unit is shown, for a number the reader likely has wrong. At most one per report.
    public struct Predict: Sendable, Equatable, Codable {
        public let question: String
        public let choices: [String]
        /// Spelled exactly as in `choices`.
        public let answer: String
        public let why: String

        public init(question: String, choices: [String], answer: String, why: String) {
            self.question = question
            self.choices = choices
            self.answer = answer
            self.why = why
        }
    }

    public let predict: Predict?

    public let inputs: [WorldInput]
    public let readouts: [WorldReadout]
    /// `world` only: the body of a pure JavaScript function from inputs to readouts, run in a sandbox.
    public let function: String
    /// `world` only. `nil` must not be promoted into a new scenario.
    public let basis: ScenarioBasis?
    public let assumptions: [String]
    public let summary: String
    /// `world` only: a chart declaration, never a topic route.
    public let chart: WorldChart?

    /// Prose around the unit's figure, up to about 120 words. Distinct from `body`. Empty outside explanation mode.
    public let prose: String
    /// One directive naming the control and what to watch. Empty when nothing to operate.
    public let tryThis: String
    /// What the reader still cannot do, which the next unit answers. Empty on the last unit.
    public let handOff: String

    public init(kind: Kind, title: String, body: String = "", evidence: [String] = [],
                whyShown: String = "", nodes: [LookupDebrief.Node] = [], edges: [LookupDebrief.Edge] = [],
                participants: [String] = [], messages: [LookupDebrief.Message] = [],
                items: [String] = [], columns: [String] = [], rows: [[String]] = [],
                shape: Shape? = nil, instance: String? = nil, leavesOut: String? = nil,
                figure: String? = nil, frames: [Frame] = [], predict: Predict? = nil,
                variants: [Variant] = [], inputs: [WorldInput] = [],
                readouts: [WorldReadout] = [], function: String = "",
                basis: ScenarioBasis? = nil, assumptions: [String] = [],
                summary: String = "", chart: WorldChart? = nil,
                prose: String = "", tryThis: String = "", handOff: String = "") {
        self.kind = kind
        self.title = title
        self.body = body
        self.evidence = evidence
        self.whyShown = whyShown
        self.nodes = nodes
        self.edges = edges
        self.participants = participants
        self.messages = messages
        self.items = items
        self.columns = columns
        self.rows = rows
        self.shape = shape
        self.instance = instance
        self.leavesOut = leavesOut
        self.figure = figure
        self.frames = frames
        self.predict = predict
        self.variants = variants
        self.inputs = inputs
        self.readouts = readouts
        self.function = function
        self.basis = basis
        self.assumptions = assumptions
        self.summary = summary
        self.chart = chart
        self.prose = prose
        self.tryThis = tryThis
        self.handOff = handOff
    }
}
