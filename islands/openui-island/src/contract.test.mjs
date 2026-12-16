import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import React from "react";
import { createStreamingParser } from "@openuidev/lang-core";
import { openuiChatLibrary } from "@openuidev/react-ui/genui-lib";
import { createLibrary, Renderer } from "@openuidev/react-lang";
import { createDocumentState } from "./document.js";
import { canvasIslandLibrary, canvasIslandComponentGroups } from "./library.js";
import { Prose } from "./components/Prose.js";
import { flattenOnce } from "./components/args.js";

const __dirname = dirname(fileURLToPath(import.meta.url));
const contract = readFileSync(join(__dirname, "..", "CONTRACT.md"), "utf8");

// Every fenced ```openui-lang block in CONTRACT.md must parse with zero errors against this
// island's library, so its prop-order claims are exercised.
const blocks = [...contract.matchAll(/```openui-lang\n([\s\S]*?)```/g)].map((m) => m[1].trimEnd());

test("CONTRACT.md has at least one openui-lang example", () => {
  assert.ok(blocks.length > 0, "expected fenced ```openui-lang blocks in CONTRACT.md");
});

// Most blocks are prop-order fragments with no `root` statement. OpenUI Lang
// 1.0 renders nothing for a document with no `root` and no `Card` statement
// (a `no-root` error), so such a fragment is parsed under a root that names
// its first statement — the statement lang-core 0.2 rendered on its own.
function asDocument(block) {
  if (/^root\s*=/m.test(block)) return block;
  const first = /^([A-Za-z_][A-Za-z0-9_]*)\s*=/m.exec(block)?.[1];
  return first ? `root = Card([${first}])\n${block}` : block;
}

for (const [i, block] of blocks.entries()) {
  test(`CONTRACT.md openui-lang block #${i + 1} parses with zero errors`, () => {
    const meta = createDocumentState().setDocument(asDocument(block), false);
    assert.deepEqual(meta.errors, [], `block:\n${block}`);
  });
}

// ── The union question (CONTRACT.md section 8) ──────────────────────────────
//
// Two separate facts, asserted separately because the brief guessed they were
// one. Parsing a document against a library is the only way to tell them apart.
const CARD_WITH_PROSE = 'root = Card([p])\np = Prose("hello")';

function parseWith(library, doc) {
  return createStreamingParser(library.toJSONSchema()).set(doc);
}

test("the stock chat library rejects Prose — because it is not registered at all", () => {
  const result = parseWith(openuiChatLibrary, CARD_WITH_PROSE);
  assert.equal(result.meta.errors.length, 1);
  assert.equal(result.meta.errors[0].code, "unknown-component");
  assert.equal(result.meta.errors[0].component, "Prose");
  // ...and the child is dropped, so nothing of ours would render.
  assert.equal(result.root?.props?.children?.length, 0);
});

test("registering Prose is enough for the PARSER — the Card children union is not enforced", () => {
  // Chat components as shipped (stock `Card`, whose `children` union does NOT
  // include Prose) plus Prose. If the union were validated this would error.
  const registeredButNotInUnion = createLibrary({
    root: "Card",
    componentGroups: openuiChatLibrary.componentGroups,
    components: [...Object.values(openuiChatLibrary.components), Prose],
  });
  const result = parseWith(registeredButNotInUnion, CARD_WITH_PROSE);
  assert.deepEqual(result.meta.errors, []);
  assert.equal(result.root?.props?.children?.length, 1);
});

test("extending the union is what changes the PROMPT the model reads", () => {
  const cardLine = (library) =>
    library
      .prompt()
      .split("\n")
      .find((l) => l.startsWith("Card(children:"));

  assert.ok(!cardLine(openuiChatLibrary).includes("Prose"), "stock Card signature must not mention Prose");
  const ours = cardLine(canvasIslandLibrary);
  assert.ok(ours.includes("Prose"), `our Card signature must offer Prose — got:\n${ours}`);
  assert.ok(ours.includes("Diff"), `our Card signature must offer Diff — got:\n${ours}`);
  assert.ok(!ours.includes("Term"), `Term is data, never a Card child — got:\n${ours}`);
});

// ── The island bundle ───────────────────────────────────────────────────────
//
// Positional argument order is the key order of the `z.object({...})` passed to `defineComponent`
// (CONTRACT.md section 2).
// A Swift builder emits documents against these orders, so a reordered key is a wire break.

const propOrder = (component) => Object.keys(component.props.shape);

test("Stat/Stats/TaggedItem prop order is pinned", async () => {
  const { Stat, Stats } = await import("./components/Stat.js");
  const { TaggedItem } = await import("./components/TaggedItem.js");
  assert.deepEqual(propOrder(Stat), ["label", "value", "detail"]);
  assert.deepEqual(propOrder(Stats), ["items"]);
  assert.deepEqual(propOrder(TaggedItem), ["tag", "text", "tone"]);
});

// The order the Swift side emits and pins in its own test. `id` leads as the statement's handle. A
// reordered key is a wire break.
test("ToolCall/ToolResult prop order is pinned", async () => {
  const { ToolCall, ToolResult } = await import("./components/Tool.js");
  assert.deepEqual(propOrder(ToolCall), ["id", "title", "tool", "request", "children"]);
  assert.deepEqual(propOrder(ToolResult), ["content", "error", "toolName"]);
});

test("TaggedItem tone is the four-tone enum, default neutral", async () => {
  const { TaggedItem } = await import("./components/TaggedItem.js");
  const tone = TaggedItem.props.shape.tone;
  assert.deepEqual([...tone.unwrap().options].sort(), ["accent", "good", "neutral", "warning"]);
  // optional: a document may leave it off entirely
  assert.deepEqual(TaggedItem.props.parse({ tag: "PASS", text: "x" }), { tag: "PASS", text: "x" });
});

test("a ToolCall carries a thought, its result and a warning — nothing else", async () => {
  const { ToolCall, ToolResult } = await import("./components/Tool.js");
  const { openuiChatLibrary } = await import("@openuidev/react-ui/genui-lib");
  const options = ToolCall.props.shape.children.element.options;
  assert.equal(options.length, 3);
  assert.ok(options.includes(openuiChatLibrary.components.TextContent.ref));
  assert.ok(options.includes(ToolResult.ref));
  assert.ok(options.includes(openuiChatLibrary.components.Callout.ref));
});

test("ToolResult's error is a required string — \"\" is the answer for a clean run", async () => {
  const { ToolResult } = await import("./components/Tool.js");
  assert.deepEqual(ToolResult.props.parse({ content: "14 passed", error: "", toolName: "run_suite" }), {
    content: "14 passed",
    error: "",
    toolName: "run_suite",
  });
  assert.throws(() => ToolResult.props.parse({ content: "14 passed", toolName: "run_suite" }));
});

