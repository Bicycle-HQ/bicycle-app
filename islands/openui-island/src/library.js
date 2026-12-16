import React from "react";
import { createLibrary, defineComponent } from "@openuidev/react-lang";
import { chatLibrary as openuiChatLibrary } from "./chat-library.js";
import { z } from "zod/v4";
import { Term } from "./components/Term.js";
import { Prose } from "./components/Prose.js";
import { Equation } from "./components/Equation.js";
import { Diff, DiffFinding } from "./components/Diff.js";
import { Stat, Stats } from "./components/Stat.js";
import { TaggedItem } from "./components/TaggedItem.js";
import { ToolCall, ToolResult } from "./components/Tool.js";
// `ListBlock` is rebuilt in its own file: its renderer is React, and this file
// stays free of renderers so Vite, `node --test` and generate-prompt.mjs all
// read the same library. See that file for why the renderer had to be ours.
import { ListBlock } from "./components/ListBlock.js";
import { Sequence, SequenceMessage } from "./components/Sequence.js";
import { Flow, FlowNode, FlowEdge, FlowGroup } from "./components/Flow.js";
import { Loop, Frame } from "./components/Loop.js";
import { Variants } from "./components/Variants.js";
import { Reveal } from "./components/Reveal.js";
import { World, WorldInput, WorldReadout, WorldChart } from "./components/World.js";
import { Timeline, AuthoredTimeline, TimelineStep, TimelineSpan, TimelineEvent, WorkFold } from "./components/Timeline.js";
import { RunStatus } from "./components/RunStatus.js";
import { Synthesis } from "./components/Synthesis.js";
import { Evidence } from "./components/Evidence.js";
import { Video } from "./components/Video.js";
import { QuadrantChart, QuadrantPoint } from "./components/QuadrantChart.js";
import { ParetoChart } from "./components/ParetoChart.js";
import { Chart, ChartSeries, ChartMark } from "./components/Chart.js";
import { withCodeLines } from "./components/CodeLines.js";
import { ChangeMap, ChangeGroup, ChangeCard, ChangeEdge } from "./components/ChangeMap.js";
import { HelperCard, StatusChip, CardControls } from "./components/RunBoard.js";
import { definePart } from "./components/Part.js";
import { withStatementGate } from "./statement-gate.js";

// The island's own component library: everything `openuiChatLibrary` ships, plus
// Term/Prose/Diff/Stat/Stats/TaggedItem/ToolCall/ToolResult,
// plus container components re-defined so their children unions offer ours.
// The parser does not enforce these unions; they feed `library.prompt()`, so a component missing
// from a union is one the model is never told it may use (CONTRACT.md section 8).

/**
 * Re-define a shipped component with extra members in one array-of-union prop, keeping its name,
 * description and renderer.
 * `swap` re-points rebuilt members (see `ListBlock`) at their new `.ref`, so `toJSONSchema()` emits
 * a `$ref` instead of an inlined copy.
 * Key order is preserved, and key order is the positional-argument order (CONTRACT.md section 2).
 */
function offerExtraChildren(component, field, extras, swap = new Map()) {
  const shape = component.props.shape;
  const union = shape[field].element;
  const options = union.options.map((option) => {
    for (const [name, replacement] of swap) {
      if (option === openuiChatLibrary.components[name]?.ref) return replacement;
    }
    return option;
  });
  return defineComponent({
    name: component.name,
    description: component.description,
    component: component.component,
    props: z.object({
      ...shape,
      [field]: z.array(z.union([...options, ...extras])),
    }),
  });
}

/**
 * Re-point a parent's array-of-one-component prop at a rebuilt child. Required: `toJSONSchema()`
 * emits a `$ref` only for the identical `.ref`,
 * and an inlined stale ref makes the parser reject the document. Rebuilding `SectionItem` without
 * `SectionBlock` breaks every SectionBlock.
 */
function pointAt(component, field, element) {
  return defineComponent({
    name: component.name,
    description: component.description,
    component: component.component,
    props: z.object({ ...component.props.shape, [field]: z.array(element.ref) }),
  });
}

/**
 * Wrap a renderer so its element carries `data-block-id="<statement name>"`. Applied to every
 * shipped `@openuidev/react-ui` component; our own components set the id themselves.
 * The original renderer is called as a plain function, so its hooks attach to this wrapper's fiber
 * in the same order.
 * How the id reaches the DOM (`tagBlockElement`): a DOM element takes it as a prop; a provider or
 * one-child fragment passes it to its child;
 * a `forwardRef` component gets it as a prop and as a ref; a plain function or `memo` component is
 * boxed in a `<div>` with the id
 * (not `display: contents`, which has no rectangle for `scrollIntoView`).
 */
const FORWARD_REF = Symbol.for("react.forward_ref");
const CONTEXT = Symbol.for("react.context");
const PROVIDER = Symbol.for("react.provider");
const CONSUMER = Symbol.for("react.consumer");

function setIdRef(blockId, inner) {
  return (node) => {
    if (node && typeof node.setAttribute === "function") node.setAttribute("data-block-id", blockId);
    if (typeof inner === "function") return inner(node);
    if (inner && typeof inner === "object") inner.current = node;
  };
}

