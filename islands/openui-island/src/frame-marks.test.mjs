// Run with: node --test src/frame-marks.test.mjs
//
// Answer marks on a paused Loop frame: the reducer, the clear rules, the readout split, the label
// chip placement, and the rendered marks.
import test from "node:test";
import assert from "node:assert/strict";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import {
  MARK_FRAME_EVENT,
  CLEAR_FRAME_MARKS_EVENT,
  MARK_CAP_MS,
  normaliseMark,
  applyFrameMark,
  clearFrameMarks,
  markForFrame,
  markExpired,
  readoutParts,
  markSets,
  labelChipBox,
  listenForFrameMarks,
} from "./frame-marks.js";
import { LABEL_MAX, cleanLabel } from "../../shared/mark-label.js";
import { LoopView, hostMarks } from "./components/Loop.js";

const wire = (fields = {}) => ({
  v: 1,
  type: "markFrame",
  statementID: "lp",
  frame: 2,
  nodes: ["C"],
  edges: [],
  readouts: [],
  carries: false,
  style: "answer",
  label: null,
  lifetime: "untilResume",
  adds: false,
  ...fields,
});

// ── The label ───────────────────────────────────────────────────────────────

test("a label is trimmed, collapsed, and at most 40 characters; longer is dropped", () => {
  assert.equal(LABEL_MAX, 40);
  assert.equal(cleanLabel("  queued from A,\n distance 1 "), "queued from A, distance 1");
  assert.equal(cleanLabel("x".repeat(40)), "x".repeat(40));
  assert.equal(cleanLabel("x".repeat(41)), null);
  assert.equal(cleanLabel(""), null);
  assert.equal(cleanLabel("   "), null);
  assert.equal(cleanLabel(null), null);
  assert.equal(cleanLabel(7), null);
});

// ── The wire message ────────────────────────────────────────────────────────

test("normaliseMark reads the wire message into sets", () => {
  const mark = normaliseMark(
    wire({ nodes: ["C", " D ", ""], edges: [" A > C "], readouts: ["queue"], carries: true, label: " queued from A " }),
    1000,
  );
  assert.equal(mark.statementID, "lp");
  assert.equal(mark.frame, 2);
  assert.deepEqual(mark.nodes, new Set(["C", "D"]));
  assert.deepEqual(mark.edges, new Set(["A>C"]));
  assert.deepEqual(mark.readouts, new Set(["queue"]));
  assert.equal(mark.carries, true);
  assert.equal(mark.style, "answer");
  assert.equal(mark.label, "queued from A");
  assert.deepEqual(mark.labelAt, { kind: "node", id: "C" });
  assert.equal(mark.lifetime, "untilResume");
  assert.equal(mark.adds, false);
  assert.equal(mark.at, 1000);
});

test("normaliseMark refuses a message with no statement or no whole frame", () => {
  assert.equal(normaliseMark(null), null);
  assert.equal(normaliseMark(wire({ statementID: "" })), null);
  assert.equal(normaliseMark(wire({ frame: -1 })), null);
  assert.equal(normaliseMark(wire({ frame: 1.5 })), null);
  assert.equal(normaliseMark(wire({ frame: "x" })), null);
});

test("normaliseMark defaults: unknown style is answer, unknown lifetime is untilNextReply, missing lists are empty", () => {
  const mark = normaliseMark({ statementID: "lp", frame: 0, style: "loud", lifetime: "forever" });
  assert.equal(mark.style, "answer");
  assert.equal(mark.lifetime, "untilNextReply");
  assert.equal(mark.nodes.size + mark.edges.size + mark.readouts.size, 0);
  assert.equal(mark.carries, false);
  assert.equal(mark.label, null);
  assert.equal(mark.labelAt, null);
});

test("the label sits at the first element of its mark: node, then edge, then readout, then carries", () => {
  assert.deepEqual(normaliseMark(wire({ nodes: [], edges: ["A>C"], label: "l" })).labelAt, { kind: "edge", id: "A>C" });
  assert.deepEqual(normaliseMark(wire({ nodes: [], readouts: ["queue"], label: "l" })).labelAt, {
    kind: "readout",
    id: "queue",
  });
  assert.deepEqual(normaliseMark(wire({ nodes: [], carries: true, label: "l" })).labelAt, { kind: "carries", id: "" });
  // A label with nothing to sit beside is dropped.
  assert.equal(normaliseMark(wire({ nodes: [], label: "l" })).label, null);
});

// ── The reducer ─────────────────────────────────────────────────────────────

