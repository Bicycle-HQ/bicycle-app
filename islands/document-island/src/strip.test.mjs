import test from "node:test";
import assert from "node:assert/strict";
import { stripText, TYPING_IDLE_MS } from "./strip.js";

test("a key in the last two seconds shows Typing over Swift's text", () => {
  assert.equal(stripText({ swiftText: "Voice goes into: Context", lastKeyAt: 1000, now: 2500 }), "Typing");
});
test("after two idle seconds Swift's text comes back", () => {
  assert.equal(stripText({ swiftText: "Voice goes into: Context", lastKeyAt: 1000, now: 1000 + TYPING_IDLE_MS + 1 }),
               "Voice goes into: Context");
  assert.equal(stripText({ swiftText: null, lastKeyAt: null, now: 5000 }), null);
});
