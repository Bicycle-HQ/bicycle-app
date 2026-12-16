import test from "node:test";
import assert from "node:assert/strict";
import { nearestBlockId, selectionMessage, sameSelection } from "./selection.js";

test("nearestBlockId finds the block id on the node itself", () => {
  const node = { dataset: { blockId: "p1" }, parentElement: null };
  assert.equal(nearestBlockId(node), "p1");
});

test("nearestBlockId walks up to the nearest ancestor that carries one", () => {
  const grandparent = { dataset: { blockId: "card1" }, parentElement: null };
  const parent = { dataset: {}, parentElement: grandparent };
  const node = { dataset: {}, parentElement: parent };
  assert.equal(nearestBlockId(node), "card1");
});

test("nearestBlockId returns null when no ancestor carries one", () => {
  const parent = { dataset: {}, parentElement: null };
  const node = { dataset: {}, parentElement: parent };
  assert.equal(nearestBlockId(node), null);
});

test("nearestBlockId returns null for a null node", () => {
  assert.equal(nearestBlockId(null), null);
});

test("nearestBlockId treats a text node (no dataset) as passthrough to its parentElement", () => {
  // A browser Selection's anchorNode is usually a Text node, which has no
  // `dataset` at all — only its parentElement does.
  const parent = { dataset: { blockId: "prose1" }, parentElement: null };
  const textNode = { parentElement: parent };
  assert.equal(nearestBlockId(textNode), "prose1");
});

test("selectionMessage reports the nearest block id and the selected text", () => {
  const node = { dataset: { blockId: "prose1" }, parentElement: null };
  assert.deepEqual(selectionMessage("hello world", node), {
    type: "selection",
    blockID: "prose1",
    text: "hello world",
  });
});

test("selectionMessage reports blockID null when the selection collapses", () => {
  const node = { dataset: { blockId: "prose1" }, parentElement: null };
  assert.deepEqual(selectionMessage("", node), { type: "selection", blockID: null, text: "" });
  assert.deepEqual(selectionMessage(null, node), { type: "selection", blockID: null, text: "" });
});

test("selectionMessage clamps the selected text to 500 characters", () => {
  const node = { dataset: { blockId: "prose1" }, parentElement: null };
  const longText = "x".repeat(600);
  const message = selectionMessage(longText, node);
  assert.equal(message.text.length, 500);
  assert.equal(message.text, "x".repeat(500));
});

test("sameSelection dedupes identical blockID+text and flags a real change", () => {
  const a = { type: "selection", blockID: "p1", text: "hi" };
  const b = { type: "selection", blockID: "p1", text: "hi" };
  const differentText = { type: "selection", blockID: "p1", text: "bye" };
  const differentBlock = { type: "selection", blockID: "p2", text: "hi" };
  assert.equal(sameSelection(a, b), true);
  assert.equal(sameSelection(a, differentText), false);
  assert.equal(sameSelection(a, differentBlock), false);
  // No prior post ("null") is never "the same" as a real message — the
  // first selection after mount always gets posted.
  assert.equal(sameSelection(null, null), false);
  assert.equal(sameSelection(a, null), false);
});
