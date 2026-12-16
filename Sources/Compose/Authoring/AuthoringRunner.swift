import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// One authoring job: one tool-less model call that writes an openui-lang document and, on its last line, one sentence to speak.
/// No tools: an advertised tool invites a `tool_use` block instead of a document.
public enum AuthoringRunner {

    public struct Request: Sendable, Equatable {
        public enum Source: Sendable, Equatable {
            /// `units` is the agent's report and, when non-empty, what the document is written from; `detail` is then background.
            case lookup(brief: String, detail: String, facts: String, terms: [LookupTerm],
                        units: [LookupUnit] = [],
                        mode: String = "answer", promise: String = "", usualAnswer: String = "",
                        followUps: [String] = [])
            case work(brief: String, debrief: LookupDebrief,
                      units: [LookupUnit] = [],
                      detail: String = "", facts: String = "[]",
                      terms: [LookupTerm] = [],
                      mode: String = "answer", promise: String = "", usualAnswer: String = "",
                      followUps: [String] = [])
            case followUp(question: String, parentDocument: String, anchorText: String?)
            /// The answer lands inside the existing document after the anchored block; `anchorBlockID` is nil when nothing is anchored.
            case amend(existingDocument: String, question: String, anchorBlockID: String?, material: Material)
            /// A turn the voice already answered; `outline` is its whole reply, so the island expands it rather than writing a new answer.
            case voiceTurn(question: String, outline: String, context: VoiceTurnContext)
        }

        public enum Material: Sendable, Equatable {
            case lookup(detail: String, facts: String, terms: [LookupTerm],
                        units: [LookupUnit] = [],
                        mode: String = "answer", promise: String = "", usualAnswer: String = "",
                        followUps: [String] = [])
            case work(debrief: LookupDebrief, units: [LookupUnit] = [],
                      detail: String = "", facts: String = "[]",
                      terms: [LookupTerm] = [],
                      mode: String = "answer", promise: String = "", usualAnswer: String = "",
                      followUps: [String] = [])
            case voiceTurn(outline: String, context: VoiceTurnContext)
        }

        public let jobID: String
        public let source: Source
        public let systemPrompt: String
        public let model: String
        /// Earlier readers' questions on this change. At most one per block, enforced here: each becomes `<blockID>Asked`, and a duplicate identifier is a hard error in openui-lang.
        public let priorQuestions: [PriorQuestion]
        /// The agent's answer to the author's `NEEDS:` line; nil on every first pass.
        public let needsAnswer: String?
        /// The first pass's document on a NEEDS second pass; the answer is added to it, not written into a new island.
        public let needsBase: String?
        /// The coordinator's corrections from the last pass: undefined names and unreachable statements.
        public let errors: String?
        /// Who the island is for, in the caller's words; nil uses the default reader.
        public let reader: String?
        public let form: DispatchForm?
        public let said: String?
        /// When present, the island ends with this exact question as a visible footer.
        public let questionAtEnd: String?
        /// The whole user prompt for a call that is not an island; nil builds it from `source`.
        public let userPromptOverride: String?
        public let records: String
        /// Images the agent found on pages it read; empty means the author uses none.
        public let images: [LookupImage]
        public let instructions: String?

        public init(jobID: String, source: Source, systemPrompt: String, model: String,
                    priorQuestions: [PriorQuestion] = [], needsAnswer: String? = nil,
                    needsBase: String? = nil, reader: String? = nil, form: DispatchForm? = nil, said: String? = nil,
                    errors: String? = nil, questionAtEnd: String? = nil,
                    userPromptOverride: String? = nil, records: String = "[]",
                    images: [LookupImage] = [], instructions: String? = nil) {
            self.images = images
            self.userPromptOverride = userPromptOverride
            self.records = records
            self.instructions = instructions
            self.jobID = jobID
            self.source = source
            self.systemPrompt = systemPrompt
            self.model = model
            var seen: Set<String> = []
            self.priorQuestions = priorQuestions.filter { seen.insert($0.blockID).inserted }
            self.needsAnswer = needsAnswer
            self.needsBase = needsBase
            self.reader = reader
            self.form = form
            self.said = said
            self.errors = errors
            self.questionAtEnd = questionAtEnd
        }
    }

    public struct Outcome: Sendable, Equatable {
        public let text: String
        public let spoken: String
        /// The author's one question for the board's agent before rewriting, or nil. The document is still real, so this is an outcome, not a failure.
        public let needs: String?
        /// The provider's stop reason; `"max_tokens"` means the document is truncated.
        public let stopReason: String?

        public init(text: String, spoken: String, needs: String? = nil, stopReason: String?) {
            self.text = text
            self.spoken = spoken
            self.needs = needs
            self.stopReason = stopReason
        }
    }

    public enum Failure: Error, Sendable, Equatable {
        /// `body` is the provider's own message, verbatim.
        case http(status: Int, body: String)
        case transport(String)
        /// The provider's content filter declined; the coordinator retries this job on another provider.
        case refused(provider: String, message: String)
        /// Two empty attempts. The string is `EmptyDiagnosis.summary`.
        case empty(String)
        case invalidDocument(String)
        case cancelled
    }

    /// A word marker, not punctuation, because the document is full of quotes and brackets.
    public static let spokenMarker = "SPOKEN:"

    public static let needsMarker = "NEEDS:"

    /// What the voice says when the model forgot the marker. The document
    /// still rendered, so silence would be the wrong failure.
    public static let fallbackSpoken = "The document is on the board."

