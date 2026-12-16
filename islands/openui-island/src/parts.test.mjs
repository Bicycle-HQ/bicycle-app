// `show` can name a part inside a block: a diagram node by its statement id, table row n as
// `<table>:r<n>`, list/steps/timeline item n as `<list>:i<n>` (1-based).
// A part not on the page once settled falls back to its parent block.
import test from "node:test";
import assert from "node:assert/strict";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { Renderer } from "@openuidev/react-lang";
import { canvasIslandLibrary } from "./library.js";
import { nearestBlockId } from "./selection.js";
import { createBlockShower, findPartElement, parsePartId, SHOW_CLASS, SHOW_SVG_CLASS, PENDING_MS } from "./show.js";
import { readFileSync } from "node:fs";

function fakeEl(id, { namespaceURI } = {}) {
  const classes = new Set();
  return {
    id,
    namespaceURI,
    dataset: id ? { blockId: id } : {},
    style: {},
    scrolls: [],
    children: [],
    selectors: {},
    classList: {
      add: (c) => classes.add(c),
      remove: (c) => classes.delete(c),
      contains: (c) => classes.has(c),
    },
    querySelectorAll(selector) {
      return this.selectors[selector] ?? [];
    },
    getBoundingClientRect: () => ({ height: 40 }),
    scrollIntoView(options) {
      this.scrolls.push(options);
    },
  };
}

function setup({ settled = true } = {}) {
  let now = 0;
  const timers = new Map();
  let next = 1;
  const blocks = new Map();
  const events = [];
  const shower = createBlockShower({
    findBlock: (id) => blocks.get(id) ?? null,
    isSettled: () => settled,
    viewportHeight: () => 600,
    prefersReducedMotion: () => false,
    log: (event, fields) => events.push({ event, ...fields }),
    now: () => now,
    setTimeout: (fn, ms) => {
      const id = next++;
      timers.set(id, { fn, at: now + ms });
      return id;
    },
    clearTimeout: (id) => timers.delete(id),
  });
  const advance = (ms) => {
    now += ms;
    for (const [id, t] of [...timers]) if (t.at <= now) (timers.delete(id), t.fn());
  };
  return { blocks, shower, events, advance };
}

test("parsePartId reads row and item ids and leaves plain ids alone", () => {
  assert.deepEqual(parsePartId("t1:r2"), { parent: "t1", kind: "r", index: 2 });
  assert.deepEqual(parsePartId("steps:i10"), { parent: "steps", kind: "i", index: 10 });
  assert.equal(parsePartId("mic"), null);
  assert.equal(parsePartId("t1:r0"), null);
});

test("a row id t1:r2 resolves to the second body row and is the one emphasised", () => {
  const { blocks, shower } = setup();
  const table = fakeEl("t1");
  const rows = [fakeEl(null), fakeEl(null), fakeEl(null)];
  table.selectors["tbody tr"] = rows;
  blocks.set("t1", table);
  assert.equal(findPartElement(table, parsePartId("t1:r2")), rows[1]);
  assert.equal(shower.show({ blockID: "t1:r2", emphasis: "highlight" }), true);
  assert.equal(rows[1].classList.contains(SHOW_CLASS.highlight), true);
  assert.equal(rows[1].scrolls.length, 1);
  assert.equal(table.classList.contains(SHOW_CLASS.highlight), false);
});

test("an item id resolves to the nth step of a shipped Steps block", () => {
  const steps = fakeEl("s1");
  const items = [fakeEl(null), fakeEl(null)];
  steps.selectors[".openui-step-item"] = items;
  assert.equal(findPartElement(steps, parsePartId("s1:i2")), items[1]);
});

test("an unknown part id falls back to its parent block once the page is settled", () => {
  const { blocks, shower, events } = setup();
  const table = fakeEl("t1");
  table.selectors["tbody tr"] = [fakeEl(null)];
  blocks.set("t1", table);
  assert.equal(shower.show({ blockID: "t1:r9", emphasis: "pulse" }), true);
  assert.equal(table.classList.contains(SHOW_CLASS.pulse), true);
  assert.ok(events.some((e) => e.event === "fallback" && e.blockID === "t1:r9" && e.to === "t1"));
});

