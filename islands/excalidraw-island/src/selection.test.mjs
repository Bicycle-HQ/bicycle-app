// Run with: node --test src/selection.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { selectionIds, sameSelectionIds } from "./selection.js";

test("selectionIds returns the host id for each selected element that has one", () => {
  const elements = [
    { id: "exc1", customData: { id: "block-a" } },
    { id: "exc2", customData: { id: "block-b" } },
    { id: "exc3" }, // drawn by the person, no host id
  ];
  const selected = { exc1: true, exc3: true };
  assert.deepEqual(selectionIds(elements, selected), ["block-a"]);
});

test("selectionIds is empty when nothing is selected", () => {
  const elements = [{ id: "exc1", customData: { id: "block-a" } }];
  assert.deepEqual(selectionIds(elements, {}), []);
  assert.deepEqual(selectionIds(elements, undefined), []);
  assert.deepEqual(selectionIds(elements, null), []);
});

test("selectionIds ignores a selected element with no customData.id", () => {
  const elements = [{ id: "exc1" }];
  assert.deepEqual(selectionIds(elements, { exc1: true }), []);
});

test("selectionIds keeps the elements array's own order", () => {
  const elements = [
    { id: "exc1", customData: { id: "block-a" } },
    { id: "exc2", customData: { id: "block-b" } },
  ];
  const selected = { exc2: true, exc1: true };
  assert.deepEqual(selectionIds(elements, selected), ["block-a", "block-b"]);
});

test("selectionIds handles an empty or missing elements array", () => {
  assert.deepEqual(selectionIds([], { exc1: true }), []);
  assert.deepEqual(selectionIds(undefined, { exc1: true }), []);
});

test("sameSelectionIds compares contents and order", () => {
  assert.equal(sameSelectionIds([], []), true);
  assert.equal(sameSelectionIds(["a", "b"], ["a", "b"]), true);
  assert.equal(sameSelectionIds(["a", "b"], ["b", "a"]), false);
  assert.equal(sameSelectionIds(["a"], ["a", "b"]), false);
  assert.equal(sameSelectionIds(null, null), false);
});
