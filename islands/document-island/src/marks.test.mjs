import test from "node:test";
import assert from "node:assert/strict";
import { markAfterApply, marksAfterCaret, marksAfterTyping } from "./marks.js";

test("a model apply marks its block", () => {
  assert.deepEqual([...markAfterApply(new Set(), "b-1", true)], ["b-1"]);
});
test("moving the caret to another block clears other marks", () => {
  assert.deepEqual([...marksAfterCaret(new Set(["b-1", "b-2"]), "b-2")], ["b-2"]);
});
test("typing in a marked block clears its mark", () => {
  assert.deepEqual([...marksAfterTyping(new Set(["b-1"]), "b-1")], []);
});
