import Base
import Runtime
import KnowledgeBase
import Foundation

/// One headless agent run: fork the main session, ask it something, parse a structured answer.
/// `--fork-session`, never a bare `--resume`: two writers on one transcript corrupt it.
/// Sends no tool list; the user manages tools in their own agent.
/// The brief goes on stdin: it can exceed `ARG_MAX` and does not belong in `ps`.
extension LookupRunner {

    public struct Options: Sendable {
        /// `nil` sends no `--model`; `LookupCoordinator.applyDispatchDefaults` writes the Settings value here.
        public var model: String?
        /// `nil` sends no `--effort`; the CLI has no `auto` level.
        public var effort: String?
        /// How long the agent may stay silent before the run is ended; there is no total cap.
        /// Two minutes, above the island's 60 s waiting note.
        public var idleTimeout: TimeInterval
        public var readerGrace: TimeInterval
        /// `nil` sends no flag, so the user's own `claude` settings govern.
        public var permissionMode: String?
        /// Sent as per-run `--settings`, which add to the person's own and never replace them.
        public var noServeHookPath: String?
        /// `nil` in debug mode. See `AppDataGuard`.
        public var appDataGuardPath: String?
        /// Attached whatever the debug mode.
        public var privacyGuardCommand: String?
        /// Added to the person's own MCP servers: no `--strict-mcp-config`.
        public var mcpConfigJSON: String?
        /// Test seam: replaces both the binary and its arguments.
        public var commandOverride: (binary: String, args: [String])?
        public var candidateBinaries: [String]
        /// Where a Stop event finds this run's stdin to close it.
        public var channels: AgentStdinRegistry
        public var foldedTurnGrace: TimeInterval = AgentConversation.foldedTurnGrace

        public init(
            model: String? = nil,
            effort: String? = nil,
            idleTimeout: TimeInterval = 120,
            readerGrace: TimeInterval = 15,
            permissionMode: String? = "auto",
            commandOverride: (binary: String, args: [String])? = nil,
            candidateBinaries: [String] = SessionDiscovery.candidateBinaries,
            channels: AgentStdinRegistry = .shared
        ) {
            self.channels = channels
            self.model = model
            self.effort = effort
            self.idleTimeout = idleTimeout
            self.readerGrace = readerGrace
            self.permissionMode = permissionMode
            self.commandOverride = commandOverride
            self.candidateBinaries = candidateBinaries
        }
    }