test("the prompt offers Stats and ToolCall in a Card — but never Stat, TaggedItem or ToolResult", () => {
  const cardLine = canvasIslandLibrary
    .prompt()
    .split("\n")
    .find((l) => l.startsWith("Card(children:"));
  for (const name of ["Stats", "ToolCall"]) {
    assert.ok(cardLine.includes(name), `Card must offer ${name} — got:\n${cardLine}`);
  }
  assert.ok(!/\bStat\b/.test(cardLine), `Stat is a Stats child, never a Card child — got:\n${cardLine}`);
  assert.ok(!cardLine.includes("TaggedItem"), `TaggedItem is a ListBlock child — got:\n${cardLine}`);
  assert.ok(!cardLine.includes("ToolResult"), `ToolResult is a ToolCall child — got:\n${cardLine}`);
});

test("the prompt offers TaggedItem inside ListBlock, beside ListItem", () => {
  const line = canvasIslandLibrary
    .prompt()
    .split("\n")
    .find((l) => l.startsWith("ListBlock("));
  assert.ok(line.includes("ListItem"), `ListBlock must still offer ListItem — got:\n${line}`);
  assert.ok(line.includes("TaggedItem"), `ListBlock must offer TaggedItem — got:\n${line}`);
});

test("every new component is registered and reaches the parser", () => {
  const doc = [
    "root = Card([st, lb, tc])",
    "st = Stats([s1, s2])",
    's1 = Stat("Suites run", "14", "2 skipped")',
    's2 = Stat("Proofing time", "90 min", "at 24 C")',
    "lb = ListBlock([ti, li])",
    'ti = TaggedItem("PASS", "every assertion held", "good")',
    'li = ListItem("A plain row", "still works")',
    'tc = ToolCall("tc", "Ran the parser suite", "run_suite", "swift test --filter Parser", [th, tr])',
    'th = TextContent("Narrowed to the one suite the change touches.")',
    'tr = ToolResult("14 passed, 0 failed", "", "run_suite")',
  ].join("\n");
  const meta = createDocumentState().setDocument(doc, false);
  assert.deepEqual(meta.errors, []);
  assert.deepEqual(meta.unresolved, []);
});

// ── Blocks carry their ids ──────────────────────────────────────────────────
//
// Every rendered block puts `data-block-id="<statement name>"` on its outermost element, so the
// host resolves a selection to its statement. Rendered for real here.

const BLOCK_ID_DOC = [
  "root = Card([p, d, st, lb, tc, sq, fl, syn, rs, note, vid])",
  'p = Prose("The reranker runs last.", [t1])',
  't1 = Term("reranker", "Re-scores an already-retrieved shortlist.")',
  'd = Diff("a.txt", "why it changed", "@@ -1 +1 @@\\n-old\\n+new")',
  "st = Stats([s1])",
  's1 = Stat("Suites run", "14", "2 skipped")',
  "lb = ListBlock([ti])",
  'ti = TaggedItem("PASS", "every assertion held", "good")',
  'tc = ToolCall("tc", "Ran the parser suite", "run_suite", "swift test --filter Parser", [tr])',
  'tr = ToolResult("14 passed, 0 failed", "", "run_suite")',
  "sq = Sequence(lanes, [m1])",
  'lanes = ["Kitchen", "Pass"]',
  'm1 = SequenceMessage("Kitchen", "Pass", "plates up", "")',
  "fl = Flow([n1, n2], [e1])",
  'n1 = FlowNode("mill", "Mill")',
  'n2 = FlowNode("silo", "Silo")',
  'e1 = FlowEdge("mill", "silo", "flour, by the sack")',
  'syn = Synthesis("Found the parser suite, still running the streaming one.")',
  'rs = RunStatus("active", "2:41", "7", "3", "4s")',
  'note = Callout("warning", "Nothing to compare against", "The crumb shot was never taken.")',
  'vid = Video("How the request travels", "A short companion explanation.", "pending", "", "First the request enters the queue.", ["Sources/Queue.swift:40-58"])',
].join("\n");

// One `data-block-id` per statement with a DOM representation. `lanes`, `n1`/`n2`/`e1` and `m1` are
// excluded: `SequenceMessage`, `FlowNode` and `FlowEdge` are data their parent reads off `.props`,
// and `lanes` is a plain array. `RunStatus` renders a real element under the root Card, so it is
// included.
const EXPECTED_BLOCK_IDS = [
  "root",
  "p",
  "t1",
  "d",
  "st",
  "s1",
  "lb",
  "ti",
  "tc",
  "tr",
  "sq",
  "fl",
  "syn",
  "rs",
  "note",
  "vid",
];

test("every registered block carries its own data-block-id, matching the source statement", async () => {
  const { renderToStaticMarkup } = await import("react-dom/server");
  const meta = createDocumentState().setDocument(BLOCK_ID_DOC, false);
  assert.deepEqual(meta.errors, [], `fixture must parse clean:\n${JSON.stringify(meta.errors)}`);

  const markup = renderToStaticMarkup(
    React.createElement(Renderer, { response: BLOCK_ID_DOC, library: canvasIslandLibrary, isStreaming: false }),
  );

  for (const id of EXPECTED_BLOCK_IDS) {
    assert.match(markup, new RegExp(`data-block-id="${id}"`), `expected data-block-id="${id}" in markup`);
  }
  // Parts inside a block (Flow nodes written as statements, list items) carry an id with
  // `data-block-part`; they are not blocks.
  const tags = [...markup.matchAll(/<[a-zA-Z][^>]*data-block-id="([^"]*)"[^>]*>/g)];
  const found = tags.filter((m) => !/data-block-part=/.test(m[0])).map((m) => m[1]);
  assert.deepEqual([...found].sort(), [...EXPECTED_BLOCK_IDS].sort(), `got extra or missing ids: ${found.join(", ")}`);
  const parts = tags.filter((m) => /data-block-part=/.test(m[0])).map((m) => m[1]);
  for (const id of ["n1", "n2"]) assert.ok(parts.includes(id), `expected Flow node part ${id}; got [${parts.join(", ")}]`);
});

test("a hoverable Term carries its own statement id, not Prose's", async () => {
  const { renderToStaticMarkup } = await import("react-dom/server");
  const doc = [
    "root = Card([p])",
    'p = Prose("The reranker runs last.", [t1])',
    't1 = Term("reranker", "Re-scores an already-retrieved shortlist.")',
  ].join("\n");
  const markup = renderToStaticMarkup(
    React.createElement(Renderer, { response: doc, library: canvasIslandLibrary, isStreaming: false }),
  );
  const span = markup.match(/<span[^>]*class="cm-term"[^>]*>/);
  assert.ok(span, `expected a cm-term span — got:\n${markup}`);
  assert.match(span[0], /data-block-id="t1"/, `the underlined term must carry its own id — got: ${span[0]}`);
});

test("the model-facing groups name the new components", () => {
  const text = JSON.stringify(canvasIslandComponentGroups);
  for (const name of ["Stat", "Stats", "TaggedItem", "ToolCall", "ToolResult"]) {
    assert.ok(text.includes(name), `componentGroups must brief the model on ${name}`);
  }
});

