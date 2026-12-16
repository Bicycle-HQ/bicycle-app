// Run with: node --test src/show-timing.test.mjs
//
// The island and the whiteboard light a named part the same way: one timing
// module (web/shared/show-timing.js) and CSS keyframes on both pages that
// match it. This file checks the shared module and this page's CSS; the
// whiteboard's copy checks its own CSS.
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { SHOW_MS, FADE_IN_SHARE, HOLD_UNTIL_SHARE, fadeInMs, glowRun } from "../../shared/show-timing.js";
import { EMPHASIS_MS } from "./show.js";

const css = readFileSync(new URL("./index.css", import.meta.url), "utf8");

test("the island uses the shared timing", () => {
  assert.equal(EMPHASIS_MS, SHOW_MS);
  assert.deepEqual({ ...SHOW_MS }, { highlight: 1600, pulse: 700 });
});

test("fade in, hold, fade out: 200 ms in, held to 1040 ms, 560 ms out for a highlight", () => {
  assert.equal(fadeInMs("highlight"), 200);
  assert.equal(fadeInMs("pulse"), 88);
  assert.equal(fadeInMs("none"), 0);
  assert.equal(SHOW_MS.highlight * HOLD_UNTIL_SHARE, 1040);
  assert.ok(FADE_IN_SHARE < HOLD_UNTIL_SHARE);
});

test("glowRun: a fresh glow runs the full length; a carried one skips the fade in and ends that much sooner", () => {
  assert.deepEqual(glowRun("highlight"), { delayMs: 0, durationMs: 1600 });
  assert.deepEqual(glowRun("highlight", { carried: true }), { delayMs: -200, durationMs: 1400 });
  assert.deepEqual(glowRun("pulse", { carried: true }), { delayMs: -88, durationMs: 612 });
  assert.deepEqual(glowRun("none", { carried: true }), { delayMs: 0, durationMs: 0 });
});

test("index.css: durations and keyframe stops match the shared timing", () => {
  assert.match(css, /\.cm-show-highlight\s*\{\s*animation:\s*cm-show-fade\s+1\.6s/);
  assert.match(css, /\.cm-show-pulse\s*\{\s*animation:\s*cm-show-fade\s+0\.7s/);
  const keyframes = /@keyframes cm-show-fade\s*\{([\s\S]*?)\n\}/.exec(css)?.[1] ?? "";
  assert.match(keyframes, new RegExp(`${FADE_IN_SHARE * 100}%,\\s*${HOLD_UNTIL_SHARE * 100}%`));
});

test("index.css: reduced motion turns the fade off", () => {
  const reduced = [...css.matchAll(/@media \(prefers-reduced-motion: reduce\)\s*\{([\s\S]*?)\n\}/g)].map((m) => m[1]);
  assert.ok(reduced.some((block) => /\.cm-show-highlight[\s\S]*animation:\s*none/.test(block)));
});
