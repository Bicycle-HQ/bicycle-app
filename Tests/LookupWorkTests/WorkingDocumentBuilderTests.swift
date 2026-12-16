import Foundation
import Testing
@testable import Base
@testable import Compose

// VOI-28, VOI-96, VOI-101: the event -> UI adapter. `WorkingDocumentBuilder`
// turns the raw `AgentStreamEvent` stream into an openui-lang document for
// the "working island" — deterministic given its inputs (events, a `tick`,
// and a clock: `ingest`/`render`/`renderFolded` all take a `now:` a test
// pins).
//
// Two rounds landed on this file at once and both ship. VOI-96 rebuilt the
// LOOK: the timeline moved off the vendored `Accordion`/`AccordionItem` (a
// plain-string trigger, no per-item icon, no field for a timestamp) onto
// `Timeline`/`TimelineStep`, `RunStatus` and `Synthesis` — this island's own
// components, in `web/openui-island/src/components/`, which are authoritative
// over any sketch for prop order. A row's thought/command/result all live
// INSIDE its one `TimelineStep(...)` call now, not as separate child
// statements: one statement per row, not up to four.
//
// VOI-101 wrote the RULES a row obeys inside that look, and they are asserted
// here too: the title is the call's `description`, then what the agent said,
// then the binary for `Bash`, never the raw command line; "found so far" is
// the agent's latest paragraph kept by its TAIL; files read are distinct
// `Read`/`Glob` paths; the newest steps are the ones kept, the earliest fold;
// and the fold's title sits ABOVE the answer's own header.
@Suite("WorkingDocumentBuilder")
struct WorkingDocumentBuilderTests {
    /// A fixed instant every test pins `now:` to (or offsets from), so the
    /// relative timestamps are exact assertions rather than "whatever the
    /// wall clock said when this ran". Under 5 seconds old is "now"
    /// (`WorkingDocumentBuilder.relativeTime`), so ingesting and rendering
    /// all at `t0` puts every row's timestamp at "now".
    static let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    /// The one `Read` input every test below reuses.
    static let readInput = #"{"file_path":"/x/LookupRunner.swift"}"#
    /// `readInput`, pretty-printed and escaped exactly as it appears inside
    /// a quoted openui-lang string — the `command` field of a `Read` row.
    static let readPretty = #"{\n  \"file_path\": \"/x/LookupRunner.swift\"\n}"#

    // MARK: - The card's shape

    @Test("an empty builder renders a card with a header, a progress row, and a synthesis callout — no bottom status until something happens")
    func empty() {
        let doc = WorkingDocumentBuilder(title: "how does the lookup lane work?").render(now: Self.t0)
        let lines = doc.split(separator: "\n").map(String.init)
        #expect(lines.first == "root = Card([header, progress, synthesis])")
        #expect(lines.contains(#"header = CardHeader("how does the lookup lane work?", "")"#))
        #expect(lines.contains(#"progress = RunStatus("active", "0:00", "0", "0", "0s")"#))
        #expect(lines.contains(#"synthesis = Synthesis("Working…")"#))
        #expect(!doc.contains("outcome"))
    }

    @Test("'Working: ' is stripped from the title so the heading isn't duplicated, and the subtitle is empty")
    func workingPrefixStripped() {
        let doc = WorkingDocumentBuilder(title: "Working: fix the lookup lane").render(now: Self.t0)
        #expect(doc.contains(#"header = CardHeader("fix the lookup lane", "")"#))
        #expect(!doc.contains("\"Working: fix the lookup lane\""))
    }

