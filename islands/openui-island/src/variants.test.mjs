import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { Renderer } from "@openuidev/react-lang";
import { canvasIslandLibrary, canvasIslandComponentGroups } from "./library.js";
import { createDocumentState } from "./document.js";
import { layOutSequence } from "./components/Sequence.js";
import {
  SHARED_SPAN_PX,
  Variants,
  VariantsView,
  figureKind,
  nextTab,
  sequenceSeconds,
  sharedScale,
} from "./components/Variants.js";

// Two to four states of one figure under a switch, and two sequences on one time axis.

const __dirname = dirname(fileURLToPath(import.meta.url));
const CORPORA = readFileSync(join(__dirname, "..", "fixtures", "voi136-bytes-versus-tokens.openui-lang"), "utf8");

const TWO_SEQUENCES = [
  "root = Card([vr])",
  'h1 = SequenceMessage("Client", "API", "GET /order/7", "")',
  'h2 = SequenceMessage("API", "Cache", "read order:7", "2 ms")',
  'h3 = SequenceMessage("API", "Client", "the order", "")',
  'hit = Sequence(["Client", "API", "Cache", "Database"], [h1, h2, h3])',
  'm1 = SequenceMessage("Client", "API", "GET /order/7", "")',
  'm2 = SequenceMessage("API", "Cache", "read order:7", "2 ms")',
  'm3 = SequenceMessage("API", "Database", "select the row", "180 ms")',
  'm4 = SequenceMessage("API", "Client", "the order", "")',
  'miss = Sequence(["Client", "API", "Cache", "Database"], [m1, m2, m3, m4])',
  'vr = Variants("One order, cached and not", ["cache hit", "cache miss"], [hit, miss])',
].join("\n");

/** Every element in a React element tree, depth first. */
function elements(node, out = []) {
  if (Array.isArray(node)) {
    node.forEach((n) => elements(n, out));
  } else if (React.isValidElement(node)) {
    out.push(node);
    elements(node.props.children, out);
  }
  return out;
}

const propOrder = (component) => Object.keys(component.props.shape);

const sequenceElement = (id, messages) => ({
  type: "element",
  typeName: "Sequence",
  statementId: id,
  props: {
    participants: ["Client", "API", "Database"],
    messages: messages.map((m) => ({ props: m })),
  },
});

const flowElement = (id) => ({
  type: "element",
  typeName: "Flow",
  statementId: id,
  props: { nodes: [{ props: { id: "in", label: "In" } }], edges: [] },
});

// ── The statement ───────────────────────────────────────────────────────────

test("Variants prop order is pinned", () => {
  assert.deepEqual(propOrder(Variants), ["title", "names", "figures", "choose", "chosen"]);
});

test("a Variants' figures array offers a Flow, a Sequence, a Loop or an HTML string, and nothing else", async () => {
  const { Flow } = await import("./components/Flow.js");
  const { Sequence } = await import("./components/Sequence.js");
  const { Loop } = await import("./components/Loop.js");
  const options = Variants.props.shape.figures.element.options;
  assert.equal(options.length, 4);
  assert.ok(options.includes(Flow.ref));
  assert.ok(options.includes(Sequence.ref));
  assert.ok(options.includes(Loop.ref));
});

// ── The document ────────────────────────────────────────────────────────────

test("two Sequences under a switch, with the switch alone in root, parse clean", () => {
  const meta = createDocumentState().setDocument(TWO_SEQUENCES, false);
  assert.deepEqual(meta.errors, []);
  assert.deepEqual(meta.unresolved, []);
});

test("the three-corpora fixture parses clean, and holds three Loops under one switch", () => {
  const meta = createDocumentState().setDocument(CORPORA, false, { maxWidth: 560 });
  assert.deepEqual(meta.errors, []);
  assert.deepEqual(meta.unresolved, []);
  assert.equal((CORPORA.match(/^\w+ = Loop\(/gm) ?? []).length, 3);
  assert.equal((CORPORA.match(/^\w+ = Variants\(/gm) ?? []).length, 1);
});

// ── Render errors (the way loopErrors already counts) ───────────────────────

const withVariants = (line, ...extra) =>
  [
    "root = Card([vr])",
    'a1 = FlowNode("in", "In")',
    'a2 = FlowNode("out", "Out")',
    'a3 = FlowEdge("in", "out", "the batch")',
    "fa = Flow([a1, a2], [a3])",
    'b1 = FlowNode("in", "In")',
    'b2 = FlowNode("out", "Out")',
    'b3 = FlowEdge("in", "out", "the batch, retried")',
    "fb = Flow([b1, b2], [b3])",
    ...extra,
    line,
  ].join("\n");

const errorsOf = (doc) => createDocumentState().setDocument(doc, false).errors;

test("a switch with one state is one render error", () => {
  const errors = errorsOf(withVariants('vr = Variants("One way", ["only"], [fa])'));
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /vr/);
  assert.match(errors[0], /two to four states/);
});

test("a switch with five states is one render error", () => {
  const errors = errorsOf(
    withVariants(
      'vr = Variants("Five ways", ["a", "b", "c", "d", "e"], [fa, fb, fc, fd, fe])',
      'c1 = FlowNode("in", "In")',
      "fc = Flow([c1], [])",
      'd1 = FlowNode("in", "In")',
      "fd = Flow([d1], [])",
      'e1 = FlowNode("in", "In")',
      "fe = Flow([e1], [])",
    ),
  );
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /at most four states/);
});

