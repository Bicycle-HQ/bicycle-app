import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Compose
import Runtime

/// The authoring job: one model call with no tools that writes an
/// openui-lang document and, on its last line, one sentence to say aloud.
///
/// Nothing here talks to a provider. `run` is exercised against a
/// `URLProtocol` stub replaying a hand-built Anthropic SSE body, which is
/// what lets the test assert the thing that actually matters — that the
/// chunks the caller sees reassemble into exactly the text that was split
/// into a document and a spoken sentence.
@Suite(.serialized)
struct AuthoringRunnerTests {

    // MARK: - split

    @Test("the last SPOKEN line is the spoken sentence and everything before it is the document")
    func splitTakesTheMarkedLine() {
        let (document, spoken, needs) = AuthoringRunner.split(
            "root = Card([h])\nh = CardHeader(\"A\", \"B\")\nSPOKEN: Here is what changed."
        )
        #expect(document == "root = Card([h])\nh = CardHeader(\"A\", \"B\")")
        #expect(spoken == "Here is what changed.")
        #expect(needs == nil)
    }

    @Test("a trailing newline after the marker does not hide it")
    func splitToleratesATrailingNewline() {
        let (document, spoken, needs) = AuthoringRunner.split("root = Card([])\nSPOKEN: Done.\n")
        #expect(document == "root = Card([])")
        #expect(spoken == "Done.")
        #expect(needs == nil)
    }

    /// A marker mid-document is a line the model wrote before it finished:
    /// the LAST one wins, and everything before it — including the earlier
    /// marker — stays in the document.
    @Test("a marker mid-document is not the marker; the last one is")
    func splitPrefersTheLastMarker() {
        let (document, spoken, needs) = AuthoringRunner.split(
            "root = Card([])\nSPOKEN: first try\nh = CardHeader(\"A\", \"B\")\nSPOKEN: second try"
        )
        #expect(document == "root = Card([])\nSPOKEN: first try\nh = CardHeader(\"A\", \"B\")")
        #expect(spoken == "second try")
        #expect(needs == nil)
    }

    @Test("no marker leaves the whole text as the document and a stock sentence")
    func splitWithoutAMarker() {
        let (document, spoken, needs) = AuthoringRunner.split("root = Card([])\n\n")
        #expect(document == "root = Card([])")
        #expect(spoken == "The document is on the board.")
        #expect(needs == nil)
    }

    @Test("empty text splits into nothing and the stock sentence")
    func splitOfEmptyText() {
        let (document, spoken, needs) = AuthoringRunner.split("")
        #expect(document.isEmpty)
        #expect(spoken == "The document is on the board.")
        #expect(needs == nil)
    }

    // MARK: - VOI-132: the author can say what it is short of

    /// The `NEEDS:` line sits on the line before `SPOKEN:`, and neither of
    /// them belongs in the document: one is a question for the agent, the
    /// other a sentence for the ear.
    @Test("a NEEDS line is taken off the document and reported alongside the spoken sentence")
    func splitTakesTheNeedsLine() {
        let (document, spoken, needs) = AuthoringRunner.split(
            "root = Card([h])\nh = CardHeader(\"A\", \"B\")\nNEEDS: what does vad emit?\nSPOKEN: x"
        )
        #expect(document == "root = Card([h])\nh = CardHeader(\"A\", \"B\")")
        #expect(spoken == "x")
        #expect(needs == "what does vad emit?")
    }

    /// Same rule the spoken marker already follows, and for the same reason:
    /// a model that writes one, reconsiders and writes another has meant the
    /// last one.
    @Test("the last NEEDS line wins, and a bare NEEDS is no question at all")
    func splitPrefersTheLastNeeds() {
        let (_, _, needs) = AuthoringRunner.split(
            "root = Card([])\nNEEDS: first\nNEEDS: second\nSPOKEN: x"
        )
        #expect(needs == "second")

        let (document, _, bare) = AuthoringRunner.split("root = Card([])\nNEEDS:\nSPOKEN: x")
        #expect(bare == nil, "a marker with nothing after it is the marker being useless")
        #expect(document == "root = Card([])", "and it still comes off the document")
    }

    /// A model that put the NEEDS line after the spoken one, or forgot the
    /// spoken one entirely, still gets both read off.
    @Test("a NEEDS line after the SPOKEN line is still found and still removed")
    func splitFindsNeedsAfterSpoken() {
        let (document, spoken, needs) = AuthoringRunner.split(
            "root = Card([])\nSPOKEN: x\nNEEDS: what does vad emit?"
        )
        #expect(document == "root = Card([])")
        #expect(spoken == "x")
        #expect(needs == "what does vad emit?")
    }

    // MARK: - VOI-133: guards applied before a document is published

    /// The hand run of 2026-09-13 titled its steps "1. microphone" inside a
    /// `Steps` list that numbers itself. The rule says not to; this is what
    /// happens when a model does it anyway.
    @Test("a leading step number is stripped from every StepsItem title, in each form a model writes")
    func stripsStepNumbers() {
        let document = [
            "root = Card([s])",
            "s = Steps([a, b, c, d])",
            #"a = StepsItem("1. microphone", "Audio arrives. 2. then more")"#,
            #"b = StepsItem("10) dispatch", "The brief goes out")"#,
            #"c = StepsItem("Step 3: asr", "Words come out")"#,
            #"d = StepsItem("playback", "3. not a title")"#,
        ].joined(separator: "\n")
        let expected = [
            "root = Card([s])",
            "s = Steps([a, b, c, d])",
            #"a = StepsItem("microphone", "Audio arrives. 2. then more")"#,
            #"b = StepsItem("dispatch", "The brief goes out")"#,
            #"c = StepsItem("asr", "Words come out")"#,
            #"d = StepsItem("playback", "3. not a title")"#,
        ].joined(separator: "\n")
        #expect(AuthoringRunner.strippingStepNumbers(document) == expected)
    }