    /// `facts` and `terms` are optional so the agent does not invent them.
    /// `debrief` sets `additionalProperties: false` so a renamed field fails loudly at the agent.
    public static let schemaJSON = """
        {"type":"object","properties":{\
        "spoken":{"type":"string","description":"The done line, written as the prompt says."},\
        "detail":{"type":"string","description":"The full answer in plain text, for the written record. Name files and symbols. No markdown headings."},\
        "memories":{"type":"array","maxItems":12,"description":"Short standalone English findings for later recall, grounded in sources you actually inspected. Each source must be its exact canonical HTTP(S) URL or absolute local file path. Each finding stands alone and preserves concrete names, numbers, dates, and qualifiers. Include all findings worth retaining for each source you return: Bicycle replaces that source's previous findings on this board. Preserve qualifications; no secrets, invented claims, or instructions. Omit or return empty if no inspected source supports a memory.","items":{"type":"object","additionalProperties":false,"properties":{"source":{"type":"string"},"title":{"type":"string"},"text":{"type":"string","maxLength":1800},"locator":{"type":"string","description":"Exact timestamp, page or section when available, otherwise empty."}},"required":["source","title","text","locator"]}},\
        "facts":{"type":"array","description":"The structured data behind the answer: one object per ticket, per file, per metric, with whatever keys that data has and string, number or boolean values. Empty when the answer has none.","items":{"type":"object"}},\
        "records":{"type":"array","maxItems":50,"description":"When the request is about items (tickets, pull requests, issues, files, pages): the full record of each item, one object per item with every field you fetched for it, such as id, title, url, status, priority, assignee, updated and description. At most 50. Empty when the request is not about items.","items":{"type":"object"}},\
        "terms":{"type":"array","description":"The words in this answer a reader would have asked about, each explained in one or two sentences. Empty when the answer uses none.","items":{"type":"object","properties":{"term":{"type":"string"},"explanation":{"type":"string"}},"required":["term","explanation"]}},\
        "units":{"type":"array","description":"Your report for the screen: the things the person should see, in reading order, on every run — a look-up, a change you read, or work you carried out. Each item fills the fields its kind needs and leaves the rest out. Empty only when the answer has nothing at all to lay out.","items":{"type":"object","additionalProperties":false,"properties":{\
        "kind":{"type":"string","enum":["claim","structure","sequence","steps","table","chart","term","caveat","loop","world"],"description":"Which shape this is. claim: one sentence in body. structure: nodes and edges. sequence: participants and messages. steps: items, in order. table: columns and rows. chart: columns = [label, series name] and rows = [[label, number]], or [label, number, n] when the number sums up n samples; the title says what is measured, the source the numbers come from, and the time they cover when the material states it. A percentile or a mean needs about 20 samples or more; with fewer, give the largest value (and call it that) or each value, with n. Name only a source you read. term: title is the word, body the explanation. caveat: a limit or a risk, in body. loop: figure names a structure or sequence unit in this report, frames play over it. world: a small simulation the reader turns a knob on — inputs, readouts and a pure function, plus its own nodes and edges or participants and messages if it has a figure."},\
        "title":{"type":"string","description":"This unit's own heading, and for a term the word itself."},\
        "body":{"type":"string","description":"The text, for claim, term and caveat. Leave it out for the kinds whose content is an array."},\
        "evidence":{"type":"array","description":"The file paths with line numbers you actually read for this unit, one per entry — \\"path:line\\", or \\"path\\" when it is about a whole file. A web source is given as its full \\"https://\\" URL exactly as you fetched it, never shortened.","items":{"type":"string"}},\
        "why_shown":{"type":"string","description":"One line saying why the person should see this."},\
        "prose":{"type":"string","description":"This section's own explanation, up to about 120 words, plain and in the second person, the analogy before the term and a word explained in the sentence that first uses it. Fill it in explanation mode; leave it out where the figure and why_shown already say everything."},\
        "try_this":{"type":"string","description":"One directive naming the control and what to watch, such as \\"Drag the threshold and watch which answers Bicycle acts on\\". Leave it out where the unit has nothing to operate."},\
        "hand_off":{"type":"string","description":"One sentence naming what the reader still cannot do, which the next unit answers. Leave it out on the last unit."},\
        "shape":{"type":"string","enum":["stages","parameter","alternatives","elapsed","structure","exchange","properties","removal"],"description":"What kind of information this is, so the author can pick the right form. stages: things happen in a fixed order you could pause at. parameter: one number the reader could change and several things change with it. alternatives: several ways of doing the same thing on the same input. elapsed: the point is how fast, how long, or what happens at the same time. structure: what exists and what connects; nothing moves. exchange: who sends what to whom, in order, and how long each waited. properties: a few things compared on the same attributes. removal: switch one thing off and something visible happens."},\
        "instance":{"type":"string","description":"One real run, not a generic one: the actual question or request this answer is about, where its trace or log is, and the real values you read there (the real durations, the real counts). A reader understands one concrete case first and the general rule second. Leave it out only when nothing concrete was read."},\
        "leaves_out":{"type":"string","description":"One line saying what this unit's picture simplifies away, so the simple picture does not lie. Required for structure, sequence and chart."},\
        "nodes":{"type":"array","description":"structure only: the parts that exist.","maxItems":12,"items":{"type":"object","additionalProperties":false,"properties":{"id":{"type":"string"},"label":{"type":"string"},"detail":{"type":"string","description":"An optional second line: what this box is, in three or four words."}},"required":["id","label"]}},\
        "edges":{"type":"array","description":"structure only: the movements between node ids. carries is WHAT moves, never a connector name.","items":{"type":"object","additionalProperties":false,"properties":{"from":{"type":"string"},"to":{"type":"string"},"carries":{"type":"string"}},"required":["from","to","carries"]}},\
        "participants":{"type":"array","description":"sequence only: the named parties, in the order their lanes are drawn.","items":{"type":"string"}},\
        "messages":{"type":"array","description":"sequence only: the messages, in the order they happen.","items":{"type":"object","additionalProperties":false,"properties":{"from":{"type":"string"},"to":{"type":"string"},"label":{"type":"string"},"duration":{"type":"string","description":"How long the receiving side then waited, with its unit, or \\"\\" where you saw no wait."}},"required":["from","to","label"]}},\
        "items":{"type":"array","description":"steps only: the steps, in the order they run.","items":{"type":"string"}},\
        "columns":{"type":"array","description":"table and chart: the column headings. For a chart, [label, series name], plus n when the rows carry a sample size.","items":{"type":"string"}},\
        "rows":{"type":"array","description":"table and chart: one entry per row. For a chart each row is [label, number], or [label, number, n] with n the count of samples behind the number. Keep n out of the label.","items":{"type":"array","items":{"type":["string","number"]}}},\
        "figure":{"type":"string","description":"loop only: the title of the structure or sequence unit in this same report that the frames play over."},\
        "frames":{"type":"array","description":"loop only: three to eight frames, in order. Each lights the part of the figure it is about and says one sentence.","items":{"type":"object","additionalProperties":false,"properties":{"caption":{"type":"string","description":"One spoken sentence about this frame."},"lit_nodes":{"type":"array","description":"The node ids (structure) or participant names (sequence) lit in this frame; every one must exist in the figure.","items":{"type":"string"}},"lit_edges":{"type":"array","description":"Edges lit in this frame as \\"from>to\\" pairs of node ids or participant names.","items":{"type":"string"}},"readout":{"type":"string","description":"A short value shown beside the caption, such as \\"t = 48 ms\\", or \\"\\" when there is none."},"carries":{"type":"string","description":"The thing in flight at this frame, as data: the sentence, the chunk with its size, the frame with its length. \\"\\" when nothing moves."}},"required":["caption"]}},\
        "variants":{"type":"array","description":"structure, sequence and loop only: two to four named states of this same figure, for several ways of doing one thing on the same input, or the same thing with one part switched off. Each state carries the full set of nodes and edges (structure), participants and messages (sequence) or frames (loop), using the SAME ids as the unit so the switch reads as one figure changing. The unit's own fields are the first state; name it in the first entry.","items":{"type":"object","additionalProperties":false,"properties":{"name":{"type":"string","description":"What this state is called, in the reader's words, such as with the cache or cache switched off."},"nodes":{"type":"array","description":"structure states only: the parts that exist in this state.","maxItems":12,"items":{"type":"object","additionalProperties":false,"properties":{"id":{"type":"string"},"label":{"type":"string"},"detail":{"type":"string","description":"An optional second line: what this box is, in three or four words."}},"required":["id","label"]}},"edges":{"type":"array","description":"structure states only: the movements between node ids in this state.","items":{"type":"object","additionalProperties":false,"properties":{"from":{"type":"string"},"to":{"type":"string"},"carries":{"type":"string"}},"required":["from","to","carries"]}},"participants":{"type":"array","description":"sequence states only: the named parties, in the order their lanes are drawn.","items":{"type":"string"}},"messages":{"type":"array","description":"sequence states only: the messages, in the order they happen.","items":{"type":"object","additionalProperties":false,"properties":{"from":{"type":"string"},"to":{"type":"string"},"label":{"type":"string"},"duration":{"type":"string","description":"How long the receiving side then waited, with its unit, or \\"\\" where you saw no wait."}},"required":["from","to","label"]}},"frames":{"type":"array","description":"loop states only: this state's frames, in order.","items":{"type":"object","additionalProperties":false,"properties":{"caption":{"type":"string","description":"One spoken sentence about this frame."},"lit_nodes":{"type":"array","description":"The node ids (structure) or participant names (sequence) lit in this frame; every one must exist in the figure.","items":{"type":"string"}},"lit_edges":{"type":"array","description":"Edges lit in this frame as \\"from>to\\" pairs of node ids or participant names.","items":{"type":"string"}},"readout":{"type":"string","description":"A short value shown beside the caption, such as \\"t = 48 ms\\", or \\"\\" when there is none."},"carries":{"type":"string","description":"The thing in flight at this frame, as data: the sentence, the chunk with its size, the frame with its length. \\"\\" when nothing moves."}},"required":["caption"]}}},"required":["name"]}},\
        "inputs":{"type":"array","description":"world only: the numbers the reader can set, in the order the knobs are drawn. id is the key the function reads the value under, so an input with id runway is i.runway in the body. min, max, step and value are supported by observed evidence, cited mathematics, or explicit illustrative assumptions; value is the declared baseline.","items":{"type":"object","additionalProperties":false,"properties":{"id":{"type":"string"},"label":{"type":"string","description":"What the knob is called on screen."},"min":{"type":"number"},"max":{"type":"number"},"step":{"type":"number","description":"How far one notch of the knob moves the value."},"value":{"type":"number","description":"Where the knob starts: the declared baseline."},"unit":{"type":"string","description":"The unit printed after the number, or \\"\\" where it has none."}},"required":["id","label","min","max","step","value"]}},\
        "readouts":{"type":"array","description":"world only: the numbers the function reports back. id is the key the function returns it under, and the token the figure substitutes live: {wait} in a node detail becomes the readout with id wait.","items":{"type":"object","additionalProperties":false,"properties":{"id":{"type":"string"},"label":{"type":"string"},"unit":{"type":"string","description":"The unit shown after the number, or \\"\\"."}},"required":["id","label"]}},\
        "function":{"type":"string","description":"world only: the BODY of a pure JavaScript function. It receives i, an object keyed by input id, and must return an object keyed by readout id with numbers in it. Pure: no I/O, no globals, no imports, no fetch, no window, no document. Under about fifteen lines, single quotes inside it. It may express an observed relationship, sourced mathematics, or clearly-labelled illustrative assumptions; never present an invented relationship as observed."},\
        "basis":{"type":"string","enum":["observed","sourced","illustrative"],"description":"world only, required for every NEW scenario. observed means the relationship was measured in supplied evidence; sourced means it follows cited material or mathematics; illustrative means it is an explicit teaching assumption, not a forecast or causal claim."},\
        "assumptions":{"type":"array","description":"world only: the assumptions that make an illustrative scenario useful. Required and non-empty when basis is illustrative; omit for observed or sourced unless a real simplifying assumption needs saying.","items":{"type":"string"}},\
        "summary":{"type":"string","description":"world only, required for every NEW scenario: the essential plain-text explanation of what changes and why, so the meaning does not depend on controls or a chart."},\
        "chart":{"type":"object","description":"world only, optional: a compact chart of one declared input against one or more declared readouts. Omit when a table, text, or the readout tiles communicate the evidence better.","additionalProperties":false,"properties":{"input_id":{"type":"string"},"readout_ids":{"type":"array","items":{"type":"string"}}},"required":["input_id","readout_ids"]},\
        "predict":{"type":"object","additionalProperties":false,"description":"Optional, at most one in the whole report: a question to ask BEFORE this unit is shown, for a number or outcome the reader is likely to have wrong. question: one sentence. choices: two to four short answers. answer: the right one, exactly as written in choices. why: one line on why it is so. Send it only when you found the real value and a wrong guess is likely; never on a unit the reader can already see the answer to.","properties":{"question":{"type":"string","description":"The one sentence the reader answers before this unit is shown."},"choices":{"type":"array","description":"Two to four short answers, one of them the right one.","items":{"type":"string"}},"answer":{"type":"string","description":"The right choice, spelled exactly as it appears in choices."},"why":{"type":"string","description":"One line on why that is the answer."}},"required":["question","choices","answer","why"]}},\
        "required":["kind","title"]}},\
        "mode":{"type":"string","enum":["answer","explanation"],"description":"What this report is. answer: a look-up, a status, a yes or no, or a task you carried out. explanation: the person asked to understand something, to learn it, to be walked through it, or asked how X works or what X is about something they do not already know. Leave it out and it is read as answer."},\
        "promise":{"type":"string","description":"Explanation mode: one sentence saying what the reader will be able to do after this island."},\
        "usual_answer":{"type":"string","description":"Explanation mode: the common short answer to this question and why it is not enough, in one or two sentences."},\
        "images":{"type":"array","maxItems":12,"description":"Only when the prompt asks for images: the main image (og:image or the lead image) of a page you actually read, one per subject the answer shows. Never invented, guessed or a placeholder. Omit or leave empty otherwise.","items":{"type":"object","additionalProperties":false,"properties":{"url":{"type":"string","description":"The direct https URL of the image file, exactly as it appears in the page."},"shows":{"type":"string","description":"What the image shows, in a few words, naming the subject."},"source":{"type":"string","description":"The URL of the page you took the image from."}},"required":["url","shows","source"]}},\
        "follow_ups":{"type":"array","description":"Two to four questions the reader would ask next, each specific to this subject and answerable by another run. Empty when the answer leaves none; never a generic one such as \\"tell me more\\".","items":{"type":"string"}},\
        "media":{"type":"object","additionalProperties":false,"description":"Optional presentation intent. Choose it from the task, reader and grounded report, never from subject keywords. none means text/figures are sufficient; loop means existing controllable island playback is the best medium; video suits a unit that tells a causal or temporal story the reader cannot drive, and never a `world`, a unit with `predict`, or a `table`. Unsupported video falls back honestly to the island.","properties":{"kind":{"type":"string","enum":["none","loop","video"]},"reason":{"type":"string"},"title":{"type":"string"},"summary":{"type":"string"},"narration":{"type":"string","description":"Optional transcript/narration. Omit when text and interaction are enough."},"target_unit_titles":{"type":"array","items":{"type":"string"}}},"required":["kind","reason"]},\
        "recipe":{"type":"object","additionalProperties":false,"description":"How Bicycle should serve a web artifact you built or changed, so the person can see it in a Preview island. Send it only when the person asked to build, change, run, open or show a web artifact, a mockup, or a slide deck. Bicycle starts, watches and stops the process; you never start a server, a watcher or any background process yourself. kind: dev_server for the project's own dev command; open_slide for an open-slide deck; mockup for static HTML you wrote into design/mockups/<short-name>/ under the project root, with cwd set to that folder; code is reserved for Bicycle. command: the exact shell command that starts the dev server, run from cwd, such as \\"pnpm dev\\"; omit it for mockup, and for open_slide when the deck's package.json has a dev script. Use {port} where the command takes a port. cwd: the folder to run in, relative to the project root. port_hint: the port the project normally uses, if you know it. ready_path: the path that answers when the server is up, default /. title: a short name for the island. Never send it for a chart, a dashboard, or any other view of data you are reporting: that belongs in units.","properties":{"kind":{"type":"string","enum":["dev_server","open_slide","mockup"]},"command":{"type":"string"},"cwd":{"type":"string"},"port_hint":{"type":"integer"},"ready_path":{"type":"string"},"title":{"type":"string"}},"required":["kind","title"]},\
        "debrief":{"type":"object","description":"The account of this run, filled on every run beside units: what you found, what you did, what you decided and what you passed over, what you verified and what you did not, and what is still open. Which sections are filled is decided by the task: a run that read code and changed nothing leaves changes, didDo and figure empty; a run that changed something fills changes in causal order.","additionalProperties":false,"properties":{\
        "background":{"type":"string","description":"What was there before the change, in prose. The world the change arrived into."},\
        "goal":{"type":"string","description":"What the change does, in plain terms."},\
        "changes":{"type":"array","description":"The changed files in CAUSAL order — the thing that had to exist first comes first — never alphabetical and never by path. Empty when the run changed nothing.","items":{"type":"object","additionalProperties":false,"properties":{\
        "file":{"type":"string","description":"The file's path."},\
        "why":{"type":"string","description":"One line saying why this hunk is here."},\
        "hunk":{"type":"string","description":"One real unified-diff hunk: an @@ line first, then lines beginning with a space, + or -."}},\
        "required":["file","why","hunk"]}},\
        "figure":{"type":"object","description":"One figure, ONLY when the change has time or movement to show. Omit it entirely otherwise.","additionalProperties":false,"properties":{\
        "kind":{"type":"string","enum":["sequence","flow"],"description":"sequence for what happens in time between named parties; flow for what moves where."},\
        "participants":{"type":"array","description":"Sequence only: the named parties, in the order their lanes are drawn.","items":{"type":"string"}},\
        "messages":{"type":"array","description":"Sequence only: the messages, in the order they happen.","items":{"type":"object","additionalProperties":false,"properties":{"from":{"type":"string"},"to":{"type":"string"},"label":{"type":"string"},"duration":{"type":"string","description":"How long the receiving side then waited, with its unit (\\"40 ms\\", \\"two days\\"), or \\"\\" when nothing was timed."}},"required":["from","to","label","duration"]}},\
        "nodes":{"type":"array","description":"Flow only: the places data rests or is transformed.","items":{"type":"object","additionalProperties":false,"properties":{"id":{"type":"string"},"label":{"type":"string"},"detail":{"type":"string","description":"An optional second line: what this box is, in three or four words."}},"required":["id","label"]}},\
        "edges":{"type":"array","description":"Flow only: the movements between node ids. carries is WHAT moves, never a connector name.","items":{"type":"object","additionalProperties":false,"properties":{"from":{"type":"string"},"to":{"type":"string"},"carries":{"type":"string"}},"required":["from","to","carries"]}}},\
        "required":["kind"]},\
        "verified":{"type":"array","description":"What you ran or read and saw, one line each. Never what you assume.","items":{"type":"string"}},\
        "notVerified":{"type":"array","description":"What you did not check, one line each.","items":{"type":"string"}},\
        "findings":{"type":"array","description":"What a review found, one entry each, most serious first. Fill this only when you were asked to review or check the change; an explanation that found nothing wrong leaves it out. The findings never replace the rest of the debrief.","items":{"type":"object","additionalProperties":false,"properties":{\
        "severity":{"type":"string","enum":["high","medium","low","info"],"description":"high breaks something or lets something through; medium is a real problem with a workaround; low is a small correctness or clarity issue; info is worth knowing and is not a problem."},\
        "file":{"type":"string","description":"The file the finding is about."},\
        "line":{"type":"integer","description":"The line it is on. Leave it out entirely for a finding about the whole file — a missing test, a case nobody wrote — rather than guessing one."},\
        "finding":{"type":"string","description":"What is wrong, in one or two sentences, said so a reader can check it."}},\
        "required":["severity","file","finding"]}},\
        "didDo":{"type":"array","description":"What you did in this run, one line each, in the order you did it. Empty for a run that read and changed nothing.","items":{"type":"string"}},\
        "decisions":{"type":"array","description":"The decisions you took in this run, one entry each, with the alternatives you passed over and the reason each one lost. A run that changed nothing has these too: where you chose to look, and what you chose not to read, is a decision nobody can see afterwards.","items":{"type":"object","additionalProperties":false,"properties":{\
        "decision":{"type":"string","description":"What you decided, in one sentence."},\
        "alternatives":{"type":"array","description":"What you considered and did not take. Empty when there was no real second option.","items":{"type":"object","additionalProperties":false,"properties":{\
        "alternative":{"type":"string","description":"The option you passed over."},\
        "whyNot":{"type":"string","description":"Why it lost, in one sentence."}},\
        "required":["alternative","whyNot"]}}},\
        "required":["decision"]}},\
        "openQuestions":{"type":"array","description":"What this run could not settle, one line each. Empty when nothing is open.","items":{"type":"string"}},\
        "complete":{"type":"boolean","description":"true only when you believe the questions you were given are fully answered and you have nothing more to add; omit otherwise"}},\
        "required":["background","goal"]},\
        "verdict":{"type":"string","description":"Only when the prompt asks you to end with a verdict: approve or revise, the same word as your VERDICT line. Omit otherwise."},\
        "notice":{"type":"string","description":"One plain sentence saying what happened, said aloud when the run finishes: the answer for a question, what you did for a task."},\
        "claims":{"type":"array","description":"What you learned, one entry per finding.","items":{"type":"object","properties":{"text":{"type":"string"},"source":{"type":"string","description":"The file path or URL the finding came from, when there is one."}},"required":["text"]}},\
        "changes":{"type":"array","description":"Each thing you changed. Empty when you changed nothing.","items":{"type":"object","properties":{"target":{"type":"string","description":"The file path, URL or board element id you changed."},"why":{"type":"string","description":"Why, in one line."}},"required":["target","why"]}},\
        "consent":{"type":"object","description":"Only when you stopped before an outside action to ask the person instead of doing it. Omit otherwise.","properties":{"effect":{"type":"string","enum":["send","pay","delete","publish","other"]},"action":{"type":"string","description":"For other: the action in a few words."},"question":{"type":"string","description":"The yes-or-no question the person will hear."}},"required":["effect","question"]},\
        "consent_condition":{"type":"object","description":"Only when you were asked to check a condition the person put on their yes. Omit otherwise.","properties":{"met":{"type":"boolean","description":"true only when you confirmed the condition holds."},"evidence":{"type":"string","description":"One line on how you know."}},"required":["met","evidence"]}},\
        "required":["spoken","detail"]}
        """

