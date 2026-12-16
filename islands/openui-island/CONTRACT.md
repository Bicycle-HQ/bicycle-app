# OpenUI contract (VOI-28 spike)

Everything below is verified against the exact versions this package installed
(`package-lock.json`): `@openuidev/lang-core@0.2.17`, `@openuidev/react-lang@0.2.15`,
`@openuidev/react-ui@0.13.10`, `@openuidev/react-headless@0.9.13` (resolved by npm;
the brief's researched guess of `^0.8.2` was superseded), `react@19.2.8`,
`zustand@4.5.7`, `zod@3.25.76`. Every fenced ` ```openui-lang ` block in section 2 is
parsed by `src/contract.test.mjs` against `openuiChatLibrary` and asserted to produce
zero `meta.errors`.

## 1. Import paths that worked

| Symbol | Package | Path |
| --- | --- | --- |
| `Renderer` | `@openuidev/react-lang` | `import { Renderer } from "@openuidev/react-lang"` |
| `ThemeProvider` | `@openuidev/react-ui` | `import { ThemeProvider } from "@openuidev/react-ui"` |
| `openuiChatLibrary` | `@openuidev/react-ui/genui-lib` | `import { openuiChatLibrary } from "@openuidev/react-ui/genui-lib"` |
| `openuiChatPromptOptions` | `@openuidev/react-ui/genui-lib` | same subpath |
| `createStreamingParser` | `@openuidev/lang-core` | `import { createStreamingParser } from "@openuidev/lang-core"` |
| `generateSystemPrompt` | `@openuidev/lang-core` | `import { generateSystemPrompt } from "@openuidev/lang-core"` |
| `enrichErrors` | `@openuidev/lang-core` | `import { enrichErrors } from "@openuidev/lang-core"` (deprecated but still what `Renderer` itself calls internally — see section 5) |
| Component styles | `@openuidev/react-ui/styles/index.css` | `import "@openuidev/react-ui/styles/index.css"` |

`createStreamingParser` and `generateSystemPrompt` are also re-exported from
`@openuidev/react-lang` (it re-exports all of `@openuidev/lang-core` plus the
React bindings — `node_modules/@openuidev/react-lang/dist/index.d.mts:1`), so
either package works for those two; this island imports parsing/prompt
functions from `@openuidev/lang-core` (framework-agnostic, smaller surface)
and only the React bits (`Renderer`) from `@openuidev/react-lang`.

**Two corrections to the brief's `document.js` sketch**, found by reading
`node_modules/@openuidev/lang-core/dist/index.d.mts`:

1. `createStreamingParser(schema: LibraryJSONSchema, rootName?: string)` takes a
   **JSON Schema**, produced by `library.toJSONSchema()` — not `library.toSpec()`
   (that returns a `PromptSpec`, for prompt generation, and not the bare
   `Library` object either). The lang-core README's own Quick Start confirms
   this: "Pass `library.toJSONSchema()` to get the schema." The brief's
   `openuiChatLibrary.toSpec?.() ?? openuiChatLibrary` guess parses nothing
   useful against `createStreamingParser`'s actual signature.
2. `ParseResult.meta.errors` is `ValidationError[]`
   (`{ code, component, path, message, statementId? }`), not strings — the
   readable text is `.message`, so `document.js` maps
   `(result.meta?.errors ?? []).map((e) => String(e?.message ?? e))`.

`Renderer`'s `library` prop, by contrast, **does** take the bare `Library`
object directly (`<Renderer library={openuiChatLibrary} .../>` — confirmed
against `@openuidev/react-ui/README.md`'s own usage example and
`RendererProps.library: Library$1` in
`node_modules/@openuidev/react-lang/dist/exports-CqIWw0ev.d.mts:26`). Two
different representations of the same library for two different consumers —
easy to conflate, so noted here explicitly.

## 2. Prop order (positional args)

Source of truth: each component's `props: z.object({...})` in
`node_modules/@openuidev/react-ui/dist/genui-lib/<Component>/schema.js` (or
inline in `<Component>/index.js` where there's no separate schema file) —
the key order in that `z.object` is the positional-argument order the parser
expects. `Card` here is the **chat-locked** `Card` defined inline in
`node_modules/@openuidev/react-ui/dist/genui-lib/openuiChatLibrary.js`
(`children` only — no `variant`/flex props; that richer `Card` exists only in
the non-chat `openuiLibrary`).

```openui-lang
root = Card([h])
```

```openui-lang
h = CardHeader("Hello", "from OpenUI")
```

```openui-lang
t = TextContent("Hello", "large-heavy")
```

```openui-lang
m = MarkDownRenderer("**bold** text")
```

```openui-lang
c = Callout("info", "Note", "Heads up.")
```

```openui-lang
cb = CodeBlock("javascript", "console.log(1)")
```

```openui-lang
lb = ListBlock([li])
```

```openui-lang
li = ListItem("One step", "detail")
```

```openui-lang
s = Steps([si])
```

```openui-lang
si = StepsItem("Step one", "Do the thing")
```

```openui-lang
a = Accordion([ai])
```

```openui-lang
ai = AccordionItem("a1", "Section", [tc])
```

```openui-lang
sb = SectionBlock([si2])
```

```openui-lang
si2 = SectionItem("s1", "Intro", [tc2])
```

```openui-lang
bs = Buttons([b1])
```

```openui-lang
b1 = Button("Why?", Action([@ToAssistant("why:s1")]), "primary")
```

`Action` is not a `defineComponent` — its schema
(`node_modules/@openuidev/react-ui/dist/genui-lib/Action/schema.js`) is a
bare `z.any()` tagged `"ActionExpression"`; it and `@ToAssistant`/`@Run`/`@Set`/
`@Reset` are parser/runtime builtins (`ACTION_STEPS`, `ACTION_NAMES` in
lang-core), not library components, so they have no "prop order" — they take
one positional argument, an array of `@`-prefixed action-step calls.

```openui-lang
fb = FollowUpBlock([fi])
```

```openui-lang
fi = FollowUpItem("Tell me more")
```

```openui-lang
tb = Tabs([ti])
```

```openui-lang
ti = TabItem("t1", "Tab One", [tc3])
```

```openui-lang
bc = BarChart(labels, [s1])
labels = ["Oct", "Nov"]
s1 = Series("Product A", [120, 150])
```

`BarChart` (and `HorizontalBarChart`) is Canvas's own since 2026-11-30
(`src/components/BarChart.js`, put in the stock one's place by
`REPLACED_STOCK_COMPONENTS` in `src/chat-library.js`), with the stock
signature plus `counts`:
`BarChart(labels: string[], series: Series[], variant?, xLabel?, yLabel?, counts?)`.
`counts` is the number of samples behind each label. Labels with an order to
keep (times, dates, numbered steps, numbers) are drawn as columns when they
fit; all other labels are horizontal bars sorted largest first. Every bar
carries its value, in a unit chosen from the magnitude when the measure's
title names a time or a size unit in brackets.
Passing a bare identifier for `labels` that is never defined is a **hard
error** (`null-required` — see section 6), unlike an unresolved
sub-component reference, which is only reported in `meta.unresolved`; that's
why this example defines `labels` rather than leaving it dangling like the
sub-component refs above.

```openui-lang
s1 = Series("Product A", [120, 150])
```

`Series`'s own schema field names are `category`/`values`
(`Charts/Series.js`), positionally `Series(category, values)`.

### 2a. Our three components (VOI-28)

`Term`, `Prose` and `Diff` are defined in `src/components/` and registered by
`src/library.js`; they are ours, not `@openuidev/react-ui`'s. Their prop order
comes from the same place as every component above — the key order of the
`z.object({...})` passed to `defineComponent`.

```openui-lang
t = Term("rerank", "A second pass that re-scores an already-retrieved shortlist.")
```

`Term` is data, not UI: it renders nothing on its own and is never a valid
child of `Card`/`SectionItem`/`AccordionItem`/`TabItem`. It exists only to be
passed in `Prose`'s second argument.

```openui-lang
p = Prose("Rerank on the final.", [t])
```

```openui-lang
d = Diff("Foo.swift", "why", "@@ -1,2 +1,2 @@\n-a\n+b", true)
```

Composed — the case that would have failed against the stock chat library:

```openui-lang
root = Card([p, d])
p = Prose("Rerank on the final shortlist.", [t])
t = Term("rerank", "A second pass that re-scores an already-retrieved shortlist.")
d = Diff("Ranker.swift", "the rerank now runs after the fetch", "@@ -1,2 +1,2 @@\n-let hits = fetch()\n+let hits = rerank(fetch())", true)
```

`Prose` and `Diff` are also valid inside a `SectionItem`, an `AccordionItem`
and a `TabItem` (see section 8 for what "valid" means here):

```openui-lang
sec = SectionBlock([s1x])
s1x = SectionItem("how", "How it works", [px, dx])
px = Prose("The **reranker** runs last.", [tx])
tx = Term("reranker", "The model that re-scores the shortlist.")
dx = Diff("Ranker.swift", "one line moved", "@@ -3,1 +3,1 @@\n-old\n+new")
```

### 2b. Stat, Stats, TaggedItem, ToolCall, ToolResult (VOI-100)

Five more of ours, defined in `src/components/` and registered by
`src/library.js`. Same rule as everything above: **the positional order is the
key order of the `z.object({...})` passed to `defineComponent`**, and every one
of the five is pinned in `src/contract.test.mjs` so a reorder fails the suite
rather than the board.

`ToolCall` and `ToolResult` are worth a sentence on provenance, because they
look like they came from the package and did not. `@openuidev/react-ui@0.13.10`
exports React components called `ToolCall`, `ToolCallComponent`,
`TimelineToolCard` and `ToolResult`, but ships **no genui-lang definitions for
them**: `dist/genui-lib/` has no `ToolCall` or `ToolResult` directory, and
`Object.keys(openuiChatLibrary.components)` does not contain either name. There
is no shipped zod schema, so there is no shipped positional order to inherit —
these two are ours, and the order below is the ruling of 2026-09-08, matched by
the Swift side (VOI-101) which emits it.

The prop **names** are lifted from the shipped React props so both halves name
the same things:

| ours | shipped source it feeds |
|---|---|
| `ToolCall.tool` | `toolCall.function.name` — `ToolCall.d.ts:2-8` props `{ toolCall, … }`, `toolCall` = @ag-ui/core `ToolCallSchema` (`@ag-ui/core/dist/index.d.ts:14-42`) `{ id, type: "function", function: { name, arguments } }`; read at `ToolCall.js:8-9` |
| `ToolCall.request` | `toolCall.function.arguments` — read at `ToolCall.js:12,21` |
| `ToolCall.title` | the label `ToolCall.js:7-9` computes for itself (`Calling the X tool` / `Called the X tool`), lifted to a prop so the agent's own phrase wins |
| `ToolCall.id` | the statement's own handle, placed first exactly as `AccordionItem(id, title, [content])` places it |
| `ToolResult.content` | `message.content` — `ToolResult.d.ts:2-8` props `{ message, toolName?, className? }`, `message` = @ag-ui/core `ToolMessageSchema` (`@ag-ui/core/dist/index.d.ts:1539-1545`) `{ id, content, role, toolCallId, error? }`; rendered at `ToolResult.js:12` |
| `ToolResult.error` | `message.error` — the failed state at `ToolResult.js:7` |
| `ToolResult.toolName` | `toolName` — the label at `ToolResult.js:10` |

The renderers are ours too, not wrappers. `ToolCallTimeline` calls `useThread`
(`ToolCallTimeline.js:2,56`) and its rows call `useArtifactRenderer` and
`useThread` again (`_shared/tool-renderer/TimelineEntry.js:2,24,27`), all of
which need a `ChatProvider` the island does not have and will not get — the
conversation lives in Swift. `TimelineToolCard` needs no thread but has no slot
for a title, a `· tool` suffix or children: its label is
`activity.statusMessage ?? defaultLabel(status, toolName)`
(`ToolCallPrimitives.js:129`) and its panel is fixed
(`TimelineToolCard.js:35-38`). `ToolCallComponent` has no failed state at all
(`ToolCall.js:6-9`). Per the owner's ruling the visual shape wins, so
`src/components/Tool.js` draws the row and `.cm-tool*` in `src/index.css`
draws the rail, the dot and the check — none of which the package has:
its only rail, `.openui-tool-call__connector`, belongs to the rejected card
variant, and its dot slot holds a `SquareCode` glyph for every status but
`error` (`ToolCallPrimitives.js:94-103`).

```openui-lang
s1 = Stat("Suites run", "14", "2 skipped")
```

```openui-lang
row = Stats([s1b, s2b])
s1b = Stat("Suites run", "14", "2 skipped")
s2b = Stat("Wall clock", "3 min 40 s")
```

`Stat` is never a child of `Card`/`SectionItem`/`AccordionItem`/`TabItem` — a
tile on its own is a row of one. It is offered only inside `Stats`, the way
`Term` is offered only inside `Prose`.

```openui-lang
ti1 = TaggedItem("PASS", "every assertion held", "good")
```

`tone` is `neutral | accent | warning | good`, default `neutral`, and colours
the tag only. `TaggedItem` is a child of `ListBlock`, beside `ListItem` — and
that took more than widening a type: the shipped `ListBlock` is a
parent-draws-children component whose `items` is `z.array(ListItem.ref)`, not a
union, and which reads `item.props.title` off each child rather than rendering
it (`genui-lib/ListBlock/index.js:12,21-32`). `src/components/ListBlock.js`
re-defines both the schema and the renderer; the renderer mirrors the shipped
one exactly for `ListItem` and calls `renderNode` for anything else.

```openui-lang
lb1 = ListBlock([ti2, li1])
ti2 = TaggedItem("SKIP", "needs a network fixture", "warning")
li1 = ListItem("A plain row", "still works")
```

```openui-lang
c1 = ToolCall("c1", "Ran the parser suite", "run_suite", "swift test --filter Parser", [th1, r1])
th1 = TextContent("Narrowed to the one suite the change touches.")
r1 = ToolResult("14 passed, 0 failed", "", "run_suite")
```

`ToolResult`'s `error` is a **required** string, `""` when the call succeeded:
a result that forgot to say whether it failed is the one ambiguity this pair
cannot afford. `ToolResult` is only ever a `ToolCall` child, and a `ToolCall`
with no `ToolResult` among its children is a step that has not landed — that,
not a `status` prop, is what draws the pulsing dot, so a document cannot claim
a step finished while showing nothing that came back.

```openui-lang
c2 = ToolCall("c2", "Checked the oven log", "read_file", "logs/bake-2026-09-08.txt", [r2])
r2 = ToolResult("", "no such file", "read_file")
```

Composed, with everything above in one card:

```openui-lang
root = Card([hdr, row2, lb2, c3])
hdr = CardHeader("Two runs", "one green, one not")
row2 = Stats([sa, sb])
sa = Stat("Suites run", "14", "2 skipped")
sb = Stat("Wall clock", "3 min 40 s")
lb2 = ListBlock([tia, tib])
tia = TaggedItem("PASS", "every assertion held", "good")
tib = TaggedItem("SKIP", "needs a network fixture", "warning")
c3 = ToolCall("c3", "Ran the parser suite", "run_suite", "swift test --filter Parser", [rc])
rc = ToolResult("14 passed, 0 failed", "", "run_suite")
```

### 2c. Sequence, SequenceMessage, Flow, FlowNode, FlowEdge (VOI-77)

Five more of ours, and the reason they exist is a ruling about SURFACES rather
than about components. On 2026-09-09 the owner split diagrams in two:
**structure** — the system at 10,000 feet, which boxes exist and what connects
to what — stays on the Excalidraw sketch beside the island, which the model
already draws with the `draw` tool's five verbs. **Sequence** and **data flow**
come here, beside the prose they explain, because the whiteboard has no time
primitive: it can put three boxes in a row and arrow them, but it cannot say
that the third waited four minutes for the second, and the waiting is usually
the answer.

Same rule as everything above: the positional order is the key order of the
`z.object({...})` passed to `defineComponent`, and all five are pinned in
`src/contract.test.mjs`.

```openui-lang
sq = Sequence(lanes, [m1, m2])
lanes = ["Kitchen", "Pass", "Table"]
m1 = SequenceMessage("Kitchen", "Pass", "plates up", "")
m2 = SequenceMessage("Pass", "Table", "service", "4 min")
```

`SequenceMessage`'s `duration` is a **required** string, `""` when the material
states no wait — the same ruling as `ToolResult.error` in 2b, for the same
reason: a missing duration and a stated-zero duration look identical to a
reader and only one of them is a claim. When present it is drawn as a
bracketed band on the RECEIVING lane, and the band takes real vertical room,
so what follows a long wait sits further down the figure than what follows a
short one. A duration printed beside an arrow would be a caption; a duration
that pushes the rest of the diagram down is time.

A `from` or `to` naming no participant is drawn as a **warning row in its own
position**, not dropped. The parser already drops unresolved children silently
(section 6); a diagram that quietly lost a step would read exactly like a
diagram that is complete, and that is a second silent path.

```openui-lang
fl = Flow([n1, n2], [e1])
n1 = FlowNode("mill", "Mill")
n2 = FlowNode("silo", "Silo")
e1 = FlowEdge("mill", "silo", "flour, by the sack")
```

`FlowEdge.carries` is required, and it is the whole difference between this and
a structure sketch: an arrow that only says two things are connected is a
connection, and connections belong on the whiteboard. `from`/`to` name
`FlowNode` **ids**, not labels; an edge naming no node is reported under the
figure rather than dropped.

**VOI-77b (2026-09-09) added three arguments, all trailing and all optional.**
The full signatures are now
`FlowNode(id, label, detail?, tone?)` and `Flow(nodes, edges, title?)`;
`FlowEdge`, `Sequence` and `SequenceMessage` are unchanged. Every call written
against the earlier signatures still parses, because a call may stop short of a
trailing optional — the same rule `TaggedItem(tag, text, tone?)` runs on, and
the fixture calls both `FlowNode("gate", "Gate")` and the four-argument form in
one document.

- `detail` is a muted second line under the title: what the box IS, in three or
  four words.
- `tone` is `neutral | accent | warning | good`, default `neutral` — the same
  four as `TaggedItem`. It colours the node's border and gives it a soft fill;
  the title keeps the primary text colour so a toned node is no harder to read.
  The node the change TOUCHED takes `accent`, and only that one.
- `title` draws a dashed frame around the whole figure with a small-caps
  eyebrow. `""` or an absent argument draws no frame at all — an empty frame
  would be a claim that the boxes are a named group.

Why optional rather than required-with-`""`, which is what
`SequenceMessage.duration` and `ToolResult.error` had to be: those two are
claims, and "nothing waited" is a different fact from "nobody timed it". A
missing subtitle is a missing subtitle, and a missing tone means neutral. There
is nothing a reader can be misled about by the absence, so there is no reason to
make the model type `""`.

```openui-lang
fl3 = Flow([n3, n4], [e3], "The mill, end to end")
n3 = FlowNode("mill", "Mill", "runs two shifts", "accent")
n4 = FlowNode("silo", "Silo")
e3 = FlowEdge("mill", "silo", "flour, by the sack")
```

### The figures are sized by their own text, not by the island (VOI-77b)

The owner hand-ran both at a real 560 px island and found the first pass had
the sizing backwards. `viewBox` plus `width: 100%` sizes a figure from whatever
box it lands in; the box was wider than the design, so the SVG scaled UP and
10.5 px text rendered at roughly 30 px. The same rule would have scaled the
text below legibility on a narrower board. And because the type size then had
nothing to do with the pixels, the boxes were fixed and the text was clipped to
fit them.

Both components now measure and then size:

- The SVG carries real `width`/`height` attributes with a viewBox of the same
  box, so the scale factor is exactly 1 in both directions. The wrapping div
  (`.cm-diagram-scroll`) scrolls horizontally when the figure is wider than the
  island. Text never shrinks below its design size.
- Nothing is clipped. Titles, lane names and message labels wrap to AT MOST TWO
  LINES, split to balance the pair rather than greedily, and a single word too
  long for the target width comes back as one over-wide line rather than broken
  mid-word.
- Spacing is computed from the widest text that has to fit there: node titles
  size a Flow column, edge labels size the GAP between two columns, lane names
  and message labels size the gap between two Sequence lanes. An edge label sits
  on a chip inside a gap, and gaps and columns share no x, so a label rect
  cannot intersect a node rect — asserted in `src/contract.test.mjs` on the
  fixture's own flow and on a generated eight-node case.
- Character widths are estimates (`src/components/diagram-text.js`), because
  SVG has no line box and `node --test` has no DOM. They were measured on
  2026-09-09 in Playwright's Chrome for Testing with `getComputedTextLength`
  over the fixture's own strings: 10.5 px/400 averages 5.10 per char and runs
  to 5.92 worst-realistic; 11 px/500 averages 5.34 and runs to 6.20. VOI-77's
  `CHAR_W = 5.6` was the AVERAGE, which is why titles truncated — a short
  capitalised word runs about 12% over it. The constants are now the worst
  realistic advance rounded up: `CHAR_W = 6.2`, `TITLE_CHAR_W = 6.5`.

`Sequence` also grew a right-hand TIME COLUMN, which appears only when at least
one message states a duration. It prints the clock reading at each step, the
durations parsed and summed in order: `"90 s"`, `"6 min"`, `"240 ms"` and
compound forms like `"4 h 20 m"` parse; anything else — `"two days"`,
`"a while"` — is printed as written and does not move the clock. Lane headers
are boxes rather than bare words, which is both the reference's shape and the
hover target.

### Hover

Both figures respond to the pointer, in about 120 ms, on theme tokens only, as
React state plus CSS classes — no library. It is a reading aid: nothing is
clickable, nothing changes, and leaving restores the figure exactly. The
`<title>` tooltips VOI-77 shipped are still there.

- **Flow.** Hovering a node outlines it in the accent, raises its incident edges
  and their labels to full ink, and drops every other node and edge to about
  40%. Hovering an edge does the same for that edge and its two endpoints.
- **Sequence.** Hovering a message raises the arrow and label to the accent and
  highlights both lane headers it connects. Hovering a lane header raises every
  message touching that lane. Everything else dims the same way.

A 1.25 px stroke is not a pointer target, so every arrow is drawn twice: once
visibly with `pointer-events: none`, once as a 14 px transparent twin
(`.cm-flow-hit` / `.cm-seq-hit`) with `pointer-events: stroke`, which is the
thing actually hovered.

**Neither schema contains a coordinate**, and that is the ticket's acceptance
test rather than a style note (`src/contract.test.mjs`, "the diagram components
put no coordinates in the JSON schema"): no `x`, `y`, `left`, `top`, `width` or
`height` anywhere under those five `$defs`, and the only such keys in the whole
library's JSON schema belong to the shipped `Point{x,y,z}` — `ScatterSeries`'s
DATA point, a value a reader reads off an axis, not a layout instruction. The
model emits structure; `layOutSequence` and `layOutFlow` (exported from the two
component files, and tested directly because `node --test` has no DOM) invent
every pixel. `Flow`'s layering is longest-path — a node sits one column right
of the longest chain reaching it — bounded by the node count so a cycle in the
material terminates instead of hanging the island.

Composed, with both in one card:

```openui-lang
root = Card([sq2, fl2])
sq2 = Sequence(lanes2, [m3, m4])
lanes2 = ["Ship", "Crane", "Yard"]
m3 = SequenceMessage("Ship", "Crane", "hatch open", "")
m4 = SequenceMessage("Crane", "Yard", "box on the stack", "90 s")
fl2 = Flow([q1, q2], [q3])
q1 = FlowNode("quay", "Quay")
q2 = FlowNode("gate", "Gate")
q3 = FlowEdge("quay", "gate", "road-bound boxes")
```

## 3. String escaping rules

Verified by parsing each line below through `createStreamingParser` and
reading the evaluated prop value back off `result.root.props.text`:

| Input (as written in openui-lang source) | Parsed value |
| --- | --- |
| `TextContent("She said \"hi\" to me")` | `She said "hi" to me` |
| `TextContent("Line one\nLine two")` | `Line one`\\n`Line two` (real newline) |
| `TextContent("C:\\\\path\\\\to\\\\file")` | `C:\path\to\file` |
| `TextContent("Café — naïve, 日本語, emoji 🎉")` | passes through unchanged — UTF-8/emoji need no escaping |

Escaping is JS-string-literal-like: `\"` for a literal quote, `\n` for a
newline, `\\` for a literal backslash. Parsed example (zero errors):

```openui-lang
t = TextContent("She said \"hi\" — line two\nvia \\backslash\\")
```

**Multi-line statements are not supported by this page's line heuristic.**
`src/document.js`'s `skippedLines` metadata is computed per *physical*
line (`statementLike.test(line)` against each `\n`-split line, independent
of the real parser), so a statement whose argument list wraps onto a
second physical line — e.g.
`h = CardHeader("Hello",\n  "from OpenUI")` — has that continuation line
(`  "from OpenUI")`) reported as skipped even though
`createStreamingParser` accepts the whole document with zero errors (see
`src/document.test.mjs`, "a statement whose argument list spans two lines
..."). `skippedLines` is host-facing debug signal, not a parser error, so
this doesn't break rendering — but it does mean a host watching
`skippedLines` for "the model said something outside the document" would
get a false positive on any wrapped statement. The authoring adapter (the
model or whatever assembles its output into openui-lang) must therefore
emit **one statement per physical line** — never wrap a call's arguments
across a line break.

## 4. The action event for a `@ToAssistant` button

No browser was available in this environment (see the note at the end of
this file) — WKWebView's actual message-handler bridge was never exercised.
This section is instead **executed, not guessed**: the parser's real
`evaluate()` was run in Node against the button's `Action([@ToAssistant(...)])`
AST, and the event-construction `switch` was read verbatim from the shipped
bundle at `node_modules/@openuidev/react-lang/dist/exports-Cab8UG5o.mjs:504-509`
(the `ACTION_STEPS.ToAssistant` case inside `triggerAction`, which is what
`useTriggerAction()` returns and what `Button`'s `onClick` calls):

```js
case ACTION_STEPS.ToAssistant:
  handler?.({
    type: BuiltinActionType.ContinueConversation,
    params: step.context ? { context: step.context } : {},
    humanFriendlyMessage: step.message,
    formState: formPayload,
    formName
  });
  break;
```

For the document `Buttons([Button("Why?", Action([@ToAssistant("why:s1")]), "primary")])`
clicked in a Card with no active form, `formPayload` is `{}` and `formName` is
`undefined`, so `handler` (our `Renderer`'s `onAction` prop, in
`src/main.jsx`) receives:

```json
{ "type": "continue_conversation", "params": {}, "humanFriendlyMessage": "why:s1", "formState": {}, "formName": undefined }
```

`src/main.jsx`'s `onAction` handler keeps only `type`, `params`, and
`humanFriendlyMessage` (per this task's message shape) and posts:

```
[openui-island] {type: "action", actionType: "continue_conversation", params: "{}", message: "why:s1"}
```

This is the line T6/T7/T9 should expect on `console.log`
(non-WKWebView fallback) or `window.webkit.messageHandlers.island.postMessage`
in a real host.

Note the field types in that message: `actionType` and `message` are plain
strings (`e.type`, `e.humanFriendlyMessage ?? ""`), but `params` is a
**JSON-encoded string**, by design — `src/main.jsx` calls
`JSON.stringify(e.params ?? {})` rather than passing the object through.
`window.webkit.messageHandlers.<name>.postMessage` only carries JSON-safe
values across the WKWebView bridge, and `e.params` shapes vary per action
type (`{}`, `{ context }`, `{ url }`, or a custom action's own params), so a
single flat string keeps the message's own JSON schema fixed regardless of
what's inside. The Swift side should decode this message into a struct with
a `paramsJSON: String` field (not `params: [String: Any]`) and parse that
string lazily, only when a given `actionType` needs to inspect a specific
key.

## 5. The `OpenUIError` shape from `onError`

`Renderer` does not hand-roll `OpenUIError`s from parse failures — internally
it calls the same (deprecated but still load-bearing) `enrichErrors` this
island imports, verbatim:
`errors.push(...enrichErrors(result.meta.errors, library.toJSONSchema(), Object.keys(library.components)))`
(`node_modules/@openuidev/react-lang/dist/exports-Cab8UG5o.mjs:171`). Running
that exact call in Node against `root = Card([x])\nx = NotAComponent("hi")`
produces:

```json
[
  {
    "source": "parser",
    "code": "unknown-component",
    "message": "Unknown component \"NotAComponent\" — not found in catalog or builtins. Available components: Card, TextContent, MarkDownRenderer, CardHeader, Callout, TextCallout, CodeBlock, Image, ImageBlock, ImageGallery, Separator, HorizontalBarChart, Series, RadarChart, PieChart, RadialChart, SingleStackedBarChart, ScatterChart, ScatterSeries, Point, AreaChart, BarChart, LineChart, Table, Col, TagBlock, Form, Buttons, Button, FormControl, Input, TextArea, Select, SelectItem, DatePicker, Slider, CheckBoxGroup, CheckBoxItem, RadioGroup, RadioItem, Steps, StepsItem, ListBlock, ListItem, FollowUpBlock, FollowUpItem, SectionBlock, SectionItem, Tabs, TabItem, Carousel, Slice, Label, SwitchGroup, SwitchItem, Accordion, AccordionItem, Tag",
    "component": "NotAComponent",
    "statementId": "x",
    "hint": "Available components: Card, CardHeader, TextContent, MarkDownRenderer, Callout, TextCallout, Image, ImageBlock, ImageGallery, CodeBlock, Separator, Table, Col, BarChart, LineChart, AreaChart, RadarChart, HorizontalBarChart, Series, PieChart, RadialChart, SingleStackedBarChart, Slice, ScatterChart, ScatterSeries, Point, Form, FormControl, Label, Input, TextArea, Select, SelectItem, DatePicker, Slider, CheckBoxGroup, CheckBoxItem, RadioGroup, RadioItem, SwitchGroup, SwitchItem, Button, Buttons, ListBlock, ListItem, FollowUpBlock, FollowUpItem, SectionBlock, SectionItem, Tabs, TabItem, Accordion, AccordionItem, Steps, StepsItem, Carousel, TagBlock, Tag"
  }
]
```

Full `OpenUIError` shape (`node_modules/@openuidev/lang-core/dist/index.d.mts:239-256`):

```ts
interface OpenUIError {
  source: "parser" | "runtime" | "query" | "mutation";
  code: string;             // e.g. "unknown-component", "null-required", "parse-failed"
  message: string;          // human/LLM-readable
  statementId?: string;
  component?: string;
  path?: string;
  toolName?: string;
  hint?: string;
}
```

`src/main.jsx`'s `onError` maps this to `{ type: "documentError", errors: [...message] }`,
same shape `document.js`'s own `meta.errors` produces from raw
`ValidationError[]` — both end up as an array of strings on the wire.

## 6. Missing root and unresolved references

All three observed by calling `createStreamingParser(...).set(text)` directly:

- **No statements at all** (`text === ""`): `result.root === null`,
  `meta.incomplete === true`, `meta.errors === []`. `main.jsx` never even
  calls `Renderer` with an empty string — `response={text || null}` passes
  `null`, and `Renderer` renders nothing (no skeleton, no blank box — a bare
  `null`).
- **Statements exist, but none is named `root`** (OpenUI Lang 1.0,
  lang-core 1.0.1): the entry is the first statement that calls the root
  component `Card`, wherever it is. That is reported as a `no-root` error with
  `severity: "warning"`, which the island does not pass on, so
  `a = Card([t])` / `t = TextContent("hi")` renders `a` with `errors=0`. With
  no `Card` statement either (`h = CardHeader("Hello")` alone) nothing
  renders and the island reports `No root statement, and no statement calls
  the root component Card`. lang-core 0.2 rendered the first statement in
  both cases, silently. The parser needs `rootName` (`createStreamingParser(schema,
  "Card")`) for the `Card` rule; `src/document.js` passes it, as the Renderer
  does.
- **`root` written last**: nothing renders while the document streams, until
  the `root` line arrives. Write `root` first.
- **A child reference that never resolves** (`root = Card([missing])` with no
  `missing = ...` statement): parses to zero errors, `root` renders as
  `Card` with `children: []` — the unresolved name is silently dropped from
  the array and reported only in `meta.unresolved: ["missing"]`. No
  skeleton or placeholder is rendered for it; it's simply absent. Contrast
  this with a **required data reference** used as a positional data arg
  (not a child), e.g. `BarChart(labels, ...)` with `labels` undefined: this
  *is* a hard `meta.errors` entry (`code: "null-required"`), because
  `labels` is evaluated as a value (via `evaluate()`), not resolved as a
  sub-component.

## 7. System prompt size

Produced by `node scripts/generate-prompt.mjs` (run automatically as part of
`npm run build`), which calls:

```js
generateSystemPrompt({ library: openuiChatLibrary.toSpec(), promptOptions: { inlineMode: false } })
```

`Library.toSpec()` (verified via `Object.keys(openuiChatLibrary.toSpec())`)
returns `["root", "components", "componentGroups", "schema"]` — exactly the
shape `generateSystemPrompt`'s `library: LibrarySpec` parameter wants
(`node_modules/@openuidev/lang-core/dist/index.d.mts:413-415`), so the
brief's anticipated `npx @openuidev/cli generate --spec` fallback was not
needed.

Output: **15,052 characters**, written to `dist/system-prompt.txt`.

(For comparison, `openuiChatLibrary.prompt(openuiChatPromptOptions)` — the
simpler one-call form documented in `@openuidev/react-ui`'s README, which
also bakes in the chat library's own examples/rules from
`openuiChatPromptOptions` — produces 19,096 characters. `generate-prompt.mjs`
follows the brief's literal `generateSystemPrompt({ library, promptOptions:
{ inlineMode: false } })` call, which does not include those chat-specific
examples/rules; a later task choosing the authoring prompt should decide
which of the two is the actual shipped prompt.)

**Updated 2026-09-08 (VOI-100).** The `generateSystemPrompt({ library:
…toSpec(), … })` call quoted above is not what ships and has not been since
VOI-28's T6 ruling: `scripts/generate-prompt.mjs` calls
`canvasIslandLibrary.prompt(openuiChatPromptOptions)`, as its own header
records. The 15,052 figure is the abandoned path's. Sizes on the real one:

| library | chars |
|---|---|
| `openuiChatLibrary.prompt(openuiChatPromptOptions)`, stock | 19,096 |
| + Term/Prose/Diff (VOI-28) | 20,281 |
| + Stat/Stats/TaggedItem/ToolCall/ToolResult (VOI-100) | 23,628 |
| + Timeline/TimelineStep/RunStatus/Synthesis (VOI-96) | 24,471 |
| + Sequence/SequenceMessage/Flow/FlowNode/FlowEdge (VOI-77) | 27,491 |
| + FlowNode.detail/tone and Flow.title (VOI-77b) | **28,321** |

VOI-100 adds **3,347 characters** (+16.5%; roughly 840 tokens at ~4 chars a
token): five new component lines, a rebuilt `ListBlock` signature, five
widened container signatures, and two new groups — `Figures & Tagged rows` and
`Tool activity` — with their notes.

VOI-77 adds **3,020 characters** (+12.3%; roughly 755 tokens): five new
component lines, `Sequence` and `Flow` appended to four widened container
signatures, and one new group — `Diagrams the sketch cannot draw` — whose notes
carry the surface split. The notes are the expensive half and they are the half
that earns it: a model told only that `Sequence` exists draws the system's
structure with it, which is the one thing this ticket exists to stop.

VOI-77b adds **830 characters** (+3.0%; roughly 210 tokens): the longer
`FlowNode` and `Flow` signatures, their two rewritten descriptions, and one
extra note plus a rewritten example in the same group. The example is where
most of it goes, and that is deliberate — the group's own note says a model
copies an example more reliably than it follows an instruction, so the example
is the one that shows `detail`, `tone` and `title` in use.

## 8. Adding components of our own, and the children unions

The island no longer renders `openuiChatLibrary`. `src/library.js` builds
`canvasIslandLibrary` — the chat catalogue plus `Term`, `Prose` and `Diff` —
and `src/main.jsx`, `src/document.js` and `scripts/generate-prompt.mjs` all
take it from there, so the renderer, the parser and the prompt cannot drift.

### The union is a prompt concern, not a validation one

The chat `Card` is locked to a union of child types
(`ChatCardChildUnion` in
`node_modules/@openuidev/react-ui/dist/genui-lib/openuiChatLibrary.js`), and
`SectionItem` / `AccordionItem` / `TabItem` are locked the same way. The
natural reading — that a component outside the union is *rejected* as a child
— is wrong. Both halves are asserted in `src/contract.test.mjs`:

- Against the stock library, `root = Card([p])` / `p = Prose("hello")` fails
  with one error, `code: "unknown-component"` — because `Prose` is not
  registered **anywhere**, not because of the union. The child is dropped and
  `root.props.children` is empty.
- Register `Prose` and change nothing else — same shipped `Card`, same union
  without `Prose` in it — and the identical document parses with
  `meta.errors === []` and one child in the tree. **The parser never checks
  the children union.**

What the union actually feeds is `Library.prompt()`. Every container's
signature in the generated prompt spells its union out member by member:

```
Card(children: (TextContent | MarkDownRenderer | ... | Tabs | Carousel)[]) — ...
```

so a component missing from the union is a component the model is never told
it may put in a `Card`. Widening the union is how `Prose` and `Diff` get
*offered*; registering them is how they get *accepted*. Both are needed, for
different reasons.

### What `src/library.js` rebuilds, and the trap in it

`Card.children`, `SectionItem.content`, `AccordionItem.content` and
`TabItem.content` are re-defined with `z.union([...existing.options,
Prose.ref, Diff.ref])`. `Term` is deliberately in none of them: it renders
nothing, so offering it as a child would only invite the model to put a bare
definition on the board.

Re-defining an item component is not enough on its own. `Library.toJSONSchema()`
emits `{"$ref": "#/$defs/SectionItem"}` only for a schema object that is
*identically* the `.ref` of a component in the library's own list
(`defineComponent` returns `ref: config.props`, and `createLibrary` matches by
identity, not by name). A parent left holding the **old** ref has that ref
inlined as a bare object instead, and the parser then rejects every document
using it:

```
field "/sections/0" expects object but got component "SectionItem"
```

So `SectionBlock.sections`, `Accordion.items` and `Tabs.items` are re-pointed
at the rebuilt items too. Verified: with that done, our library's JSON schema
differs from the stock one in exactly seven `$defs` — `Card`, `SectionItem`,
`AccordionItem` and `TabItem` changed; `Term`, `Prose` and `Diff` new — and
`SectionBlock`, `Accordion` and `Tabs` are byte-identical again.

The generated prompt grows by 1,185 characters (19,096 → 20,281): four
widened signatures, three new component lines and one new
`### Explanation & Review` group with its notes.

### What VOI-100 added, and the one place the rule bent

`Stats`, `ToolCall`, `Prose` and `Diff` are the four of ours offered as
children of `Card`/`SectionItem`/`AccordionItem`/`TabItem` — six once VOI-77's
`Sequence` and `Flow` join them, with `SequenceMessage`, `FlowNode` and
`FlowEdge` offered nowhere for the same reason `Stat` is: each is a leaf its
own figure reads, and a lone message or a lone edge is not a diagram. Three of
ours are deliberately offered nowhere:

- `Term` renders nothing — a bare definition on the board is not a thing.
- `Stat` renders, but only inside a `Stats`; a lone tile is a row of one.
- `ToolResult` renders, but only inside a `ToolCall`; a result with no call is
  a number with no provenance.

`TaggedItem` is offered in exactly one place, `ListBlock`, and that is where
the rule bent. Every other container here was widened by
`offerExtraChildren`, which appends to an existing `z.union`. `ListBlock.items`
is `z.array(ListItem.ref)` — no union to widen — and its renderer draws its
children itself rather than rendering them
(`genui-lib/ListBlock/index.js:12,21-32`), so widening the type alone would
have produced an empty numbered row per tag. `src/components/ListBlock.js`
re-defines both halves: `items` becomes
`z.array(z.union([ListItem.ref, TaggedItem.ref]))`, and the renderer mirrors
the shipped one for `ListItem` (same `OpenUIListItem` props, same
`useTriggerAction` wiring, same `listHasSubtitle`) while calling `renderNode`
for anything else. It does not reuse the `OpenUIListBlock` wrapper, because
that wrapper `cloneElement`s every child with
`variant`/`listHasSubtitle`/`index` (`components/ListBlock/ListBlock.js:8-17`)
and injecting those into a foreign child is how you get React warning about
unknown DOM props on a plain `<div>`.

Rebuilding `ListBlock` has the same stale-ref consequence as rebuilding
`SectionItem` did, one step milder. Every widened union held the OLD
`ListBlock.ref`; a stale ref is inlined as a bare object rather than emitted
as `{"$ref": "#/$defs/ListBlock"}`. Measured: the parser does not care (it
ignores unions, section 8 above) and `library.prompt()` still names
`ListBlock` in every signature, because the prompt prints component names and
not refs. So nothing breaks — but the schema quietly stops matching the
shipped one, which is a diff the next person would have to re-derive. Hence
the `swap` argument on `offerExtraChildren`: as each union is widened, the old
`ListBlock` ref in it is replaced by the new one.

`Carousel.children` (an array of arrays of `ContentChildUnion`) is left alone.
Its slides must all share one structure, which is a poor fit for prose and
diffs; if that changes, the same `offerExtraChildren` helper handles the outer
array but the nested one needs its own case.

## 9. The `selection` message (VOI-54, VOI-44)

Every rendered block puts `data-block-id="<statement name>"` on its outermost
element — the same name that names the statement in the document
(`p` from `p = Prose(...)`, `root` from `root = Card(...)`). Ours
(`src/components/Prose.js`, `Diff.js`, `ListBlock.js`, `Stat.js`,
`TaggedItem.js`, `Timeline.js`, `Tool.js`, `Sequence.js`, `Flow.js`,
`Synthesis.js`) set it directly in their own renderer, reading it off the
third argument every component receives — `{ props, renderNode, statementId
}` (`ComponentRenderProps`, `@openuidev/lang-core/dist/index.d.mts:472-477`;
confirmed empirically, section 1). Two shipped components, `Card` and
`Callout`, have no file of ours to edit; `src/library.js`'s `withBlockId`
wraps their renderer instead, cloning the single element it returns with the
attribute added (both underlying DOM components already spread unrecognised
props onto their root `<div>`).

Three leaves are deliberately left out: `SequenceMessage`, `FlowNode` and
`FlowEdge` are pure data their parent figure reads straight off `.props` —
`component: () => null`, never invoked through `renderNode` — the same
reason `TimelineStep` and `RunStatus` are not touched either. `Term` is the
one exception among the `() => null` components: its data resurfaces as a
separately selectable span (the underlined word `Prose` draws via
`TermMark`), so `Prose.js` threads the `Term` node's own `statementId`
through to that span's `data-block-id`, distinct from the `Prose` block that
contains it.

`src/main.jsx` listens for `selectionchange` (debounced 150ms — it fires on
every caret move during a drag) and `mouseup` (posted immediately, cancelling
any pending debounce), and posts:

```json
{ "type": "selection", "blockID": "p1", "text": "the selected text, max 500 chars" }
```

`blockID` is the nearest ancestor's `data-block-id` walking up from
`Selection.anchorNode` (`src/selection.js`'s `nearestBlockId`), or `null`
when the selection has collapsed — a collapsed selection is reported as
`blockID: null` outright, never as the block the empty cursor happens to sit
in. The same `blockID`+`text` pair is never posted twice in a row.

The selection logic is factored into pure functions
(`src/selection.js`: `nearestBlockId`, `selectionMessage`, `sameSelection`) so
it can be tested without a DOM (`node --test` has none) — `nearestBlockId`
takes a plain object shaped like a DOM node (`{dataset, parentElement}`).

Reading position also survives a non-streaming document replace:
`islandAPI.setDocument(next, streaming)` keeps `scrollTop` when `streaming`
is false and the document already had content — `document.js`'s
`setDocument` returns `meta.preserveScroll` (the pure decision), and
`src/main.jsx` reads/restores the actual `scrollTop` on `#root` (the element
that ends up overflowing, given `html`/`body`/`#root` are all `height: 100%;
overflow: auto`), falling back to `document.scrollingElement`.

## 10. `Loop` and `Frame` (VOI-135)

A `Loop` is one figure plus a script for reading it. The figure — a `Flow` or
a `Sequence` — is written ONCE as its own statement and named in the loop's
`figure` array; `root` lists the loop, not the figure. Each `Frame` lights a
part of that figure, says one sentence about it and shows a short reading
beside the sentence.

```openui-lang
root = Card([lp])
n1 = FlowNode("mill", "Mill")
n2 = FlowNode("silo", "Silo")
n3 = FlowNode("truck", "Truck")
e1 = FlowEdge("mill", "silo", "flour, by the sack")
e2 = FlowEdge("silo", "truck", "pallets")
fl = Flow([n1, n2, n3], [e1, e2], "The mill, end to end")
f1 = Frame("The mill grinds first.", ["mill"], [], "t = 0 min")
f2 = Frame("The flour drops into the silo.", ["silo"], ["mill>silo"], "t = 20 min")
f3 = Frame("The truck takes the pallets out.", ["truck"], ["silo>truck"], "t = 90 min")
lp = Loop("A sack of flour, end to end", [fl], [f1, f2, f3])
```

- `Frame(caption, litNodes, litEdges, readout)`. `litNodes` are `FlowNode`
  ids, or — for a `Sequence` figure — participant names spelled exactly as in
  the `participants` array. `litEdges` are `"from>to"` pairs naming `FlowEdge`
  ends or `SequenceMessage` ends; EVERY message that runs that way lights, so
  two retries of one call are one frame. `readout` is required and is `""`
  when there is no reading, the same rule as `SequenceMessage.duration`
  (section 2b): a reading is a claim, and "none to make" must not look like
  "nobody wrote one".
- `Loop(title, figure, frames)`. `figure` is a one-element array, the
  library's convention for a child reference. `title` draws a dashed frame
  labelled like `Flow`'s.
- `Loop` is offered as a `Card` child; `Frame` is in no union at all, for the
  same reason `FlowNode` and `SequenceMessage` are not (section 8).
- **Nothing plays on appearance** (the owner's ruling, 2026-09-13). The loop
  carries one speaker button. Pressing it posts the host action
  `{ type: "speak_line", params: { statementId } }` through the same
  `Renderer.onAction` bridge `open_evidence` uses (section 4) AND starts the
  playback, one frame every 1500 ms. It is the only button this library allows
  inside an island, and it is allowed because pressing it is the turn.
- The playback holds while the pointer rests on the figure, stops at the last
  frame without wrapping, and stops wherever the reader drags the slider. Under
  `prefers-reduced-motion` the automatic advance is dropped; the button still
  speaks and the slider still works, so nothing that carries meaning is only
  reachable through motion.
- The figure inside a loop keeps its OWN `data-block-id` (section 9), not the
  loop's, so a selection landing on a box still resolves to the `Flow` the
  author wrote.

## 11. Render errors, and the `errors=` on the debug line

`meta.errors` from the parser is not the whole count the host sees.
`document.js`'s `setDocument` adds RENDER errors — things a document can get
wrong that parse perfectly — and returns them in the same `errors` array, so
`errors=` on the island's debug line counts both. They are computed only for a
finished document (never mid-stream, where a figure's references may not have
arrived yet) and, for the Flow checks, at the width the page actually has.

- `flowErrors` (VOI-133): a `FlowEdge` naming a node the `Flow` does not list,
  and a box the layout would draw outside the figure's own width or height.
- `loopErrors` (VOI-135): a `figure` array that is not exactly one `Flow` or
  `Sequence`, a loop with fewer than two frames, and any `Frame` lighting a
  node id or a `"from>to"` pair the figure does not have.
- `variantsErrors` (VOI-136): fewer than two states, more than four, a `names`
  count that does not match the `figures` count, states of two different kinds,
  and a state that is not a `Flow`, a `Sequence` or a `Loop`. A state that is
  not a figure at all is reported once, as itself, and left out of the
  same-kind check, so one wrong child is one error and not two.
- `revealErrors` (VOI-137): fewer than two choices or more than four, an
  `answer` that is not one of the choices, a `gated` array that is not exactly
  one statement, and MORE THAN ONE `Reveal` in the document. The last is about
  the document rather than the block, and is counted here because a children
  union cannot say "at most one of these".

Each is reported as `"<statementId>: <what is wrong>"`. The reason both exist
is the one in section 6: the parser already drops an unresolved child
silently, and an island that draws an empty dashed frame while reporting
`errors=0` is indistinguishable from one that is correct.

## 12. `Variants` (VOI-136)

A `Variants` is ONE figure under a switch: two to four full states of the same
`Flow`, `Sequence` or `Loop`, each written once as its own statement and named
only in the `figures` array. `root` lists the `Variants`, never its states.

```openui-lang
root = Card([vr])
h1 = SequenceMessage("Client", "API", "GET /order/7", "")
h2 = SequenceMessage("API", "Cache", "read order:7", "2 ms")
h3 = SequenceMessage("API", "Client", "the order", "")
hit = Sequence(["Client", "API", "Cache", "Database"], [h1, h2, h3])
m1 = SequenceMessage("Client", "API", "GET /order/7", "")
m2 = SequenceMessage("API", "Cache", "read order:7", "2 ms")
m3 = SequenceMessage("API", "Database", "select the row", "180 ms")
m4 = SequenceMessage("API", "Client", "the order", "")
miss = Sequence(["Client", "API", "Cache", "Database"], [m1, m2, m3, m4])
vr = Variants("One order, cached and not", ["cache hit", "cache miss"], [hit, miss])
```

- `Variants(title, names, figures, choose?, chosen?)`. `names` labels the states in the same
  order, one per figure; `title` draws a dashed frame labelled like `Loop`'s.
  All states are the same kind, and the catalogue tells the author model to
  give them the SAME ids, so the switch reads as one figure changing.
- The switch is a `role="tablist"` of `role="tab"` buttons with a roving
  `tabIndex` (one tab stop for the whole switch); the arrow keys move within
  it and wrap, Home and End jump to the ends. `nextTab(index, key, count)` in
  `src/components/Variants.js` is that rule, pure and tested on its own.
- The block carries `data-block-id` (the `Variants` statement) and
  `data-variant` (the chosen name). Each state keeps its OWN `data-block-id`,
  the same rule a figure inside a `Loop` follows (section 10), so a selection
  landing on a lane still resolves to the `Sequence` the author wrote.
- A state is drawn by its own component, not by a copy of it: a `Loop` under a
  switch keeps its own speaker button, its own slider and its own frames.
- **Two Sequences also offer "side by side"**, which draws both on ONE time
  axis. `sharedScale(figures)` takes the larger total duration and returns a
  single pixels-per-second (`SHARED_SPAN_PX / max`); both figures are then laid
  out at that scale through `layOutSequence(participants, messages, { scale })`,
  so the same number of seconds is the same number of pixels in either column
  and a wait one of them does not have reads as empty space. A band never
  shrinks below the fixed `BAND_H`. With no `scale`, `layOutSequence` behaves
  exactly as it did before VOI-136.
- `Variants` is offered as a `Card` child. Its states are `Flow`, `Sequence`
  and `Loop`, each already a `Card` child in its own right.
- **A state may be a string of HTML** (question loop, 2026-11-25): an option
  that is a screen rather than a diagram. It is drawn in an `iframe` with
  `sandbox=""` (unique origin, no scripts, no forms) and `srcdoc` that starts
  with a Content-Security-Policy `default-src 'none'; style-src
  'unsafe-inline'; img-src data:; font-src data:`, so nothing loads over the
  network. The frame is 260 px tall. All states are then HTML strings.
- **`choose` and `chosen` (Bicycle only).** `Variants(title, names, figures,
  choose?, chosen?)`. With `choose` set, a "Choose <name>" button sits under
  the shown state. A press sends a `continue_conversation` action whose
  message is `choose` with `{label}` replaced by the state's name — the same
  action an agent run form's option button sends with
  `@ToAssistant("Answer <qid>: <option>")`. `chosen` is the name already
  picked: its tab carries a check mark, the switch opens on it, and its button
  reads "Chosen" and is disabled. The tabs only switch the view; only the
  button answers.

## 13. `Reveal` (VOI-137)

A `Reveal` asks before it shows. The reader picks one of two to four answers,
and only then does the gated statement — written once as its own statement and
named only in the `gated` array — become visible.

```openui-lang
root = Card([rv])
p1 = FlowNode("pool", "1,000 people")
p2 = FlowNode("sick", "10 have it")
p3 = FlowNode("well", "990 do not")
p4 = FlowNode("hits", "10 test positive")
p5 = FlowNode("flags", "50 test positive")
s1 = FlowEdge("pool", "sick", "1 in 100")
s2 = FlowEdge("pool", "well", "99 in 100")
s3 = FlowEdge("sick", "hits", "caught")
s4 = FlowEdge("well", "flags", "wrongly flagged")
counts = Flow([p1, p2, p3, p4, p5], [s1, s2, s3, s4], "1,000 people, tested once")
rv = Reveal("Your test comes back positive. How likely is it that you have it?", ["About 1 in 2", "About 1 in 6", "About 1 in 20"], "About 1 in 6", "Sixty people test positive and only ten of them have it.", [counts])
```

- `Reveal(question, choices, answer, why, gated)`. `answer` is the TEXT of the
  right choice, not an index, so a reordered `choices` array cannot silently
  change which answer is right. `gated` is a one-element array — the same
  convention as `Loop.figure` and `Variants.figures` — holding a `Flow`,
  `Sequence`, `Loop`, `Variants`, `Table` or `Prose`.
- Before the press: the question, the choices as buttons with
  `aria-pressed="false"`, and the gated block in the DOM carrying the `hidden`
  attribute. It is hidden rather than unmounted so a selection over it still
  resolves to its own `data-block-id` (section 9) and the island's `errors=`
  counts the whole document rather than the half on screen.
- After the press: the chosen button keeps `aria-pressed="true"`, every choice
  is `disabled` (one press, and the reveal is answered), the verdict is stated
  plainly — `verdict(choice, answer)` gives `You said X. That is right.` or
  `You said X. The answer is Y.` — the `why` line follows it, and the gated
  block loses `hidden`.
- **The press posts the host action** `{ type: "guess", params: { statementId,
  choice, correct } }` through the same `Renderer.onAction` bridge
  `speak_line` uses (sections 4 and 10). `choice` is the text the reader
  pressed and `correct` is the boolean. The press is a turn, which is why the
  buttons are allowed at all.
- The gated block appears with a 160 ms fade; under `prefers-reduced-motion`
  it simply appears. The reveal carries the meaning, the movement does not.
- **At most one `Reveal` per document**, counted in `document.js`. Two is a
  quiz, and a card that asks the reader twice is testing rather than
  explaining.

## 14. `World` (VOI-138)

A `World` is a reader-driven calculation grounded in observed data, a named
source, or a visibly illustrative scenario with declared assumptions. It has
named inputs with ranges, named numeric readouts, and a pure function body. The
island binds inputs to sliders, runs the body in a Web Worker, and updates the
readouts and optional figure. The renderer never invents or edits the relation.

```openui-lang
root = Card([w1])
t = WorldInput("trays", "Trays in the oven", 1, 8, 1, 4, "trays")
h = WorldInput("heat", "Temperature", 180, 260, 5, 220, "°C")
r1 = WorldReadout("loaves", "Loaves an hour", "loaves")
r2 = WorldReadout("bake", "Bake time", "min")
m1 = SequenceMessage("Bench", "Oven", "a tray goes in", "")
m2 = SequenceMessage("Oven", "Rack", "{loaves} an hour come out", "{bake}")
bakes = Sequence(["Bench", "Oven", "Rack"], [m1, m2])
w1 = World("One oven, one morning", [t, h], [r1, r2], "const bake = 60 - (i.heat - 180) / 4; return { loaves: i.trays * 60 / bake, bake };", [bakes], "proofing time, and the queue at the counter")
```

The optional final fields let the author make the calculation's basis and
sensitivity explicit:

```openui-lang
trips = WorldInput("trips", "Trips per day", 1, 21, 1, 7, "trips")
cost = WorldReadout("cost", "Daily cost", "$ / day")
costCurve = WorldChart("trips", ["cost"])
estimate = World("Delivery estimate", [trips], [cost], "return { cost: i.trips * 12 };", null, "fuel price and route length vary", "illustrative", [], ["each trip uses the same amount of fuel"], "At seven trips, estimated daily fuel cost is $84.", costCurve)
```

- `World(title, inputs, readouts, fn, figure?, leavesOut?, basis?, sources?, assumptions?, summary?, chart?)`,
  `WorldInput(id, label, min, max, step, value, unit)` and
  `WorldReadout(id, label, unit)` are positional, as everywhere else (section
  2). `WorldChart(inputID, readoutIDs)` is an optional sensitivity chart
  specification, passed as World's final argument.
- `basis` is `observed`, `sourced` or `illustrative`. Observed and sourced
  worlds require at least one `sources` entry; illustrative worlds require at
  least one `assumptions` entry. Older documents without basis remain valid
  and visibly say **Basis unverified**. The renderer also shows supplied
  sources, assumptions, limits and summary. If summary is omitted, it writes a
  text summary from the current readout labels and values.
- `WorldChart(inputID, readoutIDs)` sweeps one declared input across up to 21
  legal values in its range, respecting its step, while holding the other
  values at either the declared defaults or current slider values. It draws a
  separate chart for each selected readout so unlike units never share a
  scale. The dashed curve is the declared starting settings, the solid curve
  is the current settings, and a point marks the current slider position.
  Axes, endpoints, legend and a text equivalent identify what the lines mean.
  No values outside the declared range are sampled.
- `fn` is a function BODY, not a declaration. It receives one
  argument `i` keyed by input id and returns an object keyed by readout id with
  numeric values. It is compiled with `new Function("i", fn)` inside the
  worker, so it can see no local name in `World.js`. It must be supported by
  the evidence or explicitly illustrative; a topic name alone is not a reason
  to invent a relation.
- `figure` is an optional one-element array holding a `Flow` or `Sequence` —
  the same convention as `Loop.figure` and `Reveal.gated` — written once as its
  own statement and named only there, never in root. Anywhere in that figure's
  strings (`FlowNode.detail`, `FlowEdge.carries`, `Flow.title`,
  `SequenceMessage.label` and `SequenceMessage.duration`) the token
  `{readoutId}` is replaced by the live reading and its unit, so
  `"first sample {first}"` draws as `"first sample 363 ms"`. The figure keeps
  its own `data-block-id`, so a selection over it resolves to the statement the
  author wrote (section 9).
- `leavesOut` draws one grey line under the block, in the `Evidence` line's
  style: `leaves out: ...`.
- The current result and default-settings baseline run in the worker on each
  slider change. Each readout shows its numeric delta from the default.
  **Reset to starting values** restores the declared defaults.
- Every value is clamped into its own `[min, max]` before the call. A readout
  that comes back as anything but a finite number draws as `—` and says
  `world readout <id> is not a number` under the block.

**The implementation uses a blob-URL Web Worker** (`spawnSandbox` in
`src/components/World.js`). It sets `window`, `document`, `fetch`,
`importScripts` and `XMLHttpRequest` to `undefined` before compiling the body.
After 50 ms without an answer the worker is terminated and the UI says
`world timed out`. This bounds main-thread impact and hides those page objects;
it is not a general JavaScript security guarantee. This repository's focused
tests exercise the worker protocol and timeout, but do not establish behavior
inside WKWebView.

- Render errors, counted in `document.js` and surfaced on the `errors=` debug
  line (section 11), include missing inputs/readouts/function, duplicate or
  empty IDs, invalid ranges/steps/defaults, missing sources or assumptions for
  the declared basis, invalid figure/chart references, and unknown figure
  tokens. An unknown figure token stays visible as written.
- `world timed out`, `world sandbox unavailable` and
  `world readout <id> is not a number` are RUNTIME conditions, not document
  errors: they are known only after the function has run, so they are said
  under the block the way a Flow's unresolved edge is, and never reach the
  parse-time `errors=` count.
- Slider changes are debounced for 150 ms before an inbound
  `{type:"scenarioChanged", statementID, schemaKey, values, documentText}`
  message is posted. Pointer release and keyboard release flush the pending
  value. `documentText` is the exact DSL document used to reject stale events.
  Native persists values by statement ID and opaque `schemaKey`. The key is
  `JSON.stringify([fn, inputDefinitions, readoutDefinitions])` in declaration
  order. The page's `window.islandAPI.setScenarioValues(states)` accepts
  `[{statementID, schemaKey, values}]` before or after a World mounts.
  Restored state is applied only on an exact statement/schema match, then
  unknown and non-finite keys are dropped and remaining values are clamped.
  Receiving restored values never posts a change back to the host.

## 15. `QuadrantChart` and `ParetoChart`

Two charts the stock `ScatterChart` and `BarChart` cannot draw, each a
hand-built SVG in `src/components/QuadrantChart.js` and `ParetoChart.js`.
Both are offered in `Card`, `SectionItem`, `AccordionItem` and `TabItem`;
`QuadrantPoint` is offered nowhere, for the same reason `FlowNode` is not.

```openui-lang
root = Card([quad, pareto])
q1 = QuadrantPoint("Saved filters", 22, 78)
q2 = QuadrantPoint("Offline mode", 92, 70)
q3 = QuadrantPoint("Custom themes", 80, 24)
quad = QuadrantChart("Effort", "Impact", ["Quick wins", "Big bets", "Fill-ins", "Money pits"], [q1, q2, q3])
pareto = ParetoChart(["Password reset", "Billing question", "Sync failure", "Other"], [62, 148, 210, 31], "Cause", "Tickets", 80)
```

- `QuadrantChart(xLabel, yLabel, quadrants, points, xMid?, yMid?)` and
  `QuadrantPoint(label, x, y)`. `quadrants` is read top-left, top-right,
  bottom-left, bottom-right. A midpoint left off is 50 when every value on
  that axis lies in 0-100 (the plot then runs 0-100), and otherwise the
  middle of the data range (the plot is then centred on it, so the four
  regions are equal). `quadrantScale` is the pure function behind this.
- `ParetoChart(labels, values, xLabel?, yLabel?, threshold?)`. The bars are
  sorted largest first; ties keep the author's order. A bar is one of the
  vital few when the running share before it is under `threshold`, so the
  bar that crosses the line is counted. `threshold` defaults to 80, and 0
  hides both the dashed line and the marking. `paretoRows` is the pure
  function behind this.
- Both SVGs are drawn at the pixel width of their own box (a
  `ResizeObserver`, as Flow does), so type stays at 10.5-11 px from a 320 px
  island to a 700 px one. Quadrant labels are placed greedily beside their
  dot, trying eight spots and avoiding other labels, dots and corner names.
  Pareto category labels sit flat on up to two lines when every one fits its
  bar's band, and turn 40 degrees otherwise.
- While streaming, a point without both numbers yet is not drawn, and Pareto
  pairs labels with values only up to the first value that has not arrived.
- They add 2,564 characters to the system prompt (42,128 to 44,692): three
  component lines, both charts appended to the four container signatures, and one
  group, `Charts the stock set cannot draw`.
- `fixtures/quadrant-pareto.openui-lang` is the hand-run fixture: an effort
  vs impact backlog and a month of support tickets by cause.

## Browser vs. Node provenance

**Updated 2026-09-07 (the Term/Prose/Diff task): a real browser is now
available and was used.** Playwright's Chromium ("Google Chrome for Testing",
`~/Library/Caches/ms-playwright/chromium-1234`) drives the Vite dev server
headlessly through the Python `playwright` in `~/.pyenv/versions/3.10.13`.
Sections 1–7 below were written before that was known; the sections above were
verified against a live page at a 560px viewport in both themes — layout
measured with `getBoundingClientRect`, hover and focus driven for real, and
screenshots captured. Two things that environment still cannot do: deliver a
real `Escape` keypress to the page (a native `keydown` listener on the term
sees `a` but never `Escape`; the handler was exercised with a synthetic
`KeyboardEvent` instead, and does close the card), and exercise WKWebView's
own message-handler bridge — the `[openui-island] {type:"action",...}` line
was observed on Chromium's console, not Safari's.

The original note follows.

This environment could not drive a real browser: Safari's WebDriver
(`safaridriver`) refused a session ("You must enable 'Allow remote
automation' in the Developer section of Safari Settings"), and flipping that
toggle (or `AllowJavaScriptFromAppleEvents` for AppleScript-driven Safari)
requires either a GUI click or `sudo`, both outside this agent's permissions.
No screenshots were captured (`web/openui-island/spike/` is not populated by
this task run) and no `[openui-island] {type:"action",...}` line was
literally observed on a live console.

Everything above **is** produced by running the actual shipped package code
in Node — `createStreamingParser`, `evaluate` (traced via the verbatim
`triggerAction` source), and `enrichErrors` are the real functions from
`@openuidev/lang-core` 0.2.17 / `@openuidev/react-lang` 0.2.15, not
recollection. `npm run build` was verified to produce a working
`dist/index.html` (single file, 2,587,824 bytes) with zero required
`http(s)://` network references (only inert string literals — SVG/MathML XML
namespace URIs, a React dev-warning URL, a JSON-schema `$schema` URI, and the
`picsum.photos` placeholder mentioned in `openuiChatAdditionalRules`, none of
which the page fetches at runtime) — grep evidence, not a Wi-Fi-off run.
