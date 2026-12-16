import test from "node:test";
import assert from "node:assert/strict";
import { docSaved, docCaret, validLoadDocument, validSetVersion } from "./contract.js";

test("docSaved carries v, base, blocks, changed and reason", () => {
  const blocks = [{ id: "b-1", kind: "paragraph", markdown: "x" }];
  assert.deepEqual(docSaved({ base: 3, blocks, changed: ["b-1"], reason: "typing" }),
    { type: "docSaved", v: 1, base: 3, blocks, changed: ["b-1"], reason: "typing" });
});
test("docCaret sends null text when nothing is selected", () => {
  assert.deepEqual(docCaret("b-1", ""), { type: "docCaret", v: 1, blockID: "b-1", selectedText: null });
});
test("loadDocument without blocks is refused", () => {
  assert.equal(validLoadDocument({ v: 1, docID: "d", version: 1 }), false);
});
test("setVersion needs v and an integer version", () => {
  assert.equal(validSetVersion({ v: 1, version: 4 }), true);
  assert.equal(validSetVersion({ v: 1 }), false);
  assert.equal(validSetVersion({ v: 1, version: "4" }), false);
  assert.equal(validSetVersion({ version: 4 }), false);
});