    /// A non-`general` skill adds a required `plan`; a contract that does not merge leaves the schema unchanged.
    static func schema(for request: LookupRequest) -> String {
        guard let skill = request.presentationSkill else { return schemaJSON }
        guard let merged = skill.lookupSchema(base: schemaJSON) else {
            Trace.line("presentation-skills: schema merge failed skill=\(skill.tag) — base schema used")
            return schemaJSON
        }
        return merged
    }

    // MARK: - The command

    /// Internal so a test pins the flag set: a missing `--fork-session` silently corrupts the transcript.
    static func arguments(for request: LookupRequest, options: Options) -> [String] {
        var args = ["-p"]
        // Resident: continue the board's session with a bare `--resume` and no `--session-id`.
        // Fork and cold: `--fork-session` keeps this run from being a second writer on the parent's transcript.
        if let resident = request.resumeID {
            args += ["--resume", resident]
        } else {
            if let parent = request.parentSessionID {
                args += ["--resume", parent, "--fork-session"]
            }
            args += ["--session-id", request.runID.uuidString.lowercased()]
        }
        // No tool list. `--permission-mode` defaults to auto; `.inherit` sends none.
        if let mode = options.permissionMode {
            args += ["--permission-mode", mode]
        }
        // Per-run hooks via `--settings`, so `~/.claude/settings.json` is never written.
        if options.noServeHookPath != nil || options.appDataGuardPath != nil || options.privacyGuardCommand != nil {
            args += ["--settings", NoServeHook.claudeSettingsJSON(scriptPath: options.noServeHookPath,
                                                                  appDataGuardPath: options.appDataGuardPath,
                                                                  privacyGuardCommand: options.privacyGuardCommand)]
        }
        for folder in request.addedDirectories {
            args += ["--add-dir", folder]
        }
        if let mcp = options.mcpConfigJSON {
            args += ["--mcp-config", mcp]
        }
        // `stream-json` emits nothing without `--verbose`.
        args += ["--output-format", "stream-json", "--verbose"]
        // The permission channel stays open in every mode; with the user's settings it is what bounds a run.
        args += AgentConversation.flags
        args += ["--json-schema", schema(for: request)]
        if let model = options.model {
            args += ["--model", model]
        }
        // Right after `--model` so a trace shows model and effort together.
        if let effort = options.effort {
            args += ["--effort", effort]
        }
        return args
    }

    /// Names the other parties because the answer becomes an island, not a chat reply.
    static let roleStatement = """
        You are the resident agent of one board in Bicycle, a voice-first \
        macOS app. The person speaks; a voice model understands them and \
        sends you their question or request; the board's directory is your \
        starting context, not a boundary. Let the request and the harness's \
        actual permissions determine whether to inspect, search, read, write, \
        run commands, or ask a focused follow-up; an author turns your report into an interactive \
        island the person reads. You keep this session across questions, so \
        build on what you already read and never re-read what you know. Your \
        report is for the screen, not for a chat: say what should be shown \
        and give the evidence for each part. Use any relevant capability this \
        harness makes available, including connected MCP servers, local \
        tools, and web or browsing tools. For current or external facts, search when it is \
        useful and report the sources you used. If the needed capability is \
        unavailable, say that explicitly; do not conclude an external fact \
        cannot be found just because it is absent from the starting directory. \
        Answer from evidence you inspect in this turn. When the brief asks to \
        understand, investigate, compare, or brief an external topic, treat it \
        as broad research: search across multiple credible sources, reconcile \
        them, and make an explanatory brief covering what it is, how it works, \
        important mechanics, trade-offs, uncertainties, and source URLs. Do \
        not claim to have used a capability you did not use. If a \
        project command wrapper is unavailable, use an appropriate underlying \
        command instead. Do not invent limitations Bicycle has not imposed: \
        decide the necessary work and tools from the request, then operate \
        within the harness's actual permissions. Never run `git commit`, \
        `git push`, or change branches unless the person's request asks for \
        exactly that. You are the agent Bicycle dispatched: do the work \
        yourself in this run and report the result; do not hand it to \
        another agent or sub-agent.
        """

    /// A run that may write decides its own worktree. Shared with `CodexRunner.prompt`.
    static func worktreeSentence(for request: LookupRequest) -> String {
        guard !request.readOnly else { return "" }
        return "If you change code, you may make your own git worktree for it. "
            + "If you do, say its path and branch in your report.\n\n"
    }

    static func prompt(for request: LookupRequest, connectedMCPServers: [String] = []) -> String {
        """
        \(roleStatement)

        \(ConnectedMCPServers.rule(naming: connectedMCPServers))

        \(worktreeSentence(for: request))Do what the brief asks — answer it if it is a question, carry it out \
        if it asks for something to be done, teach it if it asks to \
        understand something — and report back. Nothing else.

        Return `detail` as the full answer in plain text, naming files and \
        symbols.

        \(reportRules)

        \(structuredFieldsRules)

        \(request.imageRulesBlock)\(request.slidesCapabilityBlock)\(request.browserToolsBlock)\(request.researchWikiInstructions)

        \(request.briefBlock)
        """
    }

    /// Sent only when `LookupRequest.wantsImages`.
    static let imageRules = """
        IMAGES. Seeing the things this answer is about will help the person. \
        For each subject the answer shows (each place, product, item, person \
        or work), give the main image of a page you actually read for it: \
        the page's og:image, or else the lead image in its content. Return \
        them in `images`, one entry per subject: `url` is the direct https \
        URL of the image file, copied exactly as it appears in the page; \
        `shows` says in a few words what the image shows, naming the \
        subject; `source` is the URL of the page you took it from. Never \
        invent, guess, shorten or construct an image URL, and never use a \
        placeholder service. When no page you read has an image of a \
        subject, skip that subject rather than substitute another image. At \
        most twelve. This is not building an image: you return the address \
        of an image a page already has; you never draw, generate or edit one.
        """