test("a mark for another loop leaves the state as it was", () => {
  const current = applyFrameMark(null, wire(), { blockId: "lp", index: 2 });
  assert.equal(applyFrameMark(current, wire({ statementID: "other" }), { blockId: "lp", index: 2 }), current);
});

test("a mark for a frame the loop is not on is dropped", () => {
  assert.equal(applyFrameMark(null, wire({ frame: 3 }), { blockId: "lp", index: 2 }), null);
  const current = applyFrameMark(null, wire(), { blockId: "lp", index: 2 });
  assert.equal(applyFrameMark(current, wire({ frame: 1, nodes: ["B"] }), { blockId: "lp", index: 2 }), current);
});

test("adds keeps C lit while D lights; a mark without adds replaces", () => {
  const where = { blockId: "lp", index: 2 };
  const c = applyFrameMark(null, wire({ nodes: ["C"] }), where);
  const cd = applyFrameMark(c, wire({ nodes: ["D"], edges: ["A>D"], adds: true, label: "queued from A, distance 1" }), where);
  assert.deepEqual(cd.nodes, new Set(["C", "D"]));
  assert.deepEqual(cd.edges, new Set(["A>D"]));
  assert.equal(cd.label, "queued from A, distance 1");
  assert.deepEqual(cd.labelAt, { kind: "node", id: "D" });
  // A later add without a label keeps the label where it was.
  const cde = applyFrameMark(cd, wire({ nodes: ["E"], adds: true }), where);
  assert.equal(cde.label, "queued from A, distance 1");
  assert.deepEqual(cde.labelAt, { kind: "node", id: "D" });
  assert.deepEqual(cde.nodes, new Set(["C", "D", "E"]));
  // Without adds the set starts over.
  const b = applyFrameMark(cde, wire({ nodes: ["B"] }), where);
  assert.deepEqual(b.nodes, new Set(["B"]));
  assert.equal(b.label, null);
});

test("adds with nothing on screen is the first mark", () => {
  const mark = applyFrameMark(null, wire({ adds: true, nodes: ["D"] }), { blockId: "lp", index: 2 });
  assert.deepEqual(mark.nodes, new Set(["D"]));
});

test("a mark that is not a whole message changes nothing", () => {
  const current = applyFrameMark(null, wire(), { blockId: "lp", index: 2 });
  assert.equal(applyFrameMark(current, { statementID: "lp" }, { blockId: "lp", index: 2 }), current);
});

// ── The clear rules ─────────────────────────────────────────────────────────

test("clearFrameMarks: null clears every loop, its own id clears it, another id does not", () => {
  const current = applyFrameMark(null, wire(), { blockId: "lp", index: 2 });
  assert.equal(clearFrameMarks(current, { statementID: null }, "lp"), null);
  assert.equal(clearFrameMarks(current, {}, "lp"), null);
  assert.equal(clearFrameMarks(current, undefined, "lp"), null);
  assert.equal(clearFrameMarks(current, { statementID: "lp" }, "lp"), null);
  assert.equal(clearFrameMarks(current, { statementID: "other" }, "lp"), current);
});

test("a mark is cleared when the loop moves to another frame", () => {
  const current = applyFrameMark(null, wire(), { blockId: "lp", index: 2 });
  assert.equal(markForFrame(current, 2), current);
  assert.equal(markForFrame(current, 3), null);
  assert.equal(markForFrame(current, 1), null);
  assert.equal(markForFrame(null, 2), null);
});

test("a mark lasts at most 60 s from its latest message", () => {
  assert.equal(MARK_CAP_MS, 60000);
  const first = applyFrameMark(null, wire(), { blockId: "lp", index: 2, now: 0 });
  assert.equal(markExpired(first, 59999), false);
  assert.equal(markExpired(first, 60000), true);
  const added = applyFrameMark(first, wire({ adds: true, nodes: ["D"] }), { blockId: "lp", index: 2, now: 30000 });
  assert.equal(markExpired(added, 60000), false);
  assert.equal(markExpired(null, 1e9), false);
});