test("one name missing from the switch row is one render error", () => {
  const errors = errorsOf(withVariants('vr = Variants("Two ways", ["only one"], [fa, fb])'));
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /one name per state/);
});

test("states of two different kinds are one render error", () => {
  const errors = errorsOf(
    withVariants(
      'vr = Variants("Mixed", ["flow", "sequence"], [fa, sq])',
      'sm = SequenceMessage("Client", "API", "ask", "")',
      'sq = Sequence(["Client", "API"], [sm])',
    ),
  );
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /same kind of figure/);
});

test("a state that is not a figure at all is one render error", () => {
  const errors = errorsOf(
    withVariants('vr = Variants("Mixed", ["flow", "words"], [fa, tx])', 'tx = TextContent("not a figure")'),
  );
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /Flow, a Sequence, a Loop or an HTML string/);
});

// ── The shared time scale ───────────────────────────────────────────────────

test("sequenceSeconds adds up the waits it can parse and ignores the ones it cannot", () => {
  const seq = sequenceElement("s", [
    { from: "Client", to: "API", label: "ask", duration: "" },
    { from: "API", to: "Database", label: "read", duration: "180 ms" },
    { from: "API", to: "Client", label: "answer", duration: "a while" },
  ]);
  assert.equal(sequenceSeconds(seq), 0.18);
  assert.equal(sequenceSeconds(flowElement("f")), 0);
});

test("sharedScale takes ONE pixels-per-second from the larger total", () => {
  const fast = sequenceElement("hit", [{ from: "API", to: "Database", label: "read", duration: "2 ms" }]);
  const slow = sequenceElement("miss", [{ from: "API", to: "Database", label: "read", duration: "182 ms" }]);
  const shared = sharedScale([fast, slow]);
  assert.deepEqual(shared.totals, [0.002, 0.182]);
  assert.equal(shared.max, 0.182);
  assert.equal(shared.pxPerSecond, SHARED_SPAN_PX / 0.182);
  // The same scale for both is the whole claim: 91 times the wait, 91 times
  // the pixels, so the shorter one is visibly the shorter one.
  assert.equal(shared.pxPerSecond * shared.totals[1], SHARED_SPAN_PX);
});

test("sharedScale falls back to no scale when nothing states a wait", () => {
  const a = sequenceElement("a", [{ from: "Client", to: "API", label: "ask", duration: "" }]);
  const b = sequenceElement("b", [{ from: "Client", to: "API", label: "ask", duration: "" }]);
  assert.deepEqual(sharedScale([a, b]), { totals: [0, 0], max: 0, pxPerSecond: 0 });
  assert.deepEqual(sharedScale([]), { totals: [], max: 0, pxPerSecond: 0 });
});

test("one shared scale draws the longer wait taller, and the figure with no wait shorter", () => {
  const participants = ["Client", "API", "Database"];
  const scale = sharedScale([
    sequenceElement("hit", [{ from: "API", to: "Database", label: "read", duration: "2 ms" }]),
    sequenceElement("miss", [{ from: "API", to: "Database", label: "read", duration: "182 ms" }]),
  ]).pxPerSecond;
  const hit = layOutSequence(participants, [{ from: "API", to: "Database", label: "read", duration: "2 ms" }], { scale });
  const miss = layOutSequence(participants, [{ from: "API", to: "Database", label: "read", duration: "182 ms" }], {
    scale,
  });
  // The larger total fills the shared span; the 2 ms wait is so much smaller
  // that it hits the floor a band cannot go under, and stays there.
  assert.equal(miss.rows[0].band.height, SHARED_SPAN_PX);
  const floor = layOutSequence(participants, [
    { from: "API", to: "Database", label: "read", duration: "2 ms" },
  ]).rows[0].band.height;
  assert.equal(hit.rows[0].band.height, floor);
  assert.ok(miss.rows[0].band.height > hit.rows[0].band.height * 8, "182 ms must dwarf 2 ms on a shared axis");
  assert.ok(miss.height > hit.height, "the figure that waited is the taller figure");
  // With no scale, both use the fixed band height whatever the wait.
  const plain = layOutSequence(participants, [{ from: "API", to: "Database", label: "read", duration: "182 ms" }]);
  assert.equal(plain.rows[0].band.height, floor);
});