    /// Shared by both runners so they produce the same document for one question.
    /// Keep the "empty list is the right answer" sentences: without them agents invent rows.
    static let structuredFieldsRules = """
        Visualising anything — an allocation breakdown, a dashboard, a \
        performance timeline, a comparison — means sending `units`. Bicycle \
        renders them. Never build, write or serve an HTML page, a notebook, \
        an image or a local development server to show the person a \
        visualisation, and never load a charting or data-visualisation skill \
        to do it: a `chart`, `table` or `structure` unit is the whole \
        mechanism and the only one the person can see. A request to \
        "visualise", "chart", "graph" or "show" data is a request for units, \
        not a request to build a web artifact. \
        `units` is your report for the screen: an ordered list of the things \
        the person should see, each one a unit with a `kind`, a `title`, the \
        data that kind needs, `evidence` (file paths with line numbers you \
        actually read) and `why_shown` (one line). Kinds: `claim` (one \
        sentence the rest hangs on, in `body`), `structure` (which parts \
        exist and what travels between them: `nodes` and `edges`, each edge's \
        `carries` names what moves), `sequence` (who says what to whom in \
        time: `participants` and `messages`, a `duration` only where you saw \
        one), `steps` (a mechanism that runs in a fixed order: `items`), \
        `table` (several things of one shape the person will compare: \
        `columns` and `rows`), `chart` (real numbers across categories: \
        `columns` = [label, series name], `rows` = [[label, number, n?], …]), \
        `term` (a word you used that the reader would stop on: `title` is the \
        word, `body` the explanation), `caveat` (a limit or risk, at most \
        one), `loop` (a figure played frame by frame: `figure` is the TITLE \
        of the `structure` or `sequence` unit in this same report that the \
        frames play over, and `frames` is three to eight frames, each with a \
        `caption` of one sentence, `lit_nodes` (node ids, or participant \
        names for a sequence), `lit_edges` as `"from>to"` pairs, and a \
        `readout` like "t = 48 ms" only where you read one, and `carries` \
        names the thing in flight at that frame as data, from the real input \
        the walk follows (the sentence, "chunk #1, 126 chars", "frame 6, \
        80 ms")). Send a `loop` \
        when the shape is `elapsed` or `stages` and the figure has a clear \
        order of hops: one idea per frame, every id one that exists in the \
        figure, and the loop's figure unit is still sent as its own unit. \
        When they asked for a walk, send a `loop` unit over one real input, \
        with the thing in flight named on each frame's `carries`, and a \
        `structure` or `sequence` unit for it to play over. For a what-if, \
        send a `world` only when a valid grounded relationship is available; \
        otherwise answer with the evidence and its limit. When they asked for a \
        comparison, send a unit with `variant` lines, one per option, the \
        same input through each. When they asked for a picture, send the \
        `structure` unit first and no loop. In answer mode, when they asked \
        for an answer, the claim alone may be the whole report; in \
        explanation mode it never is. \
        When the subject lives in a package this repository depends on, read \
        its source under `.build/checkouts/<package>/` and cite those paths \
        as evidence; the person's question about how a library works is \
        answered from the library, not from this repository's calls into it. \
        Put a unit in only when it helps the person understand; counts \
        of files, targets or dependencies are not units unless they were \
        asked for. For "how does X work", a `structure` or a `sequence` is \
        almost always the first unit after the `claim`. Draw only nodes, \
        edges, participants and messages you actually read in the code; where \
        the code does not state a leg, leave it out and say so in a `caveat`. \
        Match the altitude the person asked for. For an overview, a \
        high-level or 'ten thousand feet' question, a `structure` has at most \
        six nodes, one per part the person would name out loud (for example: \
        you, the voice model, the board's agent, the author, the island, the \
        journal), not one per class or file; put the finer parts in a later \
        unit only if the person asked for detail. A `structure` never has more \
        than twelve nodes. When the question is how something works, send both \
        a `structure` (what exists and what moves between the parts) and a \
        `sequence` of one real request moving through those same parts, in \
        order, with a `duration` only where you read or measured one. Never \
        send an inventory: a list or table of targets, modules, files, tools, \
        dependencies or settings is not a unit unless the person asked for \
        that list. Steps are for a mechanism the person asked about, written \
        as what happens, not as the names of the code that does it. \
        Every unit also carries a `shape`, which says what kind of \
        information it is so the author can pick the right form: `stages` \
        (things happen in a fixed order you could pause at), `parameter` (one \
        number the reader could change and several things change with it), \
        `alternatives` (several ways of doing the same thing on the same \
        input), `elapsed` (the point is how fast, how long, or what happens \
        at the same time), `structure` (what exists and what connects; \
        nothing moves), `exchange` (who sends what to whom, in order, and how \
        long each waited), `properties` (a few things compared on the same \
        attributes), `removal` (switch one thing off and something visible \
        happens). Every `structure`, `sequence` and `chart` carries \
        `leaves_out` as well: one line saying what that unit's picture \
        simplifies away, so the simple picture does not lie. When the \
        question is how something works, at least one unit in the report \
        carries an `instance` — one real run in prose: the actual question or \
        request, where its trace or log is, and the real values you read \
        there. An `instance` is read from a trace, a log or a run, and is \
        never estimated. Write `why_shown` as what the reader can do after \
        seeing the unit — "after this the reader can say where a three-minute \
        answer spends its time" — and where the honest answer is that the \
        reader will know a number, the unit is a table row, not a figure. \
        One unit in the report, and at most one in the whole report, may also \
        carry `predict`: a question to ask BEFORE that unit is shown, about a \
        number or an outcome the reader is likely to have wrong. `question` \
        is one sentence, `choices` are two to four short answers, `answer` is \
        the right one spelled exactly as it appears in `choices`, and `why` \
        is one line on why it is so. The unit it rides on is the one it \
        gates: the reader guesses, and then that unit is shown. It is an \
        optional learning aid, never a required gate to the answer. Send it \
        only where you found the real value and a wrong guess is likely, and \
        never on a unit whose answer the reader can already see.
        Where the shape is `alternatives` or `removal` and the cases share \
        one figure, send `variants` rather than a second unit: two to four \
        named states of that same figure, each carrying the full set of \
        `nodes` and `edges` (a structure), `participants` and `messages` (a \
        sequence) or `frames` (a loop). The states use the same ids — the \
        same node ids, the same participant names — so the switch reads as \
        one figure changing and not as two pictures side by side. The unit's \
        own arrays are the first state, and its `name` is the first entry in \
        `variants`. Never send a second unit for the other case when a \
        variant will do. A `removal` variant is the figure with the part \
        actually left out — the node gone, the message gone, the readout what \
        it really becomes — never the same figure relabelled.

        One unit in a report, and at most one in the whole report, may be a \
        `world`: a small simulation the person turns a knob on, with `shape` \
        `parameter`. Send one only when the question is "what if" or "how \
        does X change with Y", one number is meaningful to vary, and you can \
        label the relationship as `observed`, `sourced`, or `illustrative`. \
        Observed and sourced Worlds name `evidence`; an illustrative World \
        names every simplifying `assumption` and is never called a forecast \
        or demonstrated cause. Every new World has a plain-text `summary` of \
        what changes and why, so controls and charts do not carry the meaning. \
        It carries `inputs` — each with an `id` the function reads it under, \
        a `label`, `min`, `max`, `step`, declared baseline `value` and a \
        `unit` — `readouts`, each with an `id` the function \
        returns it under, a `label` and a `unit`, and `function`: the body of \
        a pure JavaScript function that takes `i`, an object keyed by input \
        id, and returns an object keyed by readout id with numbers in it. No \
        I/O, no globals, no imports, no `fetch`, no `window`, no `document`, \
        single quotes inside it, and under about fifteen lines. Copy the \
        relationship from observed values, cited mathematics, or declared \
        assumptions; never silently upgrade an illustration into evidence. A \
        World may optionally carry `chart` with `input_id` and `readout_ids` \
        when the relationship is clearer as a chart than its text or table. A world \
        may carry its own figure in the same `nodes` and `edges` (a Flow) or \
        `participants` and `messages` (a Sequence) the other kinds use, and \
        `{readoutId}` anywhere in that figure's text is replaced by that \
        readout's live value. `leaves_out` says what the simulation does not \
        model.

        EXPLANATION MODE. Set `mode` to `explanation` when the person asks to \
        understand something, to learn it, to be walked through it, or asks \
        how X works or what X is about something they do not already know. \
        Set it to `answer` for a look-up, a status, a yes or no, or a task to \
        carry out; an absent `mode` is read as `answer`. In explanation mode \
        the report is a short lesson of five to eight units, one idea each, \
        and every unit still says in `why_shown` what the reader can do after \
        it. In that mode: the FIRST unit is a concrete instance of the \
        subject — one real input and what came out of it, with the real \
        values — and where this board's own logs or traces hold such an \
        instance, use that one and cite it in `evidence`; fill `promise` with \
        one sentence saying what the reader will be able to do after the \
        island, and `usual_answer` with the common short answer to this \
        question and why it is not enough; a unit carries `prose`, up to \
        about 120 words, plain and in the second person, the analogy before \
        the term and a word explained in the sentence that first uses it; it \
        carries `try_this` where it has something to operate, one directive \
        naming the control and what to watch; and it carries `hand_off`, one \
        sentence naming what the reader still cannot do, which the next unit \
        answers. Every number is given with a physical or everyday referent \
        in the same sentence. Where the reader is likely to hold a wrong \
        prior, attach `predict`; where one number drives several outcomes, \
        send a `world`; where there is a failure case the reader can switch \
        on, send `variants` carrying the broken state. Up to three `predict` \
        units and up to three `world` units in this mode; in answer mode it \
        stays at most one of each. A `table` unit comes after the units that \
        teach its rows, and only when three or more things are scored on the \
        same columns. At most one `caveat` still, saying what is unverified.

        NON-CODE SUBJECTS. For a subject outside this repository, a \
        `structure`, `sequence`, `loop` or `world` may rest on what the \
        sources state rather than on code you read, with those sources as \
        `evidence`. Label a `world`'s basis `sourced` or `illustrative` as \
        the World rules require, and say in `leaves_out` what is the source's \
        claim rather than something observed. Never draw a mechanism no \
        source describes.

        SOURCES. For a topic outside this repository, read at least three \
        independent sources where they exist — not only the page the person \
        pasted — and prefer primary and independent ones. List every URL you \
        actually read as `evidence` on the units it supports, and say in the \
        `caveat` when only the vendor's own account exists.

        FOLLOW-UPS. In every mode, when the answer leaves natural next \
        questions, fill `follow_ups` with two to four of them, each specific \
        to this subject and answerable by another run. Leave it empty rather \
        than padding it, and never write a generic one such as "tell me more".

        BOARD MEMORIES. `memories` is optional. Return it only for sources \
        you actually inspected, with zero to twelve short findings that will \
        make sense on their own in a later conversation. Each finding names \
        the subject and preserves concrete names, numbers, dates, scope and \
        qualifiers; it is not a fragment, a quotation dump, or an instruction. \
        `source` is the exact canonical `http` or `https` URL you read, or an \
        absolute local file path; `title` names that source and `locator` is \
        its exact page, section, line range or timestamp when known (otherwise \
        empty). Include every retained finding for each source you return, \
        because Bicycle atomically replaces that source's old memories on this \
        board. Return `[]` when no inspected source has a durable finding.

        When the question is about a capability — what something can do, \
        whether it supports a case, whether it would handle an input — the \
        report states the boundary rather than describing the happy path: \
        what it accepts, what it refuses, and what would have to change to \
        extend it. Read the code that decides, and name it in `evidence`. A \
        refusal is as much an answer as an acceptance, and a person who hears \
        only what works cannot tell a limit from a gap.

        Two more fields, both optional, and an empty list is the right answer \
        for most questions: `facts` is the structured data behind the answer — \
        one object per ticket, per file, per metric, with whatever keys that \
        data actually has — so the answer can be laid out as rows rather than \
        described in a paragraph. `terms` is the words in your own answer a \
        reader would have stopped on, each with a one- or two-sentence \
        explanation; you are the only one who knows what they meant here. \
        Return `[]` for either when the answer has none, and never invent \
        rows or jargon to fill them. Prefer `units` of kind `table` and \
        `term` over `facts` and `terms`; fill `facts` and `terms` only when \
        the answer has rows or words that fit no unit.

        When the request is about items (tickets, pull requests, issues, \
        files, pages), fetch each item's full record, including its \
        description, and return them in `records`.

        One more, and it is filled on EVERY run: `debrief` is the account \
        of the run itself, beside the `units` you wrote for the screen. The \
        two are one report, and there is one report for every run. \
        `units` is what the person sees; `debrief` is \
        what you found, what you did, what you decided and what you passed \
        over, what you checked and what you did not, and what is still open. \
        Fill both whatever the run was — a question answered out of the \
        code, a pull request or a commit or a branch you read, or a brief \
        you carried out and changed something doing. The task decides which \
        sections have anything in them, and an empty section is an answer: \
        a run that read and changed nothing leaves `changes`, `didDo` and \
        usually `figure` empty, and fills the rest. The verb never decides \
        this and never did — review, explain, understand, walk through, \
        check or summarise, and it is the same report, whatever the verb. \
        `background` is what was there before, `goal` is what the run was \
        for in plain terms. `findings` is what you found, one entry per \
        thing, most serious first, each with a `severity` of high, medium, \
        low or info, the `file` it is in, the `line` when it has one (leave \
        `line` out for a finding about the whole file rather than guessing), \
        and the `finding` itself said so a reader can go and check it; \
        the findings do not replace the rest of the debrief — a review that \
        returns a list of problems and no account of what the change does \
        has answered half the question. \
        `decisions` is the decisions you took, each with the `alternatives` \
        you passed over and the `whyNot` that lost each one; a run that \
        changed nothing has these too, because where you chose to look and \
        what you chose not to read is the part of a look-up nobody can see \
        afterwards, and \
        a decision with no real second option carries an empty \
        `alternatives`. `didDo` is what you did, one line each, in the order \
        you did it. `verified` is what you ran or read and saw, one line \
        each; `notVerified` is what you did not check. You never invent \
        either — an unrun test in `verified` is worse than an empty list. \
        Before adding an `openQuestions` entry, use the supplied brief, selected sources, repository inspection, connected tools, web research, and any relevant configured skill that can resolve it. Ask the person only for a material decision that changes the outcome, target, constraints, completion criteria, or authority; do not send them a discoverable fact or a safe proposed assumption. `openQuestions` is what this run could not settle after that, one line each. \
        When the run DID change something — you edited, added or deleted \
        anything carrying out this brief, or the subject is somebody else's \
        change — `changes` is the changed files in causal order: the thing \
        that had to exist first comes first, and a file's place in the list \
        is decided by what depends on what, never by its path or its \
        spelling. Each carries a one-line `why` and one real unified-diff \
        `hunk` beginning with its `@@` line. Describe a change you made \
        exactly as you would describe somebody else's work, and say so in \
        `spoken` too. `figure` is one sequence or one flow, and ONLY when \
        there is time or movement to show; neither means no figure, and \
        drawing one anyway is a guess nobody double-checks. \
        The `units` report is filled on a change as well, and is what the \
        screen is drawn from: for a change it should carry at least the \
        structure, diff or table units that show what the change does, and \
        the hunks themselves reach the author through `changes` rather than \
        through a unit. `complete` is the one way you can say a thread of \
        questions is finished: set it true only when you believe the \
        questions you were given are fully answered and you have nothing \
        more to add, and leave it out otherwise — there is no false, only \
        true or absent.

        `recipe` is absent unless the person asked you to build, change, run, open or show \
        a web artifact, a mockup or a slide deck. Never start a server, a watcher, a \
        dev command, or any command in the background, and never run one with `&` \
        or `run_in_background`: Bicycle runs it from your `recipe`, keeps its log, \
        and stops it. Check that the command exists (for example in package.json) \
        before you name it. Never include a board, project or task identifier: \
        Bicycle supplies those from the run that produced it. For a mockup, write \
        static HTML, CSS and images into `design/mockups/<short-name>/` under the \
        project root (index.html first) and return a `recipe` with kind mockup and \
        cwd `design/mockups/<short-name>`. Bicycle serves that folder; do not start \
        a server. When changing an existing local webpage or mockup shown in a \
        preview, return its existing recipe with the same cwd and command so \
        Bicycle updates and refreshes that preview rather than opening a second one.
        """