test("an unknown item id still streaming falls back to its parent after PENDING_MS", () => {
  const { blocks, shower, advance } = setup({ settled: false });
  const list = fakeEl("l1");
  blocks.set("l1", list);
  assert.equal(shower.show({ blockID: "l1:i3", emphasis: "highlight" }), false);
  advance(PENDING_MS);
  assert.equal(list.classList.contains(SHOW_CLASS.highlight), true);
});

test("a part inside an SVG gets the SVG emphasis class", () => {
  const { blocks, shower } = setup();
  const node = fakeEl("mic", { namespaceURI: "http://www.w3.org/2000/svg" });
  blocks.set("mic", node);
  shower.show({ blockID: "mic", emphasis: "highlight" });
  assert.equal(node.classList.contains(SHOW_SVG_CLASS.highlight), true);
  assert.equal(node.classList.contains(SHOW_CLASS.highlight), false);
});

const DOC = [
  "root = Card([fl, l1])",
  "fl = Flow([mic, asr], [e1])",
  'mic = FlowNode("mic", "Microphone")',
  'asr = FlowNode("asr", "Recogniser")',
  'e1 = FlowEdge("mic", "asr", "audio frames")',
  "l1 = ListBlock([li1, li2])",
  'li1 = ListItem("First", "one")',
  'li2 = ListItem("Second", "two")',
].join("\n");

function render(doc) {
  return renderToStaticMarkup(
    React.createElement(Renderer, { response: doc, library: canvasIslandLibrary, isStreaming: false }),
  );
}

/** A minimal element tree from static markup, with dataset blockId/blockPart. */
function parseTree(markup) {
  const VOID = new Set(["img", "br", "hr", "input", "meta", "link", "source", "col", "wbr"]);
  const root = { dataset: {}, parentElement: null, tag: "#root" };
  const texts = [];
  let current = root;
  for (const m of markup.matchAll(/<(\/?)([a-zA-Z0-9-]+)([^>]*?)(\/?)>|([^<]+)/g)) {
    if (m[5] !== undefined) {
      texts.push({ text: m[5], parentElement: current });
    } else if (m[1]) {
      current = current.parentElement ?? root;
    } else {
      const dataset = {};
      const id = /data-block-id="([^"]*)"/.exec(m[3]);
      if (id) dataset.blockId = id[1];
      if (/data-block-part=/.test(m[3])) dataset.blockPart = "";
      const el = { tag: m[2], dataset, parentElement: current };
      if (!VOID.has(m[2]) && !m[4]) current = el;
    }
  }
  return texts;
}

test("a Flow node that has its own statement carries that statement id on its SVG group", () => {
  const markup = render(DOC);
  assert.match(markup, /<g[^>]*data-block-id="mic"/);
  assert.match(markup, /<g[^>]*data-block-id="asr"/);
});

test("ListBlock items carry <list>:i<n>", () => {
  const markup = render(DOC);
  assert.match(markup, /data-block-id="l1:i1"/);
  assert.match(markup, /data-block-id="l1:i2"/);
});

test("selection inside a node or a list item still reports the whole block", () => {
  const texts = parseTree(render(DOC));
  const inNode = texts.find((t) => t.text === "Microphone" && t.parentElement.tag === "text");
  assert.equal(nearestBlockId(inNode), "fl");
  const inItem = texts.find((t) => t.text === "Second");
  assert.equal(nearestBlockId(inItem), "l1");
});

test("index.css: the SVG emphasis uses the shared durations and turns off under reduced motion", () => {
  const css = readFileSync(new URL("./index.css", import.meta.url), "utf8");
  assert.match(css, /\.cm-show-svg-highlight\s*\{\s*animation:\s*cm-show-svg-fade\s+1\.6s/);
  assert.match(css, /\.cm-show-svg-pulse\s*\{\s*animation:\s*cm-show-svg-fade\s+0\.7s/);
  const reduced = [...css.matchAll(/@media \(prefers-reduced-motion: reduce\)\s*\{([\s\S]*?)\n\}/g)].map((m) => m[1]);
  assert.ok(reduced.some((block) => /\.cm-show-svg-highlight[\s\S]*animation:\s*none/.test(block)));
});