test("listenForFrameMarks routes mark and clear events for its own loop only", () => {
  const listeners = new Map();
  const target = {
    addEventListener: (name, fn) => listeners.set(name, fn),
    removeEventListener: (name) => listeners.delete(name),
  };
  const seen = [];
  const off = listenForFrameMarks(target, "lp", {
    onMark: (detail) => seen.push(["mark", detail.nodes]),
    onClear: () => seen.push(["clear"]),
  });
  assert.equal(MARK_FRAME_EVENT, "cm-loop-mark");
  assert.equal(CLEAR_FRAME_MARKS_EVENT, "cm-loop-mark-clear");
  listeners.get(MARK_FRAME_EVENT)({ detail: wire({ statementID: "other" }) });
  listeners.get(MARK_FRAME_EVENT)({ detail: wire() });
  listeners.get(CLEAR_FRAME_MARKS_EVENT)({ detail: { statementID: "other" } });
  listeners.get(CLEAR_FRAME_MARKS_EVENT)({ detail: { statementID: null } });
  listeners.get(CLEAR_FRAME_MARKS_EVENT)({ detail: { statementID: "lp" } });
  assert.deepEqual(seen, [["mark", ["C"]], ["clear"], ["clear"]]);
  off();
  assert.equal(listeners.size, 0);
});

// ── Readout parts ───────────────────────────────────────────────────────────

test("a readout splits on the middle dot; a part's name is the text before its colon", () => {
  assert.deepEqual(readoutParts("queue: B, C · visited: A"), [
    { name: "queue", text: "queue: B, C" },
    { name: "visited", text: "visited: A" },
  ]);
  assert.deepEqual(readoutParts("t = 48 ms"), [{ name: "t = 48 ms", text: "t = 48 ms" }]);
  assert.deepEqual(readoutParts(""), []);
  assert.deepEqual(readoutParts(" a: 1 ·  · b "), [
    { name: "a", text: "a: 1" },
    { name: "b", text: "b" },
  ]);
});

// ── Resolving a mark against the frame ──────────────────────────────────────

const flowElement = {
  type: "element",
  typeName: "Flow",
  statementId: "fl",
  props: {
    nodes: [{ props: { id: "A", label: "A" } }, { props: { id: "C", label: "C" } }, { props: { id: "D", label: "D" } }],
    edges: [{ props: { from: "A", to: "C", carries: "" } }, { props: { from: "A", to: "D", carries: "" } }],
  },
};

const frames = [
  { caption: "Start at A.", litNodes: ["A"], litEdges: [], readout: "queue: A" },
  { caption: "Visit A.", litNodes: ["A"], litEdges: [], readout: "queue: C, D · visited: A", carries: "A" },
  { caption: "C is next.", litNodes: ["C"], litEdges: ["A>C"], readout: "queue: C, D · visited: A", carries: "dist 1" },
];

test("markSets resolves a mark against the figure and the frame, and names what it could not", () => {
  const mark = normaliseMark(wire({ nodes: ["C", "Z"], edges: ["A>D", "C>Z"], readouts: ["queue", "depth"], carries: true }));
  const sets = markSets(mark, { nodes: ["A", "C", "D"], edges: ["A>C", "A>D"] }, frames[2]);
  assert.deepEqual(sets.nodes, new Set(["C"]));
  assert.deepEqual(sets.edges, new Set(["A>D"]));
  assert.deepEqual(sets.readouts, new Set(["queue"]));
  assert.equal(sets.carries, true);
  assert.deepEqual(sets.unknown, [
    "the answer points at Z, which the figure does not have",
    "the answer points at C>Z, which the figure does not have",
    "the answer points at the readout depth, which this frame does not show",
  ]);
});

test("markSets: carries on a frame with no carries is unknown", () => {
  const mark = normaliseMark(wire({ nodes: [], carries: true }));
  const sets = markSets(mark, { nodes: [], edges: [] }, frames[0]);
  assert.equal(sets.carries, false);
  assert.deepEqual(sets.unknown, ["the answer points at what is in flight, and nothing is in flight in this frame"]);
});

test("markSets: a label whose element is unknown moves to the first known one, or is dropped", () => {
  const mark = normaliseMark(wire({ nodes: ["Z", "C"], label: "here" }));
  const sets = markSets(mark, { nodes: ["A", "C", "D"], edges: [] }, frames[2]);
  assert.deepEqual(sets.labelAt, { kind: "node", id: "C" });
  assert.equal(sets.label, "here");
  const none = markSets(normaliseMark(wire({ nodes: ["Z"], label: "here" })), { nodes: ["A"], edges: [] }, frames[2]);
  assert.equal(none.label, null);
  assert.equal(none.labelAt, null);
});

// ── The label chip's place ──────────────────────────────────────────────────