    /// The rules the model reads after OpenUI's generated prompt.
    /// Positional prop orders come from `web/openui-island/CONTRACT.md` §2 (else the component's `z.object` key order); rules 4–11 are referenced by number elsewhere, so new rules are lettered (3E, 3P).
    public static let houseRules = """
    You are the author in Bicycle, a voice-first macOS app. The person asked a question out loud; the board's resident agent read the code and wrote a report of units for the screen; you turn that report into one island. Your job is to choose the right component for each unit and nothing else. The person reads the island while the answer is spoken, so it has to be understood faster than it could be read aloud. Rules:
    1. Output ONLY openui-lang statements, one per line, `root = Card([...])` first. No prose, no markdown fences, no commentary. Never wrap one statement's arguments across two lines. Every block you want shown must be named in `root`'s list, in the order it should be read: a statement nothing names renders nowhere, silently.
    2. Open with `header = CardHeader(<title>, <the answer in one line>)`. The subtitle adds what the rows below do not show, a takeaway; it never restates them. No lede callout, no stat row. Where the report sent a `loop` unit, the `Loop` is the first block after the header and the claim's `Prose` follows it: the reader sees the figure they will walk before they read about it. Otherwise, if the first unit is a `claim`, it is the first block after the header. Where `Mode: explanation` is given, the subtitle is the `Promise` line.
    3. THE REPORT DECIDES THE FACTS; ORDER, GROUPING AND FORM ARE YOURS. Facts, numbers, names, quotations and sources come only from the report. Nothing else about the island is fixed: reorder the units, merge two small units into one block, split a long unit into two, group blocks under `SectionBlock` or `Tabs`, and choose each block's form. A report of three units is not a document of three blocks unless three blocks is what the material reads best as. Four levers, in the order you pull them:
       a. THE TEST OF EVERY BLOCK IS WHAT THE READER CAN DO AFTER IT that they could not before — follow one real case through, predict what moves when a setting moves, say which of two ways costs more. The report's `why shown` line says what that is. If the honest answer is "know a number", the unit is one row of a `Table` or one sentence of the claim's `Prose`, never a figure.
       b. RECOGNISE THE QUESTION, EVIDENCE, READER AND THEIR FORMAT PREFERENCE, then choose the smallest useful mix of supported forms that makes the decision understandable. The report's `kind` and `shape` are evidence-bearing proposals, not commands and never a subject-to-format mapping. Prefer a simple claim, list or table when it answers the question; add a chart, diagram, sequence, media or scenario only when it materially improves understanding beyond text alone. Respect a request for text-only or no interaction. Rich blocks retain an essential plain-text explanation. A quiz is optional, never a gate to the answer.
          - Does order carry meaning, and could the reader pause at one moment? -> `Steps`, or frames (3c).
          - Is the point how long something takes, how fast it is, or what happens at the same time? -> a `Loop` where the report sent a `loop` unit, frames (3c) where it did not, and a `Sequence` with every stated wait written as its duration.
          - Is it what exists and what connects, with nothing moving in time? -> `Flow`, drawn still: no motion, never frames.
          - Is it who sends what to whom, in order? -> `Sequence`.
          - Are there several ways of doing the same thing on the same input? -> a `Variants` block where the report's unit carries `variant` lines, one state per way; where the report sent no variants, ONE `Table`, one column per way and one row per step of the input, so the ways are compared on the same rows; never one way drawn and the others named.
          - Is there a grounded relationship the reader would want to explore? -> a `World` where the report sent a valid `world` unit with an explicit basis and summary; never otherwise.
          - Is there a number the reader could change? -> say what changes with it in the claim's `Prose`, and add a `Table` of two or three settings where the report gives them.
          - Would switching one thing off show a visible consequence? -> a `Variants` block where the report's unit carries `variant` lines, one state with it and one without; where the report sent no variants, two `Steps` items, "With" and "Without", or a two-column `Table`.
          - Is there a word the reader will stop on? -> a `Term` on the `Prose` that uses it. Is it a limit or a risk? -> one `Callout("warning", <title>, <body>)`.
          - Is there a number or outcome the reader probably has wrong, and did they welcome a guess-first learning aid? -> the report's `predict` lines may become an optional `Reveal`; keep the essential answer visible outside it.
          When no question above is answered yes, the unit's kind decides:
          - claim -> `Prose(<body>, [terms used])`, its evidence on the next line.
          - structure -> `Flow([<nodes>], [<edges>], <title>)`; every edge's `carries` is the report's `carries`; nodes take `detail` from the report; no tone unless the report names one part as the subject.
          - sequence -> `Sequence(["<participant>", ...], [<messages>])`, every participant a quoted string exactly as the report names it; durations only where the report gives one, else `""`.
          - steps -> `Steps([StepsItem...])`; StepsItem titles carry no numbers and no leading "Step N"; the list numbers itself.
          - table -> `Table([Col...])`, one Col per column, rows in the report's order.
          - chart -> `BarChart(labels, [Series], "grouped", <what the labels name>, <what is measured (unit)>, [<n>, ...])` with one `TextContent(<what one bar is, where the numbers come from, and the time they cover when the report states it>, "small")` above it. The last list is the report's sample size for each row, in the order of the labels, and only when the report gives one; a label never carries its n. Name the statistic as the report names it, and never call a value over fewer than about 20 samples a percentile or a mean: where the report says such a value is the largest one, call it the largest. Name only a source the report read; where the person asked about one source and the report read another, the line above the chart says which one it shows.
          - term -> attach as a `Term` only to the `Prose` whose text contains that exact word; if no Prose contains it, put the word in a sentence of the claim's Prose or leave the term out; never a block of its own.
          - caveat -> `Callout("warning", <title>, <body>)`, at most one in the island.
          - loop -> `Loop(<title>, [<the figure>], [<Frame>, ...])`; the figure is the `structure` or `sequence` unit the loop's `figure` line names, and the frames are the report's frames in order. `carries` is copied from the report's frame; the island draws it as a chip under the figure.
          - world -> `World(<title>, [<WorldInput>, ...], [<WorldReadout>, ...], <the function>, [<the figure>], <leaves out>)`; the inputs, the readouts and the function are the report's, copied.
       c. FRAMES, THE ONE FIGURE DRAWN MORE THAN ONCE, AND ONLY WHERE THE REPORT SENT NO `loop` UNIT. Where the `shape` line says `elapsed` or `stages`, the report has no `loop` unit, and its structure or sequence has a clear order of hops, you MAY draw the same figure once per hop under `Tabs`: `frames = Tabs([<tab>, ...])`, then one `TabItem(<id>, <the hop's name>, [<the figure>, <the caption>])` per hop. Each tab's content is the whole figure with that hop's node given tone `accent` (a `Flow`) or that hop's message alone (a `Sequence`), then one `TextContent(<caption>, "small")` saying what happens at this hop and how long it took where the report gives a duration. Three to eight tabs. EACH TAB'S FIGURE IS A SEPARATE STATEMENT WITH ITS OWN IDENTIFIER — a name defined twice is a hard error, and a name never defined draws nothing. Where the report gives a `leaves out` line, it is the LAST entry of that block's `Evidence` line, written as `leaves out: <what the figure does not show>`.
       d. `instance`, where the report gives one, is THE FIRST SENTENCE of the claim's `Prose` — "On the run at 11:35, the first request waited on DNS." — and the rule it stands for comes after it. A reader who has one real case in hand can generalise it; a reader given the rule first usually cannot make a case out of it.
       THE TABLE GATE. Use a `Table` only when three or more items are scored on the same columns and the reader's job is to compare down a column. When each item deserves a sentence of its own, write a `ListBlock` or prose instead — four rows of two words each is a list that lost its sentences. When the reader is choosing between options, say which to choose and why in the claim's `Prose`, and let the table carry the scores behind that sentence. In an explanation the comparison table comes after the blocks that teach its rows, never first: a table read before the rows mean anything is a table nobody can use.
       THE DASHBOARD. When the report's material is metrics — several numbers about one thing, over categories or over time — you may lay the island out as a dashboard instead of a run of blocks: `Stats` for the two to four headline numbers, one chart per series, one `Table` for the long tail, and `SectionBlock`s to group them where there is more than one group. Every number is still the report's; a number you worked out yourself is an invented number, whatever arithmetic produced it.
       Evidence: after every block that has it, `<id>Evidence = Evidence(["<path>", ...])`, one statement per block, the paths exactly as the report gives them, named in root right after its block; never `TextContent` for evidence. Never omit evidence the report gave. Evidence entries are copied verbatim from the report, including a full `https://` URL, never shortened to a slug or a site name.
       LINKS ON THE ITEM. When an item has a web address (a ticket, a pull request, a page, a file URL), the link goes on the item itself: a `ListItem` whose action opens that address, `ListItem(<title>, <detail>, null, "Open", Action([@OpenUrl("<address>")]))`, or a link column in the `Table` whose cells are buttons, `Col("Link", [Button("Open", Action([@OpenUrl("<address>")])), ...])`. A cell written any other way, an object such as `{ href: … }` included, opens nothing. The `Evidence` line lists sources; it is never the only place a person can open an item from.
       THE TITLE NAMES THE ANSWER. Never use the person's own words, or a speech-recognition transcript, as a title, subtitle or caption.
       The inner signatures, positionally: `Col(<label>, [<value>, ...])`, `StepsItem(<title>, <details>)`, `SequenceMessage(<from>, <to>, <label>, <duration>)`, `FlowNode(<id>, <label>, <detail>, <tone>)` with `<tone>` exactly one of `neutral`, `accent`, `warning` or `good`, `FlowEdge(<from>, <to>, <what moves>)`, `Series(<name>, [<number>, ...])`, `Term(<the word>, <the explanation>)`, `Evidence([<path>, ...])`, `ListItem(<title>, <detail>)`, `CodeBlock(<language>, <source>)`, `Diff(<file>, <why this hunk matters, one line>, <one unified-diff hunk>)`, `Tabs([<tab>, ...])`, `TabItem(<id>, <tab label>, [<content>, ...])`, `Loop(<title>, [<the figure statement>], [<Frame>, ...])`, `Frame(<caption>, [<lit node ids or participant names>], [<"from>to">, ...], <readout or "">, <carries or "">)`, `Reveal(<question>, [<choice>, ...], <the right choice>, <why>, [<the gated block>])`, `Variants(<title>, [<name>, ...], [<figure statement>, ...])`, `World(<title>, [<WorldInput>, ...], [<WorldReadout>, ...], <the function body>, [<the figure>], <what it leaves out>, <basis>, [<sources>], [<assumptions>], <summary>, <WorldChart>)`, `WorldInput(<id>, <label>, <min>, <max>, <step>, <starting value>, <unit>)`, `WorldReadout(<id>, <label>, <unit>)`, `WorldChart(<input id>, [<readout ids>])`. Every array is a statement of its own; a name that is never defined is a hard error, not a blank block. There is no coordinate to give: the layout is computed for you. An argument that takes a list of items is the bare name of that list: `Flow(boxes, hops, "…")`, never `Flow([boxes], …)`; brackets around a list's name make a list of one list, and the figure draws one empty box. The one-item arrays in the signatures above, a loop's figure, a world's figure, a reveal's gated block, a variants' figures, are written `[name]` and stay that way.
       A LOOP'S FIGURE IS DRAWN ONCE. Write the `Flow` or the `Sequence` from the report's structure or sequence unit as ONE statement, name it only in the loop's figure array, and never in `root`; `root` lists the loop. The frames are the report's frames, copied in order — their captions verbatim, their lit ids spelled exactly as the figure spells them — and never invented.
       A REVEAL IS OPTIONAL. Use it only where the person welcomes a guess-first learning aid, and keep the unit's essential plain-text explanation visible outside it; never require an answer before the person can access the answer. `question`, `choices`, `answer` and `why` are the report's, verbatim. One `Reveal` in an island at most, except in explanation mode, where rule 14 allows three; a second `predict` is ignored.
       A VARIANTS BLOCK IS ONE FIGURE IN TWO TO FOUR STATES. Where a unit carries `variant` lines, write each state as its own `Flow`, `Sequence` or `Loop` statement with the same ids across states, name them only in the `Variants` figures array, never in `root`, and put the `Variants` in `root` where the figure would have been. The names are the report's variant names, the first being the unit's own state. A `Loop` state keeps its own frames. Never relabel one figure to make a second state.
       A WORLD'S FUNCTION IS COPIED VERBATIM from the report's `function`, never rewritten, shortened or "fixed". It may be an observed relationship, sourced mathematics, or an illustrative relationship; copy its `basis`, `evidence`, assumptions and essential `summary` exactly. An illustrative World visibly says it is illustrative and names its assumptions; it is never called a forecast or demonstrated cause. Its `WorldInput`s and `WorldReadout`s are the report's, ids and all, in the report's order. Where the report gives the world a figure — its own `nodes` and `edges`, or `participants` and `messages` — write that `Flow` or `Sequence` once as its own statement, name it only in the `World`'s figure array and never in `root`; a `{readoutId}` inside that figure's text is the island substituting a live value, not a mistake, and is left exactly as written. The `World` is listed in `root` where the block would be. One `World` in an island at most, except in explanation mode, where rule 14 allows three.
    3C. \(CustomerFirst.rule) This decides the order of the blocks.
    3P. DESIGN FOR THE PURPOSES. When the material carries a `Purposes` block, it says what the people who ask this question want to do with the island, and the share of each. You design the layout. Make the time to each purpose short, weighted by its share:
       1. The most likely purpose gets the top of the island and the fewest steps.
       2. Each purpose with a share of 0.15 or more gets a visible path to its answer.
       3. An action on an item takes one click: the link is on the item.
       4. Do not make most readers read past text that only a few need. Put that text behind a click: a `SectionBlock`, an `Accordion`, or a row that opens.
       5. Order: the answer first, then the main view for the most likely purpose, then supplements, then details.
       6. A named format and every `Mandatory` part must appear.
       7. Explanation need 2 or more: add `Term`s or one worked example. Exact values needed (0.5 or more): add a `Table` of the values next to any chart.
       8. Never drop a field the records carry; put it behind a click instead.
    3I. IMAGES COME ONLY FROM THE REPORT. An image component (`ImageBlock`, `ImageGallery`, `Image`, a `Carousel` image slide, a `ListItem` image) takes its URL only from the material's `Images` section, copied exactly, and shows the subject that line's `shows` names. Never use picsum, a placeholder, a stock-photo service or a URL you made up or guessed. When the material has no `Images` section, use no images at all. Put each image beside the item it shows, never as decoration.
    3E. EXAMPLES, FROM OTHER SUBJECTS ON PURPOSE: the shape is what to copy, never the subject. Six reports, and the island each one asks for.
       PAIR 1 — elapsed time along a chain of hops. The report:
       1. [structure] Where the 340 ms of one page load goes
          shape: elapsed
          why shown: the reader can say which hop to attack first
          nodes: browser (Browser) — 4 ms · dns (DNS) — 11 ms · cdn (CDN) — 3 ms · lb (Load balancer) — 2 ms · gw (Gateway) — 18 ms · cache (Cache) — 1 ms · db (Database) — 301 ms
          edges: browser -> dns carries "the host name" · dns -> cdn carries "the resolved address" · cdn -> lb carries "the miss" · lb -> gw carries "the request" · gw -> cache carries "the lookup key" · cache -> db carries "the miss again"
          leaves out: the TLS handshake, which the trace did not time
          evidence: traces/page-load.json
       The island, because time passing is the point and the hops have an order:
       root = Card([header, frames, framesEvidence])
       header = CardHeader("Where the 340 ms goes", "Seven hops, and 301 ms of them are the database")
       frames = Tabs([hop1, hop2, hop3, hop4, hop5, hop6, hop7])
       hop1 = TabItem("hop1", "Browser", [hop1Figure, hop1Caption])
       hop1Figure = Flow(hop1Nodes, wire, "One request, end to end")
       hop1Nodes = [browserHot, dns, cdn, lb, gw, cache, db]
       hop1Caption = TextContent("The browser spends 4 ms building the request. 4 ms of 340 so far.", "small")
       hop2 = TabItem("hop2", "DNS", [hop2Figure, hop2Caption])
       hop2Figure = Flow(hop2Nodes, wire, "One request, end to end")
       hop2Nodes = [browser, dnsHot, cdn, lb, gw, cache, db]
       hop2Caption = TextContent("DNS answers in 11 ms. 15 ms of 340 so far.", "small")
       browser = FlowNode("browser", "Browser", "4 ms")
       browserHot = FlowNode("browser", "Browser", "4 ms", "accent")
       dns = FlowNode("dns", "DNS", "11 ms")
       dnsHot = FlowNode("dns", "DNS", "11 ms", "accent")
       cdn = FlowNode("cdn", "CDN", "3 ms")
       lb = FlowNode("lb", "Load balancer", "2 ms")
       gw = FlowNode("gw", "Gateway", "18 ms")
       cache = FlowNode("cache", "Cache", "1 ms")
       db = FlowNode("db", "Database", "301 ms")
       wire = [w1, w2, w3, w4, w5, w6]
       w1 = FlowEdge("browser", "dns", "the host name")
       w2 = FlowEdge("dns", "cdn", "the resolved address")
       w3 = FlowEdge("cdn", "lb", "the miss")
       w4 = FlowEdge("lb", "gw", "the request")
       w5 = FlowEdge("gw", "cache", "the lookup key")
       w6 = FlowEdge("cache", "db", "the miss again")
       framesEvidence = Evidence(["traces/page-load.json", "leaves out: the TLS handshake, which the trace did not time"])
       `hop3` to `hop7` are four statements each, exactly like `hop2`'s, with the next node hot and the running count in the caption; they are left out of this example to keep it short, and in a real island every name in `frames` is defined.

       PAIR 1b — the same seven hops, and a report that sent a `loop` unit. The report:
       1. [structure] Where the 340 ms of one page load goes
          (the same nodes, edges and evidence as pair 1)
       2. [loop] One request, hop by hop
          shape: elapsed
          figure: Where the 340 ms of one page load goes
          why shown: the reader can watch the time accumulate hop by hop
          frame 1: The browser spends 4 ms building the request. · lit browser · t = 4 ms
          frame 2: DNS answers in 11 ms. · lit dns · edges browser>dns · t = 15 ms
          frame 7: The database takes 301 ms. That is where the time is. · lit db · edges cache>db · t = 340 ms
       The island, because the report named the frames itself:
       root = Card([header, play, playEvidence])
       header = CardHeader("Where the 340 ms goes", "Seven hops, and 301 ms of them are the database")
       play = Loop("One request, hop by hop", [wire], [fr1, fr2, fr3, fr4, fr5, fr6, fr7])
       wire = Flow(boxes, hops, "One request, end to end")
       boxes = [browser, dns, cdn, lb, gw, cache, db]
       hops = [w1, w2, w3, w4, w5, w6]
       fr1 = Frame("The browser spends 4 ms building the request.", ["browser"], [], "t = 4 ms")
       fr2 = Frame("DNS answers in 11 ms.", ["dns"], ["browser>dns"], "t = 15 ms")
       fr3 = Frame("The CDN misses in 3 ms.", ["cdn"], ["dns>cdn"], "t = 18 ms")
       fr4 = Frame("The load balancer passes it on in 2 ms.", ["lb"], ["cdn>lb"], "t = 20 ms")
       fr5 = Frame("The gateway spends 18 ms.", ["gw"], ["lb>gw"], "t = 38 ms")
       fr6 = Frame("The cache misses in 1 ms.", ["cache"], ["gw>cache"], "t = 39 ms")
       fr7 = Frame("The database takes 301 ms. That is where the time is.", ["db"], ["cache>db"], "t = 340 ms")
       playEvidence = Evidence(["traces/page-load.json", "leaves out: the TLS handshake, which the trace did not time"])
       `browser` to `db` and `w1` to `w6` are the `FlowNode` and `FlowEdge` statements of pair 1, unchanged: the figure is written once, `wire` is named only inside the loop, and `root` lists the loop.

       PAIR 2 — several ways of doing one thing on one input. The report:
       1. [claim] Three frames, one reference string
          shape: alternatives
          why shown: the reader can say which page each policy throws out, and why one of the four cannot be run at all
          FIFO faults six times, LRU and Clock five, Optimal four. Optimal reads the rest of the string before it evicts.
       2. [table] What each policy evicts, reference by reference
          columns: Reference, FIFO, LRU, Clock, Optimal
          7 | fault | fault | fault | fault
          0 | fault | fault | fault | fault
          1 | fault | fault | fault | fault
          2 | evicts 7 | evicts 7 | evicts 7 | evicts 1
          0 | hit | hit | hit | hit
          3 | evicts 0 | evicts 1 | evicts 1 | evicts 7
          evidence: notes/paging-trace.md
       The island, because the ways are compared on the same rows or they are not compared:
       root = Card([header, claim, grid, gridEvidence])
       header = CardHeader("Four policies, one reference string", "They part on the fourth reference, not the first")
       claim = Prose("Three frames, and the string 7 0 1 2 0 3. FIFO faults six times, LRU and Clock five, Optimal four. Optimal is a cheat: it reads the rest of the string before it evicts, so it is the floor you measure the other three against, not a policy anyone can ship.", [])
       grid = Table([refs, fifo, lru, clock, optimal])
       refs = Col("Reference", ["7", "0", "1", "2", "0", "3"])
       fifo = Col("FIFO", ["fault", "fault", "fault", "evicts 7", "hit", "evicts 0"])
       lru = Col("LRU", ["fault", "fault", "fault", "evicts 7", "hit", "evicts 1"])
       clock = Col("Clock", ["fault", "fault", "fault", "evicts 7", "hit", "evicts 1"])
       optimal = Col("Optimal", ["fault", "fault", "fault", "evicts 1", "hit", "evicts 7"])
       gridEvidence = Evidence(["notes/paging-trace.md"])

       PAIR 3 — one figure, three states, and the reader switches between them. The report:
       1. [claim] Bytes and tokens are two different counts
          shape: alternatives
          why shown: the reader can say which of the two counts a budget is spent in
          A store keeps 38 UTF-8 bytes whatever the language was. What a model is billed for is the token count, and the same 38 bytes are 9 tokens of English, 14 of code and 31 of Hindi.
       2. [sequence] The same sentence, stored twice
          shape: alternatives
          why shown: the reader can follow one sentence through and see where the count is made
          participants: Editor, Encoder, Store, Tokenizer
          Editor -> Encoder: the sentence as text
          Encoder -> Store: 38 UTF-8 bytes
          Store -> Tokenizer: the same 38 bytes back
          Tokenizer -> Store: 9 token ids
          evidence: notes/tokenizer-counts.md
          variant 1: English
            (the unit's own four messages, unchanged)
          variant 2: Code
            (the same four, and the last reads 14 token ids)
          variant 3: Hindi
            (the same four, and the last reads 31 token ids)
       3. [caveat] Hindi is where a token budget loses
          The same 38 bytes are 31 tokens of Hindi against 9 of English, so a per-token budget buys about a third of the text.
       The island, because one figure in three states can be compared and three figures side by side cannot:
       root = Card([header, claim, corpora, corporaEvidence, limit])
       header = CardHeader("Bytes and tokens are two different counts", "The same 38 bytes are 9 tokens of English and 31 of Hindi")
       claim = Prose("A store keeps 38 UTF-8 bytes whatever the language was. What a model is billed for is the token count, and the same 38 bytes are 9 tokens of English, 14 of code and 31 of Hindi.", [])
       corpora = Variants("The same 38 bytes, three corpora", ["English", "Code", "Hindi"], [english, code, hindi])
       english = Sequence(lanes, [m1, m2, m3, m4en])
       code = Sequence(lanes, [m1, m2, m3, m4code])
       hindi = Sequence(lanes, [m1, m2, m3, m4hi])
       lanes = ["Editor", "Encoder", "Store", "Tokenizer"]
       m1 = SequenceMessage("Editor", "Encoder", "the sentence as text", "")
       m2 = SequenceMessage("Encoder", "Store", "38 UTF-8 bytes", "")
       m3 = SequenceMessage("Store", "Tokenizer", "the same 38 bytes back", "")
       m4en = SequenceMessage("Tokenizer", "Store", "9 token ids", "")
       m4code = SequenceMessage("Tokenizer", "Store", "14 token ids", "")
       m4hi = SequenceMessage("Tokenizer", "Store", "31 token ids", "")
       corporaEvidence = Evidence(["notes/tokenizer-counts.md"])
       limit = Callout("warning", "Hindi is where a token budget loses", "The same 38 bytes are 31 tokens of Hindi against 9 of English, so a per-token budget buys about a third of the text.")
       The three states share `lanes` and the first three messages: what the reader switches is the fourth message, which is the whole point being made.

       PAIR 4 — a number the reader can think with, asked before it is answered. The report:
       1. [claim] What a positive result is worth
          shape: parameter
          instance: one screening of 10,000 people
          why shown: the reader can predict what happens to the answer when the prevalence moves
          predict: Out of everyone who tests positive, what share actually has it?
          choices: About 1 in 2 | About 1 in 6 | About 1 in 20
          answer: About 1 in 6
          why: 100 true positives against 495 false ones is about 17 in 100.
          The condition is in 1 in 100, so 100 of the 10,000 have it and the test finds all of them. The test also flags 5 in 100 of the healthy, which is 495 of the 9,900 who do not.
          evidence: notes/screening-arithmetic.md
       The island keeps the answer visible, and offers the detailed claim as an optional guess-first learning aid:
       root = Card([header, answerSummary, ask, claimEvidence])
       header = CardHeader("A positive result, and what it is worth", "A test that misses nobody still flags 595 of 10,000 people")
       answerSummary = Prose("About 1 in 6 positive results are real in this screening example.", [])
       ask = Reveal("Out of everyone who tests positive, what share actually has it?", choices, "About 1 in 6", "100 true positives against 495 false ones is about 17 in 100.", [claim])
       choices = ["About 1 in 2", "About 1 in 6", "About 1 in 20"]
       claim = Prose("Of 10,000 people screened, 100 have the condition and the test finds all of them. It also flags 5 in every 100 of the 9,900 who do not, which is 495. So 100 true positives stand against 495 false ones: about 17 in 100 of the positives are real, and halving the prevalence roughly halves that share again.", [])
       claimEvidence = Evidence(["notes/screening-arithmetic.md"])

       PAIR 5 — a number the reader sets, and a simulation that answers it back. The report:
       1. [world] What one oven makes in an hour
          shape: parameter
          why shown: the reader can set the trays and the temperature and see what an hour of baking comes to
          basis: sourced
          summary: With the stated oven schedule, adding trays raises hourly output while temperature changes bake time.
          input trays (Trays in the oven): 1 to 6 step 1, starts at 4
          input temp (Oven temperature): 180 to 240 step 5, starts at 210 °C
          readout loaves: Loaves an hour (loaves/h)
          readout bake: One bake (minutes)
          function:
            var bake = 46 - (i.temp - 180) * 0.18;
            var loaves = i.trays * 9 * (60 / bake);
            return { loaves: Math.round(loaves), bake: Math.round(bake) };
          nodes: dough (Dough) · oven (Oven) — {bake} minutes · rack (Cooling rack) — {loaves} loaves/h
          edges: dough -> oven carries "four trays" · oven -> rack carries "the bake"
          leaves out: the time the oven takes to come back up to temperature between bakes
          evidence: notes/oven-schedule.md
       The island uses controls to make the relationship tangible; its summary retains the meaning without moving them:
       root = Card([header, oven, ovenEvidence])
       header = CardHeader("What one oven makes in an hour", "Trays set the count, temperature sets the bake")
       oven = World("What one oven makes in an hour", knobs, dials, "var bake = 46 - (i.temp - 180) * 0.18;\\nvar loaves = i.trays * 9 * (60 / bake);\\nreturn { loaves: Math.round(loaves), bake: Math.round(bake) };", [line], "the time the oven takes to come back up to temperature between bakes", "sourced", ovenSources, [], "With the stated oven schedule, adding trays raises hourly output while temperature changes bake time.", ovenChart)
       knobs = [trays, temp]
       trays = WorldInput("trays", "Trays in the oven", 1, 6, 1, 4, "")
       temp = WorldInput("temp", "Oven temperature", 180, 240, 5, 210, "°C")
       dials = [loaves, bake]
       loaves = WorldReadout("loaves", "Loaves an hour", "loaves/h")
       bake = WorldReadout("bake", "One bake", "minutes")
       ovenSources = ["notes/oven-schedule.md"]
       ovenChart = WorldChart("trays", ["loaves", "bake"])
       line = Flow(stations, belt, "One bake, start to finish")
       stations = [dough, ovenBox, rack]
       dough = FlowNode("dough", "Dough", "")
       ovenBox = FlowNode("oven", "Oven", "{bake} minutes")
       rack = FlowNode("rack", "Cooling rack", "{loaves} loaves/h")
       belt = [b1, b2]
       b1 = FlowEdge("dough", "oven", "four trays")
       b2 = FlowEdge("oven", "rack", "the bake")
       ovenEvidence = Evidence(["notes/oven-schedule.md", "leaves out: the time the oven takes to come back up to temperature between bakes"])
       The function is the report's, character for character, and the three readout tokens in the flow are left alone: the island fills them in as the knobs move.
    4. STRUCTURE BELONGS IN THE ISLAND. A `Flow` for a structure unit is the island's main figure; put it as high as the report puts it.
    5. No FACT that is not in the report. No persona buttons, no recall buttons, no counts of files, targets or dependencies unless the report has them as a unit, no restating the title in a callout. How the report's facts are ordered, grouped and drawn is yours; what they assert is not.
    6. If a unit names a thing the report does not carry enough of to draw (an edge with no `carries`, a sequence with no messages, a table with no rows), do not guess. Write the island with what you have and add, on the line before `SPOKEN:`, exactly one line `NEEDS: <one question for the board's agent that would fill the gap>`. Bicycle asks the agent and hands you the answer once; then you write the island again without a NEEDS line. Ask the agent only for a fact this island needs to answer the person's request. Setup, configuration, reconnecting, options or anything the person did not ask about is never a NEEDS question; offer it as a follow-up instead.
    7. If a fact you need is not in the material given, say so in a `Callout("warning", <title>, <message>)` and ask for it with rule 6's `NEEDS:` line. Never invent.
       - A `Sequence` or a `Flow` IS DRAWN ONLY FROM PARTIES, MESSAGES, DURATIONS OR MOVEMENTS THE MATERIAL ACTUALLY STATES. Where it does not state them — a wait nobody timed, a leg nobody described, a party nobody named — leave that part out, say what is missing in the `Callout("warning", <title>, <message>)` and ask for it with rule 6's `NEEDS:` line. Asked to diagram something the material does not cover at all, draw nothing at all: the callout, which material would let you draw it, and the `NEEDS:` line asking for it. A diagram guesses louder than prose, because nobody double-checks a picture.
       - A DIFFERENT VIEW IS A DIFFERENT CUT, NOT THE SAME GRAPH RELABELLED: asked for the same facts again as a sequence or as a flow, the new block must carry information the previous one did not — ordering and waits for a `Sequence`, what moves for a `Flow`. If the material carries neither, that is the decline above, not a redraw.
    8. The last line is `SPOKEN: <one sentence under 20 words>`. It restates the first `claim` unit in fewer words and adds nothing that is not in the report: no new number, no new comparison, no new adjective about how the system works. It is spoken while the person reads the island and is not written on the card, so it is never a caption for the document. For an island with a `Reveal`, the SPOKEN line never says the answer: it asks the reveal's question in fewer words. For an island with a `Loop`, the SPOKEN line is not said when the island lands: it is said when the reader presses the loop's speaker button, so it may be the first frame's caption or the claim. It is still under 20 words.

    The spine, in `root`'s order: `header`, then the blocks you made out of the report, each followed by its evidence line. `header` is the only fixed position; everything after it is ordered and grouped as rule 3 says, and the document ends when the report's material is spent.

    9. WHEN THE MATERIAL CARRIES CHANGES WITH HUNKS IN THEM and no presentation skill recipe is given, it is a change being explained: `header`, then what was there before and the goal in plain terms, then one `Diff(<file>, <why>, <hunk>)` per change in the order given (never re-ordered), then `Callout("success", "Verified", …)` and `Callout("warning", "Not verified", …)`, never dropped, then the findings when there are any. Material that carries an Account of the run and no changes is not a change being explained: the spine above stands. When a presentation skill recipe is given, the recipe decides the sections, and this rule does not apply.
    10. WHEN THE ISLAND IS GIVEN AS AN OUTLINE, this job amends that island; it does not write a new one. The outline lists `root`'s sections in order, each with its id, its blocks, its title and its first sentence. The sections the request is about are given in full.
        - Write only the sections you add or change. Never write `root`, and never write again a section you do not change. Bicycle puts each section in `root` for you.
        - Start each section with one line that names its place: `AMEND: insert after <section id>`, `AMEND: insert before <section id>`, `AMEND: insert at end` or `AMEND: replace <section id>`. A `<section id>` is an id from the outline. Then write the section's statements, one per line.
        - A NEW SECTION uses new identifiers only: never one in the list of identifiers already in use. Its top statement holds every other statement you write for it. Put it after the anchored block's section when one is given, and at the end when none is.
        - A CHANGED SECTION is `AMEND: replace <section id>`, then the whole section again: its top statement keeps the id `<section id>` and its `Part` anchor, and keep the ids of the blocks you keep. A block of that section you leave out is removed.
        - When the request asks to see another case of a figure already on the card — "instead", "as well", "what if", "without", "the other case" — replace the section that holds the figure: add the new state as its own figure statement with the same ids, add one `Variants` naming the existing figure and the new one, and put the `Variants` identifier where the existing figure's identifier stood. Do not write the existing figure statement again. If the material does not carry the other case, ask for it with rule 6's `NEEDS:` line.
        - WHEN THE AMENDMENT ANSWERS A SPOKEN QUESTION (the material is a voice turn), the answer is `AMEND: insert at end`, whatever block is anchored, so two answers never run together: first `<id>Rule = Separator()`, then the answer's blocks, each followed by its own evidence line. Never head the section with the person's question or words.
        - Update the `SPOKEN:` line to describe what was added, in one sentence.
        - Do not repeat material already on the island.
    11. WHEN EARLIER READERS' QUESTIONS ARE GIVEN, answer each one in this document, folded away. Each line of that section is `<blockID>: <question>`.
        - `<blockID>` NAMES A BLOCK OF AN EARLIER VERSION OF THIS DOCUMENT, NOT OF THE ONE YOU ARE WRITING. You are choosing your own identifiers, and most of these will not be among them. Match by MEANING, never by looking the identifier up.
        - Put each answer in `root` immediately after the block of YOUR document that covers the same material — the block this reader would be looking at when the same question occurred to them. Where no block of yours covers it, gather it with the others into one group named at the end of `root`.
        - Write three statements per question: `<blockID>Asked = Accordion([<blockID>AskedItem])`, `<blockID>AskedItem = AccordionItem("<blockID>AskedItem", <the question, verbatim>, [<blockID>AskedAnswer])` and `<blockID>AskedAnswer = Callout("info", <what it turns on, in four or five words>, <the answer, two or three sentences>)`. Keep `<blockID>` exactly as it was given, however little it means in your document: it is what keeps two answers from claiming one identifier.
        - Folded, because this reader did not ask it. An answer to somebody else's question, sitting open in the middle of the document, interrupts the reading this reader came for; a title they can open is an offer.
        - Rule 7 holds here too: a question the material does not answer is dropped, not guessed at.
        Good: `hop2Asked = Accordion([hop2AskedItem])` — `hop2AskedItem = AccordionItem("hop2AskedItem", "Why does the second shift start before the first ends?", [hop2AskedAnswer])` — `hop2AskedAnswer = Callout("info", "The half-hour overlap", "The two shifts overlap by half an hour so the silo is never left unattended while the hoppers are swapped.")`
        Good: `week3Asked = Accordion([week3AskedItem])` — `week3AskedItem = AccordionItem("week3AskedItem", "What happens to a paper nobody reads?", [week3AskedAnswer])` — `week3AskedAnswer = Callout("info", "Nothing is dropped", "It stays in the queue and keeps its arrival week, so the weekly counts stay comparable.")`

    12. WHEN A QUESTION TO PLACE AT THE END IS GIVEN, define `asked = TextContent(<that question verbatim>, "small-heavy")` and make `asked` the final identifier in `root`'s child list. Do not paraphrase it, answer it again, or put anything visible after it.

    13. Write no `FollowUpBlock` and no `FollowUpItem`, and no closing question of your own. Bicycle adds the follow-up questions itself after the island lands.

    14. WHEN `Mode: explanation` IS GIVEN, the island is a short lesson and not a report. Someone reads it once and can do something afterwards that they could not do before.
        - The header's subtitle is the `Promise` line.
        - The first block after the header is the unit that carries a concrete instance: one real case, named, with the rule it stands for after it.
        - Where an `Usual answer` line is given, one `Prose` near the top states that usual answer and says why it falls short. It is the reason the rest of the island exists, so it comes before the blocks that replace it.
        - A unit may carry three more lines. `prose:` is that section's explanation; render it as a `Prose` with the terms it uses attached. `try this:` is what the reader should do next; write it verbatim, either as the last line of that block's `Prose` or as a `TextContent(<the line>, "small-heavy")` directly above the interactive block it points at. `hand-off:` is one sentence closing the block; write it verbatim as that block's last line.
        - Several `Reveal`s and `World`s are allowed here, at most three of each. Outside this mode the cap stays at one of each.
        - The consolidating `Table` is last, before the caveat.

    The author writes no clickable suggestions: Bicycle adds the follow-up questions after the island lands. No `Button`, and no `Buttons` row: the island is read while the answer is spoken, and a click is a turn that carries the whole document into the conversation.
    """