    /// **The pin.** `TimelineStep`, `Timeline`, `RunStatus` and `Synthesis`
    /// are this island's OWN components — there is no vendored schema to read
    /// a key order off, the way `web/openui-island/CONTRACT.md` section 2
    /// does for the shipped catalogue. Their `z.object` key order, which IS
    /// the positional-argument order, is declared in:
    ///
    /// - `web/openui-island/src/components/Timeline.js`
    ///   → `TimelineStep(id, title, tool, status, timestamp, thought,
    ///      commandPreview, command, resultSummary)` and `Timeline(items)`
    /// - `web/openui-island/src/components/RunStatus.js`
    ///   → `RunStatus(state, elapsed, calls, files, sinceActivity)`
    /// - `web/openui-island/src/components/Synthesis.js`
    ///   → `Synthesis(text)`
    ///
    /// A drift between those files and this one shows up here as a red test
    /// rather than as a blank island nobody can explain. Every field is
    /// emitted as a quoted string — `calls`/`files` included — because there
    /// is no confirmed numeric-literal syntax in openui-lang worth risking a
    /// whole document's parse over; the JS side coerces.
    @Test("TimelineStep and RunStatus are emitted in the prop order their own components declare")
    func propOrderIsPinned() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .thinking(text: "th")), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        b.ingest(.init(kind: .toolResult(toolUseID: "tu_1", text: "res", isError: false)), now: Self.t0)
        b.tick(elapsed: 9, sinceLastActivity: 2)
        let doc = b.render(now: Self.t0)

        #expect(doc.contains(
            #"c1 = TimelineStep("c1", "Reading LookupRunner.swift", "", "active", "now", "th", "#
                + #""Reading LookupRunner.swift", "\#(Self.readPretty)", "res")"#
        ))
        #expect(doc.contains(#"progress = RunStatus("active", "0:09", "1", "1", "2s")"#))
        #expect(doc.contains("timeline = Timeline([c1])"))
        #expect(!doc.contains("RunStatus(\"active\", \"0:09\", 1,"), "every field is a string, never a bare number")
    }

    @Test("two tool calls become two timeline rows in order, each carrying its own command and a live status on the last one")
    func twoCalls() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "tu_2", name: "Grep", inputJSON: #"{"pattern":"parentForNewWorkingIsland"}"#)), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc.hasPrefix("root = Card([header, progress, synthesis, timeline])"))
        #expect(doc.contains("timeline = Timeline([c1, c2])"))
        #expect(doc.contains(#"c1 = TimelineStep("c1", "Reading LookupRunner.swift", "", "done", "now", "", "Reading LookupRunner.swift", "\#(Self.readPretty)", "")"#))
        #expect(doc.contains(#"c2 = TimelineStep("c2", "Searching for 'parentForNewWorkingIsland'", "", "active", "now", "", "Searching for 'parentForNewWorkingIsland'", "{\n  \"pattern\": \"parentForNewWorkingIsland\"\n}", "")"#))
        #expect(doc.contains(#"progress = RunStatus("active", "0:00", "2", "1", "0s")"#))
        #expect(b.stepCount == 2)
    }

    /// A built-in tool keeps its name as the grey `tool` field; an MCP
    /// phrase already names the server and the tool, so `tool` is empty
    /// rather than printing the wire name a second time.
    @Test("an MCP row's tool field is empty; a built-in row keeps its tool name")
    func mcpRowDropsTheToolSuffix() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "mcp__claude_ai_Linear__get_project",
                                      inputJSON: #"{"id":"VOI-20"}"#)), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "tu_2", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains(#"c1 = TimelineStep("c1", "Linear: get project VOI-20", "", "done", "now", "", "Linear: get project VOI-20", "{\n  \"id\": \"VOI-20\"\n}", "")"#))
        #expect(!doc.contains("mcp__claude_ai_Linear__get_project"))
        #expect(doc.contains(#"c2 = TimelineStep("c2", "Reading LookupRunner.swift", "", "active", "now", "", "Reading LookupRunner.swift", "\#(Self.readPretty)", "")"#))
        #expect(!doc.contains("· Read"), "the tool name has its own prop; printing it twice is the wire showing through")
    }

    // MARK: - What a row is headed (VOI-96's description, VOI-101's chain)

    /// A tool call's own `description` field, when present, becomes the row's
    /// title instead of the mechanical phrase — the phrase still becomes the
    /// command-line preview, since it is the closest thing to "the command"
    /// a non-`Bash` call has.
    @Test("a tool call's description field becomes the row's title when present")
    func descriptionBecomesTitle() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(
            id: "tu_1", name: "Bash",
            inputJSON: #"{"command":"npm run build","description":"Build the island bundle"}"#
        )), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains(#"c1 = TimelineStep("c1", "Build the island bundle", "", "active", "now", "", "npm run build", "npm run build", "")"#))
    }

    /// The one place the two rounds' title rules meet. VOI-101 titles a step
    /// with what the agent said before it; VOI-96 found a `description` in
    /// the payload that was being thrown away. The `description` is written
    /// for exactly this slot, so it wins — and the paragraph the agent said
    /// is not lost, it is still what `Synthesis` shows.
    @Test("a description outranks what the agent said; what was said outranks the phrase")
    func descriptionOutranksWhatWasSaid() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .text(text: "Now I will build it.")), now: Self.t0)
        b.ingest(.init(kind: .toolUse(
            id: "tu_1", name: "Bash",
            inputJSON: #"{"command":"npm run build","description":"Build the island bundle"}"#
        )), now: Self.t0)
        b.ingest(.init(kind: .text(text: "Now I will read the runner.")), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "tu_2", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains(#"TimelineStep("c1", "Build the island bundle", """#))
        #expect(doc.contains(#"TimelineStep("c2", "Now I will read the runner.", """#))
        #expect(!doc.contains(#""Reading LookupRunner.swift", "Read""#), "the phrase yields to the agent's own words")
    }

    /// VOI-101's whole ticket: the owner's run-32 screenshot was a wall of
    /// shell. The command survives as the row's command line; the title is a
    /// sentence written for a reader.
    @Test("the assistant text before a call is that call's title, and the command is only the command line")
    func titleIsWhatTheAgentSaid() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .text(text: "First I want to see how the working island is built.")), now: Self.t0)
        b.ingest(.init(kind: .toolUse(
            id: "tu_1", name: "Bash",
            inputJSON: #"{"command":"entire graph search --repo . --profile full --query x"}"#
        )), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains(#"TimelineStep("c1", "First I want to see how the working island is built.", """#))
        #expect(doc.contains("entire graph search"), "the command survives — as the row's command line")
        #expect(!doc.contains(#""Running: entire"#), "never the raw command as the title")
    }

    /// With nothing said and no description, the phrase stands in — except
    /// for `Bash`, whose phrase IS the command ("Running: entire graph search
    /// …"), which is exactly what this ticket exists to get off the front of
    /// the card.
    @Test("with nothing said, a Bash step is titled by its binary and never by its command")
    func bashFallsBackToItsBinary() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(
            id: "tu_1", name: "Bash",
            inputJSON: #"{"command":"entire graph search --repo . --query x 2>&1 | head -150"}"#
        )), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "tu_2", name: "Bash", inputJSON: "{}")), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains(#"TimelineStep("c1", "Running entire", """#))
        #expect(!doc.contains(#""Running: "#))
        #expect(doc.contains(#"TimelineStep("c2", "Running a command", """#))
    }

    /// One sentence said before one call titles that call and no other — the
    /// next call has its own words, its own description, or falls back to
    /// its phrase.
    @Test("said text titles the next call only")
    func saidTextIsConsumedByOneCall() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .text(text: "Checking the runner.")), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "tu_2", name: "Grep", inputJSON: #"{"pattern":"fork"}"#)), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains(#"TimelineStep("c1", "Checking the runner.", """#))
        #expect(doc.contains(#"TimelineStep("c2", "Searching for 'fork'", """#))
    }

    // MARK: - Found so far

    /// `.text` used to be a deliberate no-op. It is the most valuable thing
    /// on the stream: it is what `LookupRunner.PartialAnswer` hands back when
    /// a run ends idle, and there is no reason a person should have to wait
    /// for the run to fail to read it. `Synthesis` is where it lands.
    @Test("the agent's own narration becomes the Found-so-far text")
    func narrationBecomesSynthesis() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .text(text: "The runner forks the parent session.")), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        b.ingest(.init(kind: .text(text: "It reuses the session id so the transcript continues.")), now: Self.t0)
        #expect(b.render(now: Self.t0).contains(
            #"synthesis = Synthesis("It reuses the session id so the transcript continues.")"#
        ))
        #expect(b.foundSoFar == "It reuses the session id so the transcript continues.")
    }

    @Test("an agent that has said nothing has no found-so-far text, only the working line")
    func noFoundSoFarBeforeTheAgentSpeaks() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .text(text: "   \n  ")), now: Self.t0)
        #expect(b.foundSoFar == nil)
        #expect(b.render(now: Self.t0).contains(#"synthesis = Synthesis("Working…")"#))
    }

    @Test("a long paragraph keeps its tail, capped")
    func foundSoFarKeepsTheTail() throws {
        var b = WorkingDocumentBuilder(title: "t")
        let long = String(repeating: "a", count: 40) + String(repeating: "b", count: 400)
        b.ingest(.init(kind: .text(text: long)), now: Self.t0)
        let found = try #require(b.foundSoFar)
        #expect(found.hasPrefix("…"))
        #expect(found.hasSuffix("b"))
        #expect(!found.contains("a"), "the tail is what the agent had got to, not where it started")
        #expect(found.count == WorkingDocumentBuilder.maxFoundSoFarLength + 1)
    }

    // MARK: - The RunStatus counters

    /// The strip's two clocks come from `tick`, pushed in by
    /// `WorkingIslandDriver` every second — not from the `now:` a test pins,
    /// which measures a ROW's age. See "Two clocks" in the builder.
    @Test("RunStatus counts elapsed, calls, distinct files and silence, and its clocks come from tick")
    func runStatusCounters() {
        var b = WorkingDocumentBuilder(title: "t")
        #expect(b.render(now: Self.t0).contains(#"progress = RunStatus("active", "0:00", "0", "0", "0s")"#))

        for i in 0..<7 {
            b.ingest(.init(kind: .toolUse(id: "tu_\(i)", name: "Read",
                                          inputJSON: #"{"file_path":"/x/F\#(i % 3).swift"}"#)), now: Self.t0)
        }
        b.tick(elapsed: 161, sinceLastActivity: 4)
        #expect(b.render(now: Self.t0).contains(#"progress = RunStatus("active", "2:41", "7", "3", "4s")"#))
        #expect(b.fileCount == 3, "the same file read three times is one file")

        // A second tick moves the strip on its own, with no event between:
        // that is the "it must move every second while live" requirement.
        b.tick(elapsed: 162, sinceLastActivity: 5)
        #expect(b.render(now: Self.t0).contains(#"progress = RunStatus("active", "2:42", "7", "3", "5s")"#))
    }

    /// Files read counts `Read` and `Glob` and nothing else — a `Bash` that
    /// happens to `cat` a file is not something this can see, and guessing
    /// would make the number a lie.
    @Test("only Read and Glob contribute to the file count, and each path once")
    func fileCountIsReadAndGlobOnly() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(id: "1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "2", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "3", name: "Glob", inputJSON: #"{"pattern":"Sources/**/*.swift"}"#)), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "4", name: "Grep", inputJSON: #"{"pattern":"x"}"#)), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "5", name: "Bash", inputJSON: #"{"command":"cat /x/Y.swift"}"#)), now: Self.t0)
        #expect(b.fileCount == 2)
        #expect(b.stepCount == 5)
        #expect(b.render(now: Self.t0).contains(#"RunStatus("active", "0:00", "5", "2", "0s")"#))
    }

    // MARK: - Thoughts

    @Test("a thinking event with no text renders nothing at all")
    func emptyThinkingIsDropped() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .thinking(text: "")), now: Self.t0)
        b.ingest(.init(kind: .thinking(text: "   \n  ")), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc == WorkingDocumentBuilder(title: "t").render(now: Self.t0))
        #expect(!doc.contains("Thinking"))
    }

    @Test("a thought lands inside the item of the call it preceded")
    func thoughtJoinsTheFollowingCall() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .thinking(text: "The runner forks the parent session, so check LookupRunner first.")), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains(#"c1 = TimelineStep("c1", "Reading LookupRunner.swift", "", "active", "now", "The runner forks the parent session, so check LookupRunner first.", "Reading LookupRunner.swift", "\#(Self.readPretty)", "")"#))
    }

    @Test("a trailing thought with no call after it is its own item")
    func trailingThoughtIsItsOwnItem() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        b.ingest(.init(kind: .thinking(text: "That is enough to answer.")), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains(#"c1 = TimelineStep("c1", "Reading LookupRunner.swift", "", "done", "now", "", "Reading LookupRunner.swift", "\#(Self.readPretty)", "")"#))
        #expect(doc.contains(#"c2 = TimelineStep("c2", "Thinking", "", "active", "now", "That is enough to answer.", "", "", "")"#))
        #expect(doc.contains("timeline = Timeline([c1, c2])"))
    }

    // MARK: - What came back

    @Test("a failed tool result lands on its own call's row, as a resultSummary")
    func errorJoinsItsCall() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "tu_2", name: "Grep", inputJSON: #"{"pattern":"x"}"#)), now: Self.t0)
        b.ingest(.init(kind: .toolResult(toolUseID: "tu_1", text: "denied", isError: true)), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains(#"c1 = TimelineStep("c1", "Reading LookupRunner.swift", "", "error", "now", "", "Reading LookupRunner.swift", "\#(Self.readPretty)", "denied")"#))
        #expect(doc.contains(#"c2 = TimelineStep("c2", "Searching for 'x'", "", "active", "now", "", "Searching for 'x'", "{\n  \"pattern\": \"x\"\n}", "")"#))
    }

    @Test("a failed tool result whose call is unknown becomes its own item")
    func orphanErrorIsItsOwnItem() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolResult(toolUseID: "tu_gone", text: "denied", isError: true)), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains(#"c1 = TimelineStep("c1", "Error", "", "error", "now", "", "", "", "denied")"#))
        #expect(b.stepCount == 0)
    }

    /// A result for a step that slid off the top belongs to something the
    /// card no longer shows — it is not an orphan, and minting a bare "Error"
    /// row for it would be a row about nothing (VOI-101).
    @Test("a result for a step that has folded away does not mint a row for it")
    func resultForAFoldedStepIsSilent() {
        var b = WorkingDocumentBuilder(title: "t")
        for i in 0...(WorkingDocumentBuilder.maxSteps) {
            b.ingest(.init(kind: .toolUse(id: "tu_\(i)", name: "Read",
                                          inputJSON: #"{"file_path":"/f\#(i).swift"}"#)), now: Self.t0)
        }
        let before = b.render(now: Self.t0)
        b.ingest(.init(kind: .toolResult(toolUseID: "tu_0", text: "denied", isError: true)), now: Self.t0)
        #expect(b.render(now: Self.t0) == before, "the step it belongs to is no longer on the card")
    }

    @Test("a succeeding tool result adds a derived one-line summary, not the raw payload")
    func successfulResultAddsASummary() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        let before = b.render(now: Self.t0)
        #expect(!before.contains("import Foundation"))
        b.ingest(.init(kind: .toolResult(toolUseID: "tu_1", text: "1\timport Foundation", isError: false)), now: Self.t0)
        let after = b.render(now: Self.t0)
        #expect(after != before)
        // The tab in the payload reaches the document as a tab: `OpenUILang
        // .string` escapes quotes, backslashes and newlines, and leaves every
        // other character alone.
        #expect(after.contains(
            #"c1 = TimelineStep("c1", "Reading LookupRunner.swift", "", "active", "now", "", "Reading LookupRunner.swift", "\#(Self.readPretty)", "1"#
                + "\t" + #"import Foundation")"#
        ))
    }

    /// A JSON result shaped like a search response — a `hits` array of
    /// objects carrying a `file` and a `line` — summarises to "N hits ·
    /// top: …", the design's own example (VOI-96 item 10).
    @Test("a JSON result with a hits array summarises to a count and the top entries")
    func summarizesAHitsArray() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "mcp__gbrain__search", inputJSON: #"{"query":"x"}"#)), now: Self.t0)
        let payload = #"{"schema_version":"1.1","provider":"gbrain","hits":[{"file":"AuthoringCoordinator.swift","line":217},{"file":"FollowUpDriver.swift","line":12},{"file":"Other.swift","line":3}]}"#
        b.ingest(.init(kind: .toolResult(toolUseID: "tu_1", text: payload, isError: false)), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains(#""3 hits · top: AuthoringCoordinator.swift:217, FollowUpDriver.swift:12, …""#))
        #expect(!doc.contains("schema_version"))
    }

    // MARK: - A call that has not answered (VOI-93)

    @Test("a call still unanswered says so inline, as an amber resultSummary, without becoming a row of its own")
    func waitingNoteJoinsItsCall() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "mcp__gbrain__search", inputJSON: #"{"query":"x"}"#)), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "tu_2", name: "Grep", inputJSON: #"{"pattern":"x"}"#)), now: Self.t0)
        b.note(waitingOn: "tu_1", tool: "mcp__gbrain__search", seconds: 60)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains(#"c1 = TimelineStep("c1", "gbrain: search x", "", "waiting", "now", "", "gbrain: search x", "{\n  \"query\": \"x\"\n}", "mcp__gbrain__search has not answered for 60 s")"#))
        #expect(doc.contains("timeline = Timeline([c1, c2])"), "no extra row — two calls, two items")
        #expect(!doc.contains("Callout(\"warning\""), "the note is the row's own state, not a separate callout")
        #expect(b.stepCount == 2)
    }

    @Test("a result that finally arrives replaces the waiting note with its own summary")
    func waitingNoteClearsOnResult() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        let before = b.render(now: Self.t0)
        b.note(waitingOn: "tu_1", tool: "Read", seconds: 60)
        let waiting = b.render(now: Self.t0)
        #expect(waiting != before)
        #expect(waiting.contains("Read has not answered for 60 s"))
        b.ingest(.init(kind: .toolResult(toolUseID: "tu_1", text: "1\timport Foundation", isError: false)), now: Self.t0)
        let after = b.render(now: Self.t0)
        #expect(!after.contains("has not answered"))
        #expect(after.contains("1\timport Foundation"))
    }

    /// A failure is the better news, and it must not be displaced by — nor
    /// itself displace into — a note about how long the failure took.
    @Test("an error wins over a waiting note, in either order")
    func errorWinsOverWaitingNote() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        b.note(waitingOn: "tu_1", tool: "Read", seconds: 60)
        b.ingest(.init(kind: .toolResult(toolUseID: "tu_1", text: "denied", isError: true)), now: Self.t0)
        let expected = #"c1 = TimelineStep("c1", "Reading LookupRunner.swift", "", "error", "now", "", "Reading LookupRunner.swift", "\#(Self.readPretty)", "denied")"#
        #expect(b.render(now: Self.t0).contains(expected))

        var second = WorkingDocumentBuilder(title: "t")
        second.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        second.ingest(.init(kind: .toolResult(toolUseID: "tu_1", text: "denied", isError: true)), now: Self.t0)
        second.note(waitingOn: "tu_1", tool: "Read", seconds: 60)
        #expect(second.render(now: Self.t0).contains(expected))
    }

    /// A call that has already answered — successfully — keeps its summary.
    /// Writing "has not answered" over news that arrived would be the card
    /// contradicting itself.
    @Test("a call that already answered is never given a waiting note")
    func answeredCallTakesNoNote() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        b.ingest(.init(kind: .toolResult(toolUseID: "tu_1", text: "1\timport Foundation", isError: false)), now: Self.t0)
        b.note(waitingOn: "tu_1", tool: "Read", seconds: 60)
        let doc = b.render(now: Self.t0)
        #expect(!doc.contains("has not answered"))
        #expect(doc.contains("1\timport Foundation"))
    }

    @Test("a call with no row of its own is not given one by a waiting note")
    func waitingNoteOnAnUnknownCallIsANoOp() {
        var b = WorkingDocumentBuilder(title: "t")
        let before = b.render(now: Self.t0)
        b.note(waitingOn: "tu_gone", tool: "Bash", seconds: 60)
        #expect(b.render(now: Self.t0) == before)
        #expect(b.stepCount == 0)
    }

    @Test("a permission ask is its own item, in sequence with the calls around it")
    func permission() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        b.ingest(.init(kind: .permission(tool: "Bash")), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "tu_2", name: "Grep", inputJSON: #"{"pattern":"x"}"#)), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains(#"c2 = TimelineStep("c2", "Permission · Bash", "", "waiting", "now", "", "", "", "Waiting for permission: Bash")"#))
        #expect(doc.contains("timeline = Timeline([c1, c2, c3])"))
    }

    // MARK: - Newest visible, earliest folded

    /// Reversed by VOI-101, and it survives the visual round. A run past the
    /// cap used to keep its FIRST forty steps and fold everything after, so
    /// the card froze on ancient history exactly when a person most wanted to
    /// know what it was doing now.
    ///
    /// Two things hide a row and one line reports both: `maxSteps` slides the
    /// earliest off on INGESTION, and `recentWindow` holds the rest back at
    /// RENDER. A reader is being told how many steps they are not looking at,
    /// and that is one number.
    @Test("past maxSteps the newest steps stay, the earliest fold, and one line counts everything hidden")
    func capKeepsTheNewest() {
        var b = WorkingDocumentBuilder(title: "t")
        for i in 0..<(WorkingDocumentBuilder.maxSteps + 3) {
            b.ingest(.init(kind: .toolUse(id: "tu_\(i)", name: "Grep", inputJSON: #"{"pattern":"p\#(i)"}"#)), now: Self.t0)
        }
        let doc = b.render(now: Self.t0)

        #expect(b.stepCount == WorkingDocumentBuilder.maxSteps + 3, "RunStatus counts every call, folded or not")
        // 43 calls: 3 slid off on ingestion, 34 held back by the window.
        #expect(doc.contains(#"earlier = TimelineStep("earlier", "… 37 earlier steps", "", "note", "", "", "", "", "")"#))
        #expect(doc.contains("timeline = Timeline([earlier, c35, c36, c37, c38, c39, c40])"))
        #expect(doc.contains(#"TimelineStep("c35", "Searching for 'p37'", """#),
                "the oldest step still shown is the 38th, not the first")
        #expect(doc.contains(#"TimelineStep("c40", "Searching for 'p42'", """#))
        #expect(!doc.contains("'p0'"))
        #expect(!doc.contains("'p36'"))
        #expect(!doc.contains("and 3 more"), "a sliding window has no overflow at the bottom")

        b.ingest(.init(kind: .toolUse(id: "tu_more", name: "Grep", inputJSON: #"{"pattern":"last"}"#)), now: Self.t0)
        #expect(b.render(now: Self.t0).contains(#"earlier = TimelineStep("earlier", "… 38 earlier steps", "", "note", "", "", "", "", "")"#))
        #expect(b.stepCount == WorkingDocumentBuilder.maxSteps + 4)
    }

    // MARK: - Shape invariants

    @Test("a very long command is clipped on a line boundary with a trailing ellipsis")
    func clipsLongInput() {
        var b = WorkingDocumentBuilder(title: "t")
        let command = String(repeating: "echo hello world; ", count: 200)
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Bash", inputJSON: #"{"command":"\#(command)"}"#)), now: Self.t0)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains(#"\n…"#))
        // One statement per physical line survives the clip: the clipped
        // command is still escaped, never pasted in raw.
        #expect(doc.split(separator: "\n").count == doc.split(separator: "\n").filter { $0.contains(" = ") }.count)
    }

    @Test("finish flips the outcome and the progress state; failure flips both the other way")
    func finish() {
        var b = WorkingDocumentBuilder(title: "t")
        b.finish(spoken: "It forks the parent session.", failure: nil)
        let doc = b.render(now: Self.t0)
        #expect(doc.contains("root = Card([header, progress, outcome])"), "no synthesis or timeline once finished, with nothing to show")
        #expect(doc.contains(#"progress = RunStatus("done", "0:00", "0", "0", "")"#))
        #expect(doc.contains("outcome = Callout(\"success\", \"Status\", \"It forks the parent session.\")"))

        var f = WorkingDocumentBuilder(title: "t")
        f.finish(spoken: nil, failure: "timed out")
        let failedDoc = f.render(now: Self.t0)
        #expect(failedDoc.contains(#"progress = RunStatus("error", "0:00", "0", "0", "")"#))
        #expect(failedDoc.contains("outcome = Callout(\"error\", \"Status\", \"timed out\")"))
    }

    @Test("every rendered line is one statement whose quoting is balanced")
    func oneStatementPerLine() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/agent-stream/lookup-1.jsonl")
        var b = WorkingDocumentBuilder(title: "fixture")
        for e in try AgentStreamEvent.load(fixture: url) { b.ingest(e, now: Self.t0) }
        b.ingest(.init(kind: .permission(tool: "Bash")), now: Self.t0)
        b.ingest(.init(kind: .toolResult(toolUseID: "nope", text: "denied \"loudly\"\nand twice", isError: true)), now: Self.t0)
        b.finish(spoken: "Five files.", failure: nil)

        for line in b.render(now: Self.t0).split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            #expect(line.range(of: "^[A-Za-z][A-Za-z0-9_]* = [A-Za-z]", options: .regularExpression) != nil,
                    "not a statement: \(line)")
            var quotes = 0
            var escaped = false
            for c in line {
                if escaped { escaped = false; continue }
                if c == "\\" { escaped = true; continue }
                if c == "\"" { quotes += 1 }
            }
            #expect(quotes % 2 == 0, "unbalanced quoting: \(line)")
        }
    }

    @Test("the recorded lookup renders a document every identifier of which is defined exactly once, root first")
    func fixture() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/agent-stream/lookup-1.jsonl")
        var b = WorkingDocumentBuilder(title: "fixture")
        for e in try AgentStreamEvent.load(fixture: url) { b.ingest(e, now: Self.t0) }
        let lines = b.render(now: Self.t0).split(separator: "\n").map(String.init)
        #expect(lines.first?.hasPrefix("root = ") == true)
        let ids = lines.compactMap { $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) }
        #expect(Set(ids).count == ids.count)
        let referenced = Set(lines.flatMap { line in line.split(whereSeparator: { "[], ()".contains($0) }).map(String.init) }.filter { ids.contains($0) })
        #expect(referenced.isSubset(of: Set(ids)))
        #expect(b.stepCount > 0)
        // The recorded run's one thinking block is empty (the CLI's
        // stream-json hands us thinking blocks with no text) — the bug this
        // shape was rebuilt to fix. Nothing about it should reach the page.
        #expect(!b.render(now: Self.t0).contains("\"Thinking\""))
    }

    // MARK: - Folding the timeline into the answer (the owner's "merge them")

    @Test("renderFolded prefixes every id, carries the title, and drops the header and Status callout")
    func renderFoldedPrefixesAndFolds() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .thinking(text: "Check LookupRunner first.")), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        b.ingest(.init(kind: .toolUse(id: "tu_2", name: "Grep", inputJSON: #"{"pattern":"x"}"#)), now: Self.t0)
        b.ingest(.init(kind: .toolResult(toolUseID: "tu_2", text: "denied", isError: true)), now: Self.t0)
        b.finish(spoken: "Two files.", failure: nil)

        let fold = b.renderFolded(prefix: "w_", title: "How I explored it · 2 tool calls, 1 file, 0:48", now: Self.t0)
        let text = fold.statements.joined(separator: "\n")

        #expect(fold.rootID == "w_fold")
        // a043afbe: the fold is one WorkFold line, no Accordion/AccordionItem.
        #expect(text.contains(
            #"w_fold = WorkFold("How I explored it · 2 tool calls, 1 file, 0:48", [w_timeline])"#
        ))
        #expect(text.contains("w_timeline = Timeline([w_c1, w_c2])"))
        #expect(text.contains(#"w_c1 = TimelineStep("w_c1", "Reading LookupRunner.swift", "", "done", "now", "Check LookupRunner first.", "Reading LookupRunner.swift", "\#(Self.readPretty)", "")"#))
        #expect(text.contains(#"w_c2 = TimelineStep("w_c2", "Searching for 'x'", "", "error", "now", "", "Searching for 'x'", "{\n  \"pattern\": \"x\"\n}", "denied")"#))

        // The answer IS the outcome once it lands, so the Status callout, the
        // "Working" header and the run's own counters have nothing left to
        // say. And no row is ever "active" in a folded (finished) view.
        #expect(!text.contains("Status"))
        #expect(!text.contains("CardHeader"))
        #expect(!text.contains("RunStatus"))
        #expect(!text.contains("Synthesis"))
        #expect(!text.contains("root ="))
        #expect(!text.contains("\"active\""))

        // Every id prefixed, defined once, and referenced once by something
        // else in the fold — except the fold's own root, which is what the
        // model's `root = Card([...])` names.
        let ids = fold.statements.compactMap {
            $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces)
        }
        #expect(ids.allSatisfy { $0.hasPrefix("w_") }, "an unprefixed id can collide with the model's own: \(ids)")
        #expect(Set(ids).count == ids.count, "every id defined exactly once")
        for id in ids where id != fold.rootID {
            let references = fold.statements.filter { line in
                line.split(whereSeparator: { "[], ()".contains($0) }).map(String.init).contains(id)
                    && line.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) != id
            }
            #expect(references.count == 1, "\(id) is referenced \(references.count) times, not once")
        }
    }

    @Test("an empty run still folds into one closed, empty section")
    func renderFoldedWithNothingInIt() {
        let fold = WorkingDocumentBuilder(title: "t")
            .renderFolded(prefix: "w_", title: "How I explored it · 0 tool calls, 0 files, 0:01", now: Self.t0)
        let text = fold.statements.joined(separator: "\n")
        #expect(text.contains(
            #"w_fold = WorkFold("How I explored it · 0 tool calls, 0 files, 0:01", [])"#
        ))
        #expect(!text.contains("w_timeline"), "an empty Timeline is a component with nothing in it")
    }

    /// The seed the island shows while the answer is still being written: a
    /// blank card under a folded timeline told a person nothing, and what
    /// the agent had already found was sitting right there.
    @Test("the streaming seed carries the found-so-far paragraph, and nothing when there is none")
    func seedDocument() {
        var b = WorkingDocumentBuilder(title: "t")
        #expect(b.seedDocument(prefix: "w_") == "")

        b.ingest(.init(kind: .text(text: "It forks the parent session.")), now: Self.t0)
        let seed = b.seedDocument(prefix: "w_")
        #expect(seed.split(separator: "\n").first == "root = Card([w_found])")
        #expect(seed.contains(#"w_found = TextContent("It forks the parent session.")"#))

        let fold = b.renderFolded(prefix: "w_", title: "How I explored it · 0 tool calls, 0 files, 0:03", now: Self.t0)
        let combined = WorkingDocumentBuilder.combine(document: seed, fold: fold)
        #expect(combined.split(separator: "\n").first == "root = Card([w_found, w_fold])",
                "what was found above, the fold under it — never a blank card")
    }

    /// The combining rule (a043afbe): the fold goes LAST in the model's own
    /// root list, under the answer's `CardHeader`, and the fold's statements
    /// go last so the two halves never interleave.
    @Test("combine puts the fold last in the model's root list, under the answer's CardHeader")
    func combineInsertsIntoTheModelsRoot() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        let fold = b.renderFolded(prefix: "w_", title: "How I explored it · 1 tool call, 1 file, 0:03", now: Self.t0)

        let model = """
        root = Card([header, lede])
        header = CardHeader("VOI-55", "The walking skeleton is stubbed")
        lede = TextCallout("info", "It is stubbed", "Two of the four seams are placeholders.")
        """
        let combined = WorkingDocumentBuilder.combine(document: model, fold: fold)
        let lines = combined.split(separator: "\n").map(String.init)

        #expect(lines.first == "root = Card([header, lede, w_fold])")
        #expect(lines.contains(#"header = CardHeader("VOI-55", "The walking skeleton is stubbed")"#))
        #expect(lines.last == "w_fold = WorkFold(\"How I explored it · 1 tool call, 1 file, 0:03\", [w_timeline])")
        // The invariant the page depends on: one statement per physical line,
        // every id defined exactly once across the WHOLE document.
        let ids = lines.compactMap { $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) }
        #expect(Set(ids).count == ids.count)
        #expect(lines.allSatisfy { $0.range(of: "^[A-Za-z][A-Za-z0-9_]* = [A-Za-z]", options: .regularExpression) != nil })
    }

    /// A push lands four times a second, so most pushes arrive before the
    /// model has finished writing its `root` line. A document with no root at
    /// all renders nothing, so the fold carries a provisional one.
    @Test("combine before the model's root line arrives shows the fold alone under a provisional root")
    func combineBeforeTheRootLine() {
        var b = WorkingDocumentBuilder(title: "t")
        b.ingest(.init(kind: .toolUse(id: "tu_1", name: "Read", inputJSON: Self.readInput)), now: Self.t0)
        let fold = b.renderFolded(prefix: "w_", title: "How I explored it · 1 tool call, 1 file, 0:03", now: Self.t0)

        for partial in ["", "root = Ca", "root = Card([hea"] {
            let combined = WorkingDocumentBuilder.combine(document: partial, fold: fold)
            #expect(combined.split(separator: "\n").first == "root = Card([w_fold])",
                    "a half-written root line is not a root line: \(partial)")
            #expect(!combined.contains("root = Ca\n"), "the half-written line must not reach the page")
            #expect(combined.contains("w_fold = WorkFold("))
        }
    }

    @Test("combine into an empty root list produces a well-formed list")
    func combineIntoAnEmptyRoot() {
        let fold = WorkingDocumentBuilder(title: "t")
            .renderFolded(prefix: "w_", title: "How I explored it · 0 tool calls, 0 files, 0:01", now: Self.t0)
        let combined = WorkingDocumentBuilder.combine(document: "root = Card([])", fold: fold)
        #expect(combined.split(separator: "\n").first == "root = Card([w_fold])")
    }
}