function tagBlockElement(element, blockId) {
  if (!React.isValidElement(element) || !blockId) return element;
  const type = element.type;
  if (typeof type === "string") return React.cloneElement(element, { "data-block-id": blockId });
  const kind = type?.$$typeof;
  if (type === React.Fragment || kind === CONTEXT || kind === PROVIDER || kind === CONSUMER) {
    const child = element.props.children;
    if (React.isValidElement(child)) return React.cloneElement(element, {}, tagBlockElement(child, blockId));
  } else if (kind === FORWARD_REF) {
    return React.cloneElement(element, {
      "data-block-id": blockId,
      ref: setIdRef(blockId, element.props.ref),
    });
  }
  return React.createElement("div", { "data-block-id": blockId, className: "cm-block-box" }, element);
}

function withBlockId(component) {
  return {
    ...component,
    component: function BlockIdWrapper(renderProps) {
      const rendered = component.component(renderProps);
      if (rendered == null) return rendered;
      return tagBlockElement(rendered, renderProps.statementId);
    },
  };
}

// Every shipped component, wrapped once. Pure-data children render `null` or never render, so
// `show` falls back to the nearest statement on the page (show.js).
const shipped = Object.fromEntries(
  Object.entries(openuiChatLibrary.components).map(([name, c]) => [name, withBlockId(c)]),
);
// CodeBlock marks the pseudocode line a walk step runs (components/CodeLines.js).
// Its box carries the block id, so it is not wrapped again.
if (openuiChatLibrary.components.CodeBlock) shipped.CodeBlock = withCodeLines(openuiChatLibrary.components.CodeBlock);

// Kept out of every union: Term renders nothing; Stat only lives in a `Stats` row; TaggedItem lives
// in `ListBlock` and ToolResult in `ToolCall`;
// SequenceMessage, FlowNode, FlowEdge, Frame, WorldInput, WorldReadout and QuadrantPoint are leaves
// their own parent reads.
const ours = [
  Prose.ref,
  Equation.ref,
  Diff.ref,
  Stats.ref,
  ToolCall.ref,
  Sequence.ref,
  Flow.ref,
  Loop.ref,
  Variants.ref,
  Reveal.ref,
  World.ref,
  Evidence.ref,
  QuadrantChart.ref,
  ParetoChart.ref,
  Chart.ref,
  Timeline.ref,
];

// `ListBlock` was rebuilt, so every union that held its old ref is re-pointed
// at the new one as it is widened.
const swap = new Map([["ListBlock", ListBlock.ref]]);

// Part (presentation skills) holds what a Card holds: the Card's own
// children union, with the rebuilt ListBlock swapped in, plus ours. It is
// then offered to the Card, so `Card([part1, part2])` is in the prompt.
const cardOptions = shipped.Card.props.shape.children.element.options.map((option) => {
  for (const [name, replacement] of swap) {
    if (option === openuiChatLibrary.components[name]?.ref) return replacement;
  }
  return option;
});
const Part = definePart([...cardOptions, ...ours]);

const Card = offerExtraChildren(shipped.Card, "children", [...ours, Part.ref], swap);
const SectionItem = offerExtraChildren(shipped.SectionItem, "content", ours, swap);
const AccordionItem = offerExtraChildren(shipped.AccordionItem, "content", ours, swap);
const TabItem = offerExtraChildren(shipped.TabItem, "content", ours, swap);

const containers = [
  Card,
  SectionItem,
  AccordionItem,
  TabItem,
  ListBlock,
  pointAt(shipped.SectionBlock, "sections", SectionItem),
  pointAt(shipped.Accordion, "items", AccordionItem),
  pointAt(shipped.Tabs, "items", TabItem),
];
const rebuiltNames = new Set(containers.map((c) => c.name));