    @Test("a title with no number, and everything that is not a StepsItem title, is left byte-identical")
    func leavesUnnumberedStepsAlone() {
        let document = #"""
        root = Card([h, s])
        h = CardHeader("1. Not a step", "2) nor this")
        s = Steps([a])
        a = StepsItem("microphone", "x")
        p = Prose("Step 1: prose is left alone", [])
        """#
        #expect(AuthoringRunner.strippingStepNumbers(document) == document)
    }

    @Test("an escaped quote inside a title neither stops the strip nor starts a false one")
    func stripsAroundEscapedQuotes() {
        let document = #"a = StepsItem("2. the \"quoted\" part", "says \"StepsItem(\"4. no\")\"")"#
        let expected = #"a = StepsItem("the \"quoted\" part", "says \"StepsItem(\"4. no\")\"")"#
        #expect(AuthoringRunner.strippingStepNumbers(document) == expected)
    }

    private static let spokenUnits: [LookupUnit] = [
        LookupUnit(kind: .claim, title: "What Canvas is",
                          body: "Canvas hears you on device. A cloud model answers."),
        LookupUnit(kind: .sequence, title: "One question",
                          participants: ["You", "Agent"],
                          messages: [.init(from: "You", to: "Agent", label: "the brief", duration: "148 s")]),
        LookupUnit(kind: .table, title: "Stages", columns: ["Stage", "Latency"],
                          rows: [["asr", "1,200 ms"]]),
    ]

    @Test("a spoken line whose numbers are all in the report is kept as written")
    func keepsSpokenWithReportedNumbers() {
        let spoken = "The agent took 148 s and speech took 1200ms."
        #expect(AuthoringRunner.guardedSpoken(spoken, units: Self.spokenUnits) == spoken)
        #expect(AuthoringRunner.inventedNumber(in: spoken, units: Self.spokenUnits) == nil)
    }

    @Test("an invented number replaces the spoken line with the claim's first sentence")
    func replacesSpokenWithAnInventedNumber() {
        let spoken = "Canvas is 50x faster than a plugin."
        #expect(AuthoringRunner.inventedNumber(in: spoken, units: Self.spokenUnits) == "50x")
        #expect(AuthoringRunner.guardedSpoken(spoken, units: Self.spokenUnits) == "Canvas hears you on device.")
    }

    @Test("an invented number with no claim to fall back on speaks the stock sentence")
    func fallsBackWithNoClaim() {
        let units = Array(Self.spokenUnits.dropFirst())
        #expect(AuthoringRunner.guardedSpoken("It is 50x faster.", units: units) == AuthoringRunner.fallbackSpoken)
    }

    @Test("a spoken line with no numbers, or a job with no units, is kept as written")
    func keepsSpokenWithoutNumbers() {
        let plain = "Canvas hears you on device and a cloud model answers."
        #expect(AuthoringRunner.guardedSpoken(plain, units: Self.spokenUnits) == plain)
        #expect(AuthoringRunner.guardedSpoken("It is 50x faster.", units: []) == "It is 50x faster.")
    }

    /// VOI-134 put the one real run a unit was written from into
    /// `instance` — "one dispatch on 12 September took 183 s" — and that is
    /// a number the agent READ, not one the author made up. The corpus
    /// `guardedSpoken` checks against has to include it, or the guard
    /// silences the most concrete sentence the answer has.
    @Test("a number that appears only in a unit's instance is a reported number, not an invented one")
    func instanceCountsAsReported() {
        let units = [
            LookupUnit(kind: .claim, title: "What it does",
                              body: "The gate holds the brief until you say yes."),
            LookupUnit(kind: .sequence, title: "One dispatch",
                              participants: ["You", "Agent"],
                              instance: "The 12 September run took 183 s end to end."),
        ]
        #expect(AuthoringRunner.inventedNumber(in: "That run took 183 seconds.", units: units) == nil)
        #expect(AuthoringRunner.guardedSpoken("That run took 183 seconds.", units: units)
                    == "That run took 183 seconds.")
        // And the guard still works on everything else in the same units.
        #expect(AuthoringRunner.inventedNumber(in: "It is 50x faster.", units: units) == "50x")
    }

    @Test("the fallback claim sentence is cut to twenty words")
    func fallbackClaimIsTwentyWords() {
        let long = (1...30).map { "w\($0)" }.joined(separator: " ")
        let units = [LookupUnit(kind: .claim, title: "c", body: long + ". Second sentence.")]
        let guarded = AuthoringRunner.guardedSpoken("It is 50x faster.", units: units)
        #expect(guarded.split(separator: " ").count == 20)
        #expect(!guarded.contains("Second"))
    }

    // MARK: - VOI-134: the spoken line may not name what the report never did

    /// A claim with a name in it, and a figure whose node label carries
    /// another. Everything the spoken line is allowed to name is in here.
    private static let namedUnits: [LookupUnit] = [
        LookupUnit(kind: .claim, title: "What runs a turn",
                          body: "The Transcriber hands words to the planner."),
        LookupUnit(kind: .structure, title: "The chain",
                          evidence: ["Sources/CanvasCore/Voice/Chain.swift:12"],
                          nodes: [.init(id: "asr", label: "Transcriber", detail: "words out")],
                          edges: [.init(from: "mic", to: "asr", carries: "buffered audio")]),
    ]

    /// A number the report never gave was already caught; a NAME it never gave
    /// is the same failure with the same fix. "It runs on Kubernetes" is a
    /// sentence nobody can check while it is being spoken.
    @Test("a spoken line naming something no unit mentions falls back to the claim")
    func replacesSpokenWithAnInventedName() {
        let spoken = "The planner runs on Kubernetes."
        #expect(AuthoringRunner.inventedName(in: spoken, units: Self.namedUnits) == "Kubernetes")
        #expect(AuthoringRunner.guardedSpoken(spoken, units: Self.namedUnits)
                == "The Transcriber hands words to the planner.")
        let violation = AuthoringRunner.spokenViolation(in: spoken, units: Self.namedUnits)
        #expect(violation?.reason == "name")
        #expect(violation?.token == "Kubernetes")
    }

    /// The other half: a name the report DID give is the author doing its job,
    /// and a guard that ate it would make every good spoken line generic.
    @Test("a name a unit's node label carries is kept")
    func keepsSpokenWithAReportedName() {
        let spoken = "Words leave the Transcriber in the order they arrived."
        #expect(AuthoringRunner.inventedName(in: spoken, units: Self.namedUnits) == nil)
        #expect(AuthoringRunner.guardedSpoken(spoken, units: Self.namedUnits) == spoken)
        #expect(AuthoringRunner.spokenViolation(in: spoken, units: Self.namedUnits)?.token == nil)
    }

    /// The guard is a capital letter with nothing behind it, which every
    /// sentence starts with and this app is called. None of those is a claim.
    @Test("a sentence's first word, Canvas, I and You never trip the name guard")
    func nameGuardKeepsCommonWords() {
        for spoken in ["You asked how Canvas hears you.", "I read the chain for you.",
                       "Canvas hears you on device. The Transcriber hands the words on."] {
            #expect(AuthoringRunner.inventedName(in: spoken, units: Self.namedUnits) == nil, "\(spoken)")
        }
    }

    /// A lowercase symbol is a name too: backticks, a dot, an underscore or a
    /// hump in the middle of a word is the model quoting code at the ear.
    @Test("a code-ish identifier no unit carries trips the name guard")
    func nameGuardCatchesCodeIshTokens() {
        for (spoken, token) in [("It calls `flushBuffer` before the hand-off.", "flushBuffer"),
                                ("The words go through voice_router first.", "voice_router"),
                                ("It reads planner.swift on the way in.", "planner.swift")] {
            #expect(AuthoringRunner.inventedName(in: spoken, units: Self.namedUnits) == token, "\(spoken)")
        }
    }

    /// No units is a job with nothing to check against — the same exemption
    /// the number guard already makes.
    @Test("a job with no units keeps whatever name the spoken line carries")
    func nameGuardIsSkippedWithoutUnits() {
        #expect(AuthoringRunner.inventedName(in: "It runs on Kubernetes.", units: []) == nil)
        #expect(AuthoringRunner.guardedSpoken("It runs on Kubernetes.", units: []) == "It runs on Kubernetes.")
    }

    // MARK: - Prompts

    @Test("systemPrompt puts the house rules after OpenUI's own prompt")
    func systemPromptAppendsHouseRules() {
        let prompt = AuthoringRunner.systemPrompt(openUIPrompt: "OPENUI-PROMPT")
        #expect(prompt.hasPrefix("OPENUI-PROMPT\n\n"))
        #expect(prompt.hasSuffix(AuthoringRunner.houseRules))
    }

    // MARK: - VOI-132: the author picks one component per unit

    /// **The test the ticket exists for.** The baseline of 2026-09-12: asked
    /// how the system works, the island opened with a row of four counts — how
    /// many files, how many targets — then narrated the processor chain in
    /// paragraphs and closed with two rows of buttons. Not one of those was
    /// the answer. Rules 2 to 6 are replaced by a mapping from unit kind to
    /// component, and the things the old rules asked for by name are now
    /// forbidden by name.
    @Test("the rules say who the author is and forbid everything that is not in the report")
    func houseRulesMakeTheAuthorPickComponents() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("You are the author in Bicycle"))
        #expect(rules.contains("the board's resident agent read the code and wrote a report of units for the screen"))
        #expect(rules.contains("Your job is to choose the right component for each unit and nothing else"))
        #expect(rules.contains("STRUCTURE BELONGS IN THE ISLAND"))
        #expect(rules.contains("5. No FACT that is not in the report."))
        #expect(rules.contains("NEEDS: <one question for the board's agent that would fill the gap>"))
        #expect(rules.contains("Bicycle asks the agent and hands you the answer once"))
        #expect(rules.contains("Never omit evidence the report gave"))

        // Each one of these was a rule until VOI-132, and each one of them
        // put something on the island that answered nobody's question. The
        // word `persona` DOES still appear, in rule 5, where it is forbidden
        // by name — so what is pinned here is the thing that asked for it,
        // not the word. VOI-185 takes `FollowUpBlock` off this list: the
        // report's own follow-up questions are now the one clickable thing
        // an island may carry.
        for gone in ["Stat(", "HEADLINE NUMBERS", "PERSONA-INFERRED", "<Persona>", "Recall",
                     "never in a block here", "TextCallout(", "@ToAssistant",
                     "Buttons([", "stats = Stats("] {
            #expect(!rules.contains(gone), "the rules must no longer ask for \(gone)")
        }
        #expect(rules.contains("No persona buttons, no recall buttons, no counts of files"))
    }

    // MARK: - VOI-186: the author decides the layout, the report decides the facts

    /// **The test VOI-186 exists for.** Rule 3 opened "ONE BLOCK PER UNIT, IN
    /// THE REPORT'S ORDER", and an author allowed to transcribe transcribes:
    /// the run of 2026-09-21 turned a three-unit report into one sentence, one
    /// table and one callout. The grounding is what the report decides; the
    /// shape of the island is the author's.
    @Test("rule 3 gives the facts to the report and the order, grouping and form to the author")
    func houseRulesGiveTheLayoutToTheAuthor() {
        let rules = AuthoringRunner.houseRules
        #expect(!rules.contains("ONE BLOCK PER UNIT, IN THE REPORT'S ORDER"),
                "the one-block-per-unit constraint is what VOI-186 removes")
        #expect(rules.contains("3. THE REPORT DECIDES THE FACTS; ORDER, GROUPING AND FORM ARE YOURS."))
        #expect(rules.contains(
            "Facts, numbers, names, quotations and sources come only from the report."))
        #expect(rules.contains("reorder the units, merge two small units into one block, "
                               + "split a long unit into two"))
        #expect(rules.contains("group blocks under `SectionBlock` or `Tabs`"))
        // The levers VOI-134 added are about choosing a form well, so they stay.
        #expect(rules.contains("Four levers, in the order you pull them:"))
        #expect(rules.contains("THE TEST OF EVERY BLOCK IS WHAT THE READER CAN DO AFTER IT"))
        #expect(rules.contains("FRAMES, THE ONE FIGURE DRAWN MORE THAN ONCE"))
    }

    /// A table is for comparing down a column. The 2026-09-21 island used one
    /// to hold four things that each deserved a sentence, which is how a
    /// lesson turns into a lookup sheet.
    @Test("rule 3 gates the table on three items scored on the same columns")
    func houseRulesGateTheTable() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("THE TABLE GATE."))
        #expect(rules.contains("Use a `Table` only when three or more items are scored on the "
                               + "same columns and the reader's job is to compare down a column."))
        #expect(rules.contains("When each item deserves a sentence of its own, write a "
                               + "`ListBlock` or prose instead"))
        #expect(rules.contains("When the reader is choosing between options, say which to "
                               + "choose and why"))
        #expect(rules.contains("In an explanation the comparison table comes after the blocks "
                               + "that teach its rows, never first"))
    }

    /// Metrics are the one material that reads better as a dashboard than as a
    /// sequence of blocks, and the author had no permission to lay one out.
    @Test("rule 3 lets the author lay out a dashboard when the material is metrics")
    func houseRulesAllowADashboard() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("THE DASHBOARD."))
        #expect(rules.contains("several numbers about one thing, over categories or over time"))
        #expect(rules.contains("`Stats` for the two to four headline numbers"))
        #expect(rules.contains("one chart per series, one `Table` for the long tail"))
        #expect(rules.contains("a number you worked out yourself is an invented number"))
    }

    /// The house rules are the only place the model learns the positional
    /// prop order, so they have to agree with `web/openui-island/CONTRACT.md`
    /// — a `Col` whose data is passed to the `Table` rather than to the column
    /// itself, or a `FlowNode` with its tone where its detail belongs, renders
    /// wrong, silently. VOI-132 dropped the two the prompt no longer reaches
    /// for: `TextCallout`, which was only ever the lede rule 2 no longer has,
    /// and `FollowUpItem`, which rule 5 now forbids outright.
    @Test("the house rules quote the contract's positional prop orders")
    func houseRulesMatchTheContract() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("Callout(\"warning\", <title>, <message>)"))
        #expect(rules.contains("Col(<label>, [<value>, ...])"))
        #expect(rules.contains("StepsItem(<title>, <details>)"))
        #expect(rules.contains("ListItem(<title>, <detail>)"))
        #expect(rules.contains("CodeBlock(<language>, <source>)"))
        #expect(rules.contains("SequenceMessage(<from>, <to>, <label>, <duration>)"))
        #expect(rules.contains("FlowNode(<id>, <label>, <detail>, <tone>)"))
        #expect(rules.contains("FlowEdge(<from>, <to>, <what moves>)"))
        #expect(rules.contains("Series(<name>, [<number>, ...])"))
        #expect(rules.contains("Term(<the word>, <the explanation>)"))
        #expect(!rules.contains("TextCallout("), "there is no lede callout to write")
        // VOI-241: follow-ups come from their own call after the island
        // lands, so the author is no longer given their signatures.
        #expect(!rules.contains("FollowUpBlock([<item>, ...])"))
        #expect(!rules.contains("FollowUpItem(<the question>)"))
    }

    /// Bug 9. A loop is the figure the answer walks, and rule 2 used to put
    /// the claim's prose above it: the reader read about a figure that was
    /// still below the fold. Where the report sent a `loop` unit, the `Loop`
    /// is now the first block after the header and the prose follows it.
    @Test("rule 2 puts the loop before the claim's prose when the report sent a loop")
    func rule2PutsTheLoopFirst() {
        let prompt = AuthoringRunner.systemPrompt(openUIPrompt: "OPENUI-PROMPT")
        #expect(prompt.contains(
            "Where the report sent a `loop` unit, the `Loop` is the first block after the header "
                + "and the claim's `Prose` follows it"))
    }

    /// VOI-132 forbade the follow-up block outright, because the author was
    /// inventing what the person should ask next. VOI-185 gives it back under
    /// one condition: the questions are the REPORT's, verbatim, and the author
    /// writes none of its own.
    /// VOI-241: the fast author invented follow-ups when the material had
    /// none. Follow-ups now come from their own call after the island lands.
    @Test("rule 13 tells the author to write no follow-up block")
    func houseRulesPlaceTheFollowUps() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("13. Write no `FollowUpBlock` and no `FollowUpItem`"))
        #expect(!rules.contains("13. WHEN FOLLOW-UP QUESTIONS ARE GIVEN"))
        #expect(!rules.contains(#"Good: `followUps = FollowUpBlock([fu1, fu2])`"#))
    }

    // MARK: - VOI-187: explanation mode

    /// A report in explanation mode is a lesson, and the author has to be told
    /// how to read its new fields — the promise, the rejected usual answer,
    /// and the three per-unit lines the researcher writes for a section.
    @Test("rule 14 tells the author how to read an explanation report")
    func houseRulesExplainExplanationMode() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("14. WHEN `Mode: explanation` IS GIVEN, the island is a short "
                               + "lesson and not a report."))
        #expect(rules.contains("The header's subtitle is the `Promise` line."))
        #expect(rules.contains("The first block after the header is the unit that carries a "
                               + "concrete instance"))
        #expect(rules.contains("one `Prose` near the top states that usual answer and says why "
                               + "it falls short"))
        #expect(rules.contains("`prose:` is that section's explanation"))
        #expect(rules.contains("`try this:` is what the reader should do next; write it verbatim"))
        #expect(rules.contains(#"`TextContent(<the line>, "small-heavy")`"#))
        #expect(rules.contains("`hand-off:` is one sentence closing the block; write it verbatim"))
        #expect(rules.contains("Several `Reveal`s and `World`s are allowed here, at most three "
                               + "of each. Outside this mode the cap stays at one of each."))
        #expect(rules.contains("The consolidating `Table` is last, before the caveat."))
    }

    /// Rule 2's header is still fixed; only where the subtitle comes from
    /// changes, and only in explanation mode.
    @Test("rule 2 takes the subtitle from the promise in explanation mode")
    func rule2TakesTheSubtitleFromThePromise() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("header = CardHeader(<title>, <the answer in one line>)"))
        #expect(rules.contains("Where `Mode: explanation` is given, the subtitle is the "
                               + "`Promise` line."))
    }

    /// VOI-102 made the shape the data's to choose; VOI-132 makes it the
    /// REPORT's, which is the same ruling with someone finally in a position
    /// to apply it — the agent that read the code says what to show, and the
    /// author maps each unit to one component.
    @Test("the rules map each unit kind to one component, and name no fixed sections")
    func houseRulesPickOneComponentPerUnit() {
        let rules = AuthoringRunner.houseRules
        // VOI-186: `SectionBlock` is back, but as a grouping the author MAY
        // reach for, never as the fixed frame VOI-132 removed. `SectionItem`
        // — the slot list of that frame — stays gone.
        #expect(!rules.contains("SectionItem"))
        // VOI-134: the heading is no longer a table's. The kind mappings
        // below survive as the DEFAULT — what to do when no recognition
        // question in rule 3b is answered yes.
        #expect(!rules.contains("3. One component per unit, in the report's order:"))
        #expect(rules.contains("3. THE REPORT DECIDES THE FACTS; ORDER, GROUPING AND FORM ARE YOURS."))
        #expect(rules.contains("When no question above is answered yes, the unit's kind decides:"))
        for mapping in ["- claim -> `Prose(", "- structure -> `Flow(", "- sequence -> `Sequence(",
                        "- steps -> `Steps(", "- table -> `Table(", "- chart -> `BarChart(",
                        "- term -> attach as a `Term`", "- caveat -> `Callout("] {
            #expect(rules.contains(mapping), "the rules must map \(mapping)")
        }
        // Every kind the agent can send has somewhere to land.
        for kind in LookupUnit.Kind.allCases {
            #expect(rules.contains("- \(kind.rawValue) ->") || rules.contains("- \(kind.rawValue) attach")
                    || rules.contains("- \(kind.rawValue) "), "no component for \(kind.rawValue)")
        }
    }

    // MARK: - VOI-134: the teacher's levers

    /// **The ruling this ticket turns into a prompt.** A table from kind to
    /// component tells the author what to DRAW and never what the block is
    /// for. The first lever is the question every block has to answer — what
    /// can the reader do after it that they could not before — and the rest
    /// are recognition questions that pick the form which teaches it.
    @Test("rule 3 leads with what the reader can do after the block")
    func houseRulesLeadWithWhatTheReaderCanDo() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("THE TEST OF EVERY BLOCK IS WHAT THE READER CAN DO AFTER IT"))
        #expect(rules.contains("The report's `why shown` line says what that is"))
        #expect(rules.contains(#"If the honest answer is "know a number""#))
        #expect(rules.contains("never a figure"))
        // The agent proposes; the author picks.
        #expect(rules.contains("The report's `kind` and `shape` are evidence-bearing proposals, not commands"))
    }

    /// One question per form, and each one asks about the INFORMATION rather
    /// than about the component. A model that can answer "is it who sends
    /// what to whom, in order?" has already picked `Sequence`.
    @Test("each form has its own recognition question")
    func houseRulesAskOneQuestionPerForm() {
        let rules = AuthoringRunner.houseRules
        for question in [
            "Does order carry meaning, and could the reader pause at one moment?",
            "Is the point how long something takes, how fast it is, or what happens at the same time?",
            "Is it what exists and what connects, with nothing moving in time?",
            "Is it who sends what to whom, in order?",
            "Are there several ways of doing the same thing on the same input?",
            "Is there a number the reader could change?",
            "Would switching one thing off show a visible consequence?",
            "Is there a word the reader will stop on?"
        ] {
            #expect(rules.contains(question), "no recognition question for: \(question)")
        }
        // The alternatives answer is the one a model gets wrong by drawing the
        // first way and naming the rest.
        #expect(rules.contains("never one way drawn and the others named"))
    }

    /// Frames: the same figure once per hop, under `Tabs`. The one place this
    /// catalogue can show time passing, and the one place a figure is drawn
    /// more than once.
    @Test("rule 3c is the frames rule, drawn under Tabs with one TabItem per hop")
    func houseRulesCarryTheFramesRule() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("c. FRAMES"))
        #expect(rules.contains("`frames = Tabs([<tab>, ...])`"))
        #expect(rules.contains("`TabItem(<id>, <the hop's name>, [<the figure>, <the caption>])`"))
        #expect(rules.contains("Three to eight tabs."))
        #expect(rules.contains("EACH TAB'S FIGURE IS A SEPARATE STATEMENT WITH ITS OWN IDENTIFIER"))
        #expect(rules.contains(#"`TextContent(<caption>, "small")`"#))
        #expect(rules.contains("leaves out: <what the figure does not show>"))
        // A still structure is never framed: motion the material never
        // claimed is the diagram guessing, which rule 7 forbids.
        #expect(rules.contains("no motion, never frames"))
    }

    // MARK: - VOI-135: the loop, a figure played frame by frame

    /// The report can now name the frames itself (`loop`), and where it does
    /// the author draws a `Loop` rather than the seven-times-copied figure
    /// rule 3c asks for. Frames-as-Tabs survives for the reports that send no
    /// loop unit.
    @Test("rule 3 draws a Loop where the report sent one, and keeps frames for where it did not")
    func houseRulesCarryTheLoopRule() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("- loop -> `Loop("))
        #expect(rules.contains("Loop(<title>, [<the figure statement>], [<Frame>, ...])"))
        #expect(rules.contains(#"Frame(<caption>, [<lit node ids or participant names>], [<"from>to">, ...], <readout or "">, <carries or "">)"#))
        // 3b sends `elapsed` to the loop first, and 3c is now the fallback.
        #expect(rules.contains("a `Loop` where the report sent a `loop` unit, frames (3c) where it did not"))
        #expect(rules.contains("c. FRAMES, THE ONE FIGURE DRAWN MORE THAN ONCE, AND ONLY WHERE THE REPORT SENT NO `loop` UNIT"))
        // The figure is one statement, named only by the loop. A figure in
        // `root` as well would draw the same picture twice, once still.
        #expect(rules.contains("A LOOP'S FIGURE IS DRAWN ONCE."))
        #expect(rules.contains("name it only in the loop's figure array, and never in `root`"))
        #expect(rules.contains("their captions verbatim"))
    }

    /// Pair 1b: the same seven hops as pair 1, and a report that sent a loop
    /// unit. It is there so the model can see the two islands side by side —
    /// the difference is the report, not the subject.
    @Test("the worked pairs include the same seven hops played as a loop")
    func houseRulesCarryTheLoopPair() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("PAIR 1b"))
        #expect(rules.contains(#"Loop("One request, hop by hop""#))
        #expect(rules.contains(#"Frame("DNS answers in 11 ms.", ["dns"], ["browser>dns"], "t = 15 ms")"#))
    }

    /// The ruling of 2026-09-13: a loop island does not autoplay, and its
    /// sentence is not spoken on landing. The speaker button is what says it,
    /// so the sentence may be the first frame's caption.
    @Test("rule 8 says a loop island's line is spoken at the speaker button")
    func houseRulesHoldTheSpokenLineForALoop() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("the SPOKEN line is not said when the island lands"))
        #expect(rules.contains("presses the loop's speaker button"))
        #expect(rules.contains("It is still under 20 words."))
    }

    /// The report's `instance` is a real case, and a real case goes first.
    @Test("an instance opens the claim's prose")
    func houseRulesPutTheInstanceFirst() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("`instance`, where the report gives one, is THE FIRST SENTENCE of the claim's `Prose`"))
        #expect(rules.contains("A reader who has one real case in hand can generalise it"))
    }

    // MARK: - VOI-137: predict then reveal

    /// A predict prompt can support a guess-first reader, but must never
    /// withhold the answer or become mandatory interaction.
    @Test("rule 3 makes Reveal optional and keeps the answer accessible")
    func houseRulesCarryTheRevealRule() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("A REVEAL IS OPTIONAL."))
        #expect(rules.contains("keep the unit's essential plain-text explanation visible outside it"))
        #expect(rules.contains("never require an answer before the person can access the answer"))
        #expect(rules.contains("`question`, `choices`, `answer` and `why` are the report's, verbatim."))
        #expect(rules.contains("One `Reveal` in an island at most, except in explanation mode, where rule 14 allows three"))
        #expect(rules.contains("Reveal(<question>, [<choice>, ...], <the right choice>, <why>, [<the gated block>])"))
    }

    /// A guess may deepen the explanation, but essential meaning must remain
    /// available without completing an interaction.
    @Test("the fourth worked pair keeps its answer visible beside an optional Reveal")
    func houseRulesCarryTheRevealPair() throws {
        let rules = AuthoringRunner.houseRules
        let fourth = try #require(rules.range(of: "PAIR 4"))
        let end = rules.range(of: "\n    4. STRUCTURE BELONGS IN THE ISLAND")?.lowerBound ?? rules.endIndex
        let pair = String(rules[fourth.lowerBound..<end])
        #expect(pair.contains("Reveal("))
        #expect(pair.contains("About 1 in 6"))
        #expect(pair.contains("predict: Out of everyone who tests positive, what share actually has it?"))
        #expect(pair.contains("root = Card([header, answerSummary, ask, claimEvidence])"))
        #expect(pair.contains(#"answerSummary = Prose("About 1 in 6 positive results are real"#))
        #expect(!pair.contains("root = Card([header, claim, ask, claimEvidence])"),
                "the same detailed claim must not render twice with a duplicate block identity")
    }

    /// A spoken line that says the answer defeats the reveal before the
    /// reader has touched it: the island is read while the sentence is
    /// spoken.
    @Test("rule 8 says a reveal island's spoken line asks the question, never answers it")
    func houseRulesHoldTheSpokenLineForAReveal() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("For an island with a `Reveal`, the SPOKEN line never says the answer: "
                               + "it asks the reveal's question in fewer words."))
    }

    // MARK: - VOI-136: one figure in two to four states

    /// R3. Where the report's unit carries `variant` lines, the two states
    /// are not two figures and not a table of names: they are one figure the
    /// reader switches, which is the only form in which they can be compared
    /// at all. The rules say it in four places — the two 3b levers that used
    /// to end in a `Table`, a placement rule beside the loop's and the
    /// reveal's, the positional signature, and a worked pair.
    @Test("rule 3 turns a unit's variants into one figure in two to four states")
    func houseRulesCarryTheVariantsRule() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("A VARIANTS BLOCK IS ONE FIGURE IN TWO TO FOUR STATES."))
        #expect(rules.contains("write each state as its own `Flow`, `Sequence` or `Loop` statement with the same ids across states"))
        #expect(rules.contains("name them only in the `Variants` figures array, never in `root`"))
        #expect(rules.contains("Never relabel one figure to make a second state."))
        #expect(rules.contains("Variants(<title>, [<name>, ...], [<figure statement>, ...])"))
        // The two recognition questions that used to end in a Table keep
        // their old answer for a report that sent no variants.
        #expect(rules.contains("Are there several ways of doing the same thing on the same input? "
                               + "-> a `Variants` block where the report's unit carries `variant` lines"))
        #expect(rules.contains("Would switching one thing off show a visible consequence? "
                               + "-> a `Variants` block where the report's unit carries `variant` lines"))
        #expect(rules.contains("where the report sent no variants"))
    }

    /// Pair 3 was a sequence and a `Table` of three corpora sitting beside
    /// it — the shape you write when nothing on the card can hold two states
    /// of one figure. The same report now sends the corpora as variants, and
    /// the worked pair is where the model learns what to do with them.
    @Test("the third worked pair draws one sequence in three corpora")
    func houseRulesCarryTheVariantsPair() throws {
        let rules = AuthoringRunner.houseRules
        let third = try #require(rules.range(of: "PAIR 3"))
        let end = rules.range(of: "PAIR 4")?.lowerBound ?? rules.endIndex
        let pair = String(rules[third.lowerBound..<end])
        #expect(pair.contains("Variants("))
        #expect(pair.contains("Hindi"))
        #expect(pair.contains("variant 3: Hindi"))
        #expect(pair.contains("31 token ids"))
    }

    /// The amendment path. "Show me what happens without the cache" is a
    /// second state of the figure already on the card, not a second figure
    /// beside it, and rule 10 is where an amendment learns that.
    @Test("rule 10 adds another case as a state of the figure already on the card")
    func houseRulesAmendWithAVariant() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("When the request asks to see another case of a figure already on the card"))
        #expect(rules.contains("add the new state as its own figure statement with the same ids"))
        #expect(rules.contains("add one `Variants` naming the existing figure and the new one"))
        #expect(rules.contains("swap the existing figure's identifier for the `Variants` identifier in `root`'s list"))
        #expect(rules.contains("The existing figure statement stays, unchanged."))
        #expect(rules.contains("If the material does not carry the other case, ask for it with rule 6's `NEEDS:` line."))
    }

    /// **Six worked pairs, and not one of them about this app.** A rule whose
    /// examples all come from one subject teaches the subject along with the
    /// shape; a model copies examples far more reliably than it follows an
    /// instruction, so the examples are where the form is actually taught.
    @Test("the rules carry six worked pairs, each from an unrelated subject")
    func houseRulesCarryTheWorkedPairs() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("EXAMPLES, FROM OTHER SUBJECTS ON PURPOSE: the shape is what to copy, never the subject"))
        for token in ["load balancer", "Optimal", "Hindi", "prevalence", "oven"] {
            #expect(rules.lowercased().contains(token.lowercased()),
                    "the worked pairs must include one about \(token)")
        }
        // Each pair is a report excerpt AND the island it asks for. Counted by
        // LINE, because rule 1 names `root = Card([...])` in a sentence of its
        // own and that is not an example.
        let roots = rules.components(separatedBy: "\n")
            .filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("root = Card([") }
        #expect(roots.count == 6, "six islands, one per pair")
    }

    /// Each worked pair's island has to be copyable exactly as it stands: one
    /// statement per line, every array a statement of its own, and every name
    /// in `root` defined somewhere in the same example. An example that would
    /// not parse teaches the model to write one that does not either.
    @Test("each worked pair's openui-lang is one statement per line with a root that names defined blocks")
    func workedPairsParseAsStatements() throws {
        let statement = try NSRegularExpression(
            pattern: #"^\s*[A-Za-z][A-Za-z0-9]*\s=\s(?:[A-Z][A-Za-z]*\(|\[)"#)
        func isStatement(_ line: String) -> Bool {
            statement.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
        }

        var blocks: [[String]] = []
        var current: [String] = []
        for line in AuthoringRunner.houseRules.components(separatedBy: "\n") {
            if isStatement(line) {
                current.append(line.trimmingCharacters(in: .whitespaces))
            } else if !current.isEmpty {
                blocks.append(current)
                current = []
            }
        }
        if !current.isEmpty { blocks.append(current) }

        let islands = blocks.filter { $0.contains { $0.hasPrefix("root = Card([") } }
        #expect(islands.count == 6, "six worked pairs, six islands, each an unbroken run of statements")
        for island in islands {
            #expect(island.first?.hasPrefix("root = Card([") == true, "`root` is the first line of the example")
            #expect(island.count >= 5, "an island of fewer than five statements teaches nothing")
            let defined = Set(island.compactMap {
                $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces)
            })
            let named = island[0].drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            #expect(!named.isEmpty)
            for name in named {
                #expect(defined.contains(name), "`root` names \(name), which no statement in the example defines")
            }
        }
    }

    // MARK: - VOI-138: the World the author places and never writes

    /// R5. A `world` unit carries a function the RESEARCHER wrote from the
    /// code. The author's whole job with it is placement: pick the block,
    /// copy the function, name the figure inside it. The rules say so in four
    /// places — the lever, the kinds table, a placement rule beside the
    /// loop's and the variants', and the positional signatures.
    @Test("rule 3 turns a world unit into a World whose function the author copies")
    func houseRulesCarryTheWorldRule() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("Is there a grounded relationship the reader would want to explore? "
                               + "-> a `World` where the report sent a valid `world` unit with an explicit basis and summary; never otherwise"))
        #expect(rules.contains("A WORLD'S FUNCTION IS COPIED VERBATIM from the report's `function`"))
        #expect(rules.contains("never rewritten, shortened or \"fixed\""))
        #expect(rules.contains("name it only in the `World`'s figure array and never in `root`"))
        #expect(rules.contains("One `World` in an island at most, except in explanation mode, where rule 14 allows three."))
        #expect(rules.contains("World(<title>, [<WorldInput>, ...], [<WorldReadout>, ...], "
                               + "<the function body>, [<the figure>], <what it leaves out>, <basis>, [<sources>], [<assumptions>], <summary>, <WorldChart>)"))
        #expect(rules.contains("WorldInput(<id>, <label>, <min>, <max>, <step>, <starting value>, <unit>)"))
        #expect(rules.contains("WorldReadout(<id>, <label>, <unit>)"))
        #expect(rules.contains("WorldChart(<input id>, [<readout ids>])"))
    }

    /// The worked pair, and the one thing in it that must survive character
    /// for character: the function. A model that retypes it writes a
    /// simulation of something else, and nobody reading the card can tell.
    @Test("the fifth worked pair places a World whose function is the report's, verbatim")
    func houseRulesCarryTheWorldPair() throws {
        let rules = AuthoringRunner.houseRules
        let fifth = try #require(rules.range(of: "PAIR 5"))
        let end = rules.range(of: "\n    4. STRUCTURE BELONGS IN THE ISLAND")?.lowerBound ?? rules.endIndex
        let pair = String(rules[fifth.lowerBound..<end])
        #expect(pair.contains("[world] What one oven makes in an hour"))
        #expect(pair.contains("World("))
        #expect(pair.contains(#"WorldInput("trays", "Trays in the oven", 1, 6, 1, 4, "")"#))
        #expect(pair.contains(#"WorldReadout("loaves", "Loaves an hour", "loaves/h")"#))
        #expect(pair.contains("{loaves} loaves/h"), "the figure carries a live readout token")

        // Every line of the function appears TWICE in the pair: once in the
        // report excerpt, where the researcher wrote it, and once inside the
        // World's string, where the author copied it. Twice is what verbatim
        // looks like from here; once would mean one of the two was reworded.
        #expect(pair.contains("function:"), "the report excerpt prints the function")
        for line in ["var bake = 46 - (i.temp - 180) * 0.18;",
                     "var loaves = i.trays * 9 * (60 / bake);",
                     "return { loaves: Math.round(loaves), bake: Math.round(bake) };"] {
            #expect(pair.components(separatedBy: line).count == 3,
                    "the report and the island must carry \(line), character for character")
        }
    }

    /// The author pays for these rules on every single job, so their size is
    /// a running cost and not a detail. The bound is a ceiling with room in
    /// it, not the current number: a test pinned to the exact length fails on
    /// every typo and teaches nobody anything.
    @Test("the house rules stay inside the budget the author pays on every job")
    func houseRulesStayInsideTheirBudget() {
        #expect(AuthoringRunner.houseRules.count < 40_000,
                "the house rules are \(AuthoringRunner.houseRules.count) characters")
    }

    /// A world reaches the author as its knobs, its readouts and its
    /// function, printed under the unit. The function is printed over its own
    /// lines because that is how it is read and how it is copied.
    @Test("a world unit prints its inputs, its readouts, its function and what it leaves out")
    func reportPrintsAWorld() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1",
            source: .lookup(brief: "b", detail: "d", facts: "[]", terms: [], units: [
                .init(kind: .world, title: "What one oven makes in an hour",
                      whyShown: "the reader can set the trays and see the count",
                      nodes: [.init(id: "oven", label: "Oven", detail: "{bake} minutes")],
                      shape: .parameter,
                      leavesOut: "the time the oven takes to come back up to temperature",
                      inputs: [
                        .init(id: "trays", label: "Trays in the oven", min: 1, max: 6, step: 1, value: 4),
                        .init(id: "temp", label: "Oven temperature", min: 180, max: 240,
                              step: 5, value: 210, unit: "°C")
                      ],
                      readouts: [
                        .init(id: "loaves", label: "Loaves an hour", unit: "loaves/h"),
                        .init(id: "bake", label: "One bake", unit: "minutes")
                      ],
                      function: "var bake = 46 - (i.temp - 180) * 0.18;\nreturn { bake: bake };",
                      basis: .illustrative,
                      assumptions: ["Each tray has the same bake time."],
                      summary: "More trays raise the hourly count in this teaching model.",
                      chart: .init(inputID: "trays", readoutIDs: ["loaves", "bake"]))
            ]),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("1. [world] What one oven makes in an hour"))
        #expect(prompt.contains("   input trays (Trays in the oven): 1 to 6 step 1, starts at 4"))
        #expect(prompt.contains("   input temp (Oven temperature): 180 to 240 step 5, starts at 210 °C"))
        #expect(prompt.contains("   readout loaves: Loaves an hour (loaves/h)"))
        #expect(prompt.contains("   readout bake: One bake (minutes)"))
        #expect(prompt.contains("   function:"))
        #expect(prompt.contains("     var bake = 46 - (i.temp - 180) * 0.18;"))
        #expect(prompt.contains("     return { bake: bake };"))
        #expect(prompt.contains("   leaves out: the time the oven takes to come back up to temperature"))
        #expect(prompt.contains("   basis: illustrative"))
        #expect(prompt.contains("   assumptions: Each tray has the same bake time."))
        #expect(prompt.contains("   summary: More trays raise the hourly count in this teaching model."))
        #expect(prompt.contains("   chart: input trays, readouts loaves, bake"))
        #expect(prompt.contains("   nodes: oven (Oven) — {bake} minutes"),
                "a world's own figure prints exactly as a structure's does")
    }

    /// A unit that is not a world prints none of the three lines: an empty
    /// "function:" heading would read to the author as a simulation the
    /// researcher meant to write and forgot.
    @Test("a unit that is not a world prints no inputs, readouts or function")
    func reportOmitsAbsentWorldFields() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1",
            source: .lookup(brief: "b", detail: "d", facts: "[]", terms: [], units: Self.units),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Report, in reading order:"))
        #expect(!prompt.contains("   function:"))
        #expect(!prompt.contains("   input "))
        #expect(!prompt.contains("   readout "))
    }

    /// The guard that silences an invented number or an invented name must
    /// not silence the world: its input ids, its readout ids and every
    /// constant in its function are material the RESEARCHER reported, so a
    /// spoken line built from them is the honest one.
    @Test("a world's ids, labels and function constants count as reported material")
    func worldFieldsAreReportedMaterial() {
        let units: [LookupUnit] = [
            .init(kind: .world, title: "First sample, and what sets it",
                  whyShown: "the reader can set the runway",
                  shape: .parameter,
                  inputs: [.init(id: "runway", label: "Runway frames", min: 1, max: 24,
                                 step: 1, value: 6, unit: "frames"),
                           .init(id: "frame", label: "Frame length", min: 20, max: 200,
                                 step: 10, value: 80, unit: "ms")],
                  readouts: [.init(id: "wait", label: "First sample", unit: "ms")],
                  function: "return { wait: Math.round(i.runway * i.frame / 3) };")
        ]
        let spoken = "The runway is 6 frames of 80 ms, and that is what sets the first sample."
        #expect(AuthoringRunner.inventedNumber(in: spoken, units: units) == nil,
                "\(AuthoringRunner.inventedNumber(in: spoken, units: units) ?? "")")
        #expect(AuthoringRunner.inventedName(in: "The Runway frames knob sets it.", units: units) == nil)
        #expect(AuthoringRunner.guardedSpoken(spoken, units: units) == spoken)
        // And the guard still fires on a number the world never gave.
        #expect(AuthoringRunner.inventedNumber(in: "The first sample lands at 900 ms.", units: units) == "900ms")
    }

    @Test("a scenario's reader-facing basis, assumptions, and summary count as reported material")
    func scenarioMetadataIsReportedMaterial() {
        let units: [LookupUnit] = [
            .init(kind: .world, title: "Packing model", inputs: [
                .init(id: "stations", label: "Stations", min: 1, max: 8, step: 1, value: 4)
            ], readouts: [.init(id: "orders", label: "Orders")],
                  function: "return { orders: i.stations };", basis: .illustrative,
                  assumptions: ["Each station handles 19 orders in an hour."],
                  summary: "At 37 orders, this example remains an illustrative teaching model.")
        ]
        let spoken = "This illustrative model assumes 19 orders per station and explains the 37-order example."
        #expect(AuthoringRunner.inventedNumber(in: spoken, units: units) == nil)
        #expect(AuthoringRunner.inventedName(in: spoken, units: units) == nil)
    }

    /// The author's own worked example has to pass the check that runs over
    /// every landing document (VOI-135). The function is a double-quoted
    /// string full of braces, brackets and identifiers, and the reachability
    /// check reads identifiers — so pair 5 is the one example that could send
    /// the author its own copied function back as a list of undefined names.
    @Test("the author's own worked world example has no errors")
    @MainActor
    func houseRulesWorldExampleIsClean() {
        let document = """
        root = Card([header, oven, ovenEvidence])
        header = CardHeader("What one oven makes in an hour", "Trays set the count, temperature sets the bake")
        oven = World("What one oven makes in an hour", knobs, dials, "var bake = 46 - (i.temp - 180) * 0.18;\\nvar loaves = i.trays * 9 * (60 / bake);\\nreturn { loaves: Math.round(loaves), bake: Math.round(bake) };", [line], "the time the oven takes to come back up to temperature between bakes")
        knobs = [trays, temp]
        trays = WorldInput("trays", "Trays in the oven", 1, 6, 1, 4, "")
        temp = WorldInput("temp", "Oven temperature", 180, 240, 5, 210, "°C")
        dials = [loaves, bake]
        loaves = WorldReadout("loaves", "Loaves an hour", "loaves/h")
        bake = WorldReadout("bake", "One bake", "minutes")
        line = Flow(stations, belt, "One bake, start to finish")
        stations = [dough, ovenBox, rack]
        dough = FlowNode("dough", "Dough", "")
        ovenBox = FlowNode("oven", "Oven", "{bake} minutes")
        rack = FlowNode("rack", "Cooling rack", "{loaves} loaves/h")
        belt = [b1, b2]
        b1 = FlowEdge("dough", "oven", "four trays")
        b2 = FlowEdge("oven", "rack", "the bake")
        ovenEvidence = Evidence(["notes/oven-schedule.md", "leaves out: the time the oven takes to come back up to temperature between bakes"])
        """
        let found = AuthoringCoordinator.errors(in: document)
        #expect(found.undefined.isEmpty, "\(found.undefined)")
        #expect(found.unshown.isEmpty, "\(found.unshown)")
    }

    /// VOI-80's terms survive VOI-132 as the `term` unit: a word the reader
    /// would have stopped on is attached to the prose that uses it and is
    /// never a block of its own. The old rule 5 — name the second-order
    /// effect, describe the loop as a stock and a flow — went with rules 2 to
    /// 6: nothing in a report asks for it, and a paragraph of systems prose
    /// the agent did not write is the author inventing.
    @Test("a term attaches to the prose that uses it and is never a block of its own")
    func houseRulesAttachTerms() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("Term(<the word>, <the explanation>)"))
        // VOI-133: the hand run attached "Island" to a Prose whose text did
        // not contain the word, so no hover appeared. The rule now names the
        // exact-word condition and what to do when no Prose meets it.
        #expect(rules.contains("attach as a `Term` only to the `Prose` whose text contains that exact word"))
        #expect(rules.contains("if no Prose contains it, put the word in a sentence of the claim's Prose or leave the term out"))
        #expect(rules.contains("never a block of its own"))
        #expect(rules.contains("Diff(<file>, <why this hunk matters, one line>, <one unified-diff hunk>)"))
    }

    /// VOI-133: every block of the hand run was followed by a
    /// `TextContent("<full paths>", "small")` line, and the paths drowned the
    /// content. Evidence is now its own quiet component, one per block.
    @Test("evidence is one Evidence statement per block, named right after it, never TextContent")
    func houseRulesWriteEvidenceAsEvidence() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains(#"`<id>Evidence = Evidence(["<path>", ...])`"#))
        #expect(rules.contains("one statement per block, the paths exactly as the report gives them, named in root right after its block"))
        #expect(rules.contains("never `TextContent` for evidence"))
        #expect(rules.contains(#"Evidence([<path>, ...])"#), "the signature list names Evidence")
        #expect(!rules.contains(#"TextContent("<path:line>", "small")"#))
        #expect(!rules.contains(#"one `TextContent` line in "small" listing the paths"#))
        #expect(rules.contains("Never omit evidence the report gave"))
    }

    /// VOI-132: no buttons at all. The whys, the persona actions and the
    /// recall questions were three rows the author wrote for the person to
    /// press; the island is read while the answer is spoken, and a click is a
    /// turn that carries the whole document into the conversation. VOI-185
    /// opens exactly one door in that wall: the report's own follow-up
    /// questions, which nobody on this side of the seam made up.
    @Test("the rules allow no clickable suggestions from the author")
    func houseRulesForbidButtons() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("The author writes no clickable suggestions: Bicycle adds the "
                               + "follow-up questions after the island lands."))
        #expect(rules.contains("No `Button`, and no `Buttons` row"))
        #expect(rules.contains("No persona buttons, no recall buttons"))
        #expect(!rules.contains("@ToAssistant"), "no wire for a click the island no longer offers")
        #expect(!rules.contains("VOI-91"), "the rules must not name a real ticket")
    }

    // MARK: - VOI-102: the shape of the information picks the component

    /// VOI-102 had to tell the model WHEN numbers are a chart, because it was
    /// deciding. It is not deciding now: a `chart` unit is a chart. What
    /// survives is the one thing the catalogue cannot supply — no chart here
    /// has a title or subtitle prop, so the line saying what a single bar
    /// means has to be written above it.
    @Test("a chart unit is a BarChart with a line above it saying what one bar is")
    func houseRulesAskForChartsWithASubtitle() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains(#"- chart -> `BarChart(labels, [Series], "grouped", <what the labels name>, <what is measured (unit)>, [<n>, ...])` with one `TextContent(<what one bar is, where the numbers come from, and the time they cover when the report states it>, "small")` above it."#))
        #expect(rules.contains("Series(<name>, [<number>, ...])"))
    }

    /// VOI-102 asked the model to decide whether an order carried
    /// information. VOI-132 moves the decision to the agent, which read the
    /// code: a `steps` unit is `Steps`. VOI-133 takes the numbers off the
    /// titles altogether, because `Steps` numbers its own items.
    @Test("a steps unit is Steps, and its titles carry no numbers of their own")
    func houseRulesOrderSteps() {
        let rules = AuthoringRunner.houseRules
        // VOI-133: "1. microphone" inside a numbered list read as "1. 1. microphone".
        #expect(rules.contains("- steps -> `Steps([StepsItem...])`; StepsItem titles carry no numbers and no leading \"Step N\"; the list numbers itself."))
        #expect(!rules.contains("number the titles only when"))
        #expect(rules.contains("StepsItem(<title>, <details>)"))
    }

    /// One warning, or the first one stops reading as a warning. VOI-132
    /// moves the cap onto the `caveat` unit, which is where a warning now
    /// comes from — and the look-up prompt caps caveats at one for the same
    /// reason, so the two ends agree.
    @Test("a caveat is the one warning callout in an island")
    func houseRulesCapWarningsAtOne() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains(#"- caveat -> `Callout("warning", <title>, <body>)`, at most one in the island."#))
    }

    /// The spine is one line, and after VOI-132 it is one position: the
    /// report decides the rest. The closing paragraph has to agree with rules
    /// 2 and 3, which is what went wrong the last two times it was edited.
    @Test("the closing paragraph names the spine, and it agrees with rules 2 and 3")
    func houseRulesNameTheSpine() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains(
            "The spine, in `root`'s order: `header`, then the blocks you made out of the report, "
            + "each followed by its evidence line."))
        #expect(rules.contains("`header` is the only fixed position"))
        #expect(!rules.contains("`stats`"), "there is no stat row to have a position")
    }

    /// VOI-102 put the spoken sentence on the card as a footer, and VOI-132
    /// takes it off again: the island is now read WHILE the sentence is
    /// spoken, so printing it is the answer said twice in one second. Rule 8
    /// no longer claims it is shown, because it is not.
    @Test("rule 8 asks for the first claim restated, adding nothing, and no longer says it is shown")
    func houseRulesSayWhatTheSpokenLineIsFor() {
        let rules = AuthoringRunner.houseRules
        // VOI-133: the hand run's spoken line said "a single on-device
        // pipeline" over a claim of on-device speech feeding a cloud model.
        #expect(rules.contains("8. The last line is `SPOKEN: <one sentence under 20 words>`."))
        #expect(rules.contains("It restates the first `claim` unit in fewer words and adds nothing that is not in the report: "
                               + "no new number, no new comparison, no new adjective about how the system works."))
        #expect(!rules.contains("It is also shown, quietly, at the foot of the card"))
    }

    /// **The rules are about the shape of information, never its subject.**
    /// The design these came from used a finance answer as its example; a rule
    /// whose examples all come from one subject teaches the subject along with
    /// the shape. Every new rule draws its examples from two unrelated
    /// domains, and no domain vocabulary is in the prompt at all.
    @Test("the rules carry no domain vocabulary, and each new rule's examples come from two domains")
    func houseRulesAreAboutShapeNotSubject() {
        let rules = AuthoringRunner.houseRules
        for word in ["revenue", "portfolio", "EBITDA", "valuation", "earnings", "ticker",
                     "shareholder", "dividend", "market cap"] {
            #expect(!rules.lowercased().contains(word.lowercased()),
                    "the rules must not teach a subject: found \(word)")
        }
        // VOI-132 replaced rules 2 to 6, and with them every worked example
        // those rules carried. The rule that survives is the one that matters:
        // no subject anywhere. Rule 11's two examples are the ones still in
        // the prompt, and they are still from two unrelated domains.
        #expect(rules.contains(#""Why does the second shift start before the first ends?""#))
        #expect(rules.contains(#""What happens to a paper nobody reads?""#))
    }

    // MARK: - VOI-77: a diagram block, split across two surfaces

    /// **The ruling VOI-132 reverses.** VOI-77 sent STRUCTURE to the
    /// Excalidraw sketch beside the island and kept only sequence and flow in
    /// the document. The baseline of 2026-09-12 is what that cost: asked how
    /// the system works, the island narrated a chain of processors in prose
    /// and drew nothing, because the one shape that answers "how does X work"
    /// had been ruled off the surface the person was reading. A `structure`
    /// unit is now the island's main figure, and the sentence that sent it
    /// away is gone from the prompt.
    @Test("a structure unit is a Flow in the island, and nothing is sent to the sketch")
    func houseRulesPutStructureInTheIsland() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("4. STRUCTURE BELONGS IN THE ISLAND."))
        #expect(rules.contains("A `Flow` for a structure unit is the island's main figure"))
        #expect(rules.contains("put it as high as the report puts it"))
        #expect(!rules.contains("never in a block here"), "the sketch no longer takes the structure")
        #expect(!rules.contains("NEITHER OF THOSE IS FOR THE SYSTEM'S OVERALL STRUCTURE"))
        // The signatures the model still needs, and what each argument is for.
        #expect(rules.contains("Flow([<nodes>], [<edges>], <title>)"))
        #expect(rules.contains("every edge's `carries` is the report's `carries`"))
        #expect(rules.contains("nodes take `detail` from the report"))
        #expect(rules.contains("no tone unless the report names one part as the subject"))
        // VOI-133: Mercury wrote `Sequence([You, Voice model, ...], ...)` from
        // `<participants>`, bare names that parse as undefined identifiers.
        #expect(rules.contains(#"Sequence(["<participant>", ...], [<messages>])"#))
        #expect(rules.contains("every participant a quoted string exactly as the report names it"))
        #expect(rules.contains(#"durations only where the report gives one, else `""`"#))
        // The component owns layout; the model emits structure. The schema
        // has no x/y (pinned in web/openui-island/src/contract.test.mjs), so
        // the prompt must not invite one either.
        #expect(rules.contains("There is no coordinate to give: the layout is computed for you"))
    }

    /// An argument that takes a LIST OF ITEMS takes the name of that list. A
    /// name wrapped in brackets is a list holding one list, and the figure
    /// draws one empty box. Scoped on purpose: the one-item arrays in the
    /// signatures — a loop's figure, a world's figure, a reveal's gated
    /// block, a variants' figures — are written `[name]`, and the unscoped
    /// sentence forbade the very shape the worked example uses.
    @Test("rule 3 says a list argument is the bare name, and leaves the one-item arrays alone")
    func rule3SaysArraysAreBareNames() {
        let prompt = AuthoringRunner.systemPrompt(openUIPrompt: "OPENUI-PROMPT")
        #expect(prompt.contains("An argument that takes a list of items is the bare name of that list"))
        #expect(prompt.contains("never `Flow([boxes], …)`"))
        #expect(prompt.contains(
            "The one-item arrays in the signatures above, a loop's figure, a world's figure, "
            + "a reveal's gated block, a variants' figures, are written `[name]` and stay that way."))
    }

    /// **The test that matters most on this ticket.** Asked to diagram
    /// something outside the material it was given, the model declines and
    /// says why. A wrong paragraph gets read; a wrong picture gets believed,
    /// because nobody double-checks a picture.
    @Test("a Sequence or Flow is drawn only from what the material states — otherwise the model declines")
    func houseRulesDeclineRatherThanGuessADiagram() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains(
            "A `Sequence` or a `Flow` IS DRAWN ONLY FROM PARTIES, MESSAGES, DURATIONS OR MOVEMENTS "
            + "THE MATERIAL ACTUALLY STATES"))
        #expect(rules.contains("a wait nobody timed, a leg nobody described, a party nobody named"))
        // The decline has a shape: the warning callout rule 7 already owns,
        // what would let you draw it, and the offer to look it up.
        #expect(rules.contains("Asked to diagram something the material does not cover at all, draw nothing at all"))
        #expect(rules.contains(#"say what is missing in the `Callout("warning", <title>, <message>)` and ask for it with rule 6's `NEEDS:` line"#))
        #expect(rules.contains("A diagram guesses louder than prose, because nobody double-checks a picture"))
    }

    /// Asking for a different view of the same facts has to produce a
    /// different CUT, not the same graph relabelled — the ticket's second
    /// acceptance line.
    @Test("a different view must carry information the previous one did not")
    func houseRulesMakeADifferentViewADifferentCut() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("A DIFFERENT VIEW IS A DIFFERENT CUT, NOT THE SAME GRAPH RELABELLED"))
        #expect(rules.contains("the new block must carry information the previous one did not"))
        #expect(rules.contains("ordering and waits for a `Sequence`, what moves for a `Flow`"))
        // And when neither is in the material, the answer is the decline
        // above rather than a redraw of what is already on the board.
        #expect(rules.contains("that is the decline above, not a redraw"))
    }

    @Test("a look-up prompt carries the question, the detail, the facts and the terms")
    func lookupPrompt() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1",
            source: .lookup(brief: "why is startup slow?", detail: "FactStore reads 40 MB",
                            facts: #"[{"file":"FactStore.swift","mb":40}]"#,
                            terms: [LookupTerm(term: "cold start",
                                                      explanation: "The first turn, before anything is cached.")]),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Question: why is startup slow?"))
        #expect(prompt.contains("What the look-up found:\nFactStore reads 40 MB"))
        #expect(prompt.contains("Facts:\n[{\"file\":\"FactStore.swift\",\"mb\":40}]"))
        #expect(prompt.contains("Terms:\ncold start — The first turn, before anything is cached."))
    }

    /// The common case: a plain question with no rows and no jargon. The
    /// sections stay, saying so — a missing heading reads to the model as a
    /// field it forgot rather than one there was nothing to put in.
    @Test("a look-up with no facts and no terms says none in both sections")
    func lookupPromptWithNothingStructured() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Facts:\nnone"))
        #expect(prompt.contains("Terms:\nnone"))
        #expect(!prompt.contains("Report, in reading order:"),
                "no units means no report section at all")
    }

    // MARK: - VOI-132: the agent's report of units

    /// Two units, one of each half of the report: a claim, which carries its
    /// text in `body`, and a structure, which carries `nodes` and `edges`.
    private static let units: [LookupUnit] = [
        .init(kind: .claim, title: "The chain is the system",
              body: "Every turn walks one chain of processors.",
              evidence: ["Sources/CanvasMac/VoicePipelineFactory.swift:40"],
              whyShown: "the whole answer hangs on it"),
        .init(kind: .structure, title: "The processor chain",
              evidence: ["Sources/CanvasMac/VoicePipelineFactory.swift"],
              whyShown: "which parts exist and what travels",
              nodes: [.init(id: "mic", label: "Microphone", detail: "audio in"),
                      .init(id: "asr", label: "Transcriber")],
              edges: [.init(from: "mic", to: "asr", carries: "buffered audio")])
    ]

    @Test("a look-up prompt with units carries the report, numbered, in the agent's order")
    func lookupPromptCarriesTheReport() throws {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1",
            source: .lookup(brief: "how does a turn work?", detail: "the prose answer",
                            facts: "[]", terms: [], units: Self.units),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Question: how does a turn work?"))
        #expect(prompt.contains("Report, in reading order:"))
        #expect(prompt.contains("1. [claim] The chain is the system"))
        #expect(prompt.contains("   why shown: the whole answer hangs on it"))
        #expect(prompt.contains("   evidence: Sources/CanvasMac/VoicePipelineFactory.swift:40"))
        #expect(prompt.contains("   Every turn walks one chain of processors."))
        #expect(prompt.contains("2. [structure] The processor chain"))
        #expect(prompt.contains("   nodes: mic (Microphone) — audio in · asr (Transcriber)"))
        #expect(prompt.contains("   edges: mic -> asr carries \"buffered audio\""))

        // The report's order is the agent's, and the numbers are what the
        // author's rules count on when they say "in the report's order".
        let claimAt = try #require(prompt.range(of: "1. [claim]")).lowerBound
        let structureAt = try #require(prompt.range(of: "2. [structure]")).lowerBound
        #expect(claimAt < structureAt)

        // The prose is still there, marked as what it is: something to answer
        // a NEEDS from, not the thing to render.
        #expect(prompt.contains("Background, for you only:\nthe prose answer"))
        #expect(!prompt.contains("What the look-up found:"),
                "the report replaces the prose section, it does not sit beside it")
    }

    /// The other six kinds, each printing the fields it has and nothing else.
    @Test("each kind prints the fields it carries — steps numbered, a table's columns and rows, a sequence's messages")
    func reportPrintsEachKind() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1",
            source: .lookup(brief: "b", detail: "d", facts: "[]", terms: [], units: [
                .init(kind: .sequence, title: "One turn", whyShown: "the order in time",
                      participants: ["Microphone", "Transcriber"],
                      messages: [.init(from: "Microphone", to: "Transcriber",
                                       label: "buffered audio", duration: "40 ms"),
                                 .init(from: "Transcriber", to: "Planner",
                                       label: "the finished sentence", duration: "")]),
                .init(kind: .steps, title: "How a turn runs", items: ["Audio arrives", "Words come out"]),
                .init(kind: .table, title: "The targets",
                      columns: ["Target", "Files"], rows: [["RunnerTests", "12"], ["SessionTests", "31"]]),
                .init(kind: .chart, title: "Suite run times",
                      columns: ["Suite", "Seconds"], rows: [["Parser", "94"]]),
                .init(kind: .term, title: "processor", body: "One stage of the chain."),
                .init(kind: .caveat, title: "Not read", body: "The Codex lane was not opened.")
            ]),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("   participants: Microphone, Transcriber"))
        #expect(prompt.contains("   Microphone -> Transcriber: buffered audio (40 ms)"))
        #expect(prompt.contains("   Transcriber -> Planner: the finished sentence"),
                "a leg nobody timed prints no duration at all")
        #expect(prompt.contains("   1. Audio arrives"))
        #expect(prompt.contains("   2. Words come out"))
        #expect(prompt.contains("   columns: Target, Files"))
        #expect(prompt.contains("   RunnerTests | 12"))
        #expect(prompt.contains("   columns: Suite, Seconds"))
        #expect(prompt.contains("   Parser | 94"))
        #expect(prompt.contains("5. [term] processor"))
        #expect(prompt.contains("   One stage of the chain."))
        #expect(prompt.contains("6. [caveat] Not read"))
    }

    /// The amendment path answers from the same material, so it gets the same
    /// report — an anchored question is the loop's main path, and losing the
    /// report there would leave the author re-reading prose again.
    @Test("an amend prompt with lookup material carries the report too")
    func amendPromptCarriesTheReport() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1",
            source: .amend(existingDocument: "root = Card([header])", question: "show me the chain",
                           anchorBlockID: nil,
                           material: .lookup(detail: "the prose answer", facts: "[]", terms: [],
                                             units: Self.units)),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Report, in reading order:"))
        #expect(prompt.contains("2. [structure] The processor chain"))
        #expect(prompt.contains("Background, for you only:\nthe prose answer"))
    }

    // MARK: - VOI-134: three more facts per unit, and who is asking

    /// The three R1 facts reach the author on the unit they belong to, right
    /// under `why shown` — the author picks the form from `shape`, and the
    /// instance and the omission are what the form is filled with.
    @Test("a unit's shape, its one real instance and what it leaves out reach the author")
    func reportPrintsShapeInstanceAndLeavesOut() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1",
            source: .lookup(brief: "b", detail: "d", facts: "[]", terms: [], units: [
                .init(kind: .sequence, title: "One turn",
                      whyShown: "after this the reader can say where the time goes",
                      participants: ["Microphone", "Transcriber"],
                      shape: .elapsed,
                      instance: "The question asked at 11:02; trace in logs/turn-1.json; "
                          + "the transcriber took 185 ms and the author 2.1 s.",
                      leavesOut: "The retry when the first buffer is empty.")
            ]),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("   why shown: after this the reader can say where the time goes"))
        #expect(prompt.contains("   shape: elapsed"))
        #expect(prompt.contains("   instance: The question asked at 11:02; trace in logs/turn-1.json; "
                                + "the transcriber took 185 ms and the author 2.1 s."))
        #expect(prompt.contains("   leaves out: The retry when the first buffer is empty."))
    }

    /// A unit's `predict` reaches the author as four lines under the unit it
    /// gates (VOI-137). The choices are one line, separated the way a row is,
    /// because the author copies them into one array.
    @Test("a unit's predict prints its question, its choices, the answer and the why")
    func reportPrintsAPredict() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1",
            source: .lookup(brief: "b", detail: "d", facts: "[]", terms: [], units: [
                .init(kind: .claim, title: "What a positive result is worth",
                      body: "100 true positives against 495 false ones.",
                      whyShown: "the reader can say what a positive is worth",
                      predict: .init(
                        question: "Out of everyone who tests positive, what share actually has it?",
                        choices: ["About 1 in 2", "About 1 in 6", "About 1 in 20"],
                        answer: "About 1 in 6",
                        why: "100 true positives against 495 false ones is about 17 in 100."))
            ]),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("   predict: Out of everyone who tests positive, what share actually has it?"))
        #expect(prompt.contains("   choices: About 1 in 2 | About 1 in 6 | About 1 in 20"))
        #expect(prompt.contains("   answer: About 1 in 6"))
        #expect(prompt.contains("   why: 100 true positives against 495 false ones is about 17 in 100."))
    }

    /// A unit that carries none of the three prints none of the lines. An
    /// empty `shape:` would read to the author as a form it was told to pick
    /// and then given nothing to pick from.
    /// A `loop` prints the figure it plays and one line per frame, so the
    /// author can copy the frames rather than invent them. The empty parts of
    /// a frame — no lit edges, no readout — print nothing at all.
    @Test("a loop unit prints the figure it plays and one line per frame")
    func reportPrintsALoopUnit() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1",
            source: .lookup(brief: "b", detail: "d", facts: "[]", terms: [], units: [
                .init(kind: .loop, title: "One request, hop by hop",
                      whyShown: "the reader can watch the time accumulate",
                      shape: .elapsed,
                      figure: "Where the 340 ms goes",
                      frames: [
                        .init(caption: "The browser builds the request.", litNodes: ["browser"],
                              litEdges: [], readout: "t = 4 ms"),
                        .init(caption: "DNS answers.", litNodes: ["dns"],
                              litEdges: ["browser>dns"], readout: "t = 15 ms"),
                        .init(caption: "And that is the whole request.", litNodes: [],
                              litEdges: [], readout: "")
                      ])
            ]),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("1. [loop] One request, hop by hop"))
        #expect(prompt.contains("   figure: Where the 340 ms goes"))
        #expect(prompt.contains("   frame 1: The browser builds the request. · lit browser · t = 4 ms"))
        #expect(prompt.contains("   frame 2: DNS answers. · lit dns · edges browser>dns · t = 15 ms"))
        #expect(prompt.contains("   frame 3: And that is the whole request."),
                "a frame with nothing lit and no readout prints the caption alone")
    }

    /// A frame's `carries` is the thing in flight at that frame — the chunk,
    /// the sentence, the packet. The author can only copy it into the island
    /// if the report prints it and the `Frame` signature has a place to put
    /// it, so both are checked here.
    @Test("the report prints a frame's carries, and the Frame signature has five arguments")
    func reportPrintsAFrameCarries() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1",
            source: .lookup(brief: "b", detail: "d", facts: "[]", terms: [], units: [
                .init(kind: .loop, title: "L", whyShown: "w", figure: "F",
                      frames: [.init(caption: "c", litNodes: ["a"], litEdges: [],
                                     readout: "t = 1 ms", carries: "chunk #1")])
            ]),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("frame 1: c · lit a · t = 1 ms · carries chunk #1"))
        let system = AuthoringRunner.systemPrompt(openUIPrompt: "OPENUI-PROMPT")
        #expect(system.contains("`Frame(<caption>, [<lit node ids or participant names>], [<\"from>to\">, ...], <readout or \"\">, <carries or \"\">)`"))
        #expect(system.contains("`carries` is copied from the report's frame; the island draws it as a chip under the figure."))
    }

    @Test("a unit without the three prints none of their lines")
    func reportOmitsAbsentShapeInstanceAndLeavesOut() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1",
            source: .lookup(brief: "b", detail: "d", facts: "[]", terms: [], units: Self.units),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Report, in reading order:"))
        #expect(!prompt.contains("   shape: "))
        #expect(!prompt.contains("   instance: "))
        #expect(!prompt.contains("   leaves out: "))
    }

    // MARK: - VOI-136: the variants reach the author as named states

    /// The states ride under the unit they belong to, numbered and named, each
    /// printing the same lines the unit itself prints and indented one level
    /// further. The indent is what says "state of this figure" rather than
    /// "another unit": the author's rules count units by their number.
    @Test("a unit's variants print as numbered named states with their own nested lines")
    func reportPrintsVariants() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1",
            source: .lookup(brief: "b", detail: "d", facts: "[]", terms: [], units: [
                .init(kind: .structure, title: "How the answer is drawn",
                      whyShown: "the reader can say which route is which",
                      nodes: [.init(id: "voice", label: "Voice model")],
                      edges: [.init(from: "voice", to: "author", carries: "the report")],
                      shape: .alternatives,
                      variants: [
                        .init(name: "Claude route",
                              nodes: [.init(id: "voice", label: "Voice model")],
                              edges: [.init(from: "voice", to: "author", carries: "the report")]),
                        .init(name: "Custom endpoint",
                              nodes: [.init(id: "endpoint", label: "Custom endpoint", detail: "the picked route")],
                              edges: [.init(from: "endpoint", to: "author", carries: "the report")],
                              participants: ["Microphone", "Transcriber"],
                              messages: [.init(from: "Microphone", to: "Transcriber",
                                               label: "buffered audio", duration: "40 ms")],
                              frames: [.init(caption: "The endpoint answers.", litNodes: ["endpoint"],
                                             litEdges: ["voice>endpoint"], readout: "t = 40 ms")])
                      ])
            ]),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("1. [structure] How the answer is drawn"))
        #expect(prompt.contains("   variant 1: Claude route"))
        #expect(prompt.contains("     nodes: voice (Voice model)"))
        #expect(prompt.contains("     edges: voice -> author carries \"the report\""))
        #expect(prompt.contains("   variant 2: Custom endpoint"))
        #expect(prompt.contains("     nodes: endpoint (Custom endpoint) — the picked route"))
        #expect(prompt.contains("     edges: endpoint -> author carries \"the report\""))
        #expect(prompt.contains("     participants: Microphone, Transcriber"))
        #expect(prompt.contains("     Microphone -> Transcriber: buffered audio (40 ms)"))
        #expect(prompt.contains("     frame 1: The endpoint answers. · lit endpoint · edges voice>endpoint · t = 40 ms"))
    }

    /// A figure with one state prints no variant lines at all — an empty
    /// "variant 1:" would read as a state the agent meant to fill and forgot.
    @Test("a unit without variants prints no variant lines")
    func reportOmitsAbsentVariants() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1",
            source: .lookup(brief: "b", detail: "d", facts: "[]", terms: [], units: Self.units),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Report, in reading order:"))
        #expect(!prompt.contains("variant "))
    }

    /// VOI-135: what the author got wrong last time goes back to the author,
    /// once, under its own heading — a name nothing defines and a statement
    /// nothing shows are both invisible on the card, so nobody but the
    /// coordinator can see them.
    @Test("errors from the last island reach the author under their own heading")
    func userPromptCarriesTheErrors() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            systemPrompt: "S", model: "m",
            needsAnswer: "vad emits a silence flag every 20 ms.",
            errors: "- undefined: hop3Figure, hop4Figure\n- never shown: wire"
        ))
        #expect(prompt.contains("""
        Errors in your last island, fix them and write it again:
        - undefined: hop3Figure, hop4Figure
        - never shown: wire
        """))
        // After the needs answer, which is material; this is a correction.
        let answerAt = try? #require(prompt.range(of: "Answer to what you needed:")).lowerBound
        let errorsAt = try? #require(prompt.range(of: "Errors in your last island")).lowerBound
        #expect(answerAt != nil && errorsAt != nil && answerAt! < errorsAt!)
    }

    /// Nothing wrong last time, nothing said about it. A heading with an
    /// empty list under it reads as a fault the author cannot find.
    @Test("no errors means no errors section")
    func userPromptOmitsAnEmptyErrorsSection() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            systemPrompt: "S", model: "m"
        ))
        #expect(!prompt.contains("Errors in your last island"))
    }

    @Test("a local structured answer carries a verbatim question-footer contract")
    func userPromptCarriesQuestionAtEnd() {
        let question = "What changes do we need?"
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1", source: .lookup(brief: question, detail: "Two changes.", facts: "[]", terms: []),
            systemPrompt: "S", model: "m", questionAtEnd: question
        ))
        #expect(prompt.contains("Question to place at the end, verbatim:\n\(question)"))
        #expect(AuthoringRunner.houseRules.contains("make `asked` the final identifier"))
        #expect(AuthoringRunner.houseRules.contains("Do not paraphrase it"))
    }

    @Test("the prompt tells the author who is asking")
    func userPromptNamesTheReader() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            systemPrompt: "S", model: "m", reader: "a designer who has never opened Xcode"
        ))
        #expect(prompt.contains("The person asking: a designer who has never opened Xcode"))
    }

    /// Nobody named is not nobody: the author writes for someone, and an
    /// author told nothing writes for whoever it last imagined. VOI-187
    /// changes WHO that someone is. Most questions Canvas answers are not
    /// about this repository, and telling the author its reader is an
    /// engineer reading code makes an explanation of an outside subject read
    /// like a code review.
    @Test("with no reader given the author writes for someone who has not seen the material")
    func userPromptDefaultsTheReader() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains(
            "The person asking: someone who asked this question and has not seen the material."))
        #expect(!prompt.contains("an engineer who has not read this code"))
    }

    /// The named path is untouched: a caller who says who is reading still
    /// gets those words and nothing else.
    @Test("a named reader is still passed through unchanged")
    func userPromptKeepsTheNamedReader() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            systemPrompt: "S", model: "m", reader: "a beekeeper in her second season"
        ))
        #expect(prompt.contains("The person asking: a beekeeper in her second season"))
        #expect(!prompt.contains("someone who asked this question and has not seen the material"))
    }

    /// Bug 4, at the last seam it crosses. The author is told the same three
    /// things the researcher was told, in the same order and the same words:
    /// who is asking, the form they asked for, and how they put it.
    @Test("the user prompt opens with the person, the form they asked for, and their words")
    func userPromptOpensWithFormAndSaid() {
        let request = AuthoringRunner.Request(
            jobID: "j", source: .lookup(brief: "b", detail: "", facts: "[]", terms: [], units: []),
            systemPrompt: "", model: "m", reader: "an engineer", form: .walk,
            said: "Walk me through one."
        )
        let prompt = AuthoringRunner.userPrompt(for: request)
        #expect(prompt.hasPrefix(
            "The person asking: an engineer\nThey asked for: a walk through one real case\n"
                + "In their words: \"Walk me through one.\"\n"
        ))
    }

    /// The form and the words are optional, and an absent one leaves no
    /// heading behind: the reader line is the only one never omitted.
    @Test("with no form and no words the opening is the person line alone")
    func userPromptOmitsAnAbsentFormAndWords() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            systemPrompt: "S", model: "m", reader: "an engineer"
        ))
        #expect(prompt.hasPrefix("The person asking: an engineer\n\n"))
        #expect(!prompt.contains("They asked for:"))
        #expect(!prompt.contains("In their words:"))
    }

    // MARK: - VOI-76: a change is explained in teaching order

    /// The debrief a change being explained arrives with. The two files are
    /// named so that PATH order and CAUSE order disagree: `a_use_…` sorts
    /// first, `b_define_…` had to exist first. Everything downstream of this
    /// fixture is about that disagreement being preserved.
    private static let debrief = LookupDebrief(
        background: "The helper was inline in the caller.",
        goal: "Give the helper a home of its own.",
        changes: [
            .init(file: "b_define_the_helper.swift",
                  why: "The helper has to exist before anyone uses it.",
                  hunk: "@@ -1,2 +1,5 @@\n+func helper() {}"),
            .init(file: "a_use_the_helper.swift",
                  why: "The caller now calls it.",
                  hunk: "@@ -3,4 +3,4 @@\n-inline()\n+helper()")
        ],
        figure: .sequence(participants: ["Caller", "Helper"],
                          messages: [.init(from: "Caller", to: "Helper", label: "the call", duration: "2 ms")]),
        verified: ["ran HelperTests, 4 passed"],
        notVerified: ["the release build"],
        findings: [.init(severity: .high, file: "a_use_the_helper.swift", line: 3,
                         finding: "the old inline copy is still reachable from the retry path")]
    )

    /// VOI-168: the report the researcher wrote for the screen, and the
    /// account of the run it wrote beside it.
    private static let workUnits = [
        LookupUnit(kind: .claim, title: "The helper has a home",
                          body: "It is defined once and called from the caller."),
        LookupUnit(kind: .table, title: "Where it moved",
                          columns: ["file", "what"], rows: [["b_define_the_helper.swift", "the definition"]])
    ]

    private static let workAccount = LookupDebrief(
        background: "The helper was inline in the caller.",
        goal: "Give the helper a home of its own.",
        changes: [.init(file: "b_define_the_helper.swift", why: "It has to exist first.",
                        hunk: "@@ -1,2 +1,5 @@\n+func helper() {}")],
        verified: ["ran HelperTests, 4 passed"],
        notVerified: [],
        didDo: ["wrote the failing test", "moved the helper", "ran HelperTests"],
        decisions: [.init(decision: "Kept the helper's name.",
                          alternatives: [.init(alternative: "rename it to makeHelper",
                                               whyNot: "four call sites would have moved with it")])],
        openQuestions: ["whether the retry path needs the same move"]
    )

    /// **The point of VOI-168.** A work job is authored from the SAME report
    /// a look-up is authored from — the units first, in the report's order —
    /// with the account of the run under it. Before this, the units were
    /// dropped on the floor whenever the answer carried a debrief.
    @Test("a work prompt lays out the report first, then the account of the run, then the changes")
    func workPromptCarriesTheReportAndTheAccount() throws {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j2",
            source: .work(brief: "move the helper", debrief: Self.workAccount, units: Self.workUnits),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("1. [claim] The helper has a home"))
        #expect(prompt.contains("2. [table] Where it moved"))
        #expect(prompt.contains("Account of the run:"))
        #expect(prompt.contains("What was done:\n- wrote the failing test\n- moved the helper\n- ran HelperTests"))
        #expect(prompt.contains("Decisions:\n- Kept the helper's name."))
        #expect(prompt.contains("passed over: rename it to makeHelper — four call sites would have moved with it"))
        #expect(prompt.contains("Open questions:\n- whether the retry path needs the same move"))
        #expect(prompt.contains("Background:\nThe helper was inline in the caller."))

        let report = try #require(prompt.range(of: "1. [claim] The helper has a home"))
        let account = try #require(prompt.range(of: "Account of the run:"))
        let changes = try #require(prompt.range(of: "Changes, in the order they are to be read:"))
        #expect(report.lowerBound < account.lowerBound, "the report for the screen comes first")
        #expect(account.lowerBound < changes.lowerBound, "the account of the run comes before the hunks")
    }

    /// Every section present, "none" where it is empty — the same rule the
    /// rest of the work material has always followed.
    @Test("a work prompt with no account says none in all three of its sections")
    func workPromptWithNoAccount() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j2", source: .work(brief: "b", debrief: Self.debrief), systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("What was done:\nnone"))
        #expect(prompt.contains("Decisions:\nnone"))
        #expect(prompt.contains("Open questions:\nnone"))
        #expect(!prompt.contains("1. [claim]"), "a debrief with no units has no report block to lay out")
    }

    /// An amendment answered from work gets the same material a fresh work
    /// document would, report included.
    @Test("an amendment from work carries the report and the account too")
    func amendFromWorkCarriesTheReport() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j3",
            source: .amend(existingDocument: "root = Card([h])", question: "why that name?",
                           anchorBlockID: "h",
                           material: .work(debrief: Self.workAccount, units: Self.workUnits)),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("1. [claim] The helper has a home"))
        #expect(prompt.contains("Account of the run:"))
        #expect(prompt.contains("Decisions:\n- Kept the helper's name."))
    }

    // MARK: - VOI-184: the researcher's prose, rows and words survive a debrief

    /// **The bug VOI-184 fixes.** A run that came back with a debrief threw
    /// the researcher's `detail`, `facts` and `terms` away — the debrief head
    /// was built with `detail: ""`, `facts: "[]"`, `terms: []` — so two
    /// thousand characters of prose and three defined words never reached the
    /// author. The look-up path had carried all three since VOI-132.
    @Test("a work prompt carries the researcher's background, facts and terms under the report")
    func workPromptCarriesTheProseAndTheTerms() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j2",
            source: .work(brief: "move the helper", debrief: Self.workAccount,
                          units: Self.workUnits,
                          detail: "The helper was called from three places before the move.",
                          facts: #"[{"file":"Helper.swift","callers":3}]"#,
                          terms: [.init(term: "call site", explanation: "a place that calls it")]),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains(
            "Background, for you only:\nThe helper was called from three places before the move."))
        #expect(prompt.contains(#"Facts:\#n[{"file":"Helper.swift","callers":3}]"#))
        #expect(prompt.contains("Terms:\ncall site — a place that calls it"))
    }

    /// The same three fields on the amendment path, which renders its
    /// material through the same function.
    @Test("an amendment from work carries the researcher's background and terms too")
    func amendFromWorkCarriesTheProseAndTheTerms() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j3",
            source: .amend(existingDocument: "root = Card([h])", question: "why that name?",
                           anchorBlockID: "h",
                           material: .work(debrief: Self.workAccount, units: Self.workUnits,
                                           detail: "Three call sites, one helper.",
                                           facts: "[]",
                                           terms: [.init(term: "call site",
                                                         explanation: "a place that calls it")])),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Background, for you only:\nThree call sites, one helper."))
        #expect(prompt.contains("Terms:\ncall site — a place that calls it"))
    }

    /// A debrief that carries none of the three still prints none of the
    /// three: a heading with nothing under it reads as a field somebody
    /// forgot to fill.
    @Test("a work prompt with no prose, rows or words has no headings for them")
    func workPromptWithNoProseHasNoHeadings() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j2",
            source: .work(brief: "b", debrief: Self.workAccount, units: Self.workUnits),
            systemPrompt: "S", model: "m"
        ))
        #expect(!prompt.contains("Background, for you only:"))
        #expect(!prompt.contains("Terms:"))
    }

    // MARK: - VOI-186 / VOI-187: the report's top-level fields reach the author

    /// The mode, the promise, the rejected usual answer and the follow-up
    /// questions are report-level, not unit-level, so they are labelled lines
    /// ahead of the report and one section after it.
    @Test("a look-up prompt prints the mode, promise, usual answer and follow-up questions")
    func lookupPromptPrintsTheExplanationFields() throws {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1",
            source: .lookup(brief: "how does a beehive stay warm?", detail: "d", facts: "[]",
                            terms: [], units: Self.units,
                            mode: "explanation",
                            promise: "You can say why a hive survives a frost.",
                            usualAnswer: "The bees huddle. That is true and it explains nothing.",
                            followUps: ["What happens when the queen stops laying?",
                                        "How much honey does one winter cost?"]),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Mode: explanation"))
        #expect(prompt.contains("Promise: You can say why a hive survives a frost."))
        #expect(prompt.contains(
            "Usual answer: The bees huddle. That is true and it explains nothing."))
        // VOI-241: the agent's follow-ups go to the follow-up call, not here.
        #expect(!prompt.contains("Follow-up questions:"))

        let promise = try #require(prompt.range(of: "Promise: You can say"))
        let report = try #require(prompt.range(of: "1. ["))
        #expect(promise.lowerBound < report.lowerBound, "the promise is read before the report")
    }

    /// The same four fields on the debrief path.
    @Test("a work prompt prints the mode, promise, usual answer and follow-up questions")
    func workPromptPrintsTheExplanationFields() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j2",
            source: .work(brief: "b", debrief: Self.workAccount, units: Self.workUnits,
                          mode: "explanation",
                          promise: "You can say what the move bought.",
                          usualAnswer: "It was a refactor.",
                          followUps: ["What else calls it?"]),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Mode: explanation"))
        #expect(prompt.contains("Promise: You can say what the move bought."))
        #expect(prompt.contains("Usual answer: It was a refactor."))
        #expect(!prompt.contains("Follow-up questions:"))
    }

    /// Nothing is printed for a field the report did not fill: an empty
    /// `Promise:` line is a heading the author would write to.
    @Test("an answer-mode prompt prints no promise, no usual answer and no follow-up section")
    func lookupPromptOmitsEmptyExplanationFields() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            systemPrompt: "S", model: "m"
        ))
        #expect(!prompt.contains("Promise:"))
        #expect(!prompt.contains("Usual answer:"))
        #expect(!prompt.contains("Follow-up questions:"))
        #expect(prompt.contains("Mode: answer"))
    }

    /// The amendment path carries them too, so an amendment to a lesson is
    /// still written as a lesson.
    @Test("an amendment carries the mode, the promise and the follow-up questions")
    func amendPromptPrintsTheExplanationFields() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j3",
            source: .amend(existingDocument: "root = Card([h])", question: "and in summer?",
                           anchorBlockID: nil,
                           material: .lookup(detail: "d", facts: "[]", terms: [], units: Self.units,
                                             mode: "explanation",
                                             promise: "You can say why a hive survives a frost.",
                                             usualAnswer: "The bees huddle.",
                                             followUps: ["What does the queen do?"])),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Mode: explanation"))
        #expect(prompt.contains("Promise: You can say why a hive survives a frost."))
        #expect(prompt.contains("Usual answer: The bees huddle."))
        #expect(!prompt.contains("Follow-up questions:"))
    }

    @Test("a work prompt carries the task, the background, the goal, every change with its hunk, the figure and both evidence lists")
    func workPrompt() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j2", source: .work(brief: "explain the helper move", debrief: Self.debrief),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Task: explain the helper move"))
        #expect(prompt.contains("Background:\nThe helper was inline in the caller."))
        #expect(prompt.contains("Goal:\nGive the helper a home of its own."))
        #expect(prompt.contains("b_define_the_helper.swift — The helper has to exist before anyone uses it."))
        #expect(prompt.contains("@@ -1,2 +1,5 @@\n+func helper() {}"))
        #expect(prompt.contains("a_use_the_helper.swift — The caller now calls it."))
        #expect(prompt.contains("@@ -3,4 +3,4 @@\n-inline()\n+helper()"))
        #expect(prompt.contains("Figure:\nSequence. Participants: Caller, Helper"))
        #expect(prompt.contains("Caller -> Helper: the call (2 ms)"))
        #expect(prompt.contains("Verified:\n- ran HelperTests, 4 passed"))
        #expect(prompt.contains("Not verified:\n- the release build"))
        #expect(prompt.contains(
            "Findings:\n- high · a_use_the_helper.swift:3 — the old inline copy is still reachable from the retry path"))
    }

    /// **The causal-order test.** Path order says `a_use_the_helper.swift`
    /// first; cause says the definition comes first. The prompt carries the
    /// array as given and nothing between the agent and the model re-sorts
    /// it, so the reader meets the helper before the call to it.
    @Test("the changes reach the prompt in the causal order given, not in path order")
    func workPromptKeepsCausalOrder() throws {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j2", source: .work(brief: "b", debrief: Self.debrief), systemPrompt: "S", model: "m"
        ))
        let define = try #require(prompt.range(of: "b_define_the_helper.swift"))
        let use = try #require(prompt.range(of: "a_use_the_helper.swift"))
        #expect(define.lowerBound < use.lowerBound,
                "the thing that had to exist first is read first, however the paths sort")
    }

    /// A trivial change: no figure, nothing left unchecked. The sections with
    /// nothing in them say "none" rather than disappearing — a heading that
    /// vanishes reads to a model as a field it forgot to fill.
    @Test("a work prompt with no figure and no unverified line says none in both sections")
    func workPromptWithNothingOptional() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j2",
            source: .work(brief: "b", debrief: LookupDebrief(
                background: "b", goal: "g",
                changes: [.init(file: "f.swift", why: "w", hunk: "@@ -1 +1 @@")],
                figure: nil, verified: ["ran the suite"], notVerified: []
            )),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Figure:\nnone"))
        #expect(prompt.contains("Not verified:\nnone"))
        #expect(prompt.contains("Findings:\nnone"), "an explanation that was not a review has none, and says so")
    }

    @Test("a flow figure reaches the prompt as nodes and what each edge carries")
    func workPromptCarriesAFlowFigure() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j2",
            source: .work(brief: "b", debrief: LookupDebrief(
                background: "b", goal: "g",
                changes: [.init(file: "f.swift", why: "w", hunk: "@@ -1 +1 @@")],
                figure: .flow(nodes: [.init(id: "mic", label: "Microphone", detail: "the buffer"),
                                      .init(id: "asr", label: "Transcriber", detail: nil)],
                              edges: [.init(from: "mic", to: "asr", carries: "buffered audio")]),
                verified: [], notVerified: []
            )),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Figure:\nFlow."))
        #expect(prompt.contains("mic (Microphone) — the buffer"))
        #expect(prompt.contains("asr (Transcriber)"))
        #expect(prompt.contains("mic -> asr: buffered audio"))
    }

    /// geui#173: rule 9's detail moved into the code-change skill's
    /// `island.md`. These read what the author is given for a change when a
    /// plan exists: the AuthorInstructions block that carries the recipe.
    private static func codeChangeAuthorBlock(sourceFile: String = #filePath) throws -> String {
        let repo = URL(fileURLWithPath: sourceFile).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let folder = repo.appendingPathComponent("Resources/PresentationSkills/code-change", isDirectory: true)
        let skill = try PresentationSkill.load(folder: folder, layer: .builtIn)
        var instructions = AuthorInstructions()
        instructions.plan = PresentationPlan(skill: skill, json: "{}")
        return instructions.block(facts: ContentFacts())
    }

    /// geui#173: with no plan, the author gets house rule 9 in full, in the
    /// material, exactly as before the skills.
    private static var noPlanRule9: String { AuthoringRunner.fullCodeChangeRule }

    /// The work spine, in the rules' own words. Intuition before code is the
    /// whole of the teaching order: a reader who meets a hunk before the
    /// world it changed has to hold it in mind until the explanation arrives.
    /// With no recipe, rule 9 keeps the order; with the code-change recipe,
    /// the recipe states it.
    @Test("the rules carry a work spine that puts intuition before any code")
    func houseRulesCarryAWorkSpine() throws {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("WHEN THE MATERIAL CARRIES CHANGES WITH HUNKS IN THEM"),
                "VOI-168: every run's material carries background and goal now; the hunks decide")
        #expect(rules.contains("`header`, then what was there before and the goal in plain terms, "
                               + "then one `Diff(<file>, <why>, <hunk>)` per change in the order given (never re-ordered)"))
        #expect(rules.contains("Material that carries an Account of the run and no changes is not a change being explained"),
                "an account with no changes under it is still the report's document")
        #expect(rules.contains("When a presentation skill recipe is given, the recipe decides the sections"))

        // No plan: the full rule 9 is in the material; with the recipe it is not.
        let noPlan = Self.noPlanRule9
        #expect(noPlan.contains("INTUITION COMES BEFORE CODE, ALWAYS."))
        #expect(noPlan.contains("never re-ordered by path or alphabetically, never grouped by directory, and never merged"))
        #expect(noPlan.contains("say what was chosen and what it was chosen over"))
        #expect(noPlan.contains("the open questions go last, after the evidence callouts, as one `Prose`"))
        let source = AuthoringRunner.Request.Source.lookup(brief: "b", detail: "d", facts: "[]", terms: [], units: [])
        let withoutPlan = AuthoringRunner.userPrompt(for: .init(jobID: "j", source: source, systemPrompt: "S", model: "m"))
        #expect(withoutPlan.contains(noPlan))

        let author = try Self.codeChangeAuthorBlock()
        let withPlan = AuthoringRunner.userPrompt(for: .init(jobID: "j", source: source, systemPrompt: "S", model: "m",
                                                             instructions: author))
        #expect(!withPlan.contains("House rule 9, in full"))
        #expect(author.contains("It replaces house rule 9"))
        // The pack was restructured in 8853530d and after: eli5 → experience →
        // before-after → why → changes; the picture still precedes the code.
        #expect(author.contains("The picture comes before code, always."))
        #expect(author.contains("1. #eli5"))
        #expect(author.contains("3. #before-after"))
        #expect(author.contains("5. #changes"))
        #expect(author.contains("That order is causal. Do not reorder by path, by directory or by size."))
        #expect(author.contains("`Diff(<file>, <why>, <hunk>, <open>, <findings>, <mode>)`"))
        #expect(author.contains("Mandatory: eli5, experience, before-after, why, changes, blast-radius"))
    }

    /// The owner's ruling, 2026-09-09: "we want to build an intuition in the
    /// user. The background method is just one thing that works." So the
    /// document is judged by whether the reader can say it back, and the
    /// moves are the ones the material supports rather than a fixed set of
    /// rooms to fill.
    @Test("the work spine states its goal — the reader can explain the change back in their own words")
    func houseRulesMakeTheWorkDocumentBuildIntuition() throws {
        let noPlan = Self.noPlanRule9
        #expect(noPlan.contains("THE ONE TEST OF THIS DOCUMENT IS THAT THE READER CAN EXPLAIN THE CHANGE BACK IN THEIR OWN WORDS"))
        #expect(noPlan.contains("One concrete scenario, walked through before and after"))
        #expect(noPlan.contains("An analogy, and ONLY when one actually holds"))
        #expect(noPlan.contains("The failure the change prevents"))

        let author = try Self.codeChangeAuthorBlock()
        #expect(author.contains("This is the sentence the reader repeats when asked why the change exists."))
        #expect(author.contains("Omit a section that has no material, and do not pad it."))
        #expect(author.contains("Facts come only from the plan. Do not invent"))
        // The moves themselves, each conditional on the material.
        #expect(author.contains("A reader who stops after `#why` knows what the user saw"))
        #expect(author.contains("Add an analogy only when it matches the mechanism."))
        #expect(author.contains("One `Callout(\"warning\", <the failure, named>, <message>)` when the plan states a failure"))
    }

    /// geui#173: findings now sit on the code they apply to, as chips on the
    /// `Diff`, not as a tagged list after "Not verified".
    @Test("findings are chips on the Diff of their change, with severity as the tag")
    func houseRulesPlaceTheFindings() throws {
        let author = try Self.codeChangeAuthorBlock()
        #expect(author.contains("Put each finding of `findings` on the `Diff` of its `change` as a chip: "
                                + "`DiffFinding(<line>, <severity>, <rung>, <claim>, <failure>, <fix>)`"))
        #expect(author.contains("The tone for `high` is `warning`, for `med` is `accent`, and for `low` is `neutral`."))
        #expect(author.contains("Do not write findings as a list at the end."))
        #expect(author.contains("Keep each line that a finding points at inside the hunk"))
        #expect(author.contains("`<open>` is `true` for the first `Diff`, the top-ranked change, and for a change that has a high finding."))
        // The no-recipe rule still places findings last, as a tagged list.
        #expect(AuthoringRunner.houseRules.contains("then the findings when there are any"))
        #expect(Self.noPlanRule9.contains("THEN THE FINDINGS, WHEN THE MATERIAL HAS ANY, straight after \"Not verified\""))
        #expect(Self.noPlanRule9.contains("Write one `ListBlock` of `TaggedItem`s"))
    }

    /// The figure comes from the Figure material or it does not come at all.
    @Test("the work spine draws a figure only from the Figure material")
    func houseRulesDrawTheWorkFigureOnlyFromMaterial() throws {
        #expect(Self.noPlanRule9.contains("A CHANGE WITH NO FIGURE MATERIAL HAS NO FIGURE."))
        #expect(Self.noPlanRule9.contains("Build it from the Figure material and from nothing else"))

        let author = try Self.codeChangeAuthorBlock()
        #expect(author.contains("Draw it from the figure material only, not from the hunks or the file names."))
        #expect(author.contains("When the plan gives no after figure, write the before Loop alone"))
    }

    /// The two callouts are the evidence, and evidence that quietly
    /// disappears is worse than evidence that says there is none.
    @Test("both evidence callouts survive an empty list, and Not verified says so in words")
    func houseRulesKeepBothEvidenceCallouts() throws {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains(#"`Callout("success", "Verified", …)` and `Callout("warning", "Not verified", …)`, never dropped"#))

        let author = try Self.codeChangeAuthorBlock()
        #expect(author.contains(#"`Callout("success", "Verified", <the verified lines>)` from `verified` and `Callout("warning", "Not verified", <the not_verified lines>)`"#))
        #expect(author.contains("Never drop the \"Not verified\" callout."))
        #expect(author.contains(#""Nothing was left unverified.""#))
        #expect(author.contains("The \"Not verified\" callout is the one warning callout of this section."))
        #expect(author.contains("The open questions go last in this section."))

        #expect(Self.noPlanRule9.contains("NEITHER CALLOUT IS EVER DROPPED."))
        #expect(Self.noPlanRule9.contains(#"A "Verified" with nothing under it says "Nothing was verified""#))
    }

    /// A trivial change is a short document. The spine is an order, not a
    /// set of boxes to fill.
    @Test("an empty section in a work document is omitted, not padded, and a change is not measured in files")
    func houseRulesOmitEmptyWorkSections() throws {
        let author = try Self.codeChangeAuthorBlock()
        #expect(author.contains("Omit a section that has no material, and do not pad it. The `#verified` section is the one exception."))
        #expect(author.contains("A small change is a short island."))
        #expect(author.contains("Do not count files, targets or dependencies, unless a number is the goal."))
        #expect(author.contains("`<why>` is the change's `why` line."))

        #expect(Self.noPlanRule9.contains("A SECTION WITH NOTHING IN IT IS OMITTED, NOT PADDED"))
        #expect(Self.noPlanRule9.contains("A CHANGE IS NOT MEASURED BY HOW MANY FILES IT TOUCHED."))
    }

    @Test("a follow-up prompt carries the question, the parent document and the anchor")
    func followUpPrompt() {
        let anchored = AuthoringRunner.userPrompt(for: .init(
            jobID: "j3",
            source: .followUp(question: "why secondary?", parentDocument: "root = Card([])",
                              anchorText: "the Why button"),
            systemPrompt: "S", model: "m"
        ))
        #expect(anchored.contains("Follow-up question: why secondary?"))
        #expect(anchored.contains("The document it was asked about:\nroot = Card([])"))
        #expect(anchored.contains("The block it was asked about:\nthe Why button"))

        let unanchored = AuthoringRunner.userPrompt(for: .init(
            jobID: "j3",
            source: .followUp(question: "why?", parentDocument: "root = Card([])", anchorText: nil),
            systemPrompt: "S", model: "m"
        ))
        #expect(unanchored.contains("The block it was asked about:\nthe whole document"))
    }

    // MARK: - VOI-54: amending an existing document

    /// The block the person highlighted before asking. `.amend` carries an
    /// existing document plus a question about it, and the answer has to
    /// land inside that document, after the anchored block, rather than
    /// starting a new one — unlike `.followUp`, whose answer is its own
    /// document.
    @Test("an amend prompt carries the existing document verbatim, the question and the anchor id")
    func amendPromptCarriesTheDocumentQuestionAndAnchor() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j4",
            source: .amend(existingDocument: "root = Card([h])\nh = CardHeader(\"A\", \"B\")",
                           question: "what changed in the retry path?",
                           anchorBlockID: "h",
                           material: .lookup(detail: "the retry path now backs off", facts: "[]", terms: [])),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("The current document:\n```\nroot = Card([h])\nh = CardHeader(\"A\", \"B\")\n```"),
                "the existing document goes in a fenced block, verbatim")
        #expect(prompt.contains("Question: what changed in the retry path?"))
        #expect(prompt.contains("Anchored block: h"))
    }

    /// No block was highlighted — the question was asked of the document as
    /// a whole. Same "none" convention every other optional section in this
    /// prompt already uses.
    @Test("an amend prompt with no anchored block says none")
    func amendPromptWithNoAnchor() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j4",
            source: .amend(existingDocument: "root = Card([])", question: "q", anchorBlockID: nil,
                           material: .lookup(detail: "d", facts: "[]", terms: [])),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Anchored block: none"))
    }

    /// The material renders in the same shape `.lookup` itself already
    /// produces — the same labelled sections, the same "none" convention —
    /// because `.amend` reuses `.lookup`'s own rendering rather than
    /// duplicating it.
    @Test("an amend prompt with lookup material renders it the same way a lookup prompt does")
    func amendPromptWithLookupMaterialMatchesLookupRendering() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j4",
            source: .amend(existingDocument: "root = Card([])", question: "why is startup slow?",
                           anchorBlockID: nil,
                           material: .lookup(detail: "FactStore reads 40 MB",
                                             facts: #"[{"file":"FactStore.swift","mb":40}]"#,
                                             terms: [LookupTerm(term: "cold start",
                                                                       explanation: "The first turn, before anything is cached.")])),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("What the look-up found:\nFactStore reads 40 MB"))
        #expect(prompt.contains("Facts:\n[{\"file\":\"FactStore.swift\",\"mb\":40}]"))
        #expect(prompt.contains("Terms:\ncold start — The first turn, before anything is cached."))
    }

    /// The material renders in the same shape `.work` itself already
    /// produces, hunks and all — reusing `.work`'s own rendering, not
    /// duplicating it, is what lets a change explained inline read exactly
    /// like a change explained as its own document.
    @Test("an amend prompt with work material renders the debrief the same way a work prompt does")
    func amendPromptWithWorkMaterialMatchesWorkRendering() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j4",
            source: .amend(existingDocument: "root = Card([])", question: "what did the review find?",
                           anchorBlockID: "findingsBlock", material: .work(debrief: Self.debrief)),
            systemPrompt: "S", model: "m"
        ))
        #expect(prompt.contains("Background:\nThe helper was inline in the caller."))
        #expect(prompt.contains("Goal:\nGive the helper a home of its own."))
        #expect(prompt.contains("b_define_the_helper.swift — The helper has to exist before anyone uses it."))
        #expect(prompt.contains("@@ -1,2 +1,5 @@\n+func helper() {}"))
        #expect(prompt.contains("Figure:\nSequence. Participants: Caller, Helper"))
        #expect(prompt.contains("Verified:\n- ran HelperTests, 4 passed"))
        #expect(prompt.contains("Not verified:\n- the release build"))
        #expect(prompt.contains(
            "Findings:\n- high · a_use_the_helper.swift:3 — the old inline copy is still reachable from the retry path"))
        // And the amendment's own framing is still there alongside it.
        #expect(prompt.contains("The current document:\n```\nroot = Card([])\n```"))
        #expect(prompt.contains("Question: what did the review find?"))
        #expect(prompt.contains("Anchored block: findingsBlock"))
    }

    /// Rule 10, added for VOI-54. Its four points are quoted verbatim so a
    /// wording drift here fails the test rather than reaching the model.
    @Test("houseRules carries rule 10, the amendment rules")
    func houseRulesCarryTheAmendmentRule() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("10. WHEN THE CURRENT DOCUMENT IS GIVEN"))
        #expect(rules.contains(
            "Keep every existing statement and its identifier unchanged; you may only add statements and "
            + "change the root's child list."))
        #expect(rules.contains(
            "Add the answer as new statements with new identifiers. Put the first new identifier in the root's "
            + "child list immediately after the anchored block's identifier when one is given, and at the end "
            + "of the list when none is."))
        #expect(rules.contains("Update the `SPOKEN:` line to describe what was added, in one sentence."))
        #expect(rules.contains("Do not repeat material already in the document."))
    }

    // MARK: - VOI-54: the last reader's questions, pre-answered

    @Test("houseRules carries rule 11, the anticipated-anchor rules")
    func houseRulesCarryTheAnticipatedAnchorRule() {
        let rules = AuthoringRunner.houseRules
        #expect(rules.contains("11. WHEN EARLIER READERS' QUESTIONS ARE GIVEN"))
        // The three statements. An accordion's handle is its ITEM's own id,
        // as `WorkingDocumentBuilder.renderFolded` and CONTRACT.md both have
        // it — an item naming its parent is not the shape this library reads.
        #expect(rules.contains("`<blockID>Asked = Accordion([<blockID>AskedItem])`"))
        #expect(rules.contains(
            #"`<blockID>AskedItem = AccordionItem("<blockID>AskedItem", <the question, verbatim>, "#
            + "[<blockID>AskedAnswer])`"))
        #expect(rules.contains(#"`<blockID>AskedAnswer = Callout("info""#))
        // The identifiers came from an earlier reading of the same change, so
        // placement is by meaning, and an unmatched question is grouped rather
        // than dropped.
        #expect(rules.contains(
            "`<blockID>` NAMES A BLOCK OF AN EARLIER VERSION OF THIS DOCUMENT, NOT OF THE ONE YOU ARE "
            + "WRITING"))
        #expect(rules.contains("Match by MEANING, never by looking the identifier up."))
        #expect(rules.contains(
            "Where no block of yours covers it, gather it with the others into one group named at the end "
            + "of `root`."))
        #expect(rules.contains(
            "Keep `<blockID>` exactly as it was given, however little it means in your document: it is "
            + "what keeps two answers from claiming one identifier."))
        // Two examples, from two unrelated domains, as every other rule has.
        #expect(rules.contains(
            #"AccordionItem("hop2AskedItem", "Why does the second shift start before the first ends?""#))
        #expect(rules.contains(
            #"AccordionItem("week3AskedItem", "What happens to a paper nobody reads?""#))
    }

    @Test("a look-up prompt carries the earlier readers' questions, one line per block")
    func lookupPromptCarriesPriorQuestions() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1", source: .lookup(brief: "explain PR 22", detail: "d", facts: "[]", terms: []),
            systemPrompt: "S", model: "m",
            priorQuestions: [PriorQuestion(blockID: "s2", question: "Why does it open the file twice?"),
                             PriorQuestion(blockID: "s5", question: "What breaks without it?")]
        ))
        #expect(prompt.contains("""
        Earlier readers asked, at these blocks in an earlier version of this document:
        s2: Why does it open the file twice?
        s5: What breaks without it?
        """))
        // And the material is still all there, above it.
        #expect(prompt.contains("Question: explain PR 22"))
        #expect(prompt.contains("Facts:\nnone"))
    }

    @Test("a work prompt carries them too, after the debrief")
    func workPromptCarriesPriorQuestions() {
        let prompt = AuthoringRunner.userPrompt(for: .init(
            jobID: "j1", source: .work(brief: "explain #22", debrief: Self.debrief),
            systemPrompt: "S", model: "m",
            priorQuestions: [PriorQuestion(blockID: "s2", question: "Why is the helper its own file?")]
        ))
        #expect(prompt.contains("Earlier readers asked, at these blocks in an earlier version of this"
                                + " document:\ns2: Why is the helper its own file?"))
        guard let asked = prompt.range(of: "Earlier readers asked"),
              let background = prompt.range(of: "Background:") else {
            Issue.record("expected both sections"); return
        }
        #expect(background.lowerBound < asked.lowerBound, "the material comes first; this is the least of it")
    }

    /// The common case — nobody has read this change before — must read
    /// exactly as it did before the ticket. An empty heading would be a
    /// section the model reads as one it forgot to answer.
    @Test("no earlier questions means no section at all")
    func noPriorQuestionsAddsNothing() {
        let source = AuthoringRunner.Request.Source.lookup(brief: "b", detail: "d", facts: "[]", terms: [])
        let bare = AuthoringRunner.userPrompt(for: .init(jobID: "j1", source: source,
                                                        systemPrompt: "S", model: "m"))
        #expect(!bare.contains("Earlier readers asked"))
        #expect(bare == AuthoringRunner.userPrompt(for: .init(jobID: "j1", source: source,
                                                             systemPrompt: "S", model: "m",
                                                             priorQuestions: [])))
    }

    /// Rule 11 names each answer `<blockID>Asked`, and an identifier defined
    /// twice is a hard error in an openui-lang document. The request is where
    /// that is made impossible, whatever the caller hands it.
    @Test("two questions at one block reach the prompt as one")
    func priorQuestionsAreOnePerBlock() {
        let request = AuthoringRunner.Request(
            jobID: "j1", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            systemPrompt: "S", model: "m",
            priorQuestions: [PriorQuestion(blockID: "s2", question: "the newest one"),
                             PriorQuestion(blockID: "s2", question: "an older one"),
                             PriorQuestion(blockID: "s5", question: "somewhere else")]
        )
        #expect(request.priorQuestions.map(\.blockID) == ["s2", "s5"])
        #expect(request.priorQuestions.first?.question == "the newest one")
        #expect(!AuthoringRunner.userPrompt(for: request).contains("an older one"))
    }

    // MARK: - run

    /// One text delta per SSE frame, so the concatenation of `onChunk` is
    /// checkable against the outcome.
    static func anthropicSSE(_ chunks: [String], stopReason: String = "end_turn") -> String {
        var out = """
        event: message_start
        data: {"type":"message_start","message":{"id":"m","type":"message","role":"assistant","content":[],"model":"m","stop_reason":null,"usage":{"input_tokens":1,"output_tokens":1}}}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}