// MARK: - VOI-103: the facts a card can be rebuilt from

@Suite("WorkingDocumentBuilder — activity facts (VOI-103)")
struct WorkingDocumentBuilderActivityTests {

    private let clock = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("ingest returns the fact it just folded in, carrying the title the builder computed")
    func ingestReturnsTheRenderedFact() throws {
        var builder = WorkingDocumentBuilder(title: "Working: why?")
        let fact = builder.ingest(
            AgentStreamEvent(kind: .toolUse(id: "t1", name: "Read",
                                            inputJSON: #"{"file_path":"Sources/CanvasCore/Frames.swift"}"#)),
            now: clock
        )
        guard case let .toolUse(id, title, tool, preview, path) = try #require(fact) else {
            Issue.record("expected a toolUse fact"); return
        }
        #expect(id == "t1")
        #expect(tool == "", "d4b35f54: the tool name is never printed after the title")
        #expect(path == "Sources/CanvasCore/Frames.swift")
        #expect(preview.contains("Frames.swift"))
        #expect(builder.render(now: clock).contains(title), "the fact carries what the card shows")
    }

    @Test("an event nothing can see returns no fact")
    func silentEventsRecordNothing() {
        var builder = WorkingDocumentBuilder(title: "t")
        #expect(builder.ingest(AgentStreamEvent(kind: .system(subtype: "init")), now: clock) == nil)
        #expect(builder.ingest(AgentStreamEvent(kind: .thinking(text: "mulling")), now: clock) == nil,
                "a thought belongs to the call it precedes, and is not persisted")
        #expect(builder.ingest(AgentStreamEvent(kind: .text(text: "   ")), now: clock) == nil)
    }