export const canvasIslandComponentGroups = [
  ...openuiChatLibrary.componentGroups,
  {
    name: "Sections the voice can name",
    components: ["Part"],
    notes: [
      "- Wrap each section of an answer in Part(anchor, children). anchor is a short lowercase slug (\"the-fix\", \"why-it-broke\") that is unique in the document.",
      "- The voice names a Part's anchor to move the view to it, so give every section a Part and list the Parts in root in reading order.",
      "- A Part draws no heading or frame of its own. Put a CardHeader or a TextContent heading first in its children when the section needs a title.",
      '- Example: root = Card([p1, p2])  p1 = Part("the-change", [h1, d1])  h1 = CardHeader("The change")  p2 = Part("the-risk", [t1])  t1 = TextContent("The retry now runs twice.")',
    ],
  },
  {
    name: "Explanation & Review",
    components: ["Prose", "Term", "Diff", "DiffFinding", "Evidence"],
    notes: [
      "- Prose is TextContent that can explain itself: pass Term references for the words a reader may not know.",
      "- Define each Term as its own statement; a Term is never a child of Card or SectionItem.",
      '- Example: p = Prose("The reranker runs last.", [t1])  t1 = Term("reranker", "Re-scores an already-retrieved shortlist.")',
      "- Diff(file, note, hunk, open?, findings?, mode?) shows ONE unified-diff hunk. Keep `hunk` to the lines that matter and say why in `note`.",
      "- findings is a list of DiffFinding(line, severity, rung, claim, failure, fix), each written as its own statement. line is the NEW-file line number and must be a + or context line of the hunk. severity is high, med or low; rung is 1-5; claim is a few words; failure is one concrete case where the code fails; fix says what to change. Each finding is drawn as a chip at its line, so do not repeat the findings in a list after the Diff.",
      '- mode is "unified" (default) or "split" (old left, new right). Use "split" when the old and the new lines must be read side by side; a narrow island shows it unified.',
      '- Example: d1 = Diff("Sources/Orders/Loader.swift", "The retry now runs on the main queue.", "@@ -40,3 +40,4 @@\\n retry()\\n-queue.async { load() }\\n+load()\\n+log()", true, [f1], "split")  f1 = DiffFinding(41, "high", 3, "blocks the main queue", "A slow disk read freezes the window for the whole load.", "Keep the load on the background queue.")',
      "- Evidence(paths) goes directly under the block it supports and lists the sources it was read from: a file with its line or line range when known, or a web page as its full https:// URL. It draws one muted line of short names; a click opens the file or the page. Cite a repository file with Evidence, never with @OpenUrl: @OpenUrl is for web addresses.",
      '- Example: ev = Evidence(["Sources/Orders/Loader.swift:40-58", "docs/recipes/proofing.md", "https://example.com/docs/proofing"])',
    ],
  },
  {
    name: "Equations",
    components: ["Equation"],
    notes: [
      "- Every equation or formula on an island is one Equation, never a CodeBlock, a TextContent or LaTeX inside Prose. It shows three things in this order: the equation drawn as math, each symbol named in a short list, and one plain sentence saying what it means.",
      "- Equation(latex, symbols, plain, label?). latex is the equation in LaTeX with no $ or \\[ delimiters; copy it from the source when the source gives it. symbols is one string per symbol, \"<symbol in LaTeX>: <what it is, in a few plain words>\", in the order the equation uses them; name every symbol a newcomer would not know. plain is one sentence in everyday words that says what the equation computes or claims, with no symbols. label is the source's own label, such as \"Eq. 3\", when it has one.",
      "- Inside the string every LaTeX backslash is written twice, as in any string here: \\\\frac, never \\frac.",
      '- Example: eq1 = Equation("\\\\bar{x} = \\\\frac{1}{n}\\\\sum_{i=1}^{n} x_i", ["\\\\bar{x}: the average", "n: how many values there are", "x_i: the i-th value"], "Add up all the values and divide by how many there are.", "Eq. 1")',
      "- The voice never reads an equation or its symbols aloud. It says the plain sentence and points at the equation.",
      "- When an example is worked through the equation, put the example's own numbers in a Prose or a Table right after the Equation.",
    ],
  },
  {
    name: "Figures & Tagged rows",
    components: ["Stats", "Stat", "TaggedItem"],
    notes: [
      "- Stats is a row of 2-4 Stat tiles: the few numbers the answer turns on. More than four belongs in a Table.",
      "- Stat is one tile — label, value, optional detail. Its value is a string, so carry the unit with it: \"90 min\", \"12 / 14\", \"98%\".",
      '- Example: row = Stats([s1, s2])  s1 = Stat("Suites run", "14", "2 skipped")  s2 = Stat("Wall clock", "3 min 40 s")',
      "- A Stat is never a child of Card; put it in a Stats.",
      "- TaggedItem is a row inside ListBlock: a short tag (1-2 words) beside one line of text. tone colours the tag only and is one of neutral (default), accent, warning, good.",
      '- Example: list = ListBlock([r1, r2])  r1 = TaggedItem("PASS", "every assertion held", "good")  r2 = TaggedItem("SKIP", "needs a network fixture")',
      "- Use TaggedItem whenever each row carries a verdict, a state or a bucket; use ListItem when a row is a title with detail underneath.",
    ],
  },
  {
    name: "Diagrams the sketch cannot draw",
    components: ["Sequence", "SequenceMessage", "Flow", "FlowNode", "FlowEdge", "FlowGroup"],
    notes: [
      "- Flow draws which parts exist and what moves between them, including the system's overall structure. Sequence draws the same parties in time.",
      "- Sequence is for what happens IN TIME between named parties, and how long each wait is. Lanes run left to right in the order given; messages run top to bottom in the order given; a stated duration is drawn as a span on the lane that waited.",
      '- Example: sq = Sequence(lanes, [m1, m2])  lanes = ["Kitchen", "Pass", "Table"]  m1 = SequenceMessage("Kitchen", "Pass", "plates up", "")  m2 = SequenceMessage("Pass", "Table", "service", "4 min")',
      '- SequenceMessage(from, to, label, duration) — from and to must be spelled exactly as in the participants array. duration carries its unit ("40 ms", "two days") and is "" when the material states no wait; never guess one.',
      '- SequenceMessage(from, to, label, duration, lost) — lost is optional: write true as the fifth argument for a message that never arrives; it is drawn as an arrow that stops half way and ends in a cross. Leave it off for a delivered message.',
      "- Flow is for what MOVES WHERE. Every edge says what travels along it; an arrow that only says two things are connected tells the reader nothing, so name what moves.",
      '- Example: fl = Flow([n1, n2], [e1], "The mill, end to end")  n1 = FlowNode("mill", "Mill", "runs two shifts", "accent")  n2 = FlowNode("silo", "Silo")  e1 = FlowEdge("mill", "silo", "flour, by the sack")',
      "- FlowNode(id, label, detail, tone) and Flow(nodes, edges, title): detail, tone and title are optional and may be left off. detail is a muted second line saying what the box is; tone is neutral (default), accent, warning or good, and the node the change TOUCHED takes accent; title draws a dashed frame naming the whole figure.",
      "- FlowEdge(from, to, carries) names FlowNode ids, not labels. Layout is computed for you: never try to place a node, and there is no coordinate to give.",
      '- FlowNode(id, label, detail, tone, shape) — shape is optional. Use it when the figure is a process with steps and choices: "decision" for a step that asks a question and goes one of several ways, "start" and "end" for where the process begins and stops, "store" for a place data is kept and read back. Leave it off for an ordinary box. To give shape without detail or tone, write "" and null for them.',
      "- The edges out of a decision are its answers: carries is the answer itself (\"yes\", \"no\", \"over the limit\"), drawn as a branch label. When a Loop frame lights one answer, the other answers of that decision are drawn as the branch not taken.",
      '- Example: a = FlowNode("a", "Request in", "", null, "start")  b = FlowNode("b", "Is it cached?", "", null, "decision")  c = FlowNode("c", "Cache", "", null, "store")  d = FlowNode("d", "Compute it")  e = FlowNode("e", "Reply", "", null, "end")  e1 = FlowEdge("a", "b", "the request")  e2 = FlowEdge("b", "c", "yes")  e3 = FlowEdge("b", "d", "no")  e4 = FlowEdge("c", "e", "the stored answer")  e5 = FlowEdge("d", "e", "the new answer")  fc = Flow([a, b, c, d, e], [e1, e2, e3, e4, e5])',
      "- Flow(nodes, edges, title, groups) — groups is optional: FlowGroup regions. Use it when some nodes run together inside one part (one service, one process, one machine), or when the figure crosses a line where trust changes. Every edge that crosses a region's edge is a crossing the reader can see.",
      '- FlowGroup(label, nodes, kind) — nodes lists FlowNode ids, and a node is in one group at most. kind is "boundary" (default) for a part that runs on its own, or "trust" for a trust boundary, drawn as a dashed red line. Leave nodes outside every group when they belong to no part.',
      '- Example: u = FlowNode("u", "Browser")  a = FlowNode("a", "API")  d = FlowNode("d", "Database", "", null, "store")  e1 = FlowEdge("u", "a", "the request")  e2 = FlowEdge("a", "d", "one query")  g1 = FlowGroup("Server side", ["a", "d"], "trust")  fl = Flow([u, a, d], [e1, e2], "", [g1])',
      '- FlowNode(id, label, detail, tone, shape, change) and FlowEdge(from, to, carries, change) — change is optional: "added", "removed", "changed" or "same". Use it when the answer compares two versions of one figure (what was planned and what was built, before and after): mark every node and edge of each version. Each mark has its own glyph and ink, and a key under the figure names them. Leave change off when nothing is compared.',
      "- To compare a plan with what was built, put both versions in one Variants with names [\"Plan\", \"Built\"]: the Plan Flow marks parts as same or removed (planned, then not built), the Built Flow marks them as same, added or changed. Use the same ids in both.",
      '- Example: p1 = FlowNode("a", "Form")  p2 = FlowNode("b", "Check", "", null, null, "removed")  p3 = FlowNode("c", "Save", "", null, "store")  q1 = FlowEdge("a", "b", "the entry", "removed")  q2 = FlowEdge("b", "c", "a clean entry", "removed")  plan = Flow([p1, p2, p3], [q1, q2])  b1 = FlowNode("a", "Form")  b3 = FlowNode("c", "Save", "", null, "store", "changed")  r1 = FlowEdge("a", "c", "the entry, unchecked", "added")  built = Flow([b1, b3], [r1])  vr = Variants("What was planned and what was built", ["Plan", "Built"], [plan, built])',
      "- Draw either one ONLY from parties, messages, durations or movements the material actually states. Where it does not state them, write a Callout(\"warning\", ...) saying what is missing instead — a diagram guesses louder than prose, because nobody double-checks a picture.",
    ],
  },
  {
    name: "Several lanes on one clock",
    components: ["Timeline", "TimelineSpan", "TimelineEvent"],
    notes: [
      "- Timeline is for THINGS ACTING ON ONE CLOCK WITH STATED TIMES: lanes side by side, where the answer is what overlapped, what came just before what, or how long each part took. Usually two or more lanes; one lane is right when the durations are the point. Steps in order with no times are a ListBlock or a Loop; messages between named parties are a Sequence.",
      "- Timeline(items, lanes, unit, title) — items are TimelineSpan and TimelineEvent statements. lanes names the lanes top to bottom. unit is the clock's unit (\"ms\", \"s\", \"min\", \"day\") when the times are numbers, or the time zone (\"UTC\") when the times are clock strings. title is optional.",
      "- Times read from a log, a trace or a schedule are clock strings, written exactly as the source gives them (\"15:56:37\", \"09:05\", \"15:56:37.120\", or an ISO date-time). Then unit names the time zone (\"UTC\"), and the axis reads as a clock. Never pack a clock time into a number such as 155637. One figure uses numbers or clock strings, not both.",
      "- A log, trace or session timeline gets one lane per actor: each person, service, process or agent. Never put everything in one lane.",
      "- TimelineSpan(lane, label, start, end, kind) is a stretch of time; TimelineEvent(lane, label, at, kind) is one moment. lane is spelled exactly as in lanes. kind says what the mark is, not who did it: deploy, config, alert, call, wait, error or neutral (default) for a release going out, a setting changing, a warning firing, a request being made, time spent waiting, a failure, anything else. Leave kind neutral when none fits. Each kind has its own mark; a key under the figure names the kinds when any of deploy, config, alert, error or wait is used.",
      "- A TimelineSpan with end null is still running: it runs to the figure's last time and fades out. Use it for a run the source shows starting and never shows finishing. This needs clock-string times; with number times every span has an end.",
      "- A deploy, config, alert or error event also draws a faint guide down every lane, so the reader can see what the other lanes were doing at that moment.",
      '- Example: s1 = TimelineSpan("Oven", "first batch", 0, 35)  s2 = TimelineSpan("Oven", "cooling", 35, 50, "wait")  e1 = TimelineEvent("Front", "doors open", 30)  e2 = TimelineEvent("Front", "queue past 10", 42, "alert")  s3 = TimelineSpan("Front", "serving", 30, 90)  tl = Timeline([s1, s2, e1, e2, s3], ["Oven", "Front"], "min", "One morning")',
      '- Example: r1 = TimelineSpan("Train 41", "Ashby to Colton", "06:10", "07:02")  r2 = TimelineSpan("Train 41", "held at a signal", "07:02", "07:19", "wait")  r3 = TimelineSpan("Train 41", "Colton to Dale", "07:19", null)  e1 = TimelineEvent("Signal box", "signal fault reported", "06:58", "alert")  e2 = TimelineEvent("Signal box", "fault cleared", "07:17")  e3 = TimelineEvent("Control", "passengers told of the delay", "07:05")  tl = Timeline([r1, r2, r3, e1, e2, e3], ["Train 41", "Signal box", "Control"], "UTC", "Train 41 this morning")',
      "- Place only times the material states. A time nobody measured is a guess drawn as a fact; leave the item out and say so in a Callout(\"warning\", ...).",
    ],
  },
  {
    name: "One figure, played frame by frame",
    components: ["Loop", "Frame"],
    notes: [
      "- Loop plays ONE Flow or Sequence a frame at a time. Use it for elapsed time, for a journey that accumulates time, or for stages in order — where the answer is a sequence of moments and not one picture.",
      "- A loop runs three to eight frames, one idea per frame: each frame lights the one part it is about and says one sentence about that part.",
      "- Draw the figure ONCE as its own statement and name it in the loop's figure array. The figure is NOT listed in root — the loop is. Never write the same Flow twice.",
      '- Frame(caption, litNodes, litEdges, readout, carries) — litNodes are FlowNode ids (a FlowNode statement name such as [n1] also works), or for a Sequence the participant names spelled exactly as in the participants array. litEdges are "from>to" pairs naming FlowEdge ends or SequenceMessage ends; every message running that way lights. Every id must exist in that figure. carries is the thing in flight at that frame, written as data and not as a sentence ("chunk #1, 126 chars", "frame 6, 80 ms"), and "" when nothing moves at that frame.',
      '- Frame(caption, litNodes, litEdges, readout, carries, line) — line is optional: when the same island has a CodeBlock of the process as pseudocode, line is the number of the pseudocode line the frame runs (line 1 is the first), and the CodeBlock marks it as the frame plays. Leave it off when there is no CodeBlock.',
      '- Frame(caption, litNodes, litEdges, readout, carries, line, states) — states is optional and for a Loop over a Sequence: an array with one short string per participant, in the participants order (["CLOSED", "SYN_SENT"]), drawn under each lane header and updated as the frames play. A frame that leaves it off keeps the states of the frame before it. To give states and no carries or line, write "" and null for them: Frame("...", [..], [..], "", "", null, ["CLOSED", "LISTEN"]). When a frame has carries and lights a message, a chip with that text travels along the message from sender to receiver.',
      '- caption is what the person HEARS at that frame, so write one spoken sentence. readout is a short value shown beside it ("t = 48 ms", "3 of 12 rows") and is "" when there is none.',
      "- Nothing plays on its own. The reader presses the speaker button, and that press is what speaks the line; it is the one button an island carries.",
      '- Example: root = Card([lp])  n1 = FlowNode("mill", "Mill")  n2 = FlowNode("silo", "Silo")  n3 = FlowNode("truck", "Truck")  e1 = FlowEdge("mill", "silo", "flour, by the sack")  e2 = FlowEdge("silo", "truck", "pallets")  fl = Flow([n1, n2, n3], [e1, e2], "The mill, end to end")  f1 = Frame("The mill grinds first.", ["mill"], [], "t = 0 min")  f2 = Frame("The flour drops into the silo.", ["silo"], ["mill>silo"], "t = 20 min")  f3 = Frame("The truck takes the pallets out.", ["truck"], ["silo>truck"], "t = 90 min")  lp = Loop("A sack of flour, end to end", [fl], [f1, f2, f3])',
      "- A Loop over a figure the material does not state is the same guess a Flow would be. Where the stages or the timings are not stated, write a Callout(\"warning\", ...) saying so instead.",
    ],
  },
  {
    name: "The same figure, several states",
    components: ["Variants"],
    notes: [
      "- Variants is for SEVERAL WAYS OF DOING ONE THING on the same input, or for the same thing with one part switched off. Use it when the answer is the difference between the states, not any one of them.",
      "- Two to four states, never one and never five. One state is just the figure; five is a gallery nobody switches through.",
      "- Every state is a FULL figure of the same kind — all Flows, all Sequences or all Loops — and they carry the SAME ids and the same participants, so the switch reads as one figure changing rather than as unrelated pictures.",
      "- Write each state ONCE as its own statement and name it only in the figures array. The states are NOT listed in root; the Variants is.",
      "- names labels the states in the same order, one short label per figure: \"cache hit\", \"with the retry\", \"JSON logs\".",
      "- Two Sequences also offer a side-by-side view drawn on one shared time axis, so a wait one of them does not have shows as empty space. Nothing extra to write for it.",
      "- For options that are screens rather than diagrams, a state may be a string of HTML with inline styles and, if a control should work, one inline script; it is drawn as a mockup in a sandboxed frame, 260 px tall, with nothing loaded over the network. All states are then HTML strings.",
      "- choose and chosen are set by Bicycle only, when the states are the options of a question: choose holds the answer words with {label} for the option's name, and chosen names the option already picked. Leave them off.",
      '- Example: root = Card([vr])  h1 = SequenceMessage("Client", "API", "GET /order/7", "")  h2 = SequenceMessage("API", "Cache", "read order:7", "2 ms")  h3 = SequenceMessage("API", "Client", "the order", "")  hit = Sequence(["Client", "API", "Cache", "Database"], [h1, h2, h3])  m1 = SequenceMessage("Client", "API", "GET /order/7", "")  m2 = SequenceMessage("API", "Cache", "read order:7", "2 ms")  m3 = SequenceMessage("API", "Database", "select the row", "180 ms")  m4 = SequenceMessage("API", "Client", "the order", "")  miss = Sequence(["Client", "API", "Cache", "Database"], [m1, m2, m3, m4])  vr = Variants("One order, cached and not", ["cache hit", "cache miss"], [hit, miss])',
      "- A state the material does not state is the same guess a Flow would be. Where only one way is described, draw that one figure on its own and write a Callout(\"warning\", ...) rather than inventing the other state.",
    ],
  },
  {
    name: "Ask first, then show",
    components: ["Reveal"],
    notes: [
      "- Reveal is for a number or an outcome the reader is LIKELY TO HAVE WRONG: a base rate, a tail latency, what a retry really costs. Ask first, reveal after — a reader who is simply shown the right number agrees with it and never says the wrong one they were carrying.",
      "- At most FIVE Reveals in a document, and only where each one asks about a different point the reader is likely to have wrong.",
      "- Reveal(question, choices, answer, why, gated). choices are two to four answers, one of them spelled EXACTLY as answer. why is one line saying why the answer is what it is, said after the reveal.",
      "- gated is a one-element array holding the figure or table that stays hidden until the reader commits: a Flow, Sequence, Loop, Variants, Table or Prose. Write it ONCE as its own statement and name it only here — it is NOT listed in root; the Reveal is.",
      "- The gated block is what makes the answer stick, so make it the thing that EXPLAINS the number rather than a restatement of it.",
      "- Use it only where the material actually states the answer. A question the material does not answer is a guess with a button on it.",
      '- Example: root = Card([rv])  p1 = FlowNode("pool", "1,000 people")  p2 = FlowNode("sick", "10 have it")  p3 = FlowNode("well", "990 do not")  p4 = FlowNode("hits", "10 test positive")  p5 = FlowNode("flags", "50 test positive")  s1 = FlowEdge("pool", "sick", "1 in 100")  s2 = FlowEdge("pool", "well", "99 in 100")  s3 = FlowEdge("sick", "hits", "caught")  s4 = FlowEdge("well", "flags", "wrongly flagged")  counts = Flow([p1, p2, p3, p4, p5], [s1, s2, s3, s4], "1,000 people, tested once")  rv = Reveal("A disease 1 person in 100 has, a test that wrongly flags 5 well people in 100, and your test comes back positive. How likely is it that you have it?", ["About 1 in 2", "About 1 in 6", "About 1 in 20"], "About 1 in 6", "Sixty people test positive and only ten of them have it.", [counts])',
    ],
  },
  {
    name: "A world the reader can drive",
    components: ["World", "WorldInput", "WorldReadout", "WorldChart"],
    notes: [
      "- Choose World for a \"what if\" question when supplied evidence contains a relationship the reader can vary. It may be observed, source-based, or an explicitly illustrative scenario with assumptions shown. Choose from content and evidence, never from a topic name. If no relationship is supported, use prose, a table, or a figure rather than inventing one.",
      "- World(title, inputs, readouts, fn, figure?, leavesOut?, basis?, sources?, assumptions?, summary?, chart?). The formula comes from evidence or is visibly labelled illustrative. Keep the basis, sources, assumptions, essential result, and limits visible.",
      "- basis is observed, sourced or illustrative. observed/sourced require sources; illustrative requires assumptions. Older documents without basis are marked Basis unverified.",
      "- WorldChart(inputID, readoutIDs) samples up to 21 legal points (respecting the declared step) and draws one independently scaled chart per readout, comparing starting settings with current settings. It does not extrapolate beyond the declared range.",
      "- WorldInput(id, label, min, max, step, value, unit) is one slider; WorldReadout(id, label, unit) is one numeric result. IDs must be unique and ranges and steps must be finite and valid.",
      "- leavesOut names what the model does not account for. It is kept as data and is not shown to the reader, so put any limit the reader must see in assumptions or summary.",
      "- Starting values remain visible as a comparison. Reset to starting values returns to declared defaults; changed values are saved by the host and restored only when the function and schema still match.",
      "- figure is an optional one-element array holding a Flow or Sequence written ONCE as its own statement and named only here — it is NOT listed in root; the World is. Anywhere in that figure\u2019s text the token {readoutId} is replaced by the live value and its unit, so the picture moves with the sliders.",
      "- `fn` is a pure JavaScript function body limited to declared inputs and numeric readouts. It runs in a page worker with a 50 ms timeout; a chart sweep evaluates at most 43 additional points in that worker.",
      '- Example: root = Card([w1])  t = WorldInput("trays", "Trays in the oven", 1, 8, 1, 4, "trays")  h = WorldInput("heat", "Temperature", 180, 260, 5, 220, "\u00b0C")  r1 = WorldReadout("loaves", "Loaves an hour", "loaves")  r2 = WorldReadout("bake", "Bake time", "min")  m1 = SequenceMessage("Bench", "Oven", "a tray goes in", "")  m2 = SequenceMessage("Oven", "Rack", "{loaves} an hour come out", "{bake}")  fig = Sequence(["Bench", "Oven", "Rack"], [m1, m2])  w1 = World("One oven, one morning", [t, h], [r1, r2], "const bake = 60 - (i.heat - 180) / 4; return { loaves: i.trays * 60 / bake, bake };", [fig], "proofing time, and the queue at the counter")',
    ],
  },
  {
    name: "Charts the stock set cannot draw",
    components: ["Chart", "ChartSeries", "ChartMark", "QuadrantChart", "QuadrantPoint", "ParetoChart"],
    notes: [
      "- Chart: use when BOTH axes are measured numbers with units: how one quantity changes as another grows, values at real (unevenly spaced) times or sizes, a spread of separate measurements, or a value to read against a threshold. When x is a list of names, use BarChart or LineChart instead.",
      '- Chart(kind, x, y, series, marks?, title?) — kind is "line", "area", "bar" or "scatter". x and y are {label, unit} objects, and may also carry min, max and log: true (for values that span several powers of ten). series is a list of ChartSeries(name, points), where points is a list of [x, y] number pairs; a few hundred points is fine. Give two to four series a name each; they are told apart by ink, dash, marker and a label at the line\'s end.',
      '- ChartMark(axis, value, label) is a labelled reference line: axis "x" is a vertical line at that x, axis "y" a horizontal line at that y. Use it for the one value the answer points at: where a curve bends, a limit, a target.',
      '- Example: s1 = ChartSeries("Oven A", [[1, 12], [2, 22], [4, 41], [8, 63], [16, 71], [32, 74]])  s2 = ChartSeries("Oven B", [[1, 10], [2, 19], [4, 35], [8, 52], [16, 60], [32, 62]])  m1 = ChartMark("x", 16, "levels off at 16")  ch = Chart("line", {label: "Trays", unit: "trays"}, {label: "Output", unit: "loaves/h"}, [s1, s2], [m1])',
      "- A point that is not two numbers is not drawn, and the chart says so under the figure. Plot only values the material states.",
      "- Every chart says what it measures and where its numbers come from, and the time they cover when the material states it, in its title or in the line above it: \"loaves sold per day, from the till records, 1-30 November\", \"wait before triage, from the clinic's intake log, week of 3 March\". Name only a source or a time the material has. When the person asked about one source and the material has another, say which one the chart shows.",
      "- A statistic fits its sample. A percentile (p95, p99) or a mean needs about 20 values or more. With fewer, show the largest value or each value, and say n: four test bakes give four times, not a p99.",
      "- Sample sizes go in the data, not in the labels: BarChart's last argument `counts` holds the n behind each label, and the chart marks a small n itself. Example: BarChart([\"Ward A\", \"Ward B\"], [w], \"grouped\", \"Ward\", \"Wait (min)\", [212, 9]).",
      "- QuadrantChart: use for 2x2 prioritisation, such as effort vs impact, urgent vs important or risk vs reward.",
      "- QuadrantChart(xLabel, yLabel, quadrants, points, xMid?, yMid?) — quadrants names the four regions in the order top-left, top-right, bottom-left, bottom-right. Leave xMid and yMid off unless the material states where the split falls; on a 0-100 scale it falls at 50.",
      "- QuadrantPoint(label, x, y) is one item. Keep labels to two or three words; put the detail in a Table beside the chart.",
      '- Example: q1 = QuadrantPoint("Saved filters", 22, 78)  q2 = QuadrantPoint("Offline mode", 92, 70)  quad = QuadrantChart("Effort", "Impact", ["Quick wins", "Big bets", "Fill-ins", "Money pits"], [q1, q2])',
      "- ParetoChart: use when the question is which few causes account for most of a total, such as defects by cause or revenue by customer.",
      "- ParetoChart(labels, values, xLabel?, yLabel?, threshold?) — the chart sorts the bars itself and draws the running share. threshold defaults to 80; pass 0 to hide it.",
      '- Example: pc = ParetoChart(["Sync failure", "Billing question", "Password reset", "Other"], [210, 148, 62, 31], "Cause", "Tickets")',
      "- Place only items and values the material states. A score the material does not give is a guess drawn as a fact.",
    ],
  },
  {
    name: "Tool activity",
    components: ["ToolCall", "ToolResult"],
    notes: [
      "- Use ToolCall/ToolResult ONLY for work that actually ran: a tool the answer depended on, what it sent, and what came back. Never to narrate reasoning, and never invented.",
      "- ToolCall(id, title, tool, request, [children]) — title is the step in your own words, tool is the tool that ran it, request is the command or JSON it sent.",
      "- children carry a TextContent thought, the step's ToolResult, and a Callout when the step needs a warning. Leave the ToolResult out while a step is still running: a step with no result draws as live.",
      "- ToolResult(content, error, toolName) is only ever a ToolCall child. Pass \"\" for error when the call succeeded and the failure text when it did not.",
      "- Consecutive ToolCall statements read as one trail, so put them in run order.",
      '- Example: c1 = ToolCall("c1", "Ran the parser suite", "run_suite", "swift test --filter Parser", [r1])  r1 = ToolResult("14 passed, 0 failed", "", "run_suite")',
      "- One or two steps is a trail; ten is a log. If the run had many steps, show the ones that changed the answer.",
    ],
  },
];