// ── The switch ──────────────────────────────────────────────────────────────

test("nextTab walks the switch with the arrow keys and wraps at the ends", () => {
  assert.equal(nextTab(0, "ArrowRight", 3), 1);
  assert.equal(nextTab(2, "ArrowRight", 3), 0);
  assert.equal(nextTab(0, "ArrowLeft", 3), 2);
  assert.equal(nextTab(1, "ArrowLeft", 3), 0);
  assert.equal(nextTab(1, "ArrowDown", 3), 2);
  assert.equal(nextTab(1, "ArrowUp", 3), 0);
  assert.equal(nextTab(1, "Home", 3), 0);
  assert.equal(nextTab(0, "End", 3), 2);
  // Any other key is not the switch's business, so the index does not move.
  assert.equal(nextTab(1, "a", 3), 1);
  assert.equal(nextTab(1, undefined, 3), 1);
  // Out of range in, in range out.
  assert.equal(nextTab(9, "ArrowRight", 3), 0);
  assert.equal(nextTab(0, "ArrowRight", 0), 0);
});

test("figureKind names the three kinds and refuses everything else", () => {
  assert.equal(figureKind(flowElement("f")), "Flow");
  assert.equal(figureKind(sequenceElement("s", [])), "Sequence");
  assert.equal(figureKind({ type: "element", typeName: "Loop", props: {} }), "Loop");
  assert.equal(figureKind({ type: "element", typeName: "TextContent", props: {} }), null);
  assert.equal(figureKind(null), null);
});

test("the tabs are a tablist, the chosen one is selected, and a press asks for the other", () => {
  const chosen = [];
  const view = VariantsView({
    title: "One order, cached and not",
    names: ["cache hit", "cache miss"],
    figures: [flowElement("fa"), flowElement("fb")],
    chosen: 0,
    paired: false,
    onChoose: (i) => chosen.push(i),
    onKey: () => {},
    blockId: "vr",
  });
  const tabs = elements(view).filter((el) => el.props?.role === "tab");
  assert.equal(tabs.length, 2);
  assert.equal(tabs[0].props["aria-selected"], true);
  assert.equal(tabs[1].props["aria-selected"], false);
  // Roving tabindex: one tab stop for the whole switch.
  assert.deepEqual(
    tabs.map((t) => t.props.tabIndex),
    [0, -1],
  );
  assert.ok(elements(view).some((el) => el.props?.role === "tablist"));
  tabs[1].props.onClick({ preventDefault() {} });
  assert.deepEqual(chosen, [1]);
});

test("the unified layout draws two Flows side by side with no tabs; a question keeps its tabs", () => {
  const view = (extra) =>
    elements(
      VariantsView({ title: "t", names: ["before", "after"], figures: [flowElement("a"), flowElement("b")], chosen: 0, paired: true, onChoose: () => {}, onKey: () => {}, blockId: "vr", ...extra }),
    );
  const unified = view({});
  assert.equal(unified.filter((el) => el.props?.className === "cm-variants-pane").length, 2);
  assert.equal(unified.filter((el) => el.props?.role === "tab").length, 0);
  const question = view({ onPick: () => {} });
  assert.equal(question.filter((el) => el.props?.role === "tab").length, 2);
});

// ── The rendered block ──────────────────────────────────────────────────────

test("a Variants draws one figure, the switch above it, and the chosen name in data-variant", () => {
  const markup = renderToStaticMarkup(
    React.createElement(Renderer, { response: TWO_SEQUENCES, library: canvasIslandLibrary, isStreaming: false }),
  );
  assert.match(markup, /data-block-id="vr"/);
  assert.match(markup, /data-variant="cache hit"/);
  assert.match(markup, /role="tablist"/);
  assert.match(markup, /cache miss/);
  // The chosen figure only, and it keeps its own statement id.
  assert.match(markup, /data-block-id="hit"/);
  assert.ok(!/data-block-id="miss"/.test(markup), "the unchosen state is not drawn");
  assert.ok(!/select the row/.test(markup), "the unchosen state's messages are not drawn");
});