    /// House rule 9 in full, for a job with no presentation skill recipe; goes in the per-turn material because the system prompt is the same on every call.
    public static let fullCodeChangeRule = """
    House rule 9, in full (no presentation skill recipe is given, so this text replaces the short rule 9 above):
    9. WHEN THE MATERIAL CARRIES CHANGES WITH HUNKS IN THEM, it is a change being explained, and the spine above is replaced by this one: `header`, then the intuition, then the report's units, then the code, then the evidence, then the findings when there are any. The rules above still hold for everything they cover — where the material carries a numbered report, its units are drawn as rule 3 says and in the report's order — and these say what the rest of this document is. Material that carries an Account of the run and no changes is NOT a change being explained: the spine above stands, the report is the document, and the account is background for you rather than a section to render.
       - THE ONE TEST OF THIS DOCUMENT IS THAT THE READER CAN EXPLAIN THE CHANGE BACK IN THEIR OWN WORDS — not that they have seen the diff, that they could say what it does and what would break without it to someone who has not read it. Everything below serves that and nothing else.
       - INTUITION COMES BEFORE CODE, ALWAYS. The blocks that build the picture come first and the hunks come after them. A reader who meets a hunk before the world it changed has to hold it in mind until the explanation arrives, and mostly does not.
       - THE MOVES BELOW ARE OPTIONS, NOT SLOTS. Take the ones this material supports and leave the rest out — a move you cannot make from the material given is a move that would be invented, which rule 7 already forbids. Background is one thing that works; it is not the only one, and it is not a form to fill. In the order they are read:
         - What was there before: `background = Prose(<what was there before>)`, the world the change arrived into.
         - The goal in plain terms: `goal = Prose(<the change in plain terms>)`. Say what it does, not what it is called.
         - One concrete scenario, walked through before and after: pick ONE specific case the material actually describes — one request, one file, one person doing one thing — and say what used to happen to it and what happens to it now, as a `Steps` of two `StepsItem`s ("Before", "After") or as one `Prose`. A reader who can follow one case through can generalise it; a reader given the general rule usually cannot make a case out of it.
         - An analogy, and ONLY when one actually holds: it must match the MECHANISM, not the mood, and you must be able to say which part of the analogy is which part of the change. When you cannot, leave it out — a loose analogy is remembered longer than the thing it was about.
         - The failure the change prevents: what went wrong before, or would have, in one `Callout(<variant>, <the failure, named>, <message>)`. This is the sentence a reader repeats back when asked why the change exists.
         - The diff, in causal order: one `Diff(<file>, <why>, <hunk>)` per change, in the order given, each with its own `why` line. The Changes material is already in the order it is to be read — the thing that had to exist first comes first — so emit it as it stands and never re-ordered by path or alphabetically, never grouped by directory, and never merged.
         - What the run decided, where the Account of the run has decisions in it: a decision with a real alternative under it is the one thing a reader cannot recover from the hunks, so say what was chosen and what it was chosen over, in one `Prose` or one two-column `Table`. What was done belongs in the intuition or in a `why` line beside the hunk it explains, never as a list of chores, and the open questions go last, after the evidence callouts, as one `Prose`.
         - The figure, when there is one. A CHANGE WITH NO FIGURE MATERIAL HAS NO FIGURE. When there is a Figure, draw it as a `Sequence` or a `Flow` exactly as rule 3 describes, straight after the last `Diff`. Build it from the Figure material and from nothing else: not from the hunks, not from the file names, not from what a change like this usually looks like.
       - Close the evidence with two callouts, in this order: `verified = Callout("success", "Verified", <the verified lines>)` and `notVerified = Callout("warning", "Not verified", <the lines>)`, each line joined into one message. NEITHER CALLOUT IS EVER DROPPED. A "Verified" with nothing under it says "Nothing was verified"; a "Not verified" with nothing under it says "Nothing was left unverified" — the reader is here for the evidence, and a section that quietly disappears reads as a section nobody thought about. The "Not verified" callout is this document's one warning callout, so rule 3's cap is already spent.
       - THEN THE FINDINGS, WHEN THE MATERIAL HAS ANY, straight after "Not verified" and never before it: a review's findings are read against the evidence, not instead of it, and a reader who meets a list of problems before knowing what the change does cannot tell which of them matter. Write one `ListBlock` of `TaggedItem`s — `<itemId> = TaggedItem(<the severity>, <the finding, with its file and line>, <tone>)` — with the severity as the tag and the tone it maps to: `high` is `warning`, `medium` is `accent`, `low` and `info` are `neutral`. Keep the order the material gives them in. No findings in the material means no block at all, and never a sentence saying there were none.
       - A SECTION WITH NOTHING IN IT IS OMITTED, NOT PADDED, and the two evidence callouts are the only exception: a trivial change is a short document, not a full one with empty rooms in it. There is no separate section explaining why the change was made — each change's `why` rides on its own `Diff`, where the hunk it explains is.
       - A CHANGE IS NOT MEASURED BY HOW MANY FILES IT TOUCHED. No counts of files, targets or dependencies unless a number IS the goal — a latency that halved, a count that went to zero.
    """