const libraryComponents = [
  ...Object.values(shipped).filter((c) => !rebuiltNames.has(c.name)),
  ...containers,
  Part,
  Term,
  Prose,
  Equation,
  Diff,
  DiffFinding,
  Stat,
  Stats,
  TaggedItem,
  ToolCall,
  ToolResult,
  Sequence,
  SequenceMessage,
  Flow,
  FlowNode,
  FlowEdge,
  FlowGroup,
  Loop,
  Frame,
  Variants,
  Reveal,
  World,
  WorldInput,
  WorldReadout,
  WorldChart,
  Evidence,
  QuadrantChart,
  QuadrantPoint,
  ParetoChart,
  Chart,
  ChartSeries,
  ChartMark,
  // Canvas-managed: deliberately not offered in the authoring prompt. The
  // native pipeline inserts and later patches one stable media slot.
  Video,
  // The Timeline (rail and lanes). Its rail rows, TimelineStep, are emitted by
  // WorkingDocumentBuilder only and are in WRITTEN_BY_CODE.
  Timeline,
  TimelineSpan,
  TimelineEvent,
  TimelineStep,
  WorkFold,
  RunStatus,
  Synthesis,
  // Written by code only: Work builds the PR change map from the code graph. Kept out of the
  // authoring prompt, since a model-drawn map would guess at calls.
  ChangeMap,
  ChangeGroup,
  ChangeCard,
  ChangeEdge,
  // Written by code only: the agent run's board shows live helper state the author cannot know.
  HelperCard,
  StatusChip,
  CardControls,
];