test("the paired view draws BOTH sequences, each keeping its own block id", () => {
  const markup = renderToStaticMarkup(
    React.createElement(VariantsView, {
      title: "One order, cached and not",
      names: ["cache hit", "cache miss"],
      figures: [
        sequenceElement("hit", [{ from: "API", to: "Database", label: "read", duration: "2 ms" }]),
        sequenceElement("miss", [{ from: "API", to: "Database", label: "read", duration: "182 ms" }]),
      ],
      chosen: 0,
      paired: true,
      onChoose: () => {},
      onKey: () => {},
        blockId: "vr",
    }),
  );
  assert.match(markup, /data-block-id="hit"/);
  assert.match(markup, /data-block-id="miss"/);
  assert.ok(!/role="tab"/.test(markup), "the unified layout has no tabs");
});

test("a Loop under a switch keeps its own speaker button and its own player", () => {
  const markup = renderToStaticMarkup(
    React.createElement(Renderer, { response: CORPORA, library: canvasIslandLibrary, isStreaming: false }),
  );
  assert.match(markup, /data-block-id="corpora"/);
  assert.match(markup, /data-variant="English prose"/);
  // One loop on screen, so one speaker button and one scrubber.
  assert.equal((markup.match(/cm-loop-play"/g) ?? []).length, 1);
  assert.equal((markup.match(/aria-label="frame"/g) ?? []).length, 1);
  assert.match(markup, /A megabyte of ordinary prose goes in\./);
  // Three tabs, and the other two corpora are not drawn.
  assert.equal((markup.match(/role="tab"/g) ?? []).length, 3);
  assert.ok(!/A megabyte of source goes in/.test(markup), "the unchosen state is not drawn");
});

// ── The catalogue the author model reads ────────────────────────────────────

test("the model-facing groups brief the model on Variants", () => {
  const group = canvasIslandComponentGroups.find((g) => g.components.includes("Variants"));
  assert.ok(group, "componentGroups must carry a group that names Variants");
  const notes = group.notes.join("\n");
  assert.match(notes, /two to four/i);
  assert.match(notes, /SAME ids/);
  assert.match(notes, /NOT listed in root/i);
  assert.match(notes, /side.by.side/i);
  assert.match(notes, /Variants\("/);
  assert.match(notes, /cache hit/);
  assert.match(notes, /cache miss/);
});

test("a Variants written with a nested figures array still draws its states", () => {
  // The component flattens `props.figures` too, so no state is blank.
  const doc = [
    "root = Card([vr])",
    'a1 = FlowNode("in", "In")',
    'a2 = FlowNode("out", "Out")',
    'ae = FlowEdge("in", "out", "the raw upload")',
    "alpha = Flow([a1, a2], [ae])",
    'b1 = FlowNode("in", "In")',
    'b2 = FlowNode("cache", "Cache")',
    'be = FlowEdge("in", "cache", "the raw upload")',
    "beta = Flow([b1, b2], [be])",
    "states = [alpha, beta]",
    'vr = Variants("Two ways", ["with", "without"], [states])',
  ].join("\n");
  const meta = createDocumentState().setDocument(doc, false);
  assert.ok(
    meta.errors.includes("vr: figures was nested one level and has been flattened"),
    `got: ${JSON.stringify(meta.errors)}`,
  );
  assert.deepEqual(meta.errors, ["vr: figures was nested one level and has been flattened"]);
  const markup = renderToStaticMarkup(
    React.createElement(Renderer, { response: doc, library: canvasIslandLibrary, isStreaming: false }),
  );
  assert.match(markup, /data-block-id="alpha"/);
  assert.match(markup, /data-variant="with"/);
  assert.match(markup, /without/);
});

test("side by side, a pane whose figure is already titled with its name shows the name once", () => {
  const titled = { ...flowElement("a"), props: { ...flowElement("a").props, title: "Before" } };
  const view = elements(
    VariantsView({ title: "t", names: ["Before", "After"], figures: [titled, flowElement("b")], chosen: 0, paired: true, blockId: "vr" }),
  );
  const names = view.filter((el) => el.props?.className === "cm-variants-pane-name").map((el) => el.props.children);
  assert.deepEqual(names, ["After"]);
});

test("side by side, only the pane Ada is walking is marked", () => {
  const view = elements(
    VariantsView({ title: "t", names: ["Before", "After"], figures: [flowElement("a"), flowElement("b")], chosen: 0, walking: 1, paired: true, blockId: "vr" }),
  );
  const panes = view.filter((el) => String(el.props?.className ?? "").startsWith("cm-variants-pane ") || el.props?.className === "cm-variants-pane");
  assert.deepEqual(panes.map((el) => el.props.className.includes("cm-variants-pane-walking")), [false, true]);
});
