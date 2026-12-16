import test from "node:test";
import assert from "node:assert/strict";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { layOutFlow, FlowFigure, flowGeometryWarnings } from "./components/Flow.js";
import { createDocumentState } from "./document.js";
import { CYCLIC_DOC, flowOf } from "./flow-fixture.mjs";

// A figure wider than the island wraps its columns into rows; it is never wider than the island and
// never an empty frame.

const intersects = (a, b) => a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height;

function assertInside(laid, what) {
  for (const node of laid.nodes) {
    assert.ok(node.x >= 0 && node.x + node.width <= laid.width, `${what}: ${node.id} runs past the width`);
    assert.ok(node.y >= 0 && node.y + node.height <= laid.height, `${what}: ${node.id} runs past the height`);
  }
  for (const edge of laid.edges) {
    if (!edge.label) continue;
    const l = edge.label;
    assert.ok(l.x >= 0 && l.x + l.width <= laid.width, `${what}: the chip "${edge.carries}" runs past the width`);
    assert.ok(l.y >= 0 && l.y + l.height <= laid.height, `${what}: the chip "${edge.carries}" runs past the height`);
    for (const node of laid.nodes) {
      assert.ok(!intersects(l, node), `${what}: the chip "${edge.carries}" is drawn over ${node.id}`);
    }
  }
}

for (const maxWidth of [700, 560, 400]) {
  test(`the hand-run flow wraps into rows that fit ${maxWidth} px`, () => {
    const { nodes, edges, title } = flowOf(CYCLIC_DOC);
    const natural = layOutFlow(nodes, edges, title);
    assert.ok(natural.width > maxWidth, "the fixture must be wider than the island to prove anything");
    const laid = layOutFlow(nodes, edges, title, { maxWidth });
    assert.ok(laid.width <= maxWidth, `figure is ${laid.width} px wide for a ${maxWidth} px island`);
    assert.ok(laid.bands.length >= 2, "an over-wide figure wraps into more than one row");
    assert.equal(laid.nodes.length, 11);
    assertInside(laid, `${maxWidth} px`);
    assert.deepEqual(laid.warnings, []);
    assert.deepEqual(flowGeometryWarnings(laid), []);
  });
}

test("a flow that already fits is laid out exactly as without a width", () => {
  const nodes = [
    { id: "quay", label: "Quay" },
    { id: "yard", label: "Yard stack", detail: "dry boxes wait here", tone: "accent" },
    { id: "gate", label: "Gate" },
  ];
  const edges = [
    { from: "quay", to: "yard", carries: "dry boxes" },
    { from: "yard", to: "gate", carries: "road-bound boxes" },
  ];
  const free = layOutFlow(nodes, edges, "The quay");
  const fitted = layOutFlow(nodes, edges, "The quay", { maxWidth: 900 });
  assert.equal(fitted.bands.length, 1);
  assert.deepEqual(
    fitted.nodes.map((n) => [n.id, n.x, n.y]),
    free.nodes.map((n) => [n.id, n.x, n.y]),
  );
  assert.equal(fitted.width, free.width);
  assert.equal(fitted.height, free.height);
});

test("an edge that crosses rows turns through the gap between them, its chip off every box", () => {
  const ids = ["a", "b", "c", "d"];
  const nodes = ids.map((id) => ({ id, label: `Stage ${id.toUpperCase()} of the run` }));
  const edges = [
    { from: "a", to: "b", carries: "the raw upload" },
    { from: "b", to: "c", carries: "normalised rows" },
    { from: "c", to: "d", carries: "the day's totals" },
  ];
  const laid = layOutFlow(nodes, edges, "", { maxWidth: 420 });
  assert.ok(laid.bands.length >= 2);
  const turning = laid.edges.filter((e) => e.route === "turn");
  assert.ok(turning.length >= 1, "at least one edge crosses from one row to the next");
  for (const edge of turning) {
    const from = laid.nodes.find((n) => n.id === edge.from);
    const to = laid.nodes.find((n) => n.id === edge.to);
    assert.ok(edge.label.y > from.y + from.height, "the chip sits below the source row");
    assert.ok(edge.label.y + edge.label.height < to.y, "and above the target row");
  }
  assertInside(laid, "four stages");
});

test("the rendered figure is never wider than the island and never an empty frame", () => {
  const { nodes, edges, title } = flowOf(CYCLIC_DOC);
  for (const availableWidth of [700, 400, 120]) {
    const markup = renderToStaticMarkup(React.createElement(FlowFigure, { nodes, edges, title, availableWidth }));
    const svg = markup.match(/<svg[^>]*>/)[0];
    const width = Number(svg.match(/ width="([^"]+)"/)[1]);
    assert.ok(width > 0 && width <= availableWidth, `svg is ${width} px wide in a ${availableWidth} px island`);
    const boxes = markup.match(/class="cm-flow-node"/g) ?? [];
    assert.equal(boxes.length, 11, `expected 11 boxes at ${availableWidth} px, got ${boxes.length}`);
  }
});

test("a node outside the drawn figure is a geometry warning", () => {
  const laid = layOutFlow(
    [
      { id: "a", label: "A" },
      { id: "b", label: "B" },
    ],
    [{ from: "a", to: "b", carries: "x" }],
  );
  assert.deepEqual(flowGeometryWarnings(laid), []);
  laid.nodes[1].x = laid.width + 40;
  const warnings = flowGeometryWarnings(laid);
  assert.equal(warnings.length, 1);
  assert.match(warnings[0], /\bB\b/);
});

test("an edge naming an unknown node reaches the page's error count", () => {
  const doc = [
    "root = Card([fl])",
    "fl = Flow([n1, n2], [e1, e2])",
    'n1 = FlowNode("mill", "Mill")',
    'n2 = FlowNode("silo", "Silo")',
    'e1 = FlowEdge("mill", "silo", "flour, by the sack")',
    'e2 = FlowEdge("silo", "bakery", "flour, by the pallet")',
  ].join("\n");
  const meta = createDocumentState().setDocument(doc, false, { maxWidth: 560 });
  assert.equal(meta.errors.length, 1, `expected one error, got ${JSON.stringify(meta.errors)}`);
  assert.match(meta.errors[0], /bakery/);
  // Mid-stream the nodes an edge names may simply not have arrived yet.
  const streaming = createDocumentState().setDocument(doc, true, { maxWidth: 560 });
  assert.deepEqual(streaming.errors, []);
});

test("the hand-run document reports no errors once its flow can be drawn", () => {
  const meta = createDocumentState().setDocument(CYCLIC_DOC, false, { maxWidth: 560 });
  assert.deepEqual(meta.errors, []);
});

test("a title longer than the island wraps, and no line runs past the frame", () => {
  const nodes = [{ id: "a", label: "A" }, { id: "b", label: "B" }];
  const edges = [{ from: "a", to: "b", carries: "x" }];
  const title = "How a partial reaches the interruption decision";
  const laid = layOutFlow(nodes, edges, title, { maxWidth: 236 });
  assert.ok(laid.titleLines.length > 1);
  assert.equal(laid.titleLines.join(" "), title.toUpperCase());
  for (const line of laid.titleLines) assert.ok(laid.frame.x + 8 + line.length * 7 <= laid.width);
  assert.ok(laid.nodes.every((n) => n.y > laid.frame.y));
});