/**
 * Components the authoring model is never offered. `Library.prompt` lists every component it is
 * given, so the prompt is built from a second library without them.
 */
export const WRITTEN_BY_CODE = new Set([
  "ChangeMap",
  "ChangeGroup",
  "ChangeCard",
  "ChangeEdge",
  // Bicycle inserts the companion video slot itself.
  "Video",
  // WorkingDocumentBuilder writes the working island's rows; the author never does. The prompt
  // shows `AuthoredTimeline`, the lanes form without TimelineStep.
  "TimelineStep",
  "WorkFold",
  "RunStatus",
  "Synthesis",
  // The agent run's board: live helper state.
  "HelperCard",
  "StatusChip",
  "CardControls",
]);

// Every rendered component waits for its statement to finish before it loads a resource
// (statement-gate.js).
export const canvasIslandLibrary = createLibrary({
  root: "Card",
  componentGroups: canvasIslandComponentGroups,
  components: libraryComponents.map(withStatementGate),
});

// The prompt's Timeline is the lanes form only: same name, same renderer,
// and items that leave the code-only TimelineStep out.
const authoringLibrary = createLibrary({
  root: "Card",
  componentGroups: canvasIslandComponentGroups,
  components: libraryComponents
    .filter((c) => !WRITTEN_BY_CODE.has(c.name))
    .map((c) => (c === Timeline ? AuthoredTimeline : c)),
});
canvasIslandLibrary.prompt = (options) => authoringLibrary.prompt(options);

/**
 * A list written one level too deep (`Flow([nodes], edges)` with `nodes` already a list) still
 * reaches the component.
 * lang-core 0.3.2+ prunes data in a component-only slot, which would skip the island's own "has
 * been flattened" error (components/args.js).
 * Each top-level list-of-components prop in the parser's schema also accepts one nested list. The
 * prompt is built from the zod props, so signatures do not change.
 */
function allowNestedComponentLists(schema) {
  const components = new Set(Object.keys(schema.properties ?? {}));
  const componentRef = (s) => typeof s?.$ref === "string" && components.has(s.$ref.split("/").pop());
  const onlyComponents = (s) => componentRef(s) || (Array.isArray(s?.anyOf) && s.anyOf.every(componentRef));
  for (const name of components) {
    for (const prop of Object.values(schema.$defs?.[name]?.properties ?? {})) {
      if (prop?.type === "array" && onlyComponents(prop.items)) {
        prop.items = { anyOf: [prop.items, { type: "array", items: prop.items }] };
      }
    }
  }
  return schema;
}

const buildJSONSchema = canvasIslandLibrary.toJSONSchema;
canvasIslandLibrary.toJSONSchema = () => allowNestedComponentLists(buildJSONSchema());