// ── The loop player ─────────────────────────────────────────────────────────
//
// `Loop` is a block a reader sees, so a Card may hold one. `Frame` is a line of a loop's script
// only, kept out of every union like `FlowNode`.
test("the prompt offers Loop in a Card — but never Frame", () => {
  const prompt = canvasIslandLibrary.prompt();
  const cardLine = prompt.split("\n").find((l) => l.startsWith("Card(children:"));
  assert.ok(cardLine.includes("Loop"), `Card must offer Loop — got:\n${cardLine}`);
  assert.ok(!/\bFrame\b/.test(cardLine), `Frame is a Loop child, never a Card child — got:\n${cardLine}`);
  assert.match(prompt, /^Loop\(title/m);
  assert.match(prompt, /^Frame\(caption/m);
});

// ── The switch ──────────────────────────────────────────────────────────────
//
// A `Variants` is a block a reader sees, so a Card may hold one; its states are Flow/Sequence/Loop
// statements named in its own array.
test("the prompt offers Variants in a Card", () => {
  const prompt = canvasIslandLibrary.prompt();
  const cardLine = prompt.split("\n").find((l) => l.startsWith("Card(children:"));
  assert.ok(cardLine.includes("| Variants"), `Card must offer Variants — got:\n${cardLine}`);
  assert.match(prompt, /^Variants\(title: string, names: string\[\], figures: \(Flow \| Sequence \| Loop\)\[\]\)/m);
});

// ── The reveal ──────────────────────────────────────────────────────────────
//
// A `Reveal` is a block a reader sees and answers, so a Card may hold one; `document.js` caps the
// count.
test("the prompt offers Reveal in a Card", () => {
  const prompt = canvasIslandLibrary.prompt();
  const cardLine = prompt.split("\n").find((l) => l.startsWith("Card(children:"));
  assert.ok(cardLine.includes("| Reveal"), `Card must offer Reveal — got:\n${cardLine}`);
  assert.match(prompt, /^Reveal\(question: string, choices: string\[\], answer: string, why: string, gated: \(/m);
});

test("the model-facing groups brief the model on Loop and Frame", () => {
  const group = canvasIslandComponentGroups.find((g) => g.components.includes("Loop"));
  assert.ok(group, "componentGroups must carry a group that names Loop");
  assert.ok(group.components.includes("Frame"), "the same group names Frame");
  const notes = group.notes.join("\n");
  // The things the author model has to be told, and the one complete example.
  assert.match(notes, /elapsed time/);
  assert.match(notes, /three to eight frames/);
  assert.match(notes, /one idea per frame/i);
  assert.match(notes, /speaker button/);
  assert.match(notes, /Loop\("/);
  assert.match(notes, /Frame\("/);
  // The signature bullet and the generated schema line both land in the
  // prompt, one under the other, so they must name the same arguments.
  const signature = group.notes.find((n) => n.includes("Frame(caption"));
  assert.ok(signature, `a bullet must spell the Frame signature — got:\n${notes}`);
  assert.match(signature, /Frame\(caption, litNodes, litEdges, readout, carries\)/);
  assert.match(signature, /carries is/);
  const prompt = canvasIslandLibrary.prompt();
  assert.match(prompt, /^Frame\(caption: string, litNodes: \(string \| FlowNode\)\[\], litEdges: string\[\], readout: string, carries\?: string, line\?: number, states\?: string\[\]\)/m);
  assert.ok(prompt.includes(signature.slice(2)), "the signature bullet must reach the generated prompt");
});

// ── The type scale ──────────────────────────────────────────────────────────
//
// Asserted on the stylesheet's text, since `node --test` renders nothing. These pin the decisions,
// not the pixels.

const css = readFileSync(join(__dirname, "index.css"), "utf8");

// The body step is 14px/1.6 and the header title one ellipsised line. The scale is checked inside
// the `body` block: declared at `:root`, `body` would shadow it.
test("index.css sets the island's own type scale, on `body`", () => {
  const bodyBlock = css.slice(css.indexOf("\nbody {"), css.indexOf("\nhtml,"));
  assert.match(bodyBlock, /--openui-text-body-default:\s*400 14px\/1\.6/);
  assert.match(bodyBlock, /--openui-text-body-sm:\s*400 13px\/1\.5/);
  assert.match(bodyBlock, /--openui-text-heading-sm:\s*600 17px/);
  assert.doesNotMatch(css, /:root\s*\{[^}]*--openui-text-body-default/);
});

test("index.css styles the CardHeader title and the section eyebrow", () => {
  assert.match(css, /\.openui-header-top-left\s*\{[\s\S]{0,400}text-overflow:\s*ellipsis/);
  assert.match(css, /\.openui-foldable-section-trigger-content-text[\s\S]{0,400}text-transform:\s*uppercase/);
});

// The working island's own components: the rail, the progress bar and the command box.
test("index.css carries the working island's timeline styles", () => {
  assert.match(css, /\.cm-timeline::before[\s\S]{0,400}background:\s*var\(--openui-border-default\)/);
  assert.match(css, /\.cm-progress-active .cm-progress-fill[\s\S]{0,200}animation:\s*cm-progress-sweep/);
  assert.match(css, /\.cm-command-full\s*\{/);
  assert.match(css, /\.cm-synthesis\s*\{/);
});

test("index.css keeps numerals tabular in Table and Stat", () => {
  assert.match(css, /\.openui-table[\s\S]{0,300}font-variant-numeric:\s*tabular-nums/);
  assert.match(css, /\.cm-stat-value[\s\S]{0,300}font-variant-numeric:\s*tabular-nums/);
});

test("index.css corrects the callout rule and the chart box", () => {
  assert.match(css, /\.openui-callout[\s\S]{0,400}border-left-width:\s*3px/);
  assert.match(css, /\.openui-text-callout[\s\S]{0,400}border-left-width:\s*3px/);
  assert.match(css, /openui-bar-chart-condensed-container[\s\S]{0,600}border-top:\s*1px solid/);
});

// The hand-run fixture parses clean and every reference resolves, like CONTRACT.md's examples. Its
// one error is deliberate: `g6` names a node the quay Flow does not list.
test("fixtures/kitchen-sink.openui-lang parses with zero errors", () => {
  const doc = readFileSync(join(__dirname, "..", "fixtures", "kitchen-sink.openui-lang"), "utf8");
  const meta = createDocumentState().setDocument(doc, false);
  assert.deepEqual(meta.errors, ["portFlow: the paperwork — no node named customs"]);
  assert.deepEqual(meta.unresolved, []);
  assert.ok(meta.skippedLines.every((l) => l.trimStart().startsWith("#")), "only comments may be skipped");
});

// ── The two diagram components ──────────────────────────────────────────────
//
// Structure stays on the whiteboard; sequence and data flow come here, because the whiteboard has
// no time primitive.
// A Swift side emits against these positions, so a reordered key is a wire break.

test("Sequence/SequenceMessage prop order is pinned", async () => {
  const { Sequence, SequenceMessage } = await import("./components/Sequence.js");
  assert.deepEqual(propOrder(Sequence), ["participants", "messages"]);
  assert.deepEqual(propOrder(SequenceMessage), ["from", "to", "label", "duration", "lost"]);
});

// `detail`/`tone` on FlowNode and `title` on Flow are trailing and optional, so every pinned
// position still holds.
test("Flow/FlowNode/FlowEdge prop order is pinned", async () => {
  const { Flow, FlowNode, FlowEdge } = await import("./components/Flow.js");
  assert.deepEqual(propOrder(Flow), ["nodes", "edges", "title"]);
  assert.deepEqual(propOrder(FlowNode), ["id", "label", "detail", "tone"]);
  assert.deepEqual(propOrder(FlowEdge), ["from", "to", "carries"]);
});

// Like `ToolResult.error`: "no wait here" must be said, not omitted, since a missing and a zero
// duration look identical.
test('SequenceMessage duration is a required string — "" is the answer for no wait', async () => {
  const { SequenceMessage } = await import("./components/Sequence.js");
  assert.deepEqual(SequenceMessage.props.parse({ from: "A", to: "B", label: "ask", duration: "" }), {
    from: "A",
    to: "B",
    label: "ask",
    duration: "",
  });
  assert.throws(() => SequenceMessage.props.parse({ from: "A", to: "B", label: "ask" }));
});

test("the prompt offers Sequence and Flow in a Card — never SequenceMessage, FlowNode or FlowEdge", () => {
  const cardLine = canvasIslandLibrary
    .prompt()
    .split("\n")
    .find((l) => l.startsWith("Card(children:"));
  for (const name of ["Sequence", "Flow"]) {
    assert.ok(cardLine.includes(name), `Card must offer ${name} — got:\n${cardLine}`);
  }
  // `\bSequence\b` would match inside `SequenceMessage`, so each leaf is
  // checked by its own full name.
  assert.ok(!cardLine.includes("SequenceMessage"), `SequenceMessage is a Sequence child — got:\n${cardLine}`);
  assert.ok(!cardLine.includes("FlowNode"), `FlowNode is a Flow child — got:\n${cardLine}`);
  assert.ok(!cardLine.includes("FlowEdge"), `FlowEdge is a Flow child — got:\n${cardLine}`);
});

// The schema contains no x/y: the model emits structure and the component owns layout, so no
// coordinate is invented by a language model.
test("the diagram components put no coordinates in the JSON schema", () => {
  const schema = canvasIslandLibrary.toJSONSchema();
  const COORDINATES = new Set(["x", "y", "left", "top", "width", "height"]);
  const found = [];
  const walk = (node, path) => {
    if (Array.isArray(node)) return node.forEach((v, i) => walk(v, `${path}/${i}`));
    if (!node || typeof node !== "object") return;
    for (const key of Object.keys(node)) {
      if (COORDINATES.has(key)) found.push(`${path}/${key}`);
      walk(node[key], `${path}/${key}`);
    }
  };

  for (const name of ["Sequence", "SequenceMessage", "Flow", "FlowNode", "FlowEdge"]) {
    const def = schema.$defs?.[name];
    assert.ok(def, `${name} must be registered — it is not in $defs`);
    walk(def, `/$defs/${name}`);
  }
  assert.deepEqual(found, [], "a diagram component that names a coordinate was not designed as asked");

  // And the whole schema, so no other component can carry a coordinate. Allowed: `Point{x,y,z}`
  // (ScatterSeries data) and `QuadrantPoint{x,y}` (axis scores), both data, not layout.
  walk(schema, "");
  assert.deepEqual(
    [...new Set(found.map((p) => p.split("/properties/")[0]))],
    ["/$defs/Point", "/$defs/QuadrantPoint"],
    `the only coordinates in the schema are chart data points — got:\n${found.join("\n")}`,
  );
});

test("a Sequence and a Flow reach the parser", () => {
  const doc = [
    "root = Card([sq, fl])",
    "sq = Sequence(lanes, [m1, m2])",
    'lanes = ["Kitchen", "Pass", "Table"]',
    'm1 = SequenceMessage("Kitchen", "Pass", "plates up", "")',
    'm2 = SequenceMessage("Pass", "Table", "service", "4 min")',
    "fl = Flow([n1, n2], [e1])",
    'n1 = FlowNode("mill", "Mill")',
    'n2 = FlowNode("silo", "Silo")',
    'e1 = FlowEdge("mill", "silo", "flour, by the sack")',
  ].join("\n");
  const meta = createDocumentState().setDocument(doc, false);
  assert.deepEqual(meta.errors, []);
  assert.deepEqual(meta.unresolved, []);
});

test("the model-facing groups name the diagram components", () => {
  const text = JSON.stringify(canvasIslandComponentGroups);
  for (const name of ["Sequence", "SequenceMessage", "Flow", "FlowNode", "FlowEdge"]) {
    assert.ok(text.includes(name), `componentGroups must brief the model on ${name}`);
  }
});

// The island may draw the system's overall structure as a Flow.
test("the catalogue no longer sends structure to the sketch", () => {
  const prompt = canvasIslandLibrary.prompt();
  assert.ok(!prompt.includes("goes on the sketch"), "no component or note may send structure to the sketch");
  assert.ok(!prompt.includes("belongs on the sketch"), "no component or note may send structure to the sketch");
  assert.ok(
    prompt.includes("Use it for which parts exist and what moves between them, including the system's overall structure."),
    "Flow's description names the system's overall structure",
  );
  assert.ok(prompt.includes("What happens in time between named parties"), "Sequence keeps the rest of its description");
});

// ── The layouts, exercised as functions ─────────────────────────────────────
//
// Both components compute layout in an exported pure function, so the geometry is tested where it
// is decided.

test("a SequenceMessage naming no participant becomes a warning row, never a dropped one", async () => {
  const { layOutSequence } = await import("./components/Sequence.js");
  const laid = layOutSequence(
    ["Kitchen", "Pass"],
    [
      { from: "Kitchen", to: "Pass", label: "plates up", duration: "" },
      { from: "Kitchen", to: "Cellar", label: "fetch the wine", duration: "" },
    ],
  );
  assert.equal(laid.rows.length, 2, "the unresolved row is kept, not dropped");
  assert.equal(laid.rows[0].kind, "message");
  assert.equal(laid.rows[1].kind, "warning");
  assert.ok(laid.rows[1].text.includes("Cellar"), `the warning must name the unknown lane — got: ${laid.rows[1].text}`);
});

// A sequence view represents TIME. A wait the material states has to take up
// vertical room, or the component is drawing boxes in a row with arrows.
test("a duration takes vertical room — the message after a wait starts lower", async () => {
  const { layOutSequence } = await import("./components/Sequence.js");
  const lanes = ["Press", "Dryer", "Bindery"];
  const withoutWait = layOutSequence(lanes, [
    { from: "Press", to: "Dryer", label: "sheets", duration: "" },
    { from: "Dryer", to: "Bindery", label: "signatures", duration: "" },
  ]);
  const withWait = layOutSequence(lanes, [
    { from: "Press", to: "Dryer", label: "sheets", duration: "6 h" },
    { from: "Dryer", to: "Bindery", label: "signatures", duration: "" },
  ]);
  assert.ok(
    withWait.rows[1].y > withoutWait.rows[1].y,
    `a stated wait must push what follows it down — ${withWait.rows[1].y} vs ${withoutWait.rows[1].y}`,
  );
  assert.ok(withWait.rows[0].band, "a stated duration is drawn as a span on the receiving lane");
  assert.equal(withWait.rows[0].band.lane, 1, "the span belongs to the lane that did the waiting");
  assert.ok(withWait.height > withoutWait.height);
});

test("longest-path layering puts a join node after the longest branch reaching it", async () => {
  const { layOutFlow } = await import("./components/Flow.js");
  // A diamond with one long side: intake → wash → dry → pack, and
  // intake → pack directly. `pack` belongs in layer 3, not layer 1.
  const nodes = [
    { id: "intake", label: "Intake" },
    { id: "wash", label: "Wash" },
    { id: "dry", label: "Dry" },
    { id: "pack", label: "Pack" },
  ];
  const edges = [
    { from: "intake", to: "wash", carries: "crates" },
    { from: "wash", to: "dry", carries: "wet leaves" },
    { from: "dry", to: "pack", carries: "dry leaves" },
    { from: "intake", to: "pack", carries: "the crates themselves" },
  ];
  const laid = layOutFlow(nodes, edges);
  const layerOf = Object.fromEntries(laid.nodes.map((n) => [n.id, n.layer]));
  assert.deepEqual(layerOf, { intake: 0, wash: 1, dry: 2, pack: 3 });
  assert.equal(laid.warnings.length, 0);
});

test("a cycle terminates and still lays out", async () => {
  const { layOutFlow } = await import("./components/Flow.js");
  const laid = layOutFlow(
    [
      { id: "a", label: "A" },
      { id: "b", label: "B" },
    ],
    [
      { from: "a", to: "b", carries: "forward" },
      { from: "b", to: "a", carries: "back" },
    ],
  );
  assert.equal(laid.nodes.length, 2);
  assert.ok(laid.width > 0 && laid.height > 0);
});

test("a FlowEdge naming no node is a warning, never a dropped edge", async () => {
  const { layOutFlow } = await import("./components/Flow.js");
  const laid = layOutFlow([{ id: "a", label: "A" }], [{ from: "a", to: "ghost", carries: "nothing" }]);
  assert.equal(laid.edges.length, 0);
  assert.equal(laid.warnings.length, 1);
  assert.ok(laid.warnings[0].includes("ghost"), `the warning must name the unknown node — got: ${laid.warnings[0]}`);
});

// Eight nodes lay out without a single overlapping box.
test("eight nodes lay out with no two boxes overlapping", async () => {
  const { layOutFlow } = await import("./components/Flow.js");
  const ids = ["a", "b", "c", "d", "e", "f", "g", "h"];
  const nodes = ids.map((id) => ({ id, label: id.toUpperCase() }));
  // Three layers, fanning out and back in: the shape that crowds a column.
  const edges = [
    { from: "a", to: "b", carries: "1" },
    { from: "a", to: "c", carries: "2" },
    { from: "a", to: "d", carries: "3" },
    { from: "b", to: "e", carries: "4" },
    { from: "c", to: "f", carries: "5" },
    { from: "d", to: "g", carries: "6" },
    { from: "e", to: "h", carries: "7" },
    { from: "f", to: "h", carries: "8" },
    { from: "g", to: "h", carries: "9" },
  ];
  const laid = layOutFlow(nodes, edges);
  assert.equal(laid.nodes.length, 8);
  for (const a of laid.nodes) {
    for (const b of laid.nodes) {
      if (a === b) continue;
      const apart =
        a.x + laid.nodeWidth <= b.x || b.x + laid.nodeWidth <= a.x || a.y + a.height <= b.y || b.y + b.height <= a.y;
      assert.ok(apart, `${a.id} overlaps ${b.id}`);
    }
  }
});

// The stylesheet, asserted on its text, since `node --test` renders nothing.
test("index.css carries the diagram styles, in theme tokens", () => {
  assert.match(css, /\.cm-seq-lifeline[\s\S]{0,300}var\(--openui-border-default\)/);
  assert.match(css, /\.cm-seq-band\s*\{/);
  assert.match(css, /\.cm-flow-node\s*\{/);
  assert.match(css, /\.cm-diagram-warning[\s\S]{0,400}var\(--openui-text-alert-primary\)/);
});

// The decline shape must be in the fixture: the model says "I was not told" instead of drawing a
// plausible picture.
test("the fixture shows a Sequence, a Flow and the decline callout", () => {
  const doc = readFileSync(join(__dirname, "..", "fixtures", "kitchen-sink.openui-lang"), "utf8");
  assert.match(doc, /=\s*Sequence\(/);
  assert.match(doc, /=\s*SequenceMessage\(/);
  assert.match(doc, /=\s*Flow\(/);
  assert.match(doc, /=\s*FlowNode\(/);
  assert.match(doc, /=\s*FlowEdge\(/);
  assert.match(doc, /=\s*Callout\("warning",[^\n]*not (in the material|stated)/i);
});

// ── Natural size, wrapping, and hover ───────────────────────────────────────
//
// Text decides the pixels: a title wraps to two lines and its column is as wide as the wider line,
// an edge chip's gap is at least its width,
// and the figure renders at exactly that size with `width`/`height` attributes, never a scale
// factor. Wider than the island, the wrapper scrolls.

const OVER_WIDE_NODES = [
  { id: "a", label: "Integration-voi103-104", detail: "the branch under review", tone: "accent" },
  { id: "b", label: "ComprehensionCheck", detail: "gates the merge" },
  { id: "c", label: "Reviewer" },
];
const OVER_WIDE_EDGES = [
  { from: "a", to: "b", carries: "the diff, one file at a time" },
  { from: "b", to: "c", carries: "questions that failed" },
];

test("FlowNode tone is one of the four TaggedItem tones, and defaults to neutral", async () => {
  const { FlowNode } = await import("./components/Flow.js");
  assert.deepEqual(FlowNode.props.parse({ id: "a", label: "A" }), { id: "a", label: "A" });
  for (const tone of ["neutral", "accent", "warning", "good"]) {
    assert.equal(FlowNode.props.parse({ id: "a", label: "A", detail: "d", tone }).tone, tone);
  }
  assert.throws(() => FlowNode.props.parse({ id: "a", label: "A", detail: "d", tone: "loud" }));
  // The default is applied where it is read, not in the schema — an absent
  // tone stays absent so the positional order cannot drift.
  const { layOutFlow } = await import("./components/Flow.js");
  assert.equal(layOutFlow([{ id: "a", label: "A" }], []).nodes[0].tone, "neutral");
});

test("Flow.title is optional — an absent group frame is not an empty one", async () => {
  const { Flow, layOutFlow } = await import("./components/Flow.js");
  assert.deepEqual(Flow.props.parse({ nodes: [], edges: [] }), { nodes: [], edges: [] });
  assert.equal(layOutFlow([{ id: "a", label: "A" }], []).frame, null);
  assert.ok(layOutFlow([{ id: "a", label: "A" }], [], "The merge path").frame);
});

// A trailing optional positional argument is legal here (`TaggedItem(tag, text, tone?)` is called
// both ways), so `detail`, `tone` and `title` are `.optional()`.
test("the new trailing props parse both with and without them", () => {
  const doc = [
    "root = Card([fl, fl2])",
    'fl = Flow([n1, n2], [e1], "The merge path")',
    'n1 = FlowNode("a", "Integration branch", "three commits behind", "accent")',
    'n2 = FlowNode("b", "Reviewer")',
    'e1 = FlowEdge("a", "b", "the diff, one file at a time")',
    "fl2 = Flow([n3, n4], [e2])",
    'n3 = FlowNode("c", "Mill")',
    'n4 = FlowNode("d", "Silo")',
    'e2 = FlowEdge("c", "d", "flour, by the sack")',
  ].join("\n");
  const meta = createDocumentState().setDocument(doc, false);
  assert.deepEqual(meta.errors, []);
  assert.deepEqual(meta.unresolved, []);
});

// ── Never scale up ──────────────────────────────────────────────────────────

test("a Flow is rendered at its natural size, never stretched to a container", async () => {
  const { Flow, layOutFlow } = await import("./components/Flow.js");
  const { renderToStaticMarkup } = await import("react-dom/server");
  const laid = layOutFlow(OVER_WIDE_NODES, OVER_WIDE_EDGES);
  const markup = renderToStaticMarkup(
    React.createElement(Flow.component, {
      props: {
        nodes: OVER_WIDE_NODES.map((props) => ({ props })),
        edges: OVER_WIDE_EDGES.map((props) => ({ props })),
      },
    }),
  );
  assert.match(markup, new RegExp(`width="${laid.width}"`), `the svg must carry its natural width — ${laid.width}`);
  assert.match(markup, new RegExp(`height="${laid.height}"`));
  assert.ok(!markup.includes('preserveAspectRatio="none"'), "a stretched figure is a figure with the wrong type size");
  // And the scroller is what absorbs an over-wide figure, not a scale factor.
  assert.match(markup, /class="cm-diagram-scroll"/);
});

test("a Sequence is rendered at its natural size, never stretched to a container", async () => {
  const { Sequence, layOutSequence } = await import("./components/Sequence.js");
  const { renderToStaticMarkup } = await import("react-dom/server");
  const lanes = ["ComprehensionCheck", "Reviewer", "Integration branch"];
  const messages = [
    { from: "ComprehensionCheck", to: "Reviewer", label: "requests a merge review", duration: "90 s" },
    { from: "Reviewer", to: "Integration branch", label: "approves", duration: "" },
  ];
  const laid = layOutSequence(lanes, messages);
  const markup = renderToStaticMarkup(
    React.createElement(Sequence.component, {
      props: { participants: lanes, messages: messages.map((props) => ({ props })) },
    }),
  );
  assert.match(markup, new RegExp(`width="${laid.width}"`));
  assert.match(markup, new RegExp(`height="${laid.height}"`));
  assert.ok(!markup.includes('preserveAspectRatio="none"'));
  assert.match(markup, /class="cm-diagram-scroll"/);
});

// The natural width is DERIVED from the text, so it must be at least as wide as
// the text demands and no wider than the layout's own parts add up to.
test("the natural width is the text's width, not a design constant", async () => {
  const { layOutFlow, fitTwoLines, TITLE_CHAR_W } = await import("./components/Flow.js");
  const narrow = layOutFlow([{ id: "a", label: "Mill" }], []);
  const wide = layOutFlow([{ id: "a", label: "Integration-voi103-104" }], []);
  assert.ok(wide.width > narrow.width, "a longer title must buy a wider figure, never a smaller type size");
  const fit = fitTwoLines("Integration-voi103-104", TITLE_CHAR_W, 999);
  assert.ok(
    wide.columns[0].width >= fit.width,
    `the column must hold its widest title — column ${wide.columns[0].width}, text ${fit.width}`,
  );
  // ...and the figure is exactly its parts, with nothing padded to a constant.
  const parts = wide.columns.reduce((sum, c) => sum + c.width, 0);
  assert.ok(wide.width >= parts, "the figure is at least its columns");
  assert.ok(wide.width < parts + 200, "and not a fixed canvas the columns float in");
});

// ── Never truncate ──────────────────────────────────────────────────────────

const FORTY_CHAR_INPUTS = [
  "Integration-voi103-104",
  "ComprehensionCheck",
  "requests a merge review then waits",
  "the raw upload, one row per order at a t",
  "Yard stack",
  "a single-word-token-that-cannot-be-split",
];

test("wrapping gives at most two lines and never an ellipsis, up to 40 characters", async () => {
  const { fitTwoLines, CHAR_W } = await import("./components/Flow.js");
  for (const input of FORTY_CHAR_INPUTS) {
    assert.ok(input.length <= 40);
    const fit = fitTwoLines(input, CHAR_W, 120);
    assert.ok(fit.lines.length <= 2, `${input} wrapped to ${fit.lines.length} lines`);
    assert.equal(fit.lines.join(" "), input.trim(), `${input} lost or gained text when it wrapped`);
    for (const line of fit.lines) assert.ok(!line.includes("…"), `${input} was truncated: ${line}`);
  }
});

test("no Flow node title or detail is ever clipped", async () => {
  const { layOutFlow } = await import("./components/Flow.js");
  const laid = layOutFlow(OVER_WIDE_NODES, OVER_WIDE_EDGES);
  for (const node of laid.nodes) {
    for (const line of [...node.titleLines, ...node.detailLines]) {
      assert.ok(!line.includes("…"), `${node.id} was truncated: ${line}`);
    }
    assert.ok(node.titleLines.length <= 2, `${node.id} title wrapped past two lines`);
    assert.ok(node.detailLines.length <= 2, `${node.id} detail wrapped past two lines`);
    assert.equal(node.titleLines.join(" "), node.label);
  }
});

test("no Sequence lane name or message label is ever clipped", async () => {
  const { layOutSequence } = await import("./components/Sequence.js");
  const laid = layOutSequence(
    ["ComprehensionCheck", "Reviewer", "Integration branch"],
    [
      { from: "ComprehensionCheck", to: "Reviewer", label: "requests a merge review", duration: "90 s" },
      { from: "Reviewer", to: "Integration branch", label: "approves and merges it", duration: "6 min" },
    ],
  );
  for (const lane of laid.lanes) {
    assert.ok(lane.lines.length <= 2, `${lane.name} wrapped past two lines`);
    assert.equal(lane.lines.join(" "), lane.name);
    for (const line of lane.lines) assert.ok(!line.includes("…"), `${lane.name} was truncated`);
  }
  for (const row of laid.rows.filter((r) => r.kind === "message")) {
    assert.ok(row.lines.length <= 2, `${row.label} wrapped past two lines`);
    assert.equal(row.lines.join(" "), row.label);
    for (const line of row.lines) assert.ok(!line.includes("…"), `${row.label} was truncated`);
  }
});

// ── Labels sit in the gaps, never over a box ────────────────────────────────
//
// A chip sits in the gap between two columns, sized from its widest chip, so chip and box never
// share an x-range; asserted on the fixture flow and the eight-node case.

function intersects(a, b) {
  return a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height;
}

function assertNoLabelOverANode(laid, what) {
  let checked = 0;
  for (const edge of laid.edges) {
    if (!edge.label) continue;
    for (const node of laid.nodes) {
      checked += 1;
      assert.ok(
        !intersects(edge.label, { x: node.x, y: node.y, width: node.width, height: node.height }),
        `${what}: the label "${edge.carries}" is drawn over the node ${node.id}`,
      );
    }
  }
  assert.ok(checked > 0, `${what}: nothing was checked — the layout returned no labelled edges`);
}

test("no Flow edge label is drawn over a node — the fixture's own flow", async () => {
  const { layOutFlow } = await import("./components/Flow.js");
  // The `portFlow` of fixtures/kitchen-sink.openui-lang, verbatim.
  const nodes = [
    { id: "quay", label: "Quay" },
    { id: "yard", label: "Yard stack", detail: "dry boxes wait here", tone: "accent" },
    { id: "chill", label: "Chilled row" },
    { id: "gate", label: "Gate" },
    { id: "rail", label: "Rail head" },
  ];
  const edges = [
    { from: "quay", to: "yard", carries: "dry boxes" },
    { from: "quay", to: "chill", carries: "boxes still plugged in" },
    { from: "yard", to: "gate", carries: "road-bound boxes" },
    { from: "chill", to: "gate", carries: "chilled, on a genset" },
    { from: "yard", to: "rail", carries: "block-train loads" },
    { from: "gate", to: "customs", carries: "the paperwork" },
  ];
  assertNoLabelOverANode(layOutFlow(nodes, edges, "The quay, end to end"), "the fixture's flow");
});

test("no Flow edge label is drawn over a node — a generated eight-node case", async () => {
  const { layOutFlow } = await import("./components/Flow.js");
  const ids = ["a", "b", "c", "d", "e", "f", "g", "h"];
  const nodes = ids.map((id, i) => ({
    id,
    label: `Stage ${id.toUpperCase()} of the run`,
    detail: i % 2 ? "second line, muted" : "",
    tone: i === 3 ? "accent" : "neutral",
  }));
  const edges = [
    { from: "a", to: "b", carries: "the raw upload, one row per order" },
    { from: "a", to: "c", carries: "a copy for the archive" },
    { from: "a", to: "d", carries: "the rejected rows" },
    { from: "b", to: "e", carries: "normalised rows" },
    { from: "c", to: "f", carries: "the archive manifest" },
    { from: "d", to: "g", carries: "one error report per batch" },
    { from: "e", to: "h", carries: "the day's totals" },
    { from: "f", to: "h", carries: "the manifest checksum" },
    { from: "g", to: "h", carries: "the errors, counted" },
  ];
  assertNoLabelOverANode(layOutFlow(nodes, edges), "eight nodes");
});

test("a Sequence message label never runs past the lanes it spans", async () => {
  const { layOutSequence } = await import("./components/Sequence.js");
  const cases = [
    {
      lanes: ["Ship", "Crane", "Yard", "Truck"],
      messages: [
        { from: "Ship", to: "Crane", label: "hatch open, first box hooked", duration: "" },
        { from: "Crane", to: "Yard", label: "box on the stack", duration: "90 s" },
        { from: "Yard", to: "Yard", label: "restack to reach the chilled row", duration: "6 min" },
        { from: "Yard", to: "Truck", label: "handed to the driver", duration: "" },
      ],
    },
    {
      lanes: ["ComprehensionCheck", "Reviewer", "Integration branch", "Verifier", "Main"],
      messages: Array.from({ length: 8 }, (_, i) => ({
        from: "ComprehensionCheck",
        to: ["Reviewer", "Integration branch", "Verifier", "Main"][i % 4],
        label: `step ${i + 1}: a label long enough to need the room`,
        duration: i % 2 ? "240 ms" : "",
      })),
    },
  ];
  for (const { lanes, messages } of cases) {
    const laid = layOutSequence(lanes, messages);
    for (const row of laid.rows.filter((r) => r.kind === "message" && !r.self)) {
      const from = laid.lanes[row.fromLane].x;
      const to = laid.lanes[row.toLane].x;
      const span = Math.abs(to - from);
      assert.ok(
        row.labelBox.width <= span,
        `"${row.label}" is ${row.labelBox.width} wide in a ${span} gap`,
      );
      assert.ok(row.labelBox.x >= Math.min(from, to) - 0.5, `"${row.label}" starts left of its own lane`);
      assert.ok(row.labelBox.x + row.labelBox.width <= Math.max(from, to) + 0.5, `"${row.label}" runs past its target lane`);
    }
    // Nothing may run off the figure either.
    for (const row of laid.rows.filter((r) => r.kind === "message")) {
      assert.ok(row.labelBox.x + row.labelBox.width <= laid.width, `"${row.label}" runs off the right edge`);
    }
  }
});

// ── The time column ─────────────────────────────────────────────────────────

test("durations parse, and anything unparseable stays a raw string", async () => {
  const { parseDuration, formatDuration } = await import("./components/Sequence.js");
  assert.equal(parseDuration("90 s"), 90);
  assert.equal(parseDuration("6 min"), 360);
  assert.equal(parseDuration("240 ms"), 0.24);
  assert.equal(parseDuration("4 h 20 m"), 4 * 3600 + 20 * 60);
  assert.equal(parseDuration("two days"), null);
  assert.equal(parseDuration("a while"), null);
  assert.equal(parseDuration(""), null);
  assert.equal(formatDuration(450), "7 min 30 s");
  assert.equal(formatDuration(90), "1 min 30 s");
  assert.equal(formatDuration(0.24), "240 ms");
});

test("the time column appears only when a duration exists", async () => {
  const { layOutSequence } = await import("./components/Sequence.js");
  const lanes = ["Press", "Dryer"];
  const silent = layOutSequence(lanes, [{ from: "Press", to: "Dryer", label: "sheets", duration: "" }]);
  assert.equal(silent.timeColumn, null, "no stated wait, no clock — an empty column is a claim of its own");
  const timed = layOutSequence(lanes, [{ from: "Press", to: "Dryer", label: "sheets", duration: "6 h" }]);
  assert.ok(timed.timeColumn, "a stated wait puts the clock on the right");
  assert.ok(timed.width > silent.width, "the column takes real width, it is not painted over the figure");
});

test('cumulative time sums "90 s" then "6 min" to 7 min 30 s', async () => {
  const { layOutSequence } = await import("./components/Sequence.js");
  const laid = layOutSequence(
    ["Crane", "Yard", "Truck"],
    [
      { from: "Crane", to: "Yard", label: "box on the stack", duration: "90 s" },
      { from: "Yard", to: "Truck", label: "handed over", duration: "6 min" },
      { from: "Truck", to: "Truck", label: "waits at the gate", duration: "a while" },
    ],
  );
  const rows = laid.rows.filter((r) => r.kind === "message");
  assert.equal(rows[0].elapsed.seconds, 90);
  assert.equal(rows[0].elapsed.text, "1 min 30 s");
  assert.equal(rows[1].elapsed.seconds, 450);
  assert.equal(rows[1].elapsed.text, "7 min 30 s");
  // Unparseable: shown as given, and the clock does not move.
  assert.equal(rows[2].elapsed.parsed, false);
  assert.equal(rows[2].elapsed.text, "a while");
  assert.equal(rows[2].elapsed.seconds, 450);
});

// ── Hover ───────────────────────────────────────────────────────────────────
//
// `node --test` has no pointer, so this asserts the hooks exist: the dim/light class names and the
// hit areas. The hover itself is hand-checked.

test("the Flow markup carries the hover hooks on nodes, edges and labels", async () => {
  const { Flow } = await import("./components/Flow.js");
  const { renderToStaticMarkup } = await import("react-dom/server");
  const markup = renderToStaticMarkup(
    React.createElement(Flow.component, {
      props: {
        nodes: OVER_WIDE_NODES.map((props) => ({ props })),
        edges: OVER_WIDE_EDGES.map((props) => ({ props })),
        title: "The merge path",
      },
    }),
  );
  assert.match(markup, /class="cm-flow-node-g[^"]*"/, "each node needs its own hover group");
  assert.match(markup, /class="cm-flow-edge-g[^"]*"/, "each edge needs its own hover group");
  assert.match(markup, /class="cm-flow-hit"/, "a thin arrow needs a fat invisible hit area");
  assert.match(markup, /cm-flow-node-accent/, "the accent tone must reach the markup");
  assert.match(markup, /cm-flow-frame/, "a title draws the dashed group frame");
  assert.match(markup, /cm-flow-eyebrow/, "…with a small-caps eyebrow");
  assert.match(markup, /cm-flow-node-detail/, "a detail is the muted second line");
  // The tooltips stay; hover is an addition. They are the island's own tooltip (src/tooltip.js),
  // not an SVG <title>.
  assert.match(markup, /data-cm-tip="Integration-voi103-104 — the branch under review"/);
});

test("the Sequence markup carries the hover hooks on lanes and messages", async () => {
  const { Sequence } = await import("./components/Sequence.js");
  const { renderToStaticMarkup } = await import("react-dom/server");
  const lanes = ["Crane", "Yard", "Truck"];
  const messages = [
    { from: "Crane", to: "Yard", label: "box on the stack", duration: "90 s" },
    { from: "Yard", to: "Truck", label: "handed to the driver", duration: "" },
  ];
  const markup = renderToStaticMarkup(
    React.createElement(Sequence.component, {
      props: { participants: lanes, messages: messages.map((props) => ({ props })) },
    }),
  );
  assert.match(markup, /class="cm-seq-lane-g[^"]*"/, "each lane header needs its own hover group");
  assert.match(markup, /class="cm-seq-msg-g[^"]*"/, "each message needs its own hover group");
  assert.match(markup, /class="cm-seq-hit"/, "a thin arrow needs a fat invisible hit area");
  assert.match(markup, /cm-seq-lane-box/, "a lane header is a box, not a bare word");
  assert.match(markup, /cm-seq-time/, "a stated wait puts a cumulative clock on the right");
  assert.match(markup, /data-cm-tip="box on the stack"/);
});

test("index.css carries the hover and scroll rules, in theme tokens", () => {
  assert.match(css, /\.cm-diagram-scroll[\s\S]{0,200}overflow-x:\s*auto/);
  // The figure carries no width rule: a percentage `max-width` still scales a wide figure down to
  // its column.
  const figure = css.match(/\.cm-seq,\n\.cm-flow \{[^}]*\}/)[0];
  assert.ok(!figure.includes("width"), `the figure must not be sized by its container — got:\n${figure}`);
  assert.match(css, /\.cm-diagram-canvas[\s\S]{0,140}width:\s*max-content/);
  assert.match(css, /\.cm-flow-node-g[\s\S]{0,400}120ms/, "the dim/lift transition is ~120 ms");
  assert.match(css, /\.is-dim\b/, "dimming is a class, not an inline style");
  assert.match(css, /\.cm-flow-node-g\.is-lit[\s\S]{0,300}var\(--cm-accent\)/);
  assert.match(css, /\.cm-seq-lane-box\s*\{/);
  assert.match(css, /\.cm-flow-frame[\s\S]{0,300}stroke-dasharray/);
  // Theme tokens only: no literal colour anywhere in the diagram block.
  const block = css.slice(css.indexOf(".cm-diagram {"));
  assert.ok(!/#[0-9a-fA-F]{3,6}\b/.test(block), "a literal colour in the diagram block would not follow the theme");
});

test("the fixture's quay flow carries a detail, an accent tone and a group title", () => {
  const doc = readFileSync(join(__dirname, "..", "fixtures", "kitchen-sink.openui-lang"), "utf8");
  assert.match(doc, /FlowNode\("[^"]+", "[^"]+", "[^"]+", "accent"\)/, "one node the change touched, in the accent tone");
  assert.match(doc, /portFlow = Flow\(\[[^\]]*\], \[[^\]]*\], "[^"]+"\)/, "the flow needs its group title");
});

test("flattenOnce unwraps [[a, b]] to [a, b] and says so; leaves [a, b] alone", () => {
  const a = { type: "element", typeName: "FlowNode", props: { id: "a", label: "A" } };
  const b = { type: "element", typeName: "FlowNode", props: { id: "b", label: "B" } };
  assert.deepEqual(flattenOnce([[a, b]]), { items: [a, b], flattened: true });
  assert.deepEqual(flattenOnce([a, b]), { items: [a, b], flattened: false });
  assert.deepEqual(flattenOnce(undefined), { items: [], flattened: false });
});

test("a Flow written as Flow([nodes], edges, …) still draws every node and reports the flattening", () => {
  const doc = [
    "root = Card([fig])",
    'fig = Flow([nodes], edges, "Two boxes")',
    "nodes = [a, b]",
    'a = FlowNode("a", "A", "")',
    'b = FlowNode("b", "B", "")',
    "edges = [e1]",
    'e1 = FlowEdge("a", "b", "one thing")',
  ].join("\n");
  const meta = createDocumentState().setDocument(doc, false);
  assert.deepEqual(meta.errors, ["fig: nodes was nested one level and has been flattened"]);
});
