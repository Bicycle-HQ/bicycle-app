import test from "node:test";
import assert from "node:assert/strict";
import { addPending, settle } from "./pending.js";

test("settle returns the entry once and forgets it", () => {
  let s = addPending(new Map(), { pendingID: "p1", blockID: "b-1", text: "eight gig mac" });
  const first = settle(s, "p1");
  assert.deepEqual(first.entry, { blockID: "b-1", text: "eight gig mac" });
  assert.equal(settle(first.state, "p1").entry, null);
});