test("the label chip sits above its element, inside the figure", () => {
  const box = labelChipBox({ x: 100, y: 60, width: 80, height: 30 }, "queued from A", 400, 200);
  assert.ok(box.y + box.height <= 60, `chip should end above the node: ${JSON.stringify(box)}`);
  assert.equal(box.x, 100);
  assert.ok(box.width > 0 && box.height > 0);
});

test("the label chip goes under an element at the top, and never past the figure's edges", () => {
  const top = labelChipBox({ x: 10, y: 2, width: 80, height: 30 }, "queued from A", 400, 200);
  assert.ok(top.y >= 32, `chip should be under the node: ${JSON.stringify(top)}`);
  const right = labelChipBox({ x: 380, y: 100, width: 20, height: 20 }, "a long label of thirty-six chars...", 400, 200);
  assert.ok(right.x + right.width <= 400, `chip should stay inside: ${JSON.stringify(right)}`);
  assert.ok(right.x >= 0);
});

// ── The rendered marks ──────────────────────────────────────────────────────

const view = (mark, extra = {}) =>
  renderToStaticMarkup(
    React.createElement(LoopView, {
      title: "BFS",
      figure: flowElement,
      frames,
      index: 2,
      playing: false,
      played: true,
      blockId: "lp",
      mark,
      ...extra,
    }),
  );

test("a marked node and edge carry the mark class and its ring; nothing else does", () => {
  const html = view(normaliseMark(wire({ nodes: ["D"], edges: ["A>D"] })));
  assert.equal((html.match(/cm-loop-mark-ring/g) ?? []).length, 2, html);
  assert.match(html, /cm-flow-node-g[^"]*is-marked/);
  assert.match(html, /cm-flow-edge-g[^"]*is-marked/);
  assert.match(html, /data-mark-style="answer"/);
});

test("the label chip is drawn once, in the figure, with its text", () => {
  const html = view(normaliseMark(wire({ nodes: ["D"], label: "queued from A, distance 1" })));
  assert.equal((html.match(/cm-loop-mark-label/g) ?? []).length, 1, html);
  assert.match(html, />queued from A, distance 1</);
});

test("a marked readout part and the carries chip are ringed, the label beside the readout", () => {
  const html = view(normaliseMark(wire({ nodes: [], readouts: ["queue"], carries: true, label: "two waiting" })));
  assert.match(html, /cm-loop-readout-part is-marked[^>]*>queue: C, D</);
  assert.match(html, /cm-loop-readout-part"[^>]*>visited: A</);
  assert.match(html, /cm-loop-carries is-marked/);
  assert.match(html, /cm-loop-mark-label[^>]*>two waiting</);
});

test("no mark draws the loop exactly as before", () => {
  const html = view(null);
  assert.ok(!/is-marked|cm-loop-mark/.test(html), html);
  assert.match(html, /cm-loop-readout[^>]*>queue: C, D · visited: A</);
});

test("a mark for another frame is not drawn", () => {
  const html = view(normaliseMark(wire({ frame: 1, nodes: ["D"] })));
  assert.ok(!/is-marked/.test(html), html);
});

test("an id the figure does not have is said under the figure", () => {
  const html = view(normaliseMark(wire({ nodes: ["Z"] })));
  assert.match(html, /the answer points at Z, which the figure does not have/);
});

test("a Sequence figure rings the named participant and message", () => {
  const sequenceElement = {
    type: "element",
    typeName: "Sequence",
    statementId: "sq",
    props: {
      participants: ["Kitchen", "Pass", "Table"],
      messages: [
        { props: { from: "Kitchen", to: "Pass", label: "plates up", duration: "" } },
        { props: { from: "Pass", to: "Table", label: "service", duration: "" } },
      ],
    },
  };
  const html = renderToStaticMarkup(
    React.createElement(LoopView, {
      title: "Service",
      figure: sequenceElement,
      frames: [{ caption: "Plates go up.", litNodes: ["Kitchen"], litEdges: ["Kitchen>Pass"], readout: "" }],
      index: 0,
      blockId: "lp",
      mark: normaliseMark(wire({ frame: 0, nodes: ["Pass"], edges: ["Pass>Table"], label: "waits here" })),
    }),
  );
  assert.match(html, /cm-seq-lane-g[^"]*is-marked/);
  assert.match(html, /cm-seq-msg-g[^"]*is-marked/);
  assert.equal((html.match(/cm-loop-mark-label/g) ?? []).length, 1, html);
  assert.match(html, />waits here</);
});

test("hostMarks is the page's copy, so a remounted loop keeps its marks", () => {
  assert.ok(hostMarks instanceof Map);
});
