import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import { createDocumentState } from "./document.js";
import { canvasIslandLibrary } from "./library.js";

const __dirname = dirname(fileURLToPath(import.meta.url));
const FIXTURE = readFileSync(join(__dirname, "..", "fixtures", "quadrant-pareto.openui-lang"), "utf8");

const propOrder = (component) => Object.keys(component.props.shape);

test("QuadrantChart, QuadrantPoint and ParetoChart prop order is pinned", async () => {
  const { QuadrantChart, QuadrantPoint } = await import("./components/QuadrantChart.js");
  const { ParetoChart } = await import("./components/ParetoChart.js");
  assert.deepEqual(propOrder(QuadrantChart), ["xLabel", "yLabel", "quadrants", "points", "xMid", "yMid"]);
  assert.deepEqual(propOrder(QuadrantPoint), ["label", "x", "y"]);
  assert.deepEqual(propOrder(ParetoChart), ["labels", "values", "xLabel", "yLabel", "threshold"]);
});

test("one QuadrantChart and one ParetoChart parse with zero errors", () => {
  const doc = [
    'root = Card([quad, pareto])',
    'a = QuadrantPoint("Saved filters", 22, 78)',
    'b = QuadrantPoint("Offline mode", 92, 70)',
    'quad = QuadrantChart("Effort", "Impact", ["Quick wins", "Big bets", "Fill-ins", "Money pits"], [a, b])',
    'pareto = ParetoChart(["Sync", "Billing", "Other"], [210, 148, 12], "Cause", "Tickets", 80)',
  ].join("\n");
  const meta = createDocumentState().setDocument(doc, false);
  assert.deepEqual(meta.errors, []);
  assert.deepEqual(meta.unresolved, []);
});

test("fixtures/quadrant-pareto.openui-lang parses with zero errors", () => {
  const meta = createDocumentState().setDocument(FIXTURE, false);
  assert.deepEqual(meta.errors, []);
  assert.deepEqual(meta.unresolved, []);
});

test("the prompt offers both charts in a Card but never QuadrantPoint", () => {
  const cardLine = canvasIslandLibrary
    .prompt()
    .split("\n")
    .find((l) => l.startsWith("Card(children:"));
  assert.ok(cardLine.includes("QuadrantChart"), cardLine);
  assert.ok(cardLine.includes("ParetoChart"), cardLine);
  assert.ok(!cardLine.includes("QuadrantPoint"), cardLine);
});

test("quadrant midpoints default to 50 when every value is on a 0-100 scale", async () => {
  const { quadrantScale } = await import("./components/QuadrantChart.js");
  const s = quadrantScale([{ x: 22, y: 78 }, { x: 92, y: 70 }, { x: 15, y: 30 }]);
  assert.equal(s.xMid, 50);
  assert.equal(s.yMid, 50);
  assert.deepEqual(s.xDomain, [0, 100]);
  assert.deepEqual(s.yDomain, [0, 100]);
});

test("quadrant midpoints default to the middle of the data range otherwise", async () => {
  const { quadrantScale } = await import("./components/QuadrantChart.js");
  const s = quadrantScale([{ x: 200, y: -4 }, { x: 600, y: 6 }, { x: 300, y: 0 }]);
  assert.equal(s.xMid, 400);
  assert.equal(s.yMid, 1);
  // the domain is centred on the midpoint, so the four regions are equal
  assert.equal((s.xDomain[0] + s.xDomain[1]) / 2, 400);
  assert.ok(s.xDomain[0] < 200 && s.xDomain[1] > 600);
});

test("explicit quadrant midpoints win, and no points still gives a scale", async () => {
  const { quadrantScale } = await import("./components/QuadrantChart.js");
  const s = quadrantScale([{ x: 10, y: 90 }], 30, 70);
  assert.equal(s.xMid, 30);
  assert.equal(s.yMid, 70);
  assert.deepEqual(s.xDomain, [0, 100]);
  const empty = quadrantScale([]);
  assert.equal(empty.xMid, 50);
  assert.deepEqual(empty.xDomain, [0, 100]);
});

test("pareto rows sort descending and carry the cumulative share", async () => {
  const { paretoRows } = await import("./components/ParetoChart.js");
  const rows = paretoRows(["a", "b", "c", "d"], [10, 50, 25, 15]);
  assert.deepEqual(rows.map((r) => r.label), ["b", "c", "d", "a"]);
  assert.deepEqual(rows.map((r) => r.value), [50, 25, 15, 10]);
  assert.deepEqual(rows.map((r) => r.cumulativePct), [50, 75, 90, 100]);
});

test("pareto vital few run up to and including the bar that crosses the threshold", async () => {
  const { paretoRows } = await import("./components/ParetoChart.js");
  const rows = paretoRows(["a", "b", "c", "d"], [10, 50, 25, 15], 80);
  assert.deepEqual(rows.map((r) => r.vital), [true, true, true, false]);
  const exact = paretoRows(["a", "b", "c"], [50, 30, 20], 80);
  assert.deepEqual(exact.map((r) => r.vital), [true, true, false]);
  const off = paretoRows(["a", "b"], [3, 1], 0);
  assert.deepEqual(off.map((r) => r.vital), [false, false]);
});

test("pareto rows survive streaming: short arrays, missing values, a zero total", async () => {
  const { paretoRows } = await import("./components/ParetoChart.js");
  const rows = paretoRows(["a", "b", "c"], [4, undefined]);
  assert.deepEqual(rows.map((r) => r.label), ["a"]);
  assert.deepEqual(paretoRows(["a"], [0]).map((r) => r.cumulativePct), [0]);
  assert.deepEqual(paretoRows(undefined, undefined), []);
});