    @Test("the paragraph recorded is already tail-clipped to what the card shows")
    func assistantTextIsClipped() {
        var builder = WorkingDocumentBuilder(title: "t")
        let long = String(repeating: "x", count: WorkingDocumentBuilder.maxFoundSoFarLength + 200)
        let fact = builder.ingest(AgentStreamEvent(kind: .text(text: long)), now: clock)
        #expect(fact == .assistantText(builder.foundSoFar ?? ""))
        if case let .assistantText(text) = fact {
            #expect(text.count <= WorkingDocumentBuilder.maxFoundSoFarLength + 1, "the ellipsis counts")
        }
    }

    /// The property the restore rests on: replaying the facts a live run
    /// produced rebuilds the same card. Not byte-identical — a thought and a
    /// call's full input are deliberately not stored (see `ActivityFact`) —
    /// but the same steps, the same results, the same counts, the same
    /// paragraph.
    @Test("replaying a run's facts rebuilds the same timeline, counts and found-so-far")
    func replayRebuildsTheCard() {
        var live = WorkingDocumentBuilder(title: "Working: why does it fork?")
        var facts: [ActivityFact] = []
        let events: [AgentStreamEvent] = [
            AgentStreamEvent(kind: .text(text: "Looking at the fork gate.")),
            AgentStreamEvent(kind: .thinking(text: "the gate is a byte count")),
            AgentStreamEvent(kind: .toolUse(id: "t1", name: "Read",
                                            inputJSON: #"{"file_path":"Sources/CanvasCore/Lookup/LookupRunner.swift"}"#)),
            AgentStreamEvent(kind: .toolResult(toolUseID: "t1", text: "642 lines", isError: false)),
            AgentStreamEvent(kind: .toolUse(id: "t2", name: "Grep", inputJSON: #"{"pattern":"parentTranscriptBytes"}"#)),
            AgentStreamEvent(kind: .toolResult(toolUseID: "t2", text: "boom", isError: true)),
            AgentStreamEvent(kind: .text(text: "It forks when the parent transcript is small."))
        ]
        for event in events {
            if let fact = live.ingest(event, now: clock) { facts.append(fact) }
        }

        var replayed = WorkingDocumentBuilder(title: "Working: why does it fork?")
        for fact in facts { replayed.ingest(fact: fact, now: clock) }

        #expect(replayed.stepCount == live.stepCount)
        #expect(replayed.fileCount == live.fileCount)
        // One, not two: `Grep` is deliberately not a file-reading tool (see
        // `fileReadingTools`), and the replay agrees with the live run about
        // that because it is the live run's own answer that was stored.
        #expect(replayed.fileCount == 1)
        #expect(replayed.foundSoFar == live.foundSoFar)
        let rendered = replayed.render(now: clock)
        #expect(rendered.contains("642 lines"))
        #expect(rendered.contains("boom"))
        #expect(rendered.contains(#""error""#), "the failed call is still failed")
        #expect(rendered.contains("It forks when the parent transcript is small."))
    }

    @Test("a waiting note replays as the waiting row it was")
    func replaysAWaitingNote() {
        var builder = WorkingDocumentBuilder(title: "t")
        builder.ingest(fact: .toolUse(id: "t1", title: "Search the brain", tool: "", preview: "search", path: nil),
                       now: clock)
        builder.ingest(fact: .waiting(toolUseID: "t1", tool: "mcp__gbrain__search", seconds: 60), now: clock)
        let rendered = builder.render(now: clock)
        #expect(rendered.contains("mcp__gbrain__search has not answered for 60 s"))
        #expect(rendered.contains(WorkingDocumentBuilder.waitingStatus))
    }

    @Test("a permission ask survives the round trip")
    func replaysAPermissionAsk() {
        var live = WorkingDocumentBuilder(title: "t")
        let fact = live.ingest(AgentStreamEvent(kind: .permission(tool: "Bash")), now: clock)
        #expect(fact == .permission(tool: "Bash"))

        var replayed = WorkingDocumentBuilder(title: "t")
        replayed.ingest(fact: .permission(tool: "Bash"), now: clock)
        #expect(replayed.render(now: clock) == live.render(now: clock))
    }
}
