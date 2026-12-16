// Run with: node --test src/edge-labels.test.mjs
//
// Excalidraw ignores a bound arrow label's x/y and draws it at the arrow's middle point, so the app
// bends each labelled arrow through its chosen label centre.
// fixtures/edge-labels.json is the Swift render's output (EdgeLabelPlacementTests keeps it
// current). Each label must land on the stored x/y, and no two may overlap.
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  LinearElementEditor, computeBoundTextPosition, getBoundTextMaxHeight, getBoundTextMaxWidth, restoreElements,
} from "./excalidraw-in-node.mjs";

const rendered = JSON.parse(readFileSync(new URL("./fixtures/edge-labels.json", import.meta.url), "utf8"));
const elements = restoreElements(rendered, null);
const elementsMap = new Map(elements.map((element) => [element.id, element]));
const labelled = elements
  .filter((element) => element.type === "text" && element.containerId)
  .map((label) => ({ label, arrow: elementsMap.get(label.containerId) }))
  .filter(({ arrow }) => arrow?.type === "arrow");

test("the fixture holds the insertion-sort labels and routed arrows", () => {
  const ids = labelled.map(({ arrow }) => arrow.id);
  assert.ok(ids.some((id) => id.endsWith("hook->order")), ids.join(", "));
  assert.ok(ids.some((id) => id.endsWith("hook->rule")), ids.join(", "));
  // A routed arrow (between rows or along a side lane) is more than
  // start, label, end.
  assert.ok(labelled.some(({ arrow }) => arrow.points.length > 3), "no routed labelled arrow");
});

test("Excalidraw draws every bound arrow label at the x/y the app stored", () => {
  assert.ok(labelled.length > 0);
  for (const { label, arrow } of labelled) {
    const { x, y } = LinearElementEditor.getBoundTextElementPosition(arrow, label, elementsMap);
    assert.ok(Math.abs(x - label.x) <= 0.5 && Math.abs(y - label.y) <= 0.5,
      `${label.id}: stored (${label.x}, ${label.y}), Excalidraw draws (${x}, ${y})`);
  }
});

test("no two labels in one scene overlap where Excalidraw draws them", () => {
  const drawn = labelled.map(({ label, arrow }) => {
    const { x, y } = LinearElementEditor.getBoundTextElementPosition(arrow, label, elementsMap);
    return { id: label.id, scene: label.id.split("/")[0], x, y, width: label.width, height: label.height };
  });
  for (const [i, a] of drawn.entries()) {
    for (const b of drawn.slice(i + 1)) {
      if (a.scene !== b.scene) {
        continue;
      }
      const overlap = a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height;
      assert.ok(!overlap, `${a.id} at (${a.x}, ${a.y}) overlaps ${b.id} at (${b.x}, ${b.y})`);
    }
  }
});

// A node's label is bound text too: Excalidraw re-wraps and re-centres it once touched, and grows
// the shape when the text is over its limits. ElementMapping's shapes must be ones those rules
// leave alone.
const inShapes = elements
  .filter((element) => element.type === "text" && element.containerId)
  .map((label) => ({ label, shape: elementsMap.get(label.containerId) }))
  .filter(({ shape }) => shape && shape.type !== "arrow");

test("the fixture holds rectangle and diamond labels, centred and top-aligned", () => {
  assert.ok(inShapes.some(({ shape }) => shape.type === "rectangle"));
  assert.ok(inShapes.some(({ shape }) => shape.type === "diamond"));
  assert.ok(inShapes.some(({ label }) => label.verticalAlign === "top"));
});

test("Excalidraw positions every shape's label at the x/y the app stored", () => {
  for (const { label, shape } of inShapes) {
    const { x, y } = computeBoundTextPosition(shape, label, elementsMap);
    assert.ok(Math.abs(x - label.x) <= 0.5 && Math.abs(y - label.y) <= 0.5,
      `${label.id}: stored (${label.x}, ${label.y}), Excalidraw computes (${x}, ${y})`);
  }
});

test("every shape's label is within Excalidraw's limits, so a redraw does not grow the shape", () => {
  for (const { label, shape } of inShapes) {
    const width = getBoundTextMaxWidth(shape, label), height = getBoundTextMaxHeight(shape, label);
    assert.ok(label.width <= width, `${label.id}: ${label.width} wide in ${shape.type} allowing ${width}`);
    assert.ok(label.height <= height, `${label.id}: ${label.height} tall in ${shape.type} allowing ${height}`);
  }
});
