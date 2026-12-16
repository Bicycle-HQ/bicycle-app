import test from "node:test";
import assert from "node:assert/strict";
import { createDocumentState } from "./document.js";

test("setDocument replaces the buffer and parses it", () => {
  const doc = createDocumentState();
  const meta = doc.setDocument('root = Card([t])\nt = TextContent("Hello")', false);
  assert.equal(doc.getDocument(), 'root = Card([t])\nt = TextContent("Hello")');
  assert.equal(meta.errors.length, 0);
  assert.equal(meta.incomplete, false);
});

test("a document cut mid-line while streaming is incomplete, not an error", () => {
  const doc = createDocumentState();
  const meta = doc.setDocument('root = Card([t])\nt = TextContent("Hel', true);
  assert.equal(meta.incomplete, true);
});

test("a line that is not a statement is skipped and reported", () => {
  const doc = createDocumentState();
  const meta = doc.setDocument('root = Card([t])\nSPOKEN: the answer is on the canvas\nt = TextContent("x")', false);
  assert.ok(meta.skippedLines.includes("SPOKEN: the answer is on the canvas"));
});

// Pins CONTRACT.md §6, "Statements exist, but none is named root": the
// parser falls back to the first top-level statement as the tree root,
// silently — no error, no warning. If a lang-core upgrade ever turns this
// into a hard error (or starts reporting it via `unresolved`), this test
// should be the first thing to fail.
test("a document with no statement named root is not an error (CONTRACT.md §6)", () => {
  const doc = createDocumentState();
  const meta = doc.setDocument('notRoot = Card([t])\nt = TextContent("hi")', false);
  assert.deepEqual(meta.errors, []);
  assert.deepEqual(meta.unresolved, []);
  assert.equal(meta.incomplete, false);
});

// Pins CONTRACT.md §6, "A child reference that never resolves": dropped
// silently from the rendered tree and reported only in `meta.unresolved`,
// never as a `meta.errors` entry.
test("an unresolved child reference is reported only as unresolved, not an error (CONTRACT.md §6)", () => {
  const doc = createDocumentState();
  const meta = doc.setDocument("root = Card([missing])", false);
  assert.deepEqual(meta.errors, []);
  assert.deepEqual(meta.unresolved, ["missing"]);
  assert.equal(meta.incomplete, false);
});

// Pins CONTRACT.md §3's note that the page's line-based skippedLines
// heuristic (src/document.js's `statementLike` regex) is per physical line,
// not per statement: a statement whose argument list wraps onto a second
// line has that continuation line reported as skipped, even though the
// real parser accepts the whole document with zero errors. An authoring
// adapter must therefore emit one statement per line.
test("a statement whose argument list spans two lines has its continuation line reported as skipped (CONTRACT.md §3)", () => {
  const doc = createDocumentState();
  const meta = doc.setDocument('root = Card([h])\nh = CardHeader("Hello",\n  "from OpenUI")', false);
  assert.deepEqual(meta.errors, []);
  assert.ok(meta.skippedLines.includes('  "from OpenUI")'));
});

// A reading position survives a non-streaming replace: the pure decision half of
// `meta.preserveScroll`.
test("the very first document has nothing to preserve", () => {
  const doc = createDocumentState();
  const meta = doc.setDocument('root = Card([t])\nt = TextContent("Hello")', false);
  assert.equal(meta.preserveScroll, false);
});

test("a non-streaming replace of a document that already had content preserves scroll position", () => {
  const doc = createDocumentState();
  doc.setDocument('root = Card([t])\nt = TextContent("Hello")', false);
  const meta = doc.setDocument('root = Card([t])\nt = TextContent("Hello, again")', false);
  assert.equal(meta.preserveScroll, true);
});

test("a streaming update never preserves scroll position, even once content exists", () => {
  const doc = createDocumentState();
  doc.setDocument('root = Card([t])\nt = TextContent("Hello")', false);
  const meta = doc.setDocument('root = Card([t])\nt = TextContent("Hello, ag', true);
  assert.equal(meta.preserveScroll, false);
});