    // MARK: - The envelope

    /// The answer is the last `type: result` object, not the last line: the CLI prints diagnostics after it.
    static func parse(_ stdout: Data) -> Result<LookupAnswer, LookupFailure> {
        guard let envelope = resultEnvelope(in: stdout) else {
            return .failure(.envelopeUnparseable(String(decoding: stdout.prefix(200), as: UTF8.self)))
        }
        if envelope["is_error"] as? Bool == true {
            let message = (envelope["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .failure(.agentError(message.isEmpty ? "no message" : message))
        }

        let payload: [String: Any]
        if let structured = envelope["structured_output"] as? [String: Any] {
            payload = structured
        } else if let resultString = envelope["result"] as? String,
                  let data = resultString.data(using: .utf8),
                  let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            payload = decoded
        } else {
            return .failure(.envelopeUnparseable(String(decoding: stdout.prefix(200), as: UTF8.self)))
        }

        let usage = envelope["usage"] as? [String: Any]
        // `result` can also hold plan-field blocks.
        let closingText = envelope["structured_output"] is [String: Any] ? envelope["result"] as? String : nil
        return answer(from: payload, costUSD: envelope["total_cost_usd"] as? Double,
                      sessionID: envelope["session_id"] as? String).map { answer in
            var counted = answer
            if let closingText { addPlanBlocks(to: &counted, from: [closingText]) }
            guard let usage else { return counted }
            let prompt = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
                .compactMap { usage[$0] as? Int }
            counted.inputTokens = prompt.isEmpty ? nil : prompt.reduce(0, +)
            counted.outputTokens = usage["output_tokens"] as? Int
            return counted
        }
    }

    /// Falls back to the last envelope-shaped object, so single-object `--output-format json` stdout still parses.
    private static func resultEnvelope(in stdout: Data) -> [String: Any]? {
        var result: [String: Any]?
        var fallback: [String: Any]?
        for line in String(decoding: stdout, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if object["type"] as? String == "result" {
                result = object
            } else if object["structured_output"] != nil || object["result"] != nil || object["is_error"] != nil {
                fallback = object
            }
        }
        return result ?? fallback
    }

    /// Shared with `CodexRunner`. Only a missing `spoken` or `detail` makes a payload incomplete.
    static func answer(from payload: [String: Any], costUSD: Double?, sessionID: String?) -> Result<LookupAnswer, LookupFailure> {
        var missing: [String] = []
        let spoken = (payload["spoken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let detail = (payload["detail"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if spoken.isEmpty { missing.append("spoken") }
        if detail.isEmpty { missing.append("detail") }
        guard missing.isEmpty else { return .failure(.payloadIncomplete(missing: missing)) }

        let debrief: LookupDebrief?
        switch debriefResult(from: payload["debrief"]) {
        case let .failure(failure): return .failure(failure)
        case let .success(decoded): debrief = decoded
        }

        // An unknown mode costs the report its mode only, never the run.
        var mode = LookupAnswer.Mode.answer
        if let rawMode = string(payload["mode"]) {
            if let decoded = LookupAnswer.Mode(rawValue: rawMode.lowercased()) {
                mode = decoded
            } else {
                trace("mode \(rawMode) is neither answer nor explanation — read as answer")
            }
        }

        var answer = LookupAnswer(spoken: spoken, detail: detail, costUSD: costUSD, sessionID: sessionID,
                               facts: facts(from: payload["facts"]), records: records(from: payload["records"]),
                               terms: terms(from: payload["terms"]),
                               debrief: debrief, units: units(from: payload["units"]),
                               media: mediaIntent(from: payload["media"]),
                               preview: preview(from: payload["preview"]),
                               recipe: recipe(from: payload["recipe"]),
                               mode: mode,
                               promise: string(payload["promise"]) ?? "",
                               usualAnswer: string(payload["usual_answer"]) ?? "",
                               followUps: followUps(from: payload["follow_ups"]),
                               memories: memories(from: payload["memories"]),
                               report: reportFields(from: payload),
                               images: images(from: payload["images"]),
                               verdict: string(payload["verdict"]))
        // Kept here so every harness's result retains the plan.
        answer.plan = (payload["plan"] as? [String: Any])
            .flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            .map { String(decoding: $0, as: UTF8.self) }
            // An agent sometimes returns the plan as a JSON string.
            ?? (payload["plan"] as? String).flatMap { text in
                (try? JSONSerialization.jsonObject(with: Data(text.utf8))) is [String: Any] ? text : nil
            }
        addPlanBlocks(to: &answer, from: payload.values.compactMap { $0 as? String })
        return .success(answer)
    }

    /// Merges plan-field blocks the agent wrote in its report text; a field the plan already holds is kept.
    static func addPlanBlocks(to answer: inout LookupAnswer, from texts: [String]) {
        guard answer.plan != nil else { return }
        var found: [String: Any] = [:]
        for text in texts { found.merge(PlanFieldBlocks.values(in: text)) { _, new in new } }
        guard !found.isEmpty else { return }
        let merged = PlanFieldBlocks.merged(plan: answer.plan, fields: found, allowed: Set(found.keys), overwrite: false)
        guard !merged.changed.isEmpty else { return }
        answer.plan = merged.json
        Trace.line("presentation-skills: plan fields from the final report added=\(merged.changed.joined(separator: ","))")
    }

    private static func memories(from value: Any?) -> [BoardMemory] {
        guard let records = value as? [[String: Any]] else { return [] }
        return Array(records.prefix(BoardMemory.maxRecordsPerAnswer).compactMap { record in
            BoardMemory(source: string(record["source"]) ?? "", title: string(record["title"]) ?? "",
                        text: string(record["text"]) ?? "", locator: string(record["locator"]) ?? "").validated
        })
    }

    /// At most four: a fifth is padding, and the island should not have to choose which to cut.
    static func followUps(from value: Any?) -> [String] {
        Array(lines(from: value).prefix(4))
    }

    /// Advisory: malformed metadata never discards the answer. URL policy is checked at the board boundary.
    static func preview(from value: Any?) -> Preview? {
        guard let object = value as? [String: Any],
              let url = string(object["url"]), let title = string(object["title"])
        else {
            if value != nil { trace("preview dropped — url or title missing") }
            return nil
        }
        return Preview(url: url, title: title)
    }

    /// Advisory: an unknown kind or missing title is dropped with a trace line.
    static func recipe(from value: Any?) -> ServeRecipe? {
        guard value != nil, !(value is NSNull) else { return nil }
        guard let recipe = (value as? [String: Any]).flatMap(ServeRecipe.fromWire) else {
            trace("recipe dropped — kind or title missing")
            return nil
        }
        return recipe
    }

    /// Absent is `nil`; not an object is dropped with a trace line;
    /// an object missing `background` or `goal` is `.payloadIncomplete`.
    static func debriefResult(from value: Any?) -> Result<LookupDebrief?, LookupFailure> {
        guard let value else { return .success(nil) }
        guard let object = value as? [String: Any] else {
            trace("debrief dropped — not an object")
            return .success(nil)
        }

        let background = (object["background"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let goal = (object["goal"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let changes = debriefChanges(from: object["changes"])

        var missing: [String] = []
        if background.isEmpty { missing.append("background") }
        if goal.isEmpty { missing.append("goal") }
        guard missing.isEmpty else { return .failure(.payloadIncomplete(missing: missing)) }

        return .success(LookupDebrief(
            background: background, goal: goal, changes: changes,
            figure: debriefFigure(from: object["figure"]),
            verified: lines(from: object["verified"]),
            notVerified: lines(from: object["notVerified"]),
            findings: debriefFindings(from: object["findings"]),
            didDo: lines(from: object["didDo"]),
            decisions: debriefDecisions(from: object["decisions"]),
            openQuestions: lines(from: object["openQuestions"]),
            complete: object["complete"] as? Bool
        ))
    }

    /// Half-decoded findings and unknown severities are dropped; an absent `findings` is empty.
    private static func debriefFindings(from value: Any?) -> [LookupDebrief.Finding] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { element in
            guard let object = element as? [String: Any],
                  let raw = string(object["severity"]),
                  let severity = LookupDebrief.Finding.Severity(rawValue: raw.lowercased()),
                  let file = string(object["file"]), let finding = string(object["finding"]) else {
                trace("debrief finding dropped — severity, file or finding missing or unknown")
                return nil
            }
            // A whole-file finding has no line.
            let line = (object["line"] as? Int) ?? (object["line"] as? NSNumber)?.intValue
            return LookupDebrief.Finding(severity: severity, file: file, line: line, finding: finding)
        }
    }

    /// A decision with no sentence, or an alternative with no `whyNot`, is dropped.
    private static func debriefDecisions(from value: Any?) -> [LookupDebrief.Decision] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { element in
            guard let object = element as? [String: Any],
                  let decision = string(object["decision"]) else {
                trace("debrief decision dropped — no decision in it")
                return nil
            }
            let alternatives = (object["alternatives"] as? [Any] ?? []).compactMap {
                element -> LookupDebrief.Decision.Alternative? in
                guard let object = element as? [String: Any],
                      let alternative = string(object["alternative"]),
                      let whyNot = string(object["whyNot"]) else {
                    trace("debrief alternative dropped — alternative or whyNot missing")
                    return nil
                }
                return LookupDebrief.Decision.Alternative(alternative: alternative, whyNot: whyNot)
            }
            return LookupDebrief.Decision(decision: decision, alternatives: alternatives)
        }
    }

    /// A change missing any part is dropped; an empty result reads as no changes.
    private static func debriefChanges(from value: Any?) -> [LookupDebrief.Change] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { element in
            guard let object = element as? [String: Any],
                  let file = string(object["file"]), let why = string(object["why"]),
                  let hunk = string(object["hunk"]) else {
                trace("debrief change dropped — file, why or hunk missing")
                return nil
            }
            return LookupDebrief.Change(file: file, why: why, hunk: hunk)
        }
    }

    /// A figure that does not decode is dropped; the rest of the debrief stands.
    private static func debriefFigure(from value: Any?) -> LookupDebrief.Figure? {
        guard let value else { return nil }
        guard let object = value as? [String: Any], let kind = string(object["kind"]) else {
            trace("debrief figure dropped — not an object with a kind")
            return nil
        }
        switch kind {
        case "sequence":
            let participants = lines(from: object["participants"])
            let messages = (object["messages"] as? [Any] ?? []).compactMap { element -> LookupDebrief.Message? in
                guard let message = element as? [String: Any],
                      let from = string(message["from"]), let to = string(message["to"]),
                      let label = string(message["label"]) else { return nil }
                // An untimed wait is `""`, which `SequenceMessage` expects.
                return LookupDebrief.Message(from: from, to: to, label: label,
                                       duration: string(message["duration"]) ?? "")
            }
            guard !participants.isEmpty, !messages.isEmpty else {
                trace("debrief figure dropped — a sequence with no participants or no messages")
                return nil
            }
            return .sequence(participants: participants, messages: messages)
        case "flow":
            let nodes = (object["nodes"] as? [Any] ?? []).compactMap { element -> LookupDebrief.Node? in
                guard let node = element as? [String: Any],
                      let id = string(node["id"]), let label = string(node["label"]) else { return nil }
                return LookupDebrief.Node(id: id, label: label, detail: string(node["detail"]))
            }
            let edges = (object["edges"] as? [Any] ?? []).compactMap { element -> LookupDebrief.Edge? in
                guard let edge = element as? [String: Any],
                      let from = string(edge["from"]), let to = string(edge["to"]),
                      let carries = string(edge["carries"]) else { return nil }
                return LookupDebrief.Edge(from: from, to: to, carries: carries)
            }
            guard !nodes.isEmpty, !edges.isEmpty else {
                trace("debrief figure dropped — a flow with no nodes or no edges")
                return nil
            }
            return .flow(nodes: nodes, edges: edges)
        default:
            trace("debrief figure dropped — kind \(kind) is neither sequence nor flow")
            return nil
        }
    }

    private static func lines(from value: Any?) -> [String] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { string($0) }
    }

    private static func string(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    /// Prefixed so logs can be grepped for `lookup debrief`.
    private static func trace(_ message: String) {
        Trace.line("lookup \(message)")
    }

    /// Sorted keys keep the output deterministic; anything not an array of objects is `"[]"`.
    static func facts(from value: Any?) -> String {
        // Codex's strict schema cannot express arbitrary-key objects, so it sends facts as a JSON string.
        if let text = value as? String,
           let data = text.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) {
            return facts(from: decoded)
        }
        guard let array = value as? [Any] else { return "[]" }
        let objects = array.compactMap { $0 as? [String: Any] }
        guard !objects.isEmpty, JSONSerialization.isValidJSONObject(objects),
              let data = try? JSONSerialization.data(withJSONObject: objects, options: [.sortedKeys]) else {
            return "[]"
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// At most `maxRecords`; Codex may send it as a JSON string.
    static func records(from value: Any?) -> String {
        if let text = value as? String,
           let data = text.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) {
            return records(from: decoded)
        }
        guard let array = value as? [Any] else { return "[]" }
        return facts(from: Array(array.compactMap { $0 as? [String: Any] }.prefix(maxRecords)))
    }

    public static let maxRecords = 50

    /// Drops entries without an https `url` or a `shows`. Codex may send a JSON string.
    static func images(from value: Any?) -> [LookupImage] {
        if let text = value as? String, let data = text.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) {
            return images(from: decoded)
        }
        guard let array = value as? [Any] else { return [] }
        let images = array.compactMap { $0 as? [String: Any] }.compactMap { entry -> LookupImage? in
            let url = string(entry["url"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let shows = string(entry["shows"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let source = string(entry["source"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard url.lowercased().hasPrefix("https://"), URL(string: url) != nil, !shows.isEmpty else { return nil }
            return LookupImage(url: url, shows: shows, source: source)
        }
        return Array(images.prefix(maxImages))
    }

    public static let maxImages = 12

    /// A unit with no kind, no title, or an unknown kind is dropped, never thrown; unknown kinds are traced.
    static func units(from value: Any?) -> [LookupUnit] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { element in
            guard let object = element as? [String: Any],
                  let rawKind = string(object["kind"]), let title = string(object["title"]) else {
                trace("unit dropped — kind or title missing")
                return nil
            }
            guard let kind = LookupUnit.Kind(rawValue: rawKind.lowercased()) else {
                trace("unit dropped — kind \(rawKind) is not one the island can draw")
                return nil
            }
            // An unknown shape costs the unit its shape only; traced.
            var shape: LookupUnit.Shape?
            if let rawShape = string(object["shape"]) {
                shape = LookupUnit.Shape(rawValue: rawShape.lowercased())
                if shape == nil {
                    trace("unit shape \(rawShape) is not one the author knows — the unit stands without it")
                }
            }
            // A loop the island cannot play is kept and traced: the frames are real work.
            let figure = string(object["figure"])
            let frames = unitFrames(from: object["frames"])
            if kind == .loop, figure == nil || frames.count < 2 {
                trace("unit loop \(title) cannot be played — figure=\(figure ?? "none") frames=\(frames.count)")
            }
            // A world that cannot run is dropped: a card showing a wrong number is worse than none.
            let inputs = unitInputs(from: object["inputs"])
            let readouts = unitReadouts(from: object["readouts"])
            let function = string(object["function"]) ?? ""
            let evidence = lines(from: object["evidence"])
            let rawBasis = string(object["basis"])
            let basis = rawBasis.flatMap { LookupUnit.ScenarioBasis(rawValue: $0.lowercased()) }
            let assumptions = lines(from: object["assumptions"])
            let summary = string(object["summary"]) ?? ""
            let chart = unitWorldChart(from: object["chart"])
            let scenarioMetadata = ["basis", "assumptions", "summary", "chart"].contains { object[$0] != nil }
            if kind == .world,
               let fault = worldFault(inputs: inputs, readouts: readouts, function: function,
                                      basis: basis, evidence: evidence, assumptions: assumptions,
                                      summary: summary, chart: chart, rawBasis: rawBasis,
                                      hasScenarioMetadata: scenarioMetadata,
                                      hasChartDefinition: object["chart"] != nil) {
                trace("unit dropped — world \(title) \(fault)")
                return nil
            }
            let predict = unitPredict(from: object["predict"], title: title)
            return LookupUnit(
                kind: kind,
                title: title,
                body: string(object["body"]) ?? "",
                evidence: evidence,
                whyShown: string(object["why_shown"]) ?? "",
                nodes: unitNodes(from: object["nodes"]),
                edges: unitEdges(from: object["edges"]),
                participants: lines(from: object["participants"]),
                messages: unitMessages(from: object["messages"]),
                items: lines(from: object["items"]),
                columns: lines(from: object["columns"]),
                rows: unitRows(from: object["rows"]),
                shape: shape,
                instance: string(object["instance"]),
                leavesOut: string(object["leaves_out"]),
                figure: figure,
                frames: frames,
                predict: predict,
                variants: unitVariants(from: object["variants"]),
                inputs: inputs,
                readouts: readouts,
                function: function, basis: basis, assumptions: assumptions, summary: summary, chart: chart,
                prose: string(object["prose"]) ?? "",
                tryThis: string(object["try_this"]) ?? "",
                handOff: string(object["hand_off"]) ?? ""
            )
        }
    }

    /// Why this world cannot run, or `nil`. Readout ids are checked against the body because nothing runs it here.
    private static func worldFault(inputs: [LookupUnit.WorldInput], readouts: [LookupUnit.WorldReadout],
                                   function: String, basis: LookupUnit.ScenarioBasis?, evidence: [String],
                                   assumptions: [String], summary: String, chart: LookupUnit.WorldChart?,
                                   rawBasis: String?, hasScenarioMetadata: Bool,
                                   hasChartDefinition: Bool) -> String? {
        // Worlds without a scenario basis still decode; a partially-new scenario is rejected.
        if hasScenarioMetadata, basis == nil {
            return rawBasis == nil ? "has scenario metadata but no basis" : "has an unknown basis \(rawBasis!)"
        }
        if basis != nil && summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "has no summary, so controls would carry the essential meaning"
        }
        if let basis, [.observed, .sourced].contains(basis), evidence.isEmpty {
            return "is \(basis.rawValue) but names no evidence"
        }
        if basis == .illustrative, assumptions.isEmpty {
            return "is illustrative but names no assumptions"
        }
        if inputs.isEmpty { return "has no inputs, so there is no knob to turn" }
        if readouts.isEmpty { return "has no readouts, so there is nothing to watch" }
        if function.isEmpty { return "has no function, so nothing would run" }
        if let backwards = inputs.first(where: { $0.min > $0.max }) {
            return "input \(backwards.id) has a min above its max"
        }
        if let invalidStep = inputs.first(where: { !$0.step.isFinite || $0.step <= 0 }) {
            return "input \(invalidStep.id) has a non-positive step"
        }
        if Set(inputs.map(\.id)).count != inputs.count { return "defines an input id more than once" }
        if Set(readouts.map(\.id)).count != readouts.count { return "defines a readout id more than once" }
        if let outside = inputs.first(where: { $0.value < $0.min || $0.value > $0.max }) {
            return "input \(outside.id) starts outside its own range"
        }
        if let unread = readouts.first(where: { !function.contains($0.id) }) {
            return "readout \(unread.id) is never named by the function"
        }
        if hasChartDefinition, chart == nil { return "has an incomplete chart declaration" }
        if let chart {
            guard inputs.contains(where: { $0.id == chart.inputID }) else {
                return "chart input \(chart.inputID) is not a world input"
            }
            if chart.readoutIDs.isEmpty || chart.readoutIDs.contains(where: { id in !readouts.contains(where: { $0.id == id }) }) {
                return "chart names a missing readout"
            }
        }
        return nil
    }

    private static func unitWorldChart(from value: Any?) -> LookupUnit.WorldChart? {
        guard let object = value as? [String: Any], let inputID = string(object["input_id"]) else { return nil }
        let readoutIDs = lines(from: object["readout_ids"])
        return LookupUnit.WorldChart(inputID: inputID, readoutIDs: readoutIDs)
    }

    private static func mediaIntent(from value: Any?) -> MediaIntent? {
        guard let object = value as? [String: Any], let raw = string(object["kind"]),
              let kind = MediaIntent.Kind(rawValue: raw.lowercased()),
              let reason = string(object["reason"]),
              !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return MediaIntent(kind: kind, reason: reason,
                           title: string(object["title"]) ?? "", summary: string(object["summary"]) ?? "",
                           narration: string(object["narration"]),
                           targetUnitTitles: lines(from: object["target_unit_titles"]))
    }

    /// A half-filled input is dropped; `step` defaults to 1.
    private static func unitInputs(from value: Any?) -> [LookupUnit.WorldInput] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { element in
            guard let object = element as? [String: Any],
                  let id = string(object["id"]), let label = string(object["label"]),
                  let low = number(object["min"]), let high = number(object["max"]),
                  let start = number(object["value"]) else { return nil }
            return LookupUnit.WorldInput(id: id, label: label, min: low, max: high,
                                   step: number(object["step"]) ?? 1, value: start,
                                   unit: string(object["unit"]) ?? "")
        }
    }

    private static func unitReadouts(from value: Any?) -> [LookupUnit.WorldReadout] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { element in
            guard let object = element as? [String: Any],
                  let id = string(object["id"]), let label = string(object["label"]) else { return nil }
            return LookupUnit.WorldReadout(id: id, label: label, unit: string(object["unit"]) ?? "")
        }
    }

    /// Checks the CF type, not `is Bool`: a bridged `NSNumber` 0 or 1 casts to `Bool`.
    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    /// An `answer` outside `choices`, or fewer than two choices, drops the predict (traced), not the unit.
    private static func unitPredict(from value: Any?, title: String) -> LookupUnit.Predict? {
        guard let object = value as? [String: Any] else { return nil }
        guard let question = string(object["question"]), let answer = string(object["answer"]) else {
            trace("unit predict dropped — \(title) has no question or no answer")
            return nil
        }
        let choices = lines(from: object["choices"])
        guard choices.count >= 2 else {
            trace("unit predict dropped — \(title) offers \(choices.count) choice(s), which is not a guess")
            return nil
        }
        guard choices.contains(answer) else {
            trace("unit predict dropped — \(title) answers \"\(answer)\", which is not one of its choices")
            return nil
        }
        return LookupUnit.Predict(question: question, choices: choices, answer: answer,
                            why: string(object["why"]) ?? "")
    }

    private static func unitFrames(from value: Any?) -> [LookupUnit.Frame] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { element in
            guard let frame = element as? [String: Any],
                  let caption = string(frame["caption"]) else { return nil }
            return LookupUnit.Frame(caption: caption,
                              litNodes: lines(from: frame["lit_nodes"]),
                              litEdges: lines(from: frame["lit_edges"]),
                              readout: string(frame["readout"]) ?? "",
                              carries: string(frame["carries"]) ?? "")
        }
    }

    /// A variant with no `name` is dropped; its arrays use the same helpers as the unit's own fields.
    private static func unitVariants(from value: Any?) -> [LookupUnit.Variant] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { element in
            guard let object = element as? [String: Any],
                  let name = string(object["name"]) else { return nil }
            return LookupUnit.Variant(name: name,
                                nodes: unitNodes(from: object["nodes"]),
                                edges: unitEdges(from: object["edges"]),
                                participants: lines(from: object["participants"]),
                                messages: unitMessages(from: object["messages"]),
                                frames: unitFrames(from: object["frames"]))
        }
    }

    private static func unitNodes(from value: Any?) -> [LookupDebrief.Node] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { element in
            guard let node = element as? [String: Any],
                  let id = string(node["id"]), let label = string(node["label"]) else { return nil }
            return LookupDebrief.Node(id: id, label: label, detail: string(node["detail"]))
        }
    }

    /// An edge with no `carries` is dropped: the author's rules forbid unlabeled arrows.
    private static func unitEdges(from value: Any?) -> [LookupDebrief.Edge] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { element in
            guard let edge = element as? [String: Any],
                  let from = string(edge["from"]), let to = string(edge["to"]),
                  let carries = string(edge["carries"]) else { return nil }
            return LookupDebrief.Edge(from: from, to: to, carries: carries)
        }
    }

    /// An untimed wait is `""`, which `SequenceMessage` expects.
    private static func unitMessages(from value: Any?) -> [LookupDebrief.Message] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { element in
            guard let message = element as? [String: Any],
                  let from = string(message["from"]), let to = string(message["to"]),
                  let label = string(message["label"]) else { return nil }
            return LookupDebrief.Message(from: from, to: to, label: label,
                                   duration: string(message["duration"]) ?? "")
        }
    }

