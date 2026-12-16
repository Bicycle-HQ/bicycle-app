// Run with: node --test src/show-timing.test.mjs
//
// The whiteboard lights a named element the same way the openui island
// lights a block: the timing in web/shared/show-timing.js, and keyframes in
// this page's index.css that match it.
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { SHOW_MS, FADE_IN_SHARE, HOLD_UNTIL_SHARE, fadeInMs, fadeOutMs } from "../../shared/show-timing.js";
import { GLOW_MS } from "./highlight.js";
import { EMPHASIS_MS } from "../../openui-island/src/show.js";

const css = readFileSync(new URL("./index.css", import.meta.url), "utf8");
const main = readFileSync(new URL("./main.jsx", import.meta.url), "utf8");

test("the whiteboard and the island use the same timing", () => {
  assert.equal(GLOW_MS, SHOW_MS);
  assert.equal(EMPHASIS_MS, SHOW_MS);
});

test("index.css: durations and keyframe stops match the shared timing", () => {
  assert.match(css, /\.wb-show-glow\[data-emphasis="highlight"\]\s*\{\s*animation:\s*wb-show-fade\s+1\.6s/);
  assert.match(css, /\.wb-show-glow\[data-emphasis="pulse"\]\s*\{\s*animation:\s*wb-show-fade\s+0\.7s/);
  const keyframes = /@keyframes wb-show-fade\s*\{([\s\S]*?)\n\}/.exec(css)?.[1] ?? "";
  assert.match(keyframes, new RegExp(`${FADE_IN_SHARE * 100}%,\\s*${HOLD_UNTIL_SHARE * 100}%`));
});

test("index.css: a still glow and reduced motion have no animation and no glow spread", () => {
  assert.match(css, /\.wb-show-glow\[data-still\]\s*\{\s*animation:\s*none;\s*opacity:\s*1;\s*box-shadow:\s*none;/);
  const reduced = /@media \(prefers-reduced-motion: reduce\)\s*\{([\s\S]*?)\n\}/.exec(css)?.[1] ?? "";
  // As specific as the `[data-emphasis="…"]` rules that set the animation, and
  // later in the file, so it wins over them.
  assert.match(reduced, /\.wb-show-glow\[data-emphasis\]\s*\{\s*animation:\s*none;/);
});

test("fadeOutMs is the share of the length after the hold", () => {
  assert.equal(fadeOutMs("highlight"), 560);
  assert.equal(fadeOutMs("pulse"), 245);
  assert.equal(fadeOutMs("none"), 0);
});

test("index.css: a kept glow only fades in, and a cleared one fades out, at the shared lengths", () => {
  const seconds = (ms) => String(ms / 1000).replace(/^0/, "0");
  for (const emphasis of ["highlight", "pulse"]) {
    assert.match(css, new RegExp(`\\.wb-show-glow\\[data-kept\\]\\[data-emphasis="${emphasis}"\\]\\s*\\{\\s*animation:\\s*wb-show-in\\s+${seconds(SHOW_MS[emphasis] * FADE_IN_SHARE)}s`));
    assert.match(css, new RegExp(`\\.wb-show-glow\\[data-phase="out"\\]\\[data-emphasis="${emphasis}"\\]\\s*\\{\\s*animation:\\s*wb-show-out\\s+${seconds(fadeOutMs(emphasis))}s`));
  }
  assert.ok(fadeInMs("highlight") === 200);
  assert.match(css, /@keyframes wb-show-in\s*\{/);
  assert.match(css, /@keyframes wb-show-out\s*\{/);
  const reduced = /@media \(prefers-reduced-motion: reduce\)\s*\{([\s\S]*?)\n\}/.exec(css)?.[1] ?? "";
  assert.match(reduced, /\.wb-show-glow\[data-emphasis\]\[data-kept\],\s*\.wb-show-glow\[data-emphasis\]\[data-phase\]\s*\{\s*animation:\s*none;/);
});

test("main.jsx: islandAPI exposes clearShow", () => {
  assert.match(main, /clearShow\(\)\s*\{\s*highlighter\.clearShow\(\);/);
});
