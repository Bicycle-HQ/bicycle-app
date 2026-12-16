import test from "node:test";
import assert from "node:assert/strict";
import { newBlockId, kindOfMarkdown, normaliseBlockMarkdown, documentMarkdown, changedIds } from "./blocks.js";

test("newBlockId is b- and eight base-36 characters", () => {
  let n = 0; const rnd = () => [0.1, 0.5, 0.9][n++ % 3];
  assert.match(newBlockId(rnd), /^b-[0-9a-z]{8}$/);
});
test("kindOfMarkdown reads the first line", () => {
  assert.equal(kindOfMarkdown("## Context"), "heading");
  assert.equal(kindOfMarkdown("- a\n- b"), "list");
  assert.equal(kindOfMarkdown("1. a"), "list");
  assert.equal(kindOfMarkdown("| a | b |\n| - | - |\n| 1 | 2 |"), "table");
  assert.equal(kindOfMarkdown("![](/tmp/x.png)"), "image");
  assert.equal(kindOfMarkdown("Boards save through the journal."), "paragraph");
});
test("a block never holds a blank line", () => {
  assert.equal(normaliseBlockMarkdown("  one\n\n\ntwo  "), "one\ntwo");
});
test("documentMarkdown joins blocks with one blank line", () => {
  assert.equal(documentMarkdown([{ id: "b-1", kind: "heading", markdown: "## Task" },
                                 { id: "b-2", kind: "paragraph", markdown: "Do it." }]), "## Task\n\nDo it.");
});
test("changedIds lists edited and added blocks only", () => {
  const before = [{ id: "a", kind: "paragraph", markdown: "x" }, { id: "b", kind: "paragraph", markdown: "y" }];
  const after = [{ id: "a", kind: "paragraph", markdown: "x" }, { id: "b", kind: "paragraph", markdown: "y!" },
                 { id: "c", kind: "list", markdown: "- z" }];
  assert.deepEqual(changedIds(before, after), ["b", "c"]);
});