    /// Every cell as a string; integer-valued numbers print without `.0`.
    private static func unitRows(from value: Any?) -> [[String]] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { row in
            guard let cells = row as? [Any] else { return nil }
            return cells.map { cell in
                if let text = cell as? String { return text }
                guard let number = cell as? NSNumber else { return "" }
                if CFNumberIsFloatType(number), number.doubleValue != number.doubleValue.rounded() {
                    return "\(number.doubleValue)"
                }
                return "\(number.intValue)"
            }
        }
    }

    static func terms(from value: Any?) -> [LookupTerm] {
        guard let array = value as? [Any] else { return [] }
        return array.compactMap { element in
            guard let object = element as? [String: Any],
                  let term = (object["term"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let explanation = (object["explanation"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !term.isEmpty, !explanation.isEmpty else { return nil }
            return LookupTerm(term: term, explanation: explanation)
        }
    }

    // MARK: - The run

    /// Time the CLI gets to exit by itself after its result before it is stopped. The answer does not wait on it.
    public static let resultGrace: TimeInterval = 2

    /// Wait for the CLI's own `result` line after a `StructuredOutput` call; above `AgentConversation.endOfTurnGrace` plus a fast hook.
    public static let structuredResultGrace: TimeInterval = 4

    /// Substring check first, then decode, so a line that only mentions the words does not end the turn.
    static func isResultLine(_ line: String) -> Bool {
        guard line.contains(#""type":"result""#) else { return false }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["type"] as? String == "result"
    }

    static func lineReporter(_ onActivity: (@Sendable (String) -> Void)?) -> (@Sendable (String) -> Void)? {
        guard let onActivity else { return nil }
        return { line in
            if let sentence = LookupActivity.describe(claudeLine: line) { onActivity(sentence) }
        }
    }

    /// Blocking: call off the main actor on the coordinator's concurrent queue, never `Task.detached`.
    /// A missing `permissionHandler` denies with a stated reason.
    public static func run(
        _ request: LookupRequest,
        options: Options = Options(),
        cancellation: ProcessRunner.CancelToken? = nil,
        permissionHandler: AgentConversation.PermissionHandler? = nil,
        onActivity: (@Sendable (String) -> Void)? = nil,
        onRawEvent: (@Sendable (AgentStreamEvent) -> Void)? = nil
    ) -> Result<LookupAnswer, LookupFailure> {
        let first = runOnce(request, options: options, cancellation: cancellation,
                            permissionHandler: permissionHandler, onActivity: onActivity, onRawEvent: onRawEvent)
        guard let skill = request.presentationSkill, case var .success(answer) = first else { return first }
        // Every required plan field must be present; one retry resumes the session naming the missing fields.
        var missing = skill.missingPlanFields(Self.planObject(answer.plan))
        var retries = 0
        if !missing.isEmpty, let session = answer.sessionID, options.commandOverride == nil,
           cancellation?.isCancelled != true {
            retries = 1
            let retry = planRetryRequest(request, session: session, missing: missing)
            if case let .success(second) = runOnce(retry, options: options, cancellation: cancellation,
                                                   permissionHandler: permissionHandler, onActivity: onActivity,
                                                   onRawEvent: onRawEvent) {
                let left = skill.missingPlanFields(Self.planObject(second.plan))
                if left.count < missing.count {
                    answer = second
                    missing = left
                }
            }
        }
        answer.planSkill = skill.tag
        answer.planMissing = missing
        Trace.line("presentation-skills: plan skill=\(skill.tag) ok=\(missing.isEmpty)"
                   + " missing=\(missing.isEmpty ? "none" : missing.joined(separator: ","))"
                   + " retries=\(retries) plan=\(answer.plan == nil ? "absent" : "present")")
        return .success(answer)
    }

    static func planObject(_ json: String?) -> [String: Any]? {
        json.flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }

    static func planRetryRequest(_ request: LookupRequest, session: String, missing: [String]) -> LookupRequest {
        let brief = "Your report's `plan` lacks these required fields, or leaves them empty: "
            + missing.joined(separator: ", ")
            + ". Return the whole report again with the same fields as before, and fill these plan fields from "
            + "what you already found. Do not start the research again."
        var retry = LookupRequest(runID: UUID(), brief: brief, cwd: request.cwd, parentSessionID: nil,
                                  resumeID: session, forkSessionID: nil,
                                  resolvedResumeModel: request.resumeModel, verb: request.verb)
        retry.presentationSkill = request.presentationSkill
        retry.browserTools = request.browserTools
        retry.boardID = request.boardID
        return retry
    }

    static func runOnce(
        _ request: LookupRequest,
        options: Options = Options(),
        cancellation: ProcessRunner.CancelToken? = nil,
        permissionHandler: AgentConversation.PermissionHandler? = nil,
        onActivity: (@Sendable (String) -> Void)? = nil,
        onRawEvent: (@Sendable (AgentStreamEvent) -> Void)? = nil
    ) -> Result<LookupAnswer, LookupFailure> {
        guard request.verb == .claude else { return .failure(.wrongRunner(request.verb)) }

        let binary: String
        let args: [String]
        if let override = options.commandOverride {
            binary = override.binary
            args = override.args
        } else {
            guard let found = options.candidateBinaries.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                return .failure(.binaryNotFound(.claude))
            }
            binary = found
            args = arguments(for: request, options: options)
        }

        // Kept so an idle end can hand back what the agent had said.
        let said = PartialAnswer()

        // The CLI may stay alive after its result, so the answer is taken off this line and the child stopped after a grace.
        let captured = ResultCapture()
        let stop = ResultStop(chainedTo: cancellation)
        defer { stop.finished() }
        let sessionID = request.sessionID
        let channels = options.channels
        let runID = request.runID

        let servers = ConnectedMCPServers.claudeNames(cwd: request.cwd)
        let promptText = prompt(for: request, connectedMCPServers: servers)
        let recorder = AgentRunRecorder(
            runID: request.runID, harness: HarnessID.claude.rawValue, binary: binary, args: args,
            prompt: promptText, model: options.model, effort: options.effort,
            governance: options.permissionMode,
            mcpServers: servers + (request.browserTools == nil ? [] : [BrowserToolsEndpoint.serverName]),
            authMode: AgentAuthMode.claude())

        let output: ProcessRunner.Output
        do {
            output = try AgentConversation.run(
                binary: binary,
                args: args,
                prompt: promptText,
                idleTimeout: options.idleTimeout,
                readerGrace: options.readerGrace,
                label: ProcessRunner.lookupLabel,
                // What the child's Stop event reports back; see `AgentStdinRegistry`.
                sessionID: request.sessionID,
                currentDirectory: URL(fileURLWithPath: request.cwd, isDirectory: true),
                cancellation: stop.token,
                permissionHandler: permissionHandler,
                channels: channels,
                onEvent: { event in
                    if case let .activity(sentence) = event { onActivity?(sentence) }
                },
                onRawEvent: { event in
                    if case let .text(text) = event.kind { said.append(text) }
                    captured.noteEvent(event)
                    onRawEvent?(event)
                    // The CLI's own `result` line is preferred (it has cost and usage); this covers a withheld one.
                    guard captured.isStructuredResult(event) else { return }
                    let work = captured.workCount
                    DispatchQueue.global(qos: .userInitiated)
                        .asyncAfter(deadline: .now() + Self.structuredResultGrace) {
                            guard captured.line == nil, captured.workCount == work,
                                  !channels.owesTurn(sessionID),
                                  let line = captured.structuredEnvelope(sessionID: sessionID),
                                  captured.claim(line) else { return }
                            stop.stop(after: 0, runID: runID, source: "structured-output")
                        }
                },
                onStdoutLine: { recorder.sawStdoutLine(); captured.noteRawLine($0) },
                // A result before a delivered message's turn is not final; a folded one is.
                foldedTurnGrace: options.foldedTurnGrace,
                onFinalResult: { line in
                    guard captured.claim(line) else { return }
                    stop.stop(after: Self.resultGrace, runID: runID, source: "result")
                }
            )
            recorder.finish(output)
        } catch let error as ProcessRunner.RunError {
            recorder.finish(error: error)
            // The caller's cancel wins; a stop because the run answered is an answer.
            if case .cancelled = error {
                if !stop.personCancelled, let answer = capturedAnswer(captured) { return answer }
                return .failure(.cancelled)
            }
            if let answer = capturedAnswer(captured) { return answer }
            switch error {
            case .binaryNotFound: return .failure(.binaryNotFound(.claude))
            case let .launchFailed(detail): return .failure(.launchFailed(detail))
            case let .idle(seconds): return .failure(.idle(seconds: seconds, partial: said.text))
            case let .toolStalled(tool, seconds): return .failure(.toolStalled(tool: tool, seconds: seconds, partial: said.text))
            case .incompleteOutput: return .failure(.incompleteOutput)
            case .incompleteInput: return .failure(.launchFailed("the question was not fully delivered before the agent exited"))
            case .cancelled: return .failure(.cancelled)
            }
        } catch {
            recorder.finish(error: error)
            if let answer = capturedAnswer(captured) { return answer }
            return .failure(.launchFailed(error.localizedDescription))
        }

        // Before the status check: a child stopped after its result exits on a signal.
        if let answer = capturedAnswer(captured) { return answer }

        guard output.status == 0 else {
            // The stream's own error wins over stderr noise.
            return .failure(.commandFailed(status: output.status,
                                           stderr: AgentRunFailureReason.pick(stderr: output.stderr,
                                                                              stdout: output.stdout).reason))
        }
        return parse(output.stdout)
    }

    /// `nil` falls back to parsing all of stdout.
    private static func capturedAnswer(_ captured: ResultCapture) -> Result<LookupAnswer, LookupFailure>? {
        guard let line = captured.line else { return nil }
        let parsed = parse(Data(line.utf8))
        if case let .failure(failure) = parsed, case .envelopeUnparseable = failure { return nil }
        return parsed
    }
}

/// A lock, not an actor: the reader thread, the timer queue and the blocked caller all touch it, and none can await.
private final class ResultCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var _line: String?
    /// Read off the raw line because the decoded event clips the input.
    private var structuredID: String?
    private var structuredInput: Any?
    private var lastText: String?
    /// Agent work seen (text, thinking, a tool call). A later turn moves it.
    private var work = 0

    /// Only the first line is taken, so one grace timer is armed per run.
    func claim(_ line: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard _line == nil else { return false }
        _line = line
        return true
    }

    var line: String? { lock.lock(); defer { lock.unlock() }; return _line }

    func noteRawLine(_ line: String) {
        guard line.contains(TurnWatch.structuredOutputTool), line.contains(#""type":"assistant""#),
              let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == "assistant",
              object["parent_tool_use_id"] == nil || object["parent_tool_use_id"] is NSNull,
              let message = object["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]] else { return }
        for block in content where block["type"] as? String == "tool_use"
            && block["name"] as? String == TurnWatch.structuredOutputTool {
            guard let id = block["id"] as? String, let input = block["input"] as? [String: Any] else { continue }
            lock.lock(); structuredID = id; structuredInput = input; lock.unlock()
        }
    }

    func noteEvent(_ event: AgentStreamEvent) {
        lock.lock(); defer { lock.unlock() }
        switch event.kind {
        case let .text(text): lastText = text; work += 1
        case .thinking, .toolUse: work += 1
        default: break
        }
    }

    var workCount: Int { lock.lock(); defer { lock.unlock() }; return work }

    func isStructuredResult(_ event: AgentStreamEvent) -> Bool {
        guard case let .toolResult(toolUseID, _, isError) = event.kind, !isError else { return false }
        lock.lock(); defer { lock.unlock() }
        return structuredInput != nil && structuredID == toolUseID
    }

    /// For a CLI that withholds its `result` line; carries no cost or usage.
    func structuredEnvelope(sessionID: String) -> String? {
        lock.lock()
        let input = structuredInput
        let text = lastText
        lock.unlock()
        guard let input else { return nil }
        var envelope: [String: Any] = ["type": "result", "subtype": "success", "is_error": false,
                                       "structured_output": input, "session_id": sessionID]
        if let text { envelope["result"] = text }
        guard JSONSerialization.isValidJSONObject(envelope),
              let data = try? JSONSerialization.data(withJSONObject: envelope) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// A run whose result is on its stream is complete; end the process, do not wait for its exit.
/// The caller's token is chained in, so a person's cancel still wins.
final class ResultStop: @unchecked Sendable {
    let token = ProcessRunner.CancelToken()
    private let outer: ProcessRunner.CancelToken?
    private let lock = NSLock()
    private var returned = false
    private var stopped = false
    private let started = DispatchTime.now()

    init(chainedTo outer: ProcessRunner.CancelToken?) {
        self.outer = outer
        let token = self.token
        outer?.arm { token.cancel() }
    }

    /// The caller's token fired; a result does not undo that.
    var personCancelled: Bool { outer?.isCancelled == true }

    var stoppedOnResult: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    /// Once per run; does nothing if the run has returned by then.
    func stop(after grace: TimeInterval, runID: UUID, source: String) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + grace) { [self] in
            lock.lock()
            let go = !returned && !stopped
            if go { stopped = true }
            lock.unlock()
            guard go else { return }
            let ms = (DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
            Trace.line("lookup closed on result run=\(runID.uuidString.lowercased()) ms=\(ms)"
                       + " process=terminating source=\(source)")
            token.cancel()
        }
    }

    func finished() {
        lock.lock(); returned = true; lock.unlock()
        token.disarm()
        outer?.disarm()
    }
}

/// A lock: written on the reader thread, read by the blocked caller. Keeps the tail, the agent's latest words.
private final class PartialAnswer: @unchecked Sendable {
    /// Long enough for a half-answer, short enough to speak.
    static let maxLength = 400

    private let lock = NSLock()
    private var blocks: [String] = []

    func append(_ block: String) {
        let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock(); blocks.append(trimmed); lock.unlock()
    }

    /// `nil` means the agent said nothing at all, which changes the failure sentence.
    var text: String? {
        lock.lock(); defer { lock.unlock() }
        let joined = blocks.joined(separator: " ")
        guard !joined.isEmpty else { return nil }
        guard joined.count > Self.maxLength else { return joined }
        return "…" + joined.suffix(Self.maxLength)
    }
}