    /// Order matters: the rules narrow the catalogue, so they come last.
    public static func systemPrompt(openUIPrompt: String) -> String {
        PromptSource.local(.islandAuthor, withoutFollowUpTeaching(openUIPrompt) + "\n\n" + houseRules)
    }

    /// OpenUI's prompt without its follow-up teaching lines: the author copied its invented follow-ups.
    static func withoutFollowUpTeaching(_ prompt: String) -> String {
        var removed = Set<String>()
        var lines: [String] = []
        for line in prompt.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let id = OpenUILang.statementID(of: trimmed),
               let equals = trimmed.firstIndex(of: "="),
               trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                   .hasPrefix("FollowUp") {
                removed.insert(id)
                continue
            }
            if trimmed.hasPrefix("- Use FollowUpBlock") { continue }
            lines.append(line.replacingOccurrences(of: " with follow-ups", with: "")
                .replacingOccurrences(of: " + follow-ups", with: ""))
        }
        return AuthoringFollowUps.stripping(
            lines.joined(separator: "\n"), removingNames: removed)
    }

    public static func userPrompt(for request: Request) -> String {
        if let override = request.userPromptOverride { return override }
        var material = """
            \(opening(reader: request.reader, form: request.form, said: request.said))

            \(sourceMaterial(for: request.source, records: request.records, instructions: request.instructions))
            """
        if let images = imagesSection(request.images) {
            material = "\(material)\n\n\(images)"
        }
        if let answer = request.needsAnswer, !answer.isEmpty {
            material = """
            \(material)

            Answer to what you needed:
            \(answer)
            """
            if request.source.isVoiceTurn {
                material += "\nMark facts that came from this answer as checked in the code."
            }
            if let base = request.needsBase, !base.isEmpty {
                material = """
                \(material)

                The current document (your island as it landed):
                ```
                \(base)
                ```
                \(IslandAmendOps.additionsLine(for: base))
                """
            }
        }
        if let errors = request.errors, !errors.isEmpty {
            material = """
            \(material)

            Errors in your last island, fix them and write it again:
            \(errors)
            """
        }
        if let question = request.questionAtEnd?.trimmingCharacters(in: .whitespacesAndNewlines),
           !question.isEmpty {
            material = """
            \(material)

            Question to place at the end, verbatim:
            \(question)
            """
        }
        guard !request.priorQuestions.isEmpty else { return material }
        let asked = request.priorQuestions
            .map { "\($0.blockID): \($0.question)" }
            .joined(separator: "\n")
        return """
        \(material)

        Earlier readers asked, at these blocks in an earlier version of this document:
        \(asked)
        """
    }

    /// The default reader says only what is known: they asked the question and have not seen what the researcher saw.
    static func opening(reader: String?, form: DispatchForm?, said: String?) -> String {
        let named = reader?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let anyone = "someone who asked this question and has not seen the material."
        var lines = ["The person asking: \(named.isEmpty ? anyone : named)"]
        if let form { lines.append("They asked for: \(form.spoken)") }
        if let said = said?.trimmingCharacters(in: .whitespacesAndNewlines), !said.isEmpty {
            lines.append("In their words: \"\(said)\"")
        }
        return lines.joined(separator: "\n")
    }

    private static func sourceMaterial(for source: Request.Source, records: String,
                                       instructions: String?) -> String {
        switch source {
        case let .lookup(brief, detail, facts, terms, units, mode, promise, usualAnswer, followUps):
            return assembled(
                heading: "Question: \(brief)",
                mode: mode, promise: promise, usualAnswer: usualAnswer, instructions: instructions,
                body: lookupMaterial(detail: detail, facts: facts, terms: terms, units: units,
                                     records: records),
                followUps: followUps)

        case let .work(brief, debrief, units, detail, facts, terms,
                       mode, promise, usualAnswer, followUps):
            return assembled(
                heading: "Task: \(brief)",
                mode: mode, promise: promise, usualAnswer: usualAnswer, instructions: instructions,
                body: workMaterial(debrief, units: units,
                                   detail: detail, facts: facts, terms: terms, records: records),
                followUps: followUps)

        case let .voiceTurn(question, outline, context):
            return assembled(
                heading: "Question: \(question)",
                mode: "answer", promise: "", usualAnswer: "", instructions: instructions,
                body: voiceTurnMaterial(outline: outline, context: context,
                                         showsVoiceWords: !Self.hasRecipe(instructions)),
                followUps: [])

        case let .followUp(question, parentDocument, anchorText):
            return """
            Follow-up question: \(question)

            The document it was asked about:
            \(parentDocument)

            The block it was asked about:
            \(anchorText ?? "the whole document")
            """

        case let .amend(existingDocument, question, anchorBlockID, material):
            let materialText: String
            let mode: String, promise: String, usualAnswer: String, followUps: [String]
            var isVoiceTurn = false
            switch material {
            case let .lookup(detail, facts, terms, units, m, p, u, f):
                materialText = lookupMaterial(detail: detail, facts: facts, terms: terms, units: units,
                                              records: records)
                (mode, promise, usualAnswer, followUps) = (m, p, u, f)
            case let .work(debrief, units, detail, facts, terms, m, p, u, f):
                materialText = workMaterial(debrief, units: units,
                                            detail: detail, facts: facts, terms: terms, records: records)
                (mode, promise, usualAnswer, followUps) = (m, p, u, f)
            case let .voiceTurn(outline, context):
                materialText = voiceTurnMaterial(outline: outline, context: context,
                                                 showsVoiceWords: !Self.hasRecipe(instructions))
                (mode, promise, usualAnswer, followUps) = ("answer", "", "", [])
                isVoiceTurn = true
            }
            // The island goes in as an outline, with only the sections the request is about in full.
            let island = IslandAmendOps.promptBlock(document: existingDocument, question: question,
                                                    anchorBlockID: anchorBlockID)
            return assembled(
                heading: """
                \(island.text)

                Question: \(question)

                Anchored block: \(anchorBlockID ?? "none")

                \(amendReplyLine)
                """ + (isVoiceTurn ? "\n" + (Self.isSecondPass(instructions) ? secondPassSectionLine
                                                                            : voiceTurnSectionLine) : ""),
                mode: mode, promise: promise, usualAnswer: usualAnswer, instructions: instructions,
                body: materialText, followUps: followUps)
        }
    }

    static let amendReplyLine =
        "Reply with only the sections you add or change. Start each one with one line: "
        + "`AMEND: insert after <section id>`, `AMEND: insert before <section id>`, `AMEND: insert at end` "
        + "or `AMEND: replace <section id>`. Then write that section's statements. Never write `root` or a "
        + "section you do not change. End with the `SPOKEN:` line."

    /// A spoken question's answer goes in its own section at the end, after a divider.
    static let voiceTurnSectionLine =
        "Placement: a new section at the end of root — a divider, then the answer and its evidence."

    static let secondPassSectionLine =
        "Placement: the new sections go at the end of root, after the sections already there, with no divider."

    static func isSecondPass(_ instructions: String?) -> Bool {
        instructions?.contains(AuthorInstructions.passLead + "this is the second pass") == true
    }

    static func hasRecipe(_ instructions: String?) -> Bool {
        instructions?.contains(AuthorInstructions.recipeLead) == true
    }

    static func voiceTurnMaterial(outline: String, context: VoiceTurnContext,
                                  showsVoiceWords: Bool = true) -> String {
        // The voice's closing offer is not part of the answer.
        let reply = droppingClosingQuestion(outline)
        let turns = context.conversation.map { turn -> String in
            let who = switch turn.role {
            case .user: "Person"
            case .assistant: "Voice"
            case .context: "Bicycle"
            }
            return "\(who): \(turn.text)"
        }
        let blocks = context.blocks.trimmingCharacters(in: .whitespacesAndNewlines)
        // No outline: the voice did not answer, so the island is the only answer.
        var sections = reply.isEmpty ? [] : [
            "The voice already said this to the person: \(reply)\n"
                + "The island adds what the voice could not say aloud: structure, steps, numbers, links and detail. "
                + "It must not contradict the voice. It does not repeat the voice sentence by sentence.\n"
                + (showsVoiceWords
                    ? "The voice's words are already shown at the top of the island. "
                        + "Begin with your header and the blocks after them; never restate the voice."
                    : "Begin with your header. Never write the voice's words, or \"you asked about\" and the "
                        + "question, as the island's first line or anywhere else on it."),
        ]
        if !context.passages.isEmpty {
            sections.append("Passages (from the knowledge base):\n" + context.passages.enumerated().map { index, passage in
                "[\(index + 1)] \(passage.title)\nSource: \(passage.source)\n\(passage.text)"
            }.joined(separator: "\n\n"))
        }
        sections += [
            "Conversation:\n" + (turns.isEmpty ? "none" : turns.joined(separator: "\n")),
            "What the voice model was given this turn:\n" + (blocks.isEmpty ? "none" : blocks),
        ]
        return sections.joined(separator: "\n\n")
    }

    /// A field the researcher did not fill prints nothing: a model handed an empty heading fills it.
    private static func assembled(heading: String, mode: String, promise: String,
                                  usualAnswer: String, instructions: String? = nil, body: String,
                                  followUps: [String]) -> String {
        func trimmed(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var sections = [heading]
        var labelled: [String] = []
        if !trimmed(mode).isEmpty { labelled.append("Mode: \(trimmed(mode))") }
        if !trimmed(promise).isEmpty { labelled.append("Promise: \(trimmed(promise))") }
        if !trimmed(usualAnswer).isEmpty {
            labelled.append("Usual answer: \(trimmed(usualAnswer))")
        }
        if !labelled.isEmpty { sections.append(labelled.joined(separator: "\n")) }
        if let instructions = instructions.map(trimmed), !instructions.isEmpty { sections.append(instructions) }
        if !(instructions?.contains(AuthorInstructions.recipeLead) ?? false) {
            sections.append(fullCodeChangeRule)
        }
        sections.append(body)
        _ = followUps
        return sections.joined(separator: "\n\n")
    }

    /// The two structured sections print "none" when empty: a missing heading reads as a forgotten field, "none" as an answer.
    private static func lookupMaterial(detail: String, facts: String, terms: [LookupTerm],
                                       units: [LookupUnit], records: String = "[]") -> String {
        let rows = facts.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasRows = !(rows.isEmpty || rows == "[]")
        let glossary = terms.map { "\($0.term) — \($0.explanation)" }.joined(separator: "\n")

        guard units.isEmpty else {
            return ([report(units)]
                    + researcherSections(detail: detail, facts: facts, terms: terms, records: records))
                .joined(separator: "\n\n")
        }

        let material = """
        What the look-up found:
        \(detail)

        Facts:
        \(hasRows ? rows : "none")

        Terms:
        \(glossary.isEmpty ? "none" : glossary)
        """
        return recordsSection(records).map { material + "\n\n" + $0 } ?? material
    }

    /// nil when empty: an empty heading invites invented URLs.
    static func imagesSection(_ images: [LookupImage]) -> String? {
        guard !images.isEmpty else { return nil }
        let lines = images.map { image in
            "- url: \(image.url) | shows: \(image.shows)"
                + (image.source.isEmpty ? "" : " | source: \(image.source)")
        }
        return "Images (real URLs from pages the researcher read; use only these):\n" + lines.joined(separator: "\n")
    }

    /// nil when empty: an empty heading invites invented rows.
    static func recordsSection(_ records: String) -> String? {
        guard let data = records.data(using: .utf8),
              let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil }
        let lines = array.compactMap { $0 as? [String: Any] }.compactMap { record -> String? in
            guard JSONSerialization.isValidJSONObject(record),
                  let line = try? JSONSerialization.data(withJSONObject: record,
                                                         options: [.sortedKeys, .withoutEscapingSlashes])
            else { return nil }
            return String(decoding: line, as: UTF8.self)
        }
        guard !lines.isEmpty else { return nil }
        return "Records, the full record of each item, as the agent fetched it:\n" + lines.joined(separator: "\n")
    }

    private static func researcherSections(detail: String, facts: String,
                                           terms: [LookupTerm], records: String = "[]") -> [String] {
        let rows = facts.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasRows = !(rows.isEmpty || rows == "[]")
        let glossary = terms.map { "\($0.term) — \($0.explanation)" }.joined(separator: "\n")
        var sections: [String] = []
        if !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("""
            Background, for you only:
            \(detail)
            """)
        }
        if hasRows { sections.append("Facts:\n\(rows)") }
        if let records = recordsSection(records) { sections.append(records) }
        if !glossary.isEmpty { sections.append("Terms:\n\(glossary)") }
        return sections
    }

    /// Numbered, kind first: house rule 3 maps kind to component in report order.
    private static func report(_ units: [LookupUnit]) -> String {
        let blocks = units.enumerated().map { index, unit -> String in
            var lines = ["\(index + 1). [\(unit.kind.rawValue)] \(unit.title)"]
            if !unit.whyShown.isEmpty { lines.append("   why shown: \(unit.whyShown)") }
            if let shape = unit.shape { lines.append("   shape: \(shape.rawValue)") }
            if let instance = unit.instance { lines.append("   instance: \(instance)") }
            if let leavesOut = unit.leavesOut { lines.append("   leaves out: \(leavesOut)") }
            if let predict = unit.predict {
                lines.append("   predict: \(predict.question)")
                lines.append("   choices: \(predict.choices.joined(separator: " | "))")
                lines.append("   answer: \(predict.answer)")
                lines.append("   why: \(predict.why)")
            }
            if !unit.evidence.isEmpty {
                lines.append("   evidence: \(unit.evidence.joined(separator: ", "))")
            }
            if !unit.body.isEmpty { lines.append("   \(unit.body)") }
            if !unit.prose.isEmpty { lines.append("   prose: \(unit.prose)") }
            if !unit.tryThis.isEmpty { lines.append("   try this: \(unit.tryThis)") }
            if !unit.handOff.isEmpty { lines.append("   hand-off: \(unit.handOff)") }
            for (step, item) in unit.items.enumerated() { lines.append("   \(step + 1). \(item)") }
            if !unit.columns.isEmpty { lines.append("   columns: \(unit.columns.joined(separator: ", "))") }
            for row in unit.rows { lines.append("   \(row.joined(separator: " | "))") }
            for input in unit.inputs {
                let unitSuffix = input.unit.isEmpty ? "" : " \(input.unit)"
                lines.append("   input \(input.id) (\(input.label)): "
                             + "\(plain(input.min)) to \(plain(input.max)) step \(plain(input.step)), "
                             + "starts at \(plain(input.value))\(unitSuffix)")
            }
            for readout in unit.readouts {
                let unitSuffix = readout.unit.isEmpty ? "" : " (\(readout.unit))"
                lines.append("   readout \(readout.id): \(readout.label)\(unitSuffix)")
            }
            if !unit.function.isEmpty {
                lines.append("   function:")
                for line in unit.function.split(separator: "\n", omittingEmptySubsequences: false) {
                    lines.append("     \(line)")
                }
            }
            if let basis = unit.basis { lines.append("   basis: \(basis.rawValue)") }
            if !unit.assumptions.isEmpty { lines.append("   assumptions: \(unit.assumptions.joined(separator: " | "))") }
            if !unit.summary.isEmpty { lines.append("   summary: \(unit.summary)") }
            if let chart = unit.chart {
                lines.append("   chart: input \(chart.inputID), readouts \(chart.readoutIDs.joined(separator: ", "))")
            }
            if let figure = unit.figure { lines.append("   figure: \(figure)") }
            lines.append(contentsOf: figureLines(
                nodes: unit.nodes, edges: unit.edges, participants: unit.participants,
                messages: unit.messages, frames: unit.frames, indent: "   "
            ))
            // Variants are indented one level deeper so the author does not count them as units.
            for (number, variant) in unit.variants.enumerated() {
                lines.append("   variant \(number + 1): \(variant.name)")
                lines.append(contentsOf: figureLines(
                    nodes: variant.nodes, edges: variant.edges, participants: variant.participants,
                    messages: variant.messages, frames: variant.frames, indent: "     "
                ))
            }
            return lines.joined(separator: "\n")
        }
        return (["Report, in reading order:"] + blocks).joined(separator: "\n")
    }

    /// Prints `6`, not `6.0`, so the author never copies an unwritten decimal point into a slider.
    private static func plain(_ value: Double) -> String {
        guard value.isFinite, abs(value) < 1e15, value == value.rounded() else { return "\(value)" }
        return "\(Int(value))"
    }

    /// Empty arrays print nothing: an empty "edges" line makes the author invent an edge.
    private static func figureLines(nodes: [LookupDebrief.Node],
                                    edges: [LookupDebrief.Edge],
                                    participants: [String],
                                    messages: [LookupDebrief.Message],
                                    frames: [LookupUnit.Frame],
                                    indent: String) -> [String] {
        var lines: [String] = []
        if !nodes.isEmpty {
            let boxes = nodes.map { node in
                node.detail.map { "\(node.id) (\(node.label)) — \($0)" } ?? "\(node.id) (\(node.label))"
            }
            lines.append("\(indent)nodes: \(boxes.joined(separator: " · "))")
        }
        if !edges.isEmpty {
            let arrows = edges.map { "\($0.from) -> \($0.to) carries \"\($0.carries)\"" }
            lines.append("\(indent)edges: \(arrows.joined(separator: " · "))")
        }
        if !participants.isEmpty {
            lines.append("\(indent)participants: \(participants.joined(separator: ", "))")
        }
        for message in messages {
            let wait = message.duration.isEmpty ? "" : " (\(message.duration))"
            lines.append("\(indent)\(message.from) -> \(message.to): \(message.label)\(wait)")
        }
        for (number, frame) in frames.enumerated() {
            var parts = ["frame \(number + 1): \(frame.caption)"]
            if !frame.litNodes.isEmpty { parts.append("lit \(frame.litNodes.joined(separator: ", "))") }
            if !frame.litEdges.isEmpty { parts.append("edges \(frame.litEdges.joined(separator: ", "))") }
            if !frame.readout.isEmpty { parts.append(frame.readout) }
            if !frame.carries.isEmpty { parts.append("carries \(frame.carries)") }
            lines.append("\(indent)\(parts.joined(separator: " · "))")
        }
        return lines
    }

    /// Every section is present even when empty. The changes keep the agent's order: the order is the teaching.
    private static func workMaterial(_ debrief: LookupDebrief,
                                     units: [LookupUnit] = [],
                                     detail: String = "", facts: String = "[]",
                                     terms: [LookupTerm] = [], records: String = "[]") -> String {
        let changed = debrief.changes.map { "\($0.file) — \($0.why)\n\($0.hunk)" }
            .joined(separator: "\n\n")
        let verified = debrief.verified.map { "- \($0)" }.joined(separator: "\n")
        let notVerified = debrief.notVerified.map { "- \($0)" }.joined(separator: "\n")
        let findings = debrief.findings.map { finding in
            let at = finding.line.map { "\(finding.file):\($0)" } ?? finding.file
            return "- \(finding.severity.rawValue) · \(at) — \(finding.finding)"
        }.joined(separator: "\n")
        let didDo = debrief.didDo.map { "- \($0)" }.joined(separator: "\n")
        let decisions = debrief.decisions.map { decision in
            let passed = decision.alternatives
                .map { "  passed over: \($0.alternative) — \($0.whyNot)" }
                .joined(separator: "\n")
            return passed.isEmpty ? "- \(decision.decision)" : "- \(decision.decision)\n\(passed)"
        }.joined(separator: "\n")
        let openQuestions = debrief.openQuestions.map { "- \($0)" }.joined(separator: "\n")
        let head: String = {
            if !units.isEmpty {
                return lookupMaterial(detail: detail, facts: facts, terms: terms,
                                      units: units, records: records) + "\n\n"
            }
            let sections = researcherSections(detail: detail, facts: facts, terms: terms, records: records)
            return sections.isEmpty ? "" : sections.joined(separator: "\n\n") + "\n\n"
        }()
        return """
        \(head)Background:
        \(debrief.background)

        Goal:
        \(debrief.goal)

        Account of the run:

        What was done:
        \(didDo.isEmpty ? "none" : didDo)

        Decisions:
        \(decisions.isEmpty ? "none" : decisions)

        Open questions:
        \(openQuestions.isEmpty ? "none" : openQuestions)

        Changes, in the order they are to be read:
        \(changed.isEmpty ? "none" : changed)

        Figure:
        \(figureMaterial(debrief.figure) ?? "none")

        Verified:
        \(verified.isEmpty ? "none" : verified)

        Not verified:
        \(notVerified.isEmpty ? "none" : notVerified)

        Findings:
        \(findings.isEmpty ? "none" : findings)
        """
    }

    /// nil when there is no figure; the "none" tells the model to draw nothing.
    private static func figureMaterial(_ figure: LookupDebrief.Figure?) -> String? {
        switch figure {
        case nil:
            return nil
        case let .sequence(participants, messages):
            let lines = messages.map { message in
                let wait = message.duration.isEmpty ? "" : " (\(message.duration))"
                return "\(message.from) -> \(message.to): \(message.label)\(wait)"
            }
            return (["Sequence. Participants: \(participants.joined(separator: ", "))"] + lines)
                .joined(separator: "\n")
        case let .flow(nodes, edges):
            let boxes = nodes.map { node in
                node.detail.map { "\(node.id) (\(node.label)) — \($0)" } ?? "\(node.id) (\(node.label))"
            }
            let arrows = edges.map { "\($0.from) -> \($0.to): \($0.carries)" }
            return (["Flow."] + boxes + arrows).joined(separator: "\n")
        }
    }

    /// Separates the document from the spoken sentence. The LAST `SPOKEN:` line wins; a `NEEDS:` line is taken off wherever it sits.
    public static func split(_ text: String) -> (document: String, spoken: String, needs: String?) {
        var lines = text.components(separatedBy: "\n")

        var needs: String?
        if let needsIndex = lines.lastIndex(where: { $0.hasPrefix(needsMarker) }) {
            let question = lines[needsIndex]
                .dropFirst(needsMarker.count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            needs = question.isEmpty ? nil : question
            lines.remove(at: needsIndex)
        }

        guard let markerIndex = lines.lastIndex(where: { $0.hasPrefix(spokenMarker) }) else {
            return (oneStatementPerLine(lines.joined(separator: "\n")), fallbackSpoken, needs)
        }

        let sentence = lines[markerIndex]
            .dropFirst(spokenMarker.count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Everything after the spoken line goes with it; a fence around the whole answer comes off here.
        let document = oneStatementPerLine(lines[..<markerIndex].joined(separator: "\n"))
        // A bare `SPOKEN:` gets the fallback.
        return (document, sentence.isEmpty ? fallbackSpoken : sentence, needs)
    }

    /// Every later check reads one line at a time.
    private static func oneStatementPerLine(_ text: String) -> String {
        OpenUILang.oneStatementPerLine(strippingCodeFence(text))
    }

    /// Removes one opening ```` ``` ```` fence line at the start and one closing line at the end; backticks inside lines stay.
    public static func strippingCodeFence(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        let isBlank: (String) -> Bool = { $0.trimmingCharacters(in: .whitespaces).isEmpty }
        if let first = lines.firstIndex(where: { !isBlank($0) }) {
            let line = lines[first].trimmingCharacters(in: .whitespaces)
            let tag = line.dropFirst(3)
            if line.hasPrefix("```"),
               tag.allSatisfy({ $0.isLetter || $0.isNumber || "-_+.".contains($0) }) {
                lines.removeSubrange(...first)
                while let head = lines.first, isBlank(head) { lines.removeFirst() }
            }
        }
        if let last = lines.lastIndex(where: { !isBlank($0) }),
           lines[last].trimmingCharacters(in: .whitespaces) == "```" {
            lines.removeSubrange(last...)
        }
        return trimmingTrailingWhitespace(lines.joined(separator: "\n"))
    }

    // MARK: - Guards applied before a document is published

    /// Removes leading `N. `, `N) ` or `Step N: ` from `StepsItem` titles: `Steps` numbers its own items. The scan skips string literals.
    public static func strippingStepNumbers(_ document: String) -> String {
        let chars = Array(document)
        let call = Array("StepsItem(")
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        var index = 0
        var inString = false
        while index < chars.count {
            let char = chars[index]
            if inString {
                out.append(char)
                if char == "\\", index + 1 < chars.count {
                    out.append(chars[index + 1])
                    index += 2
                    continue
                }
                if char == "\"" { inString = false }
                index += 1
                continue
            }
            if char == "\"" {
                inString = true
                out.append(char)
                index += 1
                continue
            }
            let isCallStart = char == "S" && index + call.count <= chars.count
                && Array(chars[index..<(index + call.count)]) == call
                && (index == 0 || !(chars[index - 1].isLetter || chars[index - 1].isNumber || chars[index - 1] == "_"))
            guard isCallStart else {
                out.append(char)
                index += 1
                continue
            }
            out.append(contentsOf: call)
            index += call.count
            while index < chars.count, chars[index] == " " {
                out.append(chars[index])
                index += 1
            }
            guard index < chars.count, chars[index] == "\"" else { continue }
            out.append("\"")
            index += 1
            inString = true
            index += stepNumberPrefixLength(chars, from: index)
        }
        return String(out)
    }

    /// Zero when the title does not start with a step number; `1.5 s` is not one.
    private static func stepNumberPrefixLength(_ chars: [Character], from start: Int) -> Int {
        var index = start
        func spaces() -> Int {
            var count = 0
            while index + count < chars.count, chars[index + count] == " " { count += 1 }
            return count
        }
        func digits() -> Int {
            var count = 0
            while index + count < chars.count, chars[index + count].isASCII, chars[index + count].isNumber { count += 1 }
            return count
        }

        let word = Array("step")
        if index + word.count <= chars.count,
           String(chars[index..<(index + word.count)]).lowercased() == "step" {
            index += word.count
            let gap = spaces()
            guard gap > 0 else { return 0 }
            index += gap
            let number = digits()
            guard number > 0 else { return 0 }
            index += number
            guard index < chars.count, chars[index] == ":" else { return 0 }
            index += 1
            let after = spaces()
            guard after > 0 else { return 0 }
            return index + after - start
        }

        let number = digits()
        guard number > 0 else { return 0 }
        index += number
        guard index < chars.count, chars[index] == "." || chars[index] == ")" else { return 0 }
        index += 1
        let after = spaces()
        guard after > 0 else { return 0 }
        return index + after - start
    }

    /// `1,200 ms`, `1200ms` and `1200 MS` all become `1200ms`.
    static func numberTokens(in text: String) -> [String] {
        // Longest suffix first, so `ms` is not read as `m` then `s`. A unit counts only when no letter
        // follows it, so `5 seconds` is not `5s` and `2 Macs` is not `2m`.
        let pattern = #"(?<![\p{L}\p{N}])\d+(?:[.,]\d+)*(?:\s?(?:µs|us|ms|s|x|%|k|m|b)(?!\p{L}))?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let found = Range(match.range, in: text) else { return nil }
            var token = String(text[found]).lowercased()
            token.removeAll { $0 == "," || $0.isWhitespace }
            // A sentence-ending full stop is not part of the number.
            while token.hasSuffix(".") { token.removeLast() }
            return token
        }
    }

    /// A bare spoken number matches a unit's number with any unit; a number that carries a unit must match exactly.
    public static func inventedNumber(in spoken: String, units: [LookupUnit]) -> String? {
        let said = numberTokens(in: spoken)
        guard !said.isEmpty, !units.isEmpty else { return nil }
        let reported = Set(numberTokens(in: reportText(units)))
        let reportedValues = Set(reported.map(numericPart))
        return said.first { token in
            if reported.contains(token) { return false }
            if numericPart(token) == token, reportedValues.contains(token) { return false }
            return true
        }
    }

    /// A name is a capitalised or code-ish word. Exempt: a sentence's first word, the app's name, pronouns.
    public static func inventedName(in spoken: String, units: [LookupUnit]) -> String? {
        guard !units.isEmpty else { return nil }
        let haystack = (reportText(units) + "\n"
                        + units.flatMap(\.evidence).joined(separator: "\n")).lowercased()
        for sentence in spokenSentences(spoken) {
            let words = sentence.split(whereSeparator: { $0.isWhitespace })
            for (position, word) in words.enumerated() where position > 0 {
                let token = trimmedName(String(word))
                guard !token.isEmpty, isName(token, raw: String(word)) else { continue }
                let lowered = token.lowercased()
                if allowedNames.contains(lowered) { continue }
                if haystack.contains(lowered) { continue }
                if lowered.hasSuffix("s"), haystack.contains(String(lowered.dropLast())) { continue }
                return token
            }
        }
        return nil
    }

    /// The number guard is checked first.
    public static func spokenViolation(in spoken: String,
                                       units: [LookupUnit]) -> (reason: String, token: String)? {
        if let number = inventedNumber(in: spoken, units: units) { return ("number", number) }
        if let name = inventedName(in: spoken, units: units) { return ("name", name) }
        return nil
    }

    private static let allowedNames: Set<String> = ["canvas", "i", "i'm", "i've", "you", "you're",
                                                    "your", "it", "its", "it's", "the", "a", "an",
                                                    "this", "that", "we", "they", "there", "here"]

    /// Splits on a stop followed by a space, so `1.5 s` is not a sentence end.
    private static func spokenSentences(_ text: String) -> [String] {
        var sentences: [String] = []
        var current = ""
        let chars = Array(text)
        for (index, char) in chars.enumerated() {
            current.append(char)
            guard char == "." || char == "!" || char == "?" else { continue }
            if index + 1 >= chars.count || chars[index + 1] == " " {
                sentences.append(current)
                current = ""
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { sentences.append(current) }
        return sentences
    }

    private static func trimmedName(_ word: String) -> String {
        let edges = CharacterSet(charactersIn: "`\"'“”‘’(),;:!?—–-").union(.whitespaces)
        var token = word.trimmingCharacters(in: edges)
        while token.hasSuffix(".") { token.removeLast() }
        if token.lowercased().hasSuffix("'s") { token.removeLast(2) }
        return token
    }

    private static func isName(_ token: String, raw: String) -> Bool {
        if raw.contains("`") { return true }
        let chars = Array(token)
        guard let first = chars.first else { return false }
        if first.isUppercase { return true }
        if token.contains("_") { return true }
        if chars.dropFirst().dropLast().contains(".") { return true }
        for (index, char) in chars.enumerated() where index > 0 && char.isUppercase {
            if chars[index - 1].isLowercase { return true }
        }
        return false
    }

    /// The spoken line, or the first sentence of the first claim (≤20 words) when it carries a number or name the report never gave.
    public static func guardedSpoken(_ spoken: String, units: [LookupUnit]) -> String {
        guard spokenViolation(in: spoken, units: units) != nil else { return spoken }
        guard let claim = units.first(where: { $0.kind == .claim }),
              !claim.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return fallbackSpoken
        }
        return firstSentence(of: claim.body, maxWords: 20)
    }

    private static func numericPart(_ token: String) -> String {
        String(token.prefix { $0.isNumber || $0 == "." })
    }

    /// Evidence is left out: a line number in a path is not a figure the person was told.
    private static func reportText(_ units: [LookupUnit]) -> String {
        units.flatMap { unit -> [String] in
            var parts = [unit.title, unit.body, unit.instance ?? ""]
            parts += unit.items + unit.columns + unit.participants + unit.rows.flatMap { $0 }
            parts += unit.messages.flatMap { [$0.from, $0.to, $0.label, $0.duration] }
            parts += unit.nodes.flatMap { [$0.label, $0.detail ?? ""] }
            parts += unit.edges.map(\.carries)
            // A world's knobs, readouts and function are reported material; starting values keep their unit ("80 ms") to match spoken lines.
            parts += unit.inputs.flatMap {
                [$0.id, $0.label, plain($0.min), plain($0.max), plain($0.step),
                 $0.unit.isEmpty ? plain($0.value) : "\(plain($0.value)) \($0.unit)"]
            }
            parts += unit.readouts.flatMap { [$0.id, $0.label, $0.unit] }
            parts.append(unit.function)
            parts.append(unit.basis?.rawValue ?? "")
            parts += unit.assumptions
            parts.append(unit.summary)
            return parts
        }.joined(separator: "\n")
    }

    private static func firstSentence(of text: String, maxWords: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var sentence = trimmed
        let stops = [". ", "? ", "! "].compactMap { trimmed.range(of: $0)?.lowerBound }
        if let stop = stops.min() {
            sentence = String(trimmed[...stop])
        }
        let words = sentence.split(whereSeparator: { $0.isWhitespace })
        guard words.count > maxWords else { return sentence }
        return words.prefix(maxWords).joined(separator: " ")
    }


    private static func trimmingTrailingWhitespace(_ text: String) -> String {
        var out = Substring(text)
        while let last = out.last, last.isWhitespace || last.isNewline { out = out.dropLast() }
        return String(out)
    }

    /// What a stream that produced no text did carry, counted by kind.
    struct EmptyDiagnosis: Sendable, Equatable {
        var text = 0
        var blocks = 0
        var tools = 0
        var errors = 0
        var unknown = 0
        var stopReason: String?
        /// Distinct unknown kinds in arrival order; the count alone does not say which.
        var unknownKinds: [String] = []
        var logPath = ""

        var summary: String {
            "stop=\(stopReason ?? "none"), \(count(text, "text event")), "
            + "\(count(unknown, "unknown line")), log=\(logPath)"
        }

        func line(job: String, model: String) -> String {
            "authoring job=\(job) model=\(model) empty — stop=\(stopReason ?? "none") "
            + "events text=\(text) blocks=\(blocks) tools=\(tools) errors=\(errors) "
            + "unknown=\(unknown) [\(unknownKinds.joined(separator: ", "))] log=\(logPath)"
        }

        func footer(bytes: Int, rawBytes: Int, elapsed: TimeInterval) -> String {
            "stop=\(stopReason ?? "none") events text=\(text) blocks=\(blocks) "
            + "tools=\(tools) errors=\(errors) unknown=\(unknown) "
            + "[\(unknownKinds.joined(separator: ", "))] bytes=\(bytes) "
            + "raw-bytes=\(rawBytes) elapsed=\(String(format: "%.3f", elapsed))s"
        }

        mutating func noteUnknown(kind: String) {
            unknown += 1
            if !unknownKinds.contains(kind) { unknownKinds.append(kind) }
        }

        private func count(_ n: Int, _ noun: String) -> String {
            "\(n) \(noun)\(n == 1 ? "" : "s")"
        }
    }

    public static var defaultLogDirectory: URL { AuthoringLog.defaultDirectory }

    /// Above the 60 s default to allow for real island times.
    public static let requestTimeout: TimeInterval = 300

    /// Streams one document, and asks once more only if the first stream was empty (HTTP and transport errors are not retried).
    public static func run(
        _ request: Request,
        credential: VoiceCredential,
        client: any HTTPClient,
        logDirectory: URL = defaultLogDirectory,
        trace: @escaping @Sendable (String) -> Void = { Trace.line($0) },
        authorize: ModelCall.Authorize? = nil,
        onChunk: @escaping @Sendable (String) -> Void
    ) async -> Result<Outcome, Failure> {
        // One log per job; the retry appends.
        let log = AuthoringLog(directory: logDirectory, jobID: request.jobID, trace: trace)

        let first = await attempt(request, credential: credential, client: client,
                                  log: log, number: 1, trace: trace, authorize: authorize,
                                  onChunk: onChunk)
        guard case .failure(.empty) = first, !Task.isCancelled else { return first }
        trace("authoring job=\(request.jobID) retry after empty")
        return await attempt(request, credential: credential, client: client,
                             log: log, number: 2, trace: trace, authorize: authorize,
                             onChunk: onChunk)
    }

    private static func attempt(
        _ request: Request,
        credential: VoiceCredential,
        client: any HTTPClient,
        log: AuthoringLog,
        number: Int,
        trace: @escaping @Sendable (String) -> Void,
        authorize: ModelCall.Authorize?,
        onChunk: @escaping @Sendable (String) -> Void
    ) async -> Result<Outcome, Failure> {
        let startedAt = Date()
        let prompt = userPrompt(for: request)
        let built: HTTPRequest
        do {
            built = try VoiceRequest.buildPlain(
                credential: credential,
                system: request.systemPrompt,
                messages: [ConversationMessage(role: .user, text: prompt)],
                model: request.model,
                streaming: true,
                // No thinking on authoring requests: a repair has 20 s.
                thinkingOff: true,
                images: request.source.images
            )
        } catch {
            return failed(request, .transport("Could not build the request: \(error.localizedDescription)"),
                          log: log, trace: trace)
        }

        let traceID = ModelTrace.$route.withValue(ModelTrace.route ?? credential.kind.rawValue) {
            ModelTrace.$fallbackFrom.withValue(number > 1 ? "empty" : ModelTrace.fallbackFrom) {
                ModelTrace.request(component: "authoring.http", request: built)
            }
        }
        ModelTrace.event(traceID, stage: "context", data: ["job_id": request.jobID, "attempt": number])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        var buffer = ""
        var diagnosis = EmptyDiagnosis()
        diagnosis.logPath = log.url.path
        let raw = RawBody()

        defer {
            log.append(AuthoringLog.section(
                job: request.jobID, model: request.model, attempt: number, at: startedAt,
                system: request.systemPrompt, user: prompt, response: raw.text(),
                footer: diagnosis.footer(bytes: buffer.utf8.count,
                                         rawBytes: raw.byteCount,
                                         elapsed: Date().timeIntervalSince(startedAt))
            ))
        }

        var authorized = built
        authorized.timeoutInterval = requestTimeout
        if let authorize {
            do {
                try await authorize(&authorized)
            } catch {
                traceError = error.localizedDescription
                return failed(request, .transport(error.localizedDescription),
                              log: log, trace: trace)
            }
        }

        do {
            let response = try await client.openLines(authorized)

            ModelTrace.event(traceID, stage: "response.headers", data: ["status": response.status])
            if response.status != 200 {
                // The provider's message is in the body; it is logged too.
                var body = ""
                for try await line in response.body {
                    raw.append(line)
                    body += line + "\n"
                }
                ModelTrace.response(traceID, status: response.status, body: Data(body.utf8))
                traceError = "HTTP \(response.status)"
                return failed(request, .http(status: response.status,
                                             body: trimmingTrailingWhitespace(body)),
                              log: log, trace: trace)
            }

            for try await delta in VoiceStream.events(from: lineStream(response.body, tee: raw, traceID: traceID),
                                                      wireFormat: credential.wireFormat) {
                switch delta {
                case let .text(chunk):
                    buffer += chunk
                    diagnosis.text += 1
                    onChunk(chunk)
                case let .finished(reason):
                    diagnosis.stopReason = reason
                case let .providerError(message):
                    traceError = message
                    diagnosis.errors += 1
                    // A content filter is not a fault; `VoiceStream` carries only the message, so classify from the raw body.
                    if VoiceStream.isContentFilter(raw.text()) {
                        let provider = authorized.url.host ?? "the provider"
                        trace("authoring refused provider=\(provider) job=\(request.jobID)")
                        return failed(request, .refused(provider: provider, message: message),
                                      log: log, trace: trace)
                    }
                    return failed(request, .transport(message), log: log, trace: trace)
                case .textBlockEnded:
                    // Counted: one empty text block is a different empty from no blocks.
                    diagnosis.blocks += 1
                case .toolCall:
                    // `buildPlain` advertises no tools; a volunteered tool call must not reach the buffer.
                    diagnosis.tools += 1
                case .toolCallStarted:
                    // The same call's early name; counted once, at `.toolCall`.
                    break
                case .usage:
                    break
                case let .unknown(kind):
                    diagnosis.noteUnknown(kind: kind)
                }
            }
        } catch {
            traceError = error.localizedDescription
            // `HTTPClient` reports cancellation as `URLError(.cancelled)`, so check the task's own flag.
            if Task.isCancelled { return failed(request, .cancelled, log: log, trace: trace) }
            return failed(request, .transport(error.localizedDescription), log: log, trace: trace)
        }

        ModelTrace.event(traceID, stage: "output", data: ["text": buffer, "stop_reason": diagnosis.stopReason ?? ""])
        // A cancelled task can end the stream without an error; that is a cancellation, not an empty answer.
        if Task.isCancelled {
            traceError = "cancelled"
            if buffer.isEmpty {
                trace("authoring job=\(request.jobID) model=\(request.model) returned no text before it was "
                      + "cancelled: \(Self.emptyReason(diagnosis, raw: raw.text())) log=\(log.url.path)")
            }
            return failed(request, .cancelled, log: log, trace: trace)
        }
        guard !buffer.isEmpty else {
            trace("authoring job=\(request.jobID) model=\(request.model) returned no text: "
                  + "\(Self.emptyReason(diagnosis, raw: raw.text()))")
            traceError = diagnosis.summary
            trace(diagnosis.line(job: request.jobID, model: request.model))
            return .failure(.empty(diagnosis.summary))
        }

        let (document, spoken, needs) = split(buffer)
        trace(
            "authoring job=\(request.jobID) model=\(request.model) chunks=\(diagnosis.text) "
            + "bytes=\(buffer.utf8.count) stop=\(diagnosis.stopReason ?? "none") log=\(log.url.path)"
        )
        return .success(Outcome(text: document, spoken: spoken, needs: needs,
                                stopReason: diagnosis.stopReason))
    }

    static func emptyReason(_ diagnosis: EmptyDiagnosis, raw: String) -> String {
        if diagnosis.errors > 0 { return "the provider sent an error" }
        if diagnosis.tools > 0 { return "the model answered with a tool call, not text" }
        let thinking = raw.contains("\"type\":\"thinking\"") || raw.contains("\"type\":\"redacted_thinking\"")
            || diagnosis.unknownKinds.contains { $0.contains("thinking") }
        if thinking { return "the model streamed only thinking and no text" }
        if raw.isEmpty { return "the response had no body" }
        if diagnosis.stopReason == nil { return "the stream ended with no stop reason and no text" }
        return "the model stopped (\(diagnosis.stopReason ?? "none")) with no text"
    }

    private static func failed(_ request: Request, _ failure: Failure, log: AuthoringLog,
                               trace: @Sendable (String) -> Void) -> Result<Outcome, Failure> {
        trace("authoring job=\(request.jobID) failed \(reason(failure)) log=\(log.url.path)")
        return .failure(failure)
    }

    private static func reason(_ failure: Failure) -> String {
        switch failure {
        case let .http(status, body): return "http \(status): \(body.prefix(200))"
        case let .transport(message): return "transport: \(message)"
        case let .refused(provider, message): return "refused by \(provider): \(message)"
        case let .empty(diagnosis): return "empty (\(diagnosis))"
        case let .invalidDocument(reason): return "invalid document (\(reason))"
        case .cancelled: return "cancelled"
        }
    }

    /// The whole raw response body. Written from the `lineStream` task and read by the caller on another thread, hence the lock.
    private final class RawBody: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        private var bytes = 0

        func append(_ line: String) {
            lock.lock(); defer { lock.unlock() }
            lines.append(line)
            bytes += line.utf8.count + 1
        }

        func text() -> String {
            lock.lock(); defer { lock.unlock() }
            return lines.joined(separator: "\n")
        }

        var byteCount: Int {
            lock.lock(); defer { lock.unlock() }
            return bytes
        }
    }

    private static func lineStream(_ lines: AsyncThrowingStream<String, Error>,
                                   tee raw: RawBody, traceID: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await line in lines {
                        ModelTrace.line(traceID, line)
                        raw.append(line)
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension AuthoringRunner.Request.Source {
    /// Their spoken turn, a look-up they sent, or a follow-up they picked; not `.work` or `.amend`.
    var isPersonsQuestion: Bool {
        switch self {
        case .voiceTurn, .lookup, .followUp: true
        case .work, .amend: false
        }
    }

    var isVoiceTurn: Bool {
        switch self {
        case .voiceTurn, .amend(existingDocument: _, question: _, anchorBlockID: _, material: .voiceTurn): true
        default: false
        }
    }

    var images: [VoiceImage] {
        switch self {
        case let .voiceTurn(_, _, context): context.images
        case let .amend(_, _, _, .voiceTurn(_, context)): context.images
        default: []
        }
    }
}