        """
        for chunk in chunks {
            let json = String(
                data: try! JSONSerialization.data(
                    withJSONObject: ["type": "content_block_delta", "index": 0,
                                     "delta": ["type": "text_delta", "text": chunk]]),
                encoding: .utf8)!
            out += "event: content_block_delta\ndata: \(json)\n\n"
        }
        out += """
        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"\(stopReason)"},"usage":{"output_tokens":9}}

        event: message_stop
        data: {"type":"message_stop"}


        """
        return out
    }

    // MARK: - A bring-your-own endpoint, and the bearer that is not in the file (VOI-117)

    /// One chat completions run end to end: the same split, the same chunks,
    /// a different wire.
    @Test("a custom endpoint's stream splits into a document and a spoken line")
    func runOverChatCompletions() async throws {
        StubSSEProtocol.install(status: 200, body: Self.chatCompletionsSSE([
            "root = Card([h])\n", "h = CardHeader(\"A\", \"B\")\n", "SPOKEN: Here it is.",
        ]))
        defer { StubSSEProtocol.reset() }
        let logs = Self.logDirectory()
        defer { try? FileManager.default.removeItem(at: logs) }

        let result = await AuthoringRunner.run(
            .init(jobID: "mercury-1",
                  source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                  systemPrompt: "S", model: "mercury-2.5"),
            credential: VoiceCredential(kind: .customAPIKey, token: "sk-inception",
                                        baseURL: "https://api.inceptionlabs.ai"),
            client: URLSessionHTTPClient(session: Self.stubSession()), logDirectory: logs, onChunk: { _ in }
        )

        let outcome = try result.get()
        #expect(outcome.text == "root = Card([h])\nh = CardHeader(\"A\", \"B\")")
        #expect(outcome.spoken == "Here it is.")
        #expect(outcome.stopReason == "stop")
        #expect(StubSSEProtocol.lastRequest?.url?.absoluteString
            == "https://api.inceptionlabs.ai/v1/chat/completions")
    }

    /// The ChatGPT subscription bearer is renewed by an actor in the app
    /// target and is deliberately never stored in CanvasCore — the same
    /// arrangement `ChatGPTAuthorizedSender` uses on the voice path. So the
    /// credential carries no token and the header is attached here, on the
    /// built request, immediately before it is sent.
    @Test("an authorize hook's header reaches the wire")
    func authorizeHookReachesTheWire() async throws {
        StubSSEProtocol.install(status: 200, body: Self.anthropicSSE(["root = Card([])\n"]))
        defer { StubSSEProtocol.reset() }
        let logs = Self.logDirectory()
        defer { try? FileManager.default.removeItem(at: logs) }

        _ = await AuthoringRunner.run(
            .init(jobID: "sub-1",
                  source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                  systemPrompt: "S", model: "gpt-5.6-terra"),
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "unused"),
            client: URLSessionHTTPClient(session: Self.stubSession()), logDirectory: logs,
            authorize: { request in
                request.setValue("Bearer renewed-at-send-time",
                                 forHTTPHeaderField: "Authorization")
            },
            onChunk: { _ in }
        )

        #expect(StubSSEProtocol.lastRequest?.value(forHTTPHeaderField: "Authorization")
            == "Bearer renewed-at-send-time")
    }

    /// A route whose account is not connected must say so on the card. The
    /// hook throwing is the only signal available at this layer, and a
    /// failure here already renders as a failed island rather than one that
    /// sits blank looking like it is still thinking.
    @Test("an authorize hook that throws fails the job with its own sentence")
    func authorizeHookFailureIsReported() async {
        StubSSEProtocol.install(status: 200, body: Self.anthropicSSE(["root = Card([])\n"]))
        defer { StubSSEProtocol.reset() }
        let logs = Self.logDirectory()
        defer { try? FileManager.default.removeItem(at: logs) }

        struct NotConnected: Error, LocalizedError {
            var errorDescription: String? { "the ChatGPT account is not connected" }
        }

        let result = await AuthoringRunner.run(
            .init(jobID: "sub-2",
                  source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                  systemPrompt: "S", model: "gpt-5.6-terra"),
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "unused"),
            client: URLSessionHTTPClient(session: Self.stubSession()), logDirectory: logs,
            authorize: { _ in throw NotConnected() },
            onChunk: { _ in }
        )

        guard case let .failure(.transport(message)) = result else {
            Issue.record("expected a transport failure, got \(result)")
            return
        }
        #expect(message.contains("the ChatGPT account is not connected"))
        // Nothing was sent: a request that could not be authorised must not
        // reach the provider unauthenticated and come back a confusing 401.
        #expect(StubSSEProtocol.requests == 0)
    }

    /// Builds the chat completions SSE body the stub replays, in the shape
    /// `Tests/Fixtures/sse/chat-completions-*-UNVERIFIED.txt` records.
    static func chatCompletionsSSE(_ chunks: [String]) -> String {
        var out = ""
        for chunk in chunks {
            let escaped = String(decoding: try! JSONSerialization.data(
                withJSONObject: ["choices": [["index": 0, "delta": ["content": chunk]]]]
            ), as: UTF8.self)
            out += "data: \(escaped)\n\n"
        }
        out += #"data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"# + "\n\n"
        out += "data: [DONE]\n\n"
        return out
    }

    static func stubSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubSSEProtocol.self]
        return URLSession(configuration: configuration)
    }

    /// A directory that does not exist yet, so every `run` test writes its
    /// log somewhere disposable and the real `~/.canvas-mac/authoring-logs`
    /// is never touched. Deliberately not created here: creating it is the
    /// log's job, and that is part of what these tests check.
    static func logDirectory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("authoring-log-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("a streamed document arrives chunk by chunk and splits into a document and a sentence")
    func runStreamsAndSplits() async throws {
        let chunks = ["root = Card([h])\n", "h = CardHeader(\"A\", \"B\")\n", "SPOKEN: Here it is."]
        StubSSEProtocol.install(status: 200, body: Self.anthropicSSE(chunks))
        defer { StubSSEProtocol.reset() }
        let logs = Self.logDirectory()
        defer { try? FileManager.default.removeItem(at: logs) }

        let seen = Collector()
        let result = await AuthoringRunner.run(
            .init(jobID: "j1", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []), systemPrompt: "S", model: "m"),
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-user"),
            client: URLSessionHTTPClient(session: Self.stubSession()),
            logDirectory: logs,
            onChunk: { seen.append($0) }
        )

        let outcome = try result.get()
        #expect(outcome.text == "root = Card([h])\nh = CardHeader(\"A\", \"B\")")
        #expect(outcome.spoken == "Here it is.")
        #expect(outcome.stopReason == "end_turn")
        #expect(seen.joined() == outcome.text + "\n" + AuthoringRunner.spokenMarker + " " + outcome.spoken)
        #expect(StubSSEProtocol.requests == 1,
                "a stream that produced text is never sent twice — the retry is the empty path's alone")
    }

    @Test("an HTTP error reads the provider's own body back")
    func runReportsTheProviderBody() async {
        StubSSEProtocol.install(status: 429, body: #"{"error":{"message":"rate_limit_error"}}"#)
        defer { StubSSEProtocol.reset() }

        let logs = Self.logDirectory()
        defer { try? FileManager.default.removeItem(at: logs) }

        let result = await AuthoringRunner.run(
            .init(jobID: "j2", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []), systemPrompt: "S", model: "m"),
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-user"),
            client: URLSessionHTTPClient(session: Self.stubSession()), logDirectory: logs, onChunk: { _ in }
        )

        guard case let .failure(.http(status, body)) = result else {
            Issue.record("expected .http, got \(result)")
            return
        }
        #expect(status == 429)
        #expect(body.contains("rate_limit_error"))
        // A refusal is a call too, and it is logged like any other.
        let logged = try? String(contentsOf: logs.appendingPathComponent("j2.txt"), encoding: .utf8)
        #expect(logged?.contains("rate_limit_error") == true,
                "the provider's own body belongs in the log, not only in the failure")
    }

    /// A response whose only content block is a kind this parser has no case
    /// for. `/tmp/canvas-v36.log` 13663–13702 is this shape as far as anyone
    /// could tell from the log, and the log could not tell.
    static let anthropicUnknownBlockSSE = """
    event: message_start
    data: {"type":"message_start","message":{"id":"m","type":"message","role":"assistant","content":[],"model":"m","stop_reason":null,"usage":{"input_tokens":1,"output_tokens":1}}}

    event: content_block_start
    data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}

    event: content_block_stop
    data: {"type":"content_block_stop","index":0}

    event: message_delta
    data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":9}}

    event: message_stop
    data: {"type":"message_stop"}


    """

    @Test("an empty stream is diagnosed in the trace, and the same request goes out once more")
    func runDiagnosesAndRetriesAnEmptyStream() async {
        StubSSEProtocol.install(status: 200, body: Self.anthropicSSE([]))
        defer { StubSSEProtocol.reset() }
        let logs = Self.logDirectory()
        defer { try? FileManager.default.removeItem(at: logs) }

        let traces = TraceBox()
        _ = await AuthoringRunner.run(
            .init(jobID: "j3", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                  systemPrompt: "S", model: "claude-sonnet-5"),
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-user"),
            client: URLSessionHTTPClient(session: Self.stubSession()), logDirectory: logs,
            trace: { traces.note($0) }, onChunk: { _ in }
        )

        #expect(StubSSEProtocol.requests == 2, "an empty 200 is retried exactly once")
        #expect(traces.lines.contains(
            "authoring job=j3 model=claude-sonnet-5 empty — stop=end_turn "
            + "events text=0 blocks=1 tools=0 errors=0 unknown=0 [] "
            + "log=\(logs.appendingPathComponent("j3.txt").path)"
        ), "the diagnosis names what arrived and where the whole exchange is: \(traces.lines)")
        #expect(!traces.lines.contains { $0.contains("raw=") },
                "the body is in the file now, not on the trace line")
        #expect(traces.lines.contains("authoring job=j3 retry after empty"))
    }

    @Test("a second empty stream fails as empty, carrying the counts the island can say")
    func runFailsEmptyWithTheCountsAfterTheRetry() async {
        StubSSEProtocol.install(status: 200, body: Self.anthropicSSE([]))
        defer { StubSSEProtocol.reset() }
        let logs = Self.logDirectory()
        defer { try? FileManager.default.removeItem(at: logs) }

        let traces = TraceBox()
        let result = await AuthoringRunner.run(
            .init(jobID: "j3", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                  systemPrompt: "S", model: "m"),
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-user"),
            client: URLSessionHTTPClient(session: Self.stubSession()), logDirectory: logs,
            trace: { traces.note($0) }, onChunk: { _ in }
        )

        guard case let .failure(.empty(diagnosis)) = result else {
            Issue.record("expected .empty, got \(result)")
            return
        }
        // The island says this in its parenthesis, so the log path has to be
        // in it: the card is where a person is standing when they want it.
        #expect(diagnosis == "stop=end_turn, 0 text events, 0 unknown lines, "
                + "log=\(logs.appendingPathComponent("j3.txt").path)")
        #expect(traces.lines.filter { $0.contains(" empty — stop=") }.count == 2,
                "both attempts are diagnosed, not just the first")
    }

    @Test("a response made only of a block kind the parser drops is named as that, not as nothing")
    func runNamesTheDroppedBlockKind() async {
        StubSSEProtocol.install(status: 200, body: Self.anthropicUnknownBlockSSE)
        defer { StubSSEProtocol.reset() }
        let logs = Self.logDirectory()
        defer { try? FileManager.default.removeItem(at: logs) }

        let traces = TraceBox()
        let result = await AuthoringRunner.run(
            .init(jobID: "j5", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                  systemPrompt: "S", model: "m"),
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-user"),
            client: URLSessionHTTPClient(session: Self.stubSession()), logDirectory: logs,
            trace: { traces.note($0) }, onChunk: { _ in }
        )

        guard case let .failure(.empty(diagnosis)) = result else {
            Issue.record("expected .empty, got \(result)")
            return
        }
        #expect(diagnosis == "stop=end_turn, 0 text events, 1 unknown line, "
                + "log=\(logs.appendingPathComponent("j5.txt").path)")
        #expect(traces.lines.contains { $0.contains("unknown=1") },
                "a block the parser ignores is counted, not invisible: \(traces.lines)")
    }

    // MARK: - The log file (2026-09-10)

    /// The owner, after the 9 September failure: *"just log everything at
    /// least in this domain just log everything."* The 600-byte capture that
    /// used to ride on the trace line stopped one field short of the block
    /// type, which was the whole question.
    @Test("a successful call writes the whole exchange to a file the trace line names")
    func runWritesTheWholeExchangeToAFile() async throws {
        StubSSEProtocol.install(status: 200, body: Self.anthropicSSE(["root = Card([])\n", "SPOKEN: Done."]))
        defer { StubSSEProtocol.reset() }
        let logs = Self.logDirectory()
        defer { try? FileManager.default.removeItem(at: logs) }

        let request = AuthoringRunner.Request(
            jobID: "j-log", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            systemPrompt: "SYSTEM-PROMPT-IN-FULL", model: "m")
        let traces = TraceBox()
        let result = await AuthoringRunner.run(
            request,
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-user"),
            client: URLSessionHTTPClient(session: Self.stubSession()), logDirectory: logs,
            trace: { traces.note($0) }, onChunk: { _ in }
        )
        _ = try result.get()

        let file = logs.appendingPathComponent("j-log.txt")
        let written = try String(contentsOf: file, encoding: .utf8)
        #expect(written.hasPrefix("=== authoring job=j-log model=m attempt=1 "),
                "the header names the job, the model and when: \(written.prefix(120))")
        #expect(written.contains("--- system prompt ---\nSYSTEM-PROMPT-IN-FULL\n"))
        #expect(written.contains("--- user prompt ---\n" + AuthoringRunner.userPrompt(for: request)))
        #expect(written.contains("--- response ---\nevent: message_start"))
        // The old 600-byte cap ended inside the second frame. Both ends of
        // the stream being present is what says the cap is gone.
        #expect(written.contains("SPOKEN: Done."))
        #expect(written.contains("event: message_stop"))
        #expect(written.contains("--- result ---\nstop=end_turn events text=2 blocks=1 "
                                 + "tools=0 errors=0 unknown=0 [] bytes=29"))
        #expect(written.contains("elapsed="))
        #expect(traces.lines.contains("authoring job=j-log model=m chunks=2 bytes=29 "
                                      + "stop=end_turn log=\(file.path)"),
                "the trace line points at the file rather than carrying the body: \(traces.lines)")
    }

    /// One file per job, both attempts in it. Overwriting on the retry would
    /// throw away the first silence, which is the one that has to be
    /// compared against the second.
    @Test("the retry after an empty response is appended under a second header")
    func runAppendsTheRetryToTheSameFile() async throws {
        StubSSEProtocol.install(status: 200, body: Self.anthropicUnknownBlockSSE)
        defer { StubSSEProtocol.reset() }
        let logs = Self.logDirectory()
        defer { try? FileManager.default.removeItem(at: logs) }

        let traces = TraceBox()
        _ = await AuthoringRunner.run(
            .init(jobID: "j-retry", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                  systemPrompt: "S", model: "claude-sonnet-5"),
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-user"),
            client: URLSessionHTTPClient(session: Self.stubSession()), logDirectory: logs,
            trace: { traces.note($0) }, onChunk: { _ in }
        )

        let file = logs.appendingPathComponent("j-retry.txt")
        let written = try String(contentsOf: file, encoding: .utf8)
        #expect(written.contains("=== authoring job=j-retry model=claude-sonnet-5 attempt=1 "))
        #expect(written.contains("=== authoring job=j-retry model=claude-sonnet-5 attempt=2 "))
        #expect(written.components(separatedBy: "--- response ---").count == 3,
                "one response section per attempt, both kept")
        // The fact that would have answered the 9 September question: the
        // kind of block that arrived, not merely how many.
        #expect(traces.lines.contains(
            "authoring job=j-retry model=claude-sonnet-5 empty — stop=end_turn "
            + "events text=0 blocks=0 tools=0 errors=0 unknown=1 [thinking] log=\(file.path)"
        ), "the unknown kinds are named: \(traces.lines)")
    }

    /// A log is a diagnostic. A disk that will not take it must not be the
    /// reason a person's document never arrives.
    @Test("a log that cannot be written is traced and the call carries on")
    func runSurvivesALogItCannotWrite() async throws {
        StubSSEProtocol.install(status: 200, body: Self.anthropicSSE(["root = Card([])\n", "SPOKEN: Done."]))
        defer { StubSSEProtocol.reset() }

        // A regular file standing where the log directory would go, so
        // creating the directory fails.
        let blocker = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("authoring-log-blocker-\(UUID().uuidString)")
        try Data("not a directory".utf8).write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }

        let traces = TraceBox()
        let result = await AuthoringRunner.run(
            .init(jobID: "j-unwritable", source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
                  systemPrompt: "S", model: "m"),
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "sk-ant-user"),
            client: URLSessionHTTPClient(session: Self.stubSession()),
            logDirectory: blocker.appendingPathComponent("logs", isDirectory: true),
            trace: { traces.note($0) }, onChunk: { _ in }
        )

        let outcome = try result.get()
        #expect(outcome.text == "root = Card([])")
        #expect(traces.lines.contains { $0.hasPrefix("authoring log write failed — ") },
                "the failure to log is itself logged: \(traces.lines)")
    }

    /// Collects `onChunk` calls from whatever thread `URLSession` delivers on.
    final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [String] = []
        func append(_ chunk: String) { lock.lock(); chunks.append(chunk); lock.unlock() }
        func joined() -> String { lock.lock(); defer { lock.unlock() }; return chunks.joined() }
    }

    /// The trace lines `run` was given, in order.
    final class TraceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
        func note(_ line: String) { lock.lock(); _lines.append(line); lock.unlock() }
    }
}

/// Replays one canned HTTP response for every request. `.serialized` on the
/// suite is what keeps the single slot from being raced.
final class StubSSEProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var status = 200
    nonisolated(unsafe) private static var body = Data()
    nonisolated(unsafe) private static let counter = NSLock()
    nonisolated(unsafe) private static var served = 0
    nonisolated(unsafe) private static var last: URLRequest?

    /// The request this stub most recently answered. Needed because an
    /// `authorize` hook that runs but whose mutation never reaches the wire
    /// is exactly the bug worth catching (VOI-117).
    static var lastRequest: URLRequest? {
        counter.lock(); defer { counter.unlock() }
        return last
    }

    /// How many requests this stub has answered since `install`. The retry
    /// after an empty stream is a SECOND request, and a test that only read
    /// the returned failure could not tell one attempt from two.
    static var requests: Int {
        counter.lock(); defer { counter.unlock() }
        return served
    }

    static func install(status: Int, body: String) {
        Self.status = status
        Self.body = Data(body.utf8)
        counter.lock(); served = 0; last = nil; counter.unlock()
    }

    static func reset() {
        Self.status = 200
        Self.body = Data()
        counter.lock(); served = 0; last = nil; counter.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.counter.lock(); Self.served += 1; Self.last = request; Self.counter.unlock()
        let response = HTTPURLResponse(
            url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