test("a world input declares finite, ordered bounds, a positive step, and an in-range default", () => {
  const doc = createDocumentState();
  const source = [
    "root = Card([w])",
    'i = WorldInput("trays", "Trays", 8, 1, 0, 9, "trays")',
    'r = WorldReadout("loaves", "Loaves", "")',
    'w = World("Oven", [i], [r], "return { loaves: 1 };")',
  ].join("\n");
  const errors = doc.setDocument(source, false).errors.join("\n");
  assert.match(errors, /min greater than max/);
  assert.match(errors, /positive step/);
  assert.match(errors, /default outside its range/);
});

test("world validates basis evidence, assumptions, unique ids, and chart references", () => {
  const base = [
    "root = Card([w])",
    'i = WorldInput("trays", "Trays", 1, 8, 1, 4, "trays")',
    'r = WorldReadout("loaves", "Loaves", "")',
  ];
  const sourced = createDocumentState().setDocument([
    ...base,
    'c = WorldChart("missing", ["loaves"])',
    'w = World("Oven", [i], [r], "return { loaves: 1 };", null, "limits", "sourced", [], ["queue capacity"], "Current estimate", c)',
  ].join("\n"), false).errors.join("\n");
  assert.match(sourced, /needs at least one source/);
  assert.match(sourced, /chart input missing/);

  const illustrative = createDocumentState().setDocument([
    ...base,
    'w = World("Oven", [i], [r], "return { loaves: 1 };", null, "limits", "illustrative", [], [], "Current estimate")',
  ].join("\n"), false).errors.join("\n");
  assert.match(illustrative, /needs at least one assumption/);

  const duplicate = createDocumentState().setDocument([
    "root = Card([w])",
    'i1 = WorldInput("trays", "Trays", 1, 8, 1, 4, "trays")',
    'i2 = WorldInput("trays", "Extra trays", 1, 8, 1, 4, "trays")',
    'r1 = WorldReadout("loaves", "Loaves", "")',
    'r2 = WorldReadout("loaves", "Other loaves", "")',
    'w = World("Oven", [i1, i2], [r1, r2], "return { loaves: 1 };", null, "limits", "observed", ["bench log"], [], "Current estimate")',
  ].join("\n"), false).errors.join("\n");
  assert.match(duplicate, /duplicate input id trays/);
  assert.match(duplicate, /duplicate readout id loaves/);
});

test("phase-two World metadata is all-or-legacy and requires an essential summary", () => {
  const base = [
    "root = Card([w])",
    'i = WorldInput("trips", "Trips", 1, 10, 1, 4, "trips")',
    'r = WorldReadout("cost", "Cost", "$")',
  ];
  const partial = createDocumentState().setDocument([
    ...base,
    'w = World("Estimate", [i], [r], "return { cost: i.trips };", null, null, null, [], [], "", null)',
  ].join("\n"), false).errors.join("\n");
  assert.match(partial, /phase-two World metadata requires a basis/);
  const noSummary = createDocumentState().setDocument([
    ...base,
    'w = World("Estimate", [i], [r], "return { cost: i.trips };", null, null, "sourced", ["rates.csv"], [], "", null)',
  ].join("\n"), false).errors.join("\n");
  assert.match(noSummary, /needs a non-empty summary/);
});

test("an evidence-backed World with a bounded chart parses cleanly", () => {
  const doc = [
    "root = Card([w])",
    'i = WorldInput("traffic", "Traffic", 0, 20, 2, 8, "cars/min")',
    'r = WorldReadout("wait", "Wait", "min")',
    'c = WorldChart("traffic", ["wait"])',
    'w = World("Observed queue", [i], [r], "return { wait: i.traffic * 2 };", null, "service rate is fixed", "observed", ["measurements.csv:2-22"], [], "At 8 cars/min, estimated wait is 16 minutes.", c)',
  ].join("\n");
  assert.deepEqual(createDocumentState().setDocument(doc, false).errors, []);
});
