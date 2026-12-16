// Run with: node --test src/highlight.test.mjs
//
// "Show this part" on the whiteboard. `node --test` has no DOM and no Excalidraw, so the
// highlighter takes everything it touches as arguments; these fakes stand in.
import test from "node:test";
import assert from "node:assert/strict";
import {
  createWhiteboardHighlighter,
  findElements,
  elementBounds,
  screenBox,
  GLOW_MS,
  PENDING_MS,
  GLOW_PAD,
  glowBoxes,
  UNION_MIN_COUNT,
  UNION_VIEWPORT_SHARE,
  KEEP_PENDING_MS,
} from "./highlight.js";
import { fadeInMs, fadeOutMs } from "../../shared/show-timing.js";

function fakeClock() {
  let now = 0;
  let nextId = 1;
  const timers = new Map();
  return {
    now: () => now,
    setTimeout(fn, ms) {
      const id = nextId++;
      timers.set(id, { fn, at: now + ms });
      return id;
    },
    clearTimeout(id) {
      timers.delete(id);
    },
    advance(ms) {
      const until = now + ms;
      for (;;) {
        let due = null;
        for (const [id, t] of timers) if (t.at <= until && (!due || t.at < due[1].at)) due = [id, t];
        if (!due) break;
        timers.delete(due[0]);
        now = due[1].at;
        due[1].fn();
      }
      now = until;
    },
  };
}

function rect(id, x, y, width = 100, height = 50, extra = {}) {
  return { id, type: "rectangle", x, y, width, height, angle: 0, isDeleted: false, ...extra };
}

function setup({ reducedMotion = false, viewport = {} } = {}) {
  const clock = fakeClock();
  const scene = { elements: [] };
  const view = { scrollX: 0, scrollY: 0, zoom: { value: 1 }, offsetLeft: 0, offsetTop: 0, width: 1000, height: 800, ...viewport };
  const scrolls = [];
  const draws = [];
  const events = [];
  // Anything that would change the board: none of these may ever be called.
  const forbidden = { updateScene: 0, postSelection: 0, postChange: 0 };
  const highlighter = createWhiteboardHighlighter({
    getElements: () => scene.elements,
    getViewport: () => view,
    scrollTo: (elements, options) => scrolls.push({ ids: elements.map((e) => e.id), ...options }),
    draw: (boxes) => draws.push(boxes),
    prefersReducedMotion: () => reducedMotion,
    log: (event, fields) => events.push([event, fields]),
    now: clock.now,
    setTimeout: clock.setTimeout,
    clearTimeout: clock.clearTimeout,
  });
  return { clock, scene, view, scrolls, draws, events, forbidden, highlighter };
}

const lastDraw = (draws) => draws.at(-1) ?? [];

// ── pure helpers ────────────────────────────────────────────────────────

test("findElements matches the Excalidraw id or the host stamp, skips deleted ones, keeps the rest as missing", () => {
  const elements = [
    rect("a", 0, 0),
    rect("ex-b", 0, 0, 10, 10, { customData: { id: "b" } }),
    rect("c", 0, 0, 10, 10, { isDeleted: true }),
  ];
  const { found, missing } = findElements(elements, ["a", "b", "c", "d"]);
  assert.deepEqual(found.map((e) => e.id), ["a", "ex-b"]);
  assert.deepEqual(missing, ["c", "d"]);
});

test("elementBounds covers several elements, an arrow's points and a rotated box", () => {
  assert.deepEqual(elementBounds([rect("a", 10, 20, 100, 50), rect("b", -30, 5, 20, 20)]), {
    minX: -30,
    minY: 5,
    maxX: 110,
    maxY: 70,
  });
  const arrow = { id: "e", type: "arrow", x: 100, y: 100, width: 50, height: 40, angle: 0, points: [[0, 0], [-50, 40]] };
  assert.deepEqual(elementBounds([arrow]), { minX: 50, minY: 100, maxX: 100, maxY: 140 });
  const turned = elementBounds([rect("r", 0, 0, 100, 0, { angle: Math.PI / 2 })]);
  assert.ok(Math.abs(turned.minX - 50) < 1e-9 && Math.abs(turned.maxX - 50) < 1e-9);
  assert.ok(Math.abs(turned.minY + 50) < 1e-9 && Math.abs(turned.maxY - 50) < 1e-9);
});

test("screenBox maps scene bounds through scroll, zoom and the canvas offset, padded", () => {
  const bounds = { minX: 10, minY: 20, maxX: 110, maxY: 70 };
  const box = screenBox(bounds, { scrollX: 5, scrollY: -10, zoom: { value: 2 }, offsetLeft: 3, offsetTop: 4 });
  assert.deepEqual(box, {
    left: (10 + 5) * 2 + 3 - GLOW_PAD,
    top: (20 - 10) * 2 + 4 - GLOW_PAD,
    width: 100 * 2 + 2 * GLOW_PAD,
    height: 50 * 2 + 2 * GLOW_PAD,
  });
  // A scalar zoom is read the same way.
  assert.deepEqual(screenBox(bounds, { scrollX: 5, scrollY: -10, zoom: 2, offsetLeft: 3, offsetTop: 4 }), box);
});

// ── the highlighter ─────────────────────────────────────────────────────

test("an element already drawn is scrolled to and glows; show returns true", () => {
  const { scene, scrolls, draws, highlighter } = setup();
  scene.elements = [rect("a", 0, 0)];
  assert.equal(highlighter.show({ blockID: "a", emphasis: "highlight" }), true);
  assert.deepEqual(scrolls, [{ ids: ["a"], animate: true, fit: false }]);
  const boxes = lastDraw(draws);
  assert.equal(boxes.length, 1);
  assert.equal(boxes[0].id, "a");
  assert.equal(boxes[0].emphasis, "highlight");
});

test("the glow comes off once the fade ends", () => {
  const { clock, scene, draws, highlighter } = setup();
  scene.elements = [rect("a", 0, 0)];
  highlighter.show({ blockID: "a", emphasis: "highlight" });
  clock.advance(GLOW_MS.highlight - 1);
  highlighter.refresh();
  assert.equal(lastDraw(draws).length, 1);
  clock.advance(1);
  assert.deepEqual(lastDraw(draws), []);
});

test("pulse is shorter; none scrolls without a glow", () => {
  const { clock, scene, scrolls, draws, highlighter } = setup();
  scene.elements = [rect("a", 0, 0), rect("b", 300, 0)];
  highlighter.show({ blockID: "a", emphasis: "pulse" });
  assert.ok(GLOW_MS.pulse < GLOW_MS.highlight);
  clock.advance(GLOW_MS.pulse);
  assert.deepEqual(lastDraw(draws), []);
  highlighter.show({ blockID: "b", emphasis: "none" });
  assert.equal(scrolls.length, 2);
  assert.deepEqual(lastDraw(draws), []);
});

test("an element not drawn yet is held, then shown when it appears", () => {
  const { clock, scene, scrolls, draws, highlighter } = setup();
  assert.equal(highlighter.show({ blockID: "late", emphasis: "highlight" }), false);
  assert.equal(scrolls.length, 0);
  clock.advance(1000);
  highlighter.sceneChanged();
  assert.equal(scrolls.length, 0);
  scene.elements = [rect("late", 0, 0)];
  clock.advance(500);
  highlighter.sceneChanged();
  assert.deepEqual(scrolls, [{ ids: ["late"], animate: true, fit: false }]);
  assert.deepEqual(lastDraw(draws).map((b) => b.id), ["late"]);
});

test("a held element is still shown at 2999 ms and dropped at 3000 ms", () => {
  {
    const { clock, scene, scrolls, highlighter } = setup();
    highlighter.show({ blockID: "late", emphasis: "highlight" });
    clock.advance(PENDING_MS - 1);
    scene.elements = [rect("late", 0, 0)];
    highlighter.sceneChanged();
    assert.equal(scrolls.length, 1);
  }
  {
    const { clock, scene, scrolls, draws, events, highlighter } = setup();
    highlighter.show({ blockID: "never", emphasis: "pulse" });
    clock.advance(PENDING_MS);
    assert.deepEqual(events.at(-1), ["dropped", { blockIDs: ["never"], emphasis: "pulse", waitedMs: PENDING_MS }]);
    scene.elements = [rect("never", 0, 0)];
    highlighter.sceneChanged();
    assert.equal(scrolls.length, 0);
    assert.deepEqual(lastDraw(draws), []);
  }
});

test("several ids glow together; the ones not drawn yet are held and join when they appear", () => {
  const { clock, scene, scrolls, draws, events, highlighter } = setup();
  scene.elements = [rect("a", 0, 0), rect("b", 200, 0)];
  assert.equal(highlighter.show({ blockIDs: ["a", "b", "c"], emphasis: "highlight" }), true);
  assert.deepEqual(scrolls, [{ ids: ["a", "b"], animate: true, fit: false }]);
  assert.deepEqual(lastDraw(draws).map((b) => b.id), ["a", "b"]);
  assert.deepEqual(events.find(([e]) => e === "queued"), ["queued", { blockIDs: ["c"], emphasis: "highlight" }]);
  clock.advance(200);
  scene.elements = [...scene.elements, rect("c", 400, 0)];
  highlighter.sceneChanged();
  assert.deepEqual(lastDraw(draws).map((b) => b.id), ["a", "b", "c"]);
  assert.deepEqual(scrolls.at(-1).ids, ["a", "b", "c"], "the scroll keeps the earlier ones in view too");
  assert.deepEqual(events.find(([e]) => e === "applied-later"), [
    "applied-later",
    { blockIDs: ["c"], emphasis: "highlight", waitedMs: 200 },
  ]);
  // Each glow keeps its own clock: a and b end first, c 200 ms later.
  clock.advance(GLOW_MS.highlight - 200);
  assert.deepEqual(lastDraw(draws).map((b) => b.id), ["c"]);
  clock.advance(200);
  assert.deepEqual(lastDraw(draws), []);
});

test("the glow box follows a pan and a zoom while it is visible", () => {
  const { scene, view, draws, highlighter } = setup();
  scene.elements = [rect("a", 10, 20, 100, 50)];
  highlighter.show({ blockID: "a", emphasis: "highlight" });
  const before = lastDraw(draws)[0];
  assert.equal(before.left, 10 - GLOW_PAD);
  view.scrollX = 40;
  view.scrollY = -5;
  view.zoom = { value: 0.5 };
  highlighter.refresh();
  const after = lastDraw(draws)[0];
  assert.equal(after.left, (10 + 40) * 0.5 - GLOW_PAD);
  assert.equal(after.top, (20 - 5) * 0.5 - GLOW_PAD);
  assert.equal(after.width, 100 * 0.5 + 2 * GLOW_PAD);
  assert.equal(after.height, 50 * 0.5 + 2 * GLOW_PAD);
  assert.equal(after.startedAt, before.startedAt, "following a pan does not restart the fade");
});

test("a show never changes the scene, selects, or posts anything", () => {
  const { clock, scene, highlighter } = setup();
  const before = [rect("a", 0, 0, 100, 50, { strokeColor: "#000" })];
  scene.elements = before;
  const snapshot = JSON.stringify(before);
  // The highlighter's deps contain no way to write the scene or post to the
  // host; check it does not reach for one through the elements either.
  highlighter.show({ blockIDs: ["a", "missing"], emphasis: "highlight" });
  highlighter.sceneChanged();
  clock.advance(PENDING_MS + GLOW_MS.highlight);
  assert.equal(JSON.stringify(scene.elements), snapshot);
  assert.equal(scene.elements, before, "the elements array is not replaced");
  assert.equal("selectedElementIds" in scene, false);
});

test("an element larger than the viewport is fitted; reduced motion jumps instead of animating", () => {
  {
    const { scene, scrolls, highlighter } = setup({ viewport: { width: 400, height: 300 } });
    scene.elements = [rect("big", 0, 0, 2000, 100)];
    highlighter.show({ blockID: "big", emphasis: "highlight" });
    assert.deepEqual(scrolls, [{ ids: ["big"], animate: true, fit: true }]);
  }
  {
    const { scene, scrolls, highlighter } = setup({ reducedMotion: true });
    scene.elements = [rect("a", 0, 0)];
    highlighter.show({ blockID: "a", emphasis: "highlight" });
    assert.deepEqual(scrolls, [{ ids: ["a"], animate: false, fit: false }]);
  }
});

test("a small target at a low zoom is zoomed in to (fit with the readable clamp)", () => {
  const { scene, scrolls, highlighter } = setup({ viewport: { zoom: { value: 0.4 } } });
  // 100x50 at 0.4 is 40x20 on a 1000x800 viewport: far under 40% each way.
  scene.elements = [rect("a", 0, 0)];
  highlighter.show({ blockID: "a", emphasis: "highlight" });
  assert.deepEqual(scrolls, [{ ids: ["a"], animate: true, fit: true, zoomIn: true }]);
});

test("a small target under reduced motion zooms in the same way without animating", () => {
  const { scene, scrolls, highlighter } = setup({ reducedMotion: true, viewport: { zoom: { value: 0.4 } } });
  scene.elements = [rect("a", 0, 0)];
  highlighter.show({ blockID: "a", emphasis: "highlight" });
  assert.deepEqual(scrolls, [{ ids: ["a"], animate: false, fit: true, zoomIn: true }]);
});

test("a large target at a low zoom keeps the zoom-out fit, not a zoom in", () => {
  const { scene, scrolls, highlighter } = setup({ viewport: { zoom: { value: 0.4 } } });
  // 3000 wide at 0.4 is 1200 on screen: wider than the viewport.
  scene.elements = [rect("big", 0, 0, 3000, 100)];
  highlighter.show({ blockID: "big", emphasis: "highlight" });
  assert.deepEqual(scrolls, [{ ids: ["big"], animate: true, fit: true }]);
});

test("a target at a low zoom that already covers 40% of the viewport one way is only scrolled", () => {
  const { scene, scrolls, highlighter } = setup({ viewport: { zoom: { value: 0.4 } } });
  // 1100 wide at 0.4 is 440 on a 1000 viewport: 44%.
  scene.elements = [rect("wide", 0, 0, 1100, 50)];
  highlighter.show({ blockID: "wide", emphasis: "highlight" });
  assert.deepEqual(scrolls, [{ ids: ["wide"], animate: true, fit: false }]);
});

test("a small target at a readable zoom is only scrolled", () => {
  const { scene, scrolls, highlighter } = setup({ viewport: { zoom: { value: 0.8 } } });
  scene.elements = [rect("a", 0, 0)];
  highlighter.show({ blockID: "a", emphasis: "highlight" });
  assert.deepEqual(scrolls, [{ ids: ["a"], animate: true, fit: false }]);
});

test("a new show replaces the glow and the held ids of the last one", () => {
  const { scene, draws, scrolls, highlighter } = setup();
  scene.elements = [rect("a", 0, 0), rect("b", 300, 0)];
  highlighter.show({ blockIDs: ["a", "held"], emphasis: "highlight" });
  highlighter.show({ blockID: "b", emphasis: "highlight" });
  assert.deepEqual(lastDraw(draws).map((x) => x.id), ["b"]);
  scene.elements = [...scene.elements, rect("held", 600, 0)];
  highlighter.sceneChanged();
  assert.deepEqual(lastDraw(draws).map((x) => x.id), ["b"]);
  assert.equal(scrolls.length, 2);
});

test("an element deleted while it glows loses its glow", () => {
  const { scene, draws, highlighter } = setup();
  scene.elements = [rect("a", 0, 0)];
  highlighter.show({ blockID: "a", emphasis: "highlight" });
  scene.elements = [rect("a", 0, 0, 100, 50, { isDeleted: true })];
  highlighter.sceneChanged();
  assert.deepEqual(lastDraw(draws), []);
});

test("a missing or empty id is ignored", () => {
  const { scrolls, events, highlighter } = setup();
  assert.equal(highlighter.show({ blockID: "", emphasis: "highlight" }), false);
  assert.equal(highlighter.show({ blockIDs: [], emphasis: "highlight" }), false);
  assert.equal(highlighter.show(undefined), false);
  assert.equal(scrolls.length, 0);
  assert.deepEqual(events, []);
});

test("log reports received, found, queued, applied-later and emphasis like show.js", () => {
  const { clock, scene, events, highlighter } = setup();
  scene.elements = [rect("a", 0, 0)];
  highlighter.show({ blockIDs: ["a", "late"], emphasis: "highlight" });
  clock.advance(120);
  scene.elements = [...scene.elements, rect("late", 0, 0)];
  highlighter.sceneChanged();
  assert.deepEqual(events, [
    ["received", { blockIDs: ["a", "late"], emphasis: "highlight" }],
    ["found", { blockIDs: ["a"], emphasis: "highlight" }],
    ["emphasis", { blockIDs: ["a"], emphasis: "highlight", glow: true }],
    ["queued", { blockIDs: ["late"], emphasis: "highlight" }],
    ["applied-later", { blockIDs: ["late"], emphasis: "highlight", waitedMs: 120 }],
    ["emphasis", { blockIDs: ["late"], emphasis: "highlight", glow: true }],
  ]);
});

// ── review fixes ────────────────────────────────────────────────────────

test("an exact Excalidraw id wins over a label that carries the same host stamp", () => {
  // Swift stamps a node's bound label (and an edge's label) with the shape's
  // own customData.id, so the label must not be picked for the shape's id.
  const label = { id: "lbl", type: "text", x: 40, y: 10, width: 20, height: 10, angle: 0, containerId: "n1", customData: { id: "n1" } };
  const shape = rect("n1", 0, 0, 100, 50, { customData: { id: "n1" } });
  const { found } = findElements([label, shape], ["n1"]);
  assert.deepEqual(found.map((e) => e.id), ["n1"]);
});

test("a person-drawn shape is found by its host id user-<elementID>", () => {
  const { found, missing } = findElements([rect("abc", 0, 0)], ["user-abc"]);
  assert.deepEqual(found.map((e) => e.id), ["abc"]);
  assert.deepEqual(missing, []);
});

test("when held ids arrive, the scroll covers every found element of the request", () => {
  const { scene, scrolls, draws, highlighter } = setup();
  scene.elements = [rect("a", 0, 0)];
  highlighter.show({ blockIDs: ["a", "late"], emphasis: "highlight" });
  scene.elements = [...scene.elements, rect("late", 900, 0)];
  highlighter.sceneChanged();
  assert.deepEqual(scrolls.at(-1).ids, ["a", "late"]);
  assert.deepEqual(lastDraw(draws).map((b) => b.id), ["a", "late"]);
});

test("a show on a hidden page starts its glow timer only once the page is visible", () => {
  const clock = fakeClock();
  const scene = { elements: [rect("a", 0, 0)] };
  const draws = [];
  const page = { hidden: true };
  const highlighter = createWhiteboardHighlighter({
    getElements: () => scene.elements,
    getViewport: () => ({ scrollX: 0, scrollY: 0, zoom: { value: 1 }, width: 1000, height: 800 }),
    scrollTo: () => {},
    draw: (boxes) => draws.push(boxes),
    prefersReducedMotion: () => false,
    isHidden: () => page.hidden,
    now: clock.now,
    setTimeout: clock.setTimeout,
    clearTimeout: clock.clearTimeout,
  });
  assert.equal(highlighter.show({ blockID: "a", emphasis: "highlight" }), true);
  clock.advance(GLOW_MS.highlight * 3);
  assert.deepEqual(lastDraw(draws), [], "nothing is drawn while nobody can see it");
  page.hidden = false;
  highlighter.visibilityChanged();
  const [box] = lastDraw(draws);
  assert.equal(box.id, "a");
  assert.equal(box.startedAt, GLOW_MS.highlight * 3, "the fade starts when the page is shown");
  clock.advance(GLOW_MS.highlight - 1);
  highlighter.refresh();
  assert.equal(lastDraw(draws).length, 1);
  clock.advance(1);
  assert.deepEqual(lastDraw(draws), []);
});

test("an emphasis named like an Object.prototype key is treated as none", () => {
  const { scene, draws, events, highlighter } = setup();
  scene.elements = [rect("a", 0, 0)];
  highlighter.show({ blockID: "a", emphasis: "toString" });
  assert.deepEqual(events[0], ["received", { blockIDs: ["a"], emphasis: "none" }]);
  assert.deepEqual(lastDraw(draws), []);
});

test("an empty blockIDs list falls back to blockID", () => {
  const { scene, scrolls, highlighter } = setup();
  scene.elements = [rect("a", 0, 0)];
  assert.equal(highlighter.show({ blockIDs: [], blockID: "a", emphasis: "highlight" }), true);
  assert.deepEqual(scrolls.at(-1).ids, ["a"]);
});

// ── One glow for a large draw, rapid shows, reduced motion ──

function box(id, left, top, width = 50, height = 50, startedAt = 0) {
  return { id, emphasis: "highlight", startedAt, delayMs: 0, still: false, left, top, width, height };
}

test("glowBoxes: up to six small boxes stay one glow each", () => {
  const viewport = { width: 1000, height: 800 };
  const boxes = Array.from({ length: UNION_MIN_COUNT - 1 }, (_, i) => box(`e${i}`, i * 60, 0));
  assert.equal(UNION_MIN_COUNT, 7);
  assert.deepEqual(glowBoxes(boxes, viewport), boxes);
  assert.deepEqual(glowBoxes([], viewport), []);
});

test("glowBoxes: seven or more boxes become one glow around all of them, with the earliest start", () => {
  const viewport = { width: 1000, height: 800 };
  const boxes = Array.from({ length: UNION_MIN_COUNT }, (_, i) => box(`e${i}`, 10 + i * 60, 20 + i, 50, 50, 100 - i));
  const [union, ...rest] = glowBoxes(boxes, viewport);
  assert.equal(rest.length, 0);
  assert.equal(union.id, "union");
  assert.equal(union.count, 7);
  assert.equal(union.outlineOnly, true, "a group is context without a filled yellow wash");
  assert.equal(union.startedAt, 94);
  assert.deepEqual([union.left, union.top, union.width, union.height], [10, 20, 6 * 60 + 50, 6 + 50]);
});

test("a structural table frame is outline-only while a row cue keeps active emphasis", () => {
  const { scene, draws, highlighter } = setup();
  const frame = rect("table", 0, 0);
  frame.customData = { role: "table-frame" };
  const row = rect("row", 0, 60);
  row.customData = { role: "table-row" };
  scene.elements = [frame, row];
  highlighter.show({ blockID: "table", emphasis: "highlight" });
  assert.equal(lastDraw(draws)[0].outlineOnly, true);
  highlighter.show({ blockID: "row", emphasis: "highlight" });
  assert.equal(lastDraw(draws)[0].outlineOnly ?? false, false);
});

test("glowBoxes: two boxes that together cover most of the viewport become one glow", () => {
  const viewport = { width: 1000, height: 800 };
  assert.equal(UNION_VIEWPORT_SHARE, 0.6);
  const wide = [box("a", 0, 0, 400, 700), box("b", 600, 0, 400, 700)]; // shared box 1000×700 = 87.5 %
  assert.deepEqual(glowBoxes(wide, viewport).map((b) => b.id), ["union"]);
  const small = [box("a", 0, 0, 100, 100), box("b", 800, 600, 100, 100)]; // two small boxes far apart: 900×700 = 78.75 %
  assert.deepEqual(glowBoxes(small, viewport).map((b) => b.id), ["union"], "spread out counts by the shared box");
  const near = [box("a", 0, 0, 100, 100), box("b", 200, 0, 100, 100)]; // 300×100 = 3.75 %
  assert.deepEqual(glowBoxes(near, viewport).map((b) => b.id), ["a", "b"]);
  const one = [box("a", 0, 0, 1000, 800)];
  assert.deepEqual(glowBoxes(one, viewport).map((b) => b.id), ["a"], "a single element keeps its own id");
});

test("a show naming a large draw draws one glow", () => {
  const { scene, draws, highlighter } = setup();
  scene.elements = Array.from({ length: 8 }, (_, i) => rect(`n${i}`, i * 110, 0));
  highlighter.show({ blockIDs: scene.elements.map((e) => e.id), emphasis: "highlight" });
  const boxes = lastDraw(draws);
  assert.equal(boxes.length, 1);
  assert.equal(boxes[0].id, "union");
  assert.equal(boxes[0].left, -GLOW_PAD);
  assert.equal(boxes[0].width, 7 * 110 + 100 + 2 * GLOW_PAD);
});

test("a held element that joins a one-glow draw ends with it: the glow goes once and never comes back", () => {
  const { clock, scene, draws, highlighter } = setup();
  scene.elements = Array.from({ length: 7 }, (_, i) => rect(`n${i}`, i * 110, 0));
  highlighter.show({ blockIDs: [...scene.elements.map((e) => e.id), "late"], emphasis: "highlight" });
  const first = lastDraw(draws);
  assert.deepEqual(first.map((b) => b.id), ["union"]);
  clock.advance(400);
  scene.elements = [...scene.elements, rect("late", 0, 200)];
  highlighter.sceneChanged();
  const joined = lastDraw(draws);
  assert.deepEqual(joined.map((b) => b.id), ["union"]);
  assert.equal(joined[0].startedAt, first[0].startedAt, "same glow, same clock: no restart");
  assert.equal(joined[0].height, 250 + 2 * GLOW_PAD, "the late element is inside the one glow's box");
  const before = draws.length;
  clock.advance(GLOW_MS.highlight - 400);
  assert.deepEqual(lastDraw(draws), [], "the glow ends when the first batch's fade ends");
  highlighter.refresh();
  clock.advance(1000);
  highlighter.refresh();
  const after = draws.slice(before);
  assert.ok(after.every((boxes) => boxes.length === 0), `nothing glows again after the one glow ends: ${JSON.stringify(after.map((b) => b.map((x) => `${x.id}|${x.startedAt}`)))}`);
});

test("the one-glow-or-many choice holds while the view zooms, so the glow does not change shape mid-fade", () => {
  const { scene, view, draws, highlighter } = setup();
  // Shared box about 900×600 of a 1000×800 view: over 60 %, one glow.
  scene.elements = [rect("a", 0, 0, 100, 100), rect("b", 800, 500, 100, 100)];
  highlighter.show({ blockIDs: ["a", "b"], emphasis: "highlight" });
  assert.deepEqual(lastDraw(draws).map((b) => b.id), ["union"]);
  // A fit-to-view scroll zooms out under the glow: the same pair now covers far less.
  view.zoom = { value: 0.5 };
  highlighter.refresh();
  assert.deepEqual(lastDraw(draws).map((b) => b.id), ["union"]);
  // And the other way: two glows stay two when a zoom in makes them cover most of the view.
  const second = setup();
  second.scene.elements = [rect("a", 0, 0, 100, 100), rect("b", 400, 300, 100, 100)]; // about 25 %
  second.highlighter.show({ blockIDs: ["a", "b"], emphasis: "highlight" });
  assert.deepEqual(lastDraw(second.draws).map((b) => b.id), ["a", "b"]);
  second.view.zoom = { value: 2 };
  second.highlighter.refresh();
  assert.deepEqual(lastDraw(second.draws).map((b) => b.id), ["a", "b"]);
});

test("rapid shows: each replaces the last with no stacking; a replacement skips its fade in", () => {
  const { clock, scene, draws, scrolls, highlighter } = setup();
  scene.elements = [rect("a", 0, 0), rect("b", 300, 0), rect("c", 600, 0)];
  highlighter.show({ blockID: "a", emphasis: "highlight" });
  assert.equal(lastDraw(draws)[0].delayMs, 0, "the first glow fades in");
  clock.advance(400);
  highlighter.show({ blockID: "b", emphasis: "highlight" });
  clock.advance(400);
  highlighter.show({ blockID: "c", emphasis: "highlight" });
  const boxes = lastDraw(draws);
  assert.deepEqual(boxes.map((b) => b.id), ["c"]);
  assert.equal(boxes[0].delayMs, -200);
  assert.equal(scrolls.length, 3);
  clock.advance(GLOW_MS.highlight - 200 - 1);
  highlighter.refresh();
  assert.deepEqual(lastDraw(draws).map((b) => b.id), ["c"]);
  clock.advance(1);
  assert.deepEqual(lastDraw(draws), []);
});

test("a show after the last glow ended fades in from the start", () => {
  const { clock, scene, draws, highlighter } = setup();
  scene.elements = [rect("a", 0, 0), rect("b", 300, 0)];
  highlighter.show({ blockID: "a", emphasis: "highlight" });
  clock.advance(GLOW_MS.highlight);
  highlighter.show({ blockID: "b", emphasis: "highlight" });
  assert.equal(lastDraw(draws)[0].delayMs, 0);
});

test("reduced motion: the glow is a still outline with no fade delay, kept its full length; the scroll jumps", () => {
  const { clock, scene, draws, scrolls, highlighter } = setup({ reducedMotion: true });
  scene.elements = [rect("a", 0, 0), rect("b", 300, 0)];
  highlighter.show({ blockID: "a", emphasis: "highlight" });
  clock.advance(300);
  highlighter.show({ blockID: "b", emphasis: "highlight" });
  const [glow] = lastDraw(draws);
  assert.equal(glow.still, true);
  assert.equal(glow.delayMs, 0);
  assert.equal(scrolls.every((s) => s.animate === false), true);
  clock.advance(GLOW_MS.highlight - 1);
  highlighter.refresh();
  assert.equal(lastDraw(draws).length, 1);
  clock.advance(1);
  assert.deepEqual(lastDraw(draws), []);
  {
    const { scene: s2, draws: d2, highlighter: h2 } = setup();
    s2.elements = [rect("a", 0, 0)];
    h2.show({ blockID: "a", emphasis: "highlight" });
    assert.equal(lastDraw(d2)[0].still, false);
  }
});

// ── keep: cues named in one reply stay lit together until cleared ──

const ids = (draws) => lastDraw(draws).map((b) => b.id);

test("keep adds to the glows on screen and they stay lit past the timer", () => {
  const { clock, scene, draws, highlighter } = setup();
  scene.elements = [rect("c", 0, 0), rect("d", 300, 0)];
  assert.equal(highlighter.show({ blockID: "c", emphasis: "highlight", keep: true }), true);
  clock.advance(500);
  highlighter.show({ blockID: "d", emphasis: "highlight", keep: true });
  assert.deepEqual(ids(draws), ["c", "d"]);
  const [c, d] = lastDraw(draws);
  assert.equal(c.kept, true);
  assert.equal(d.kept, true);
  assert.equal(d.delayMs, 0, "a kept glow added beside another fades in as usual");
  assert.equal(c.startedAt, 0, "the earlier glow is not restarted");
  clock.advance(GLOW_MS.highlight * 10);
  highlighter.refresh();
  assert.deepEqual(ids(draws), ["c", "d"], "kept glows have no fade out on a timer");
});

test("clearShow fades every kept glow out over the normal fade-out length", () => {
  const { clock, scene, draws, events, highlighter } = setup();
  scene.elements = [rect("c", 0, 0), rect("d", 300, 0)];
  highlighter.show({ blockIDs: ["c", "d"], emphasis: "highlight", keep: true });
  clock.advance(5000);
  highlighter.clearShow();
  const out = lastDraw(draws);
  assert.deepEqual(out.map((b) => b.id), ["c", "d"]);
  assert.ok(out.every((b) => b.phase === "out" && b.fadeStartedAt === 5000));
  assert.equal(fadeOutMs("highlight"), 560);
  clock.advance(fadeOutMs("highlight") - 1);
  highlighter.refresh();
  assert.deepEqual(ids(draws), ["c", "d"]);
  clock.advance(1);
  assert.deepEqual(lastDraw(draws), []);
  assert.equal(highlighter.glowing, false);
  assert.deepEqual(events.at(-1), ["cleared", { blockIDs: ["c", "d"], emphasis: "highlight" }]);
});

test("clearShow under reduced motion removes the kept glows at once", () => {
  const { scene, draws, highlighter } = setup({ reducedMotion: true });
  scene.elements = [rect("c", 0, 0)];
  highlighter.show({ blockID: "c", emphasis: "highlight", keep: true });
  assert.equal(lastDraw(draws)[0].still, true);
  highlighter.clearShow();
  assert.deepEqual(lastDraw(draws), []);
});

test("clearShow drops held ids", () => {
  const { scene, scrolls, draws, highlighter } = setup();
  highlighter.show({ blockID: "late", emphasis: "highlight", keep: true });
  highlighter.clearShow();
  scene.elements = [rect("late", 0, 0)];
  highlighter.sceneChanged();
  assert.equal(scrolls.length, 0);
  assert.deepEqual(lastDraw(draws), []);
});

test("with keep a held id waits 8 s: shown at 7999 ms, dropped at 8000 ms", () => {
  assert.equal(KEEP_PENDING_MS, 8000);
  {
    const { clock, scene, draws, highlighter } = setup();
    highlighter.show({ blockID: "late", emphasis: "highlight", keep: true });
    clock.advance(KEEP_PENDING_MS - 1);
    scene.elements = [rect("late", 0, 0)];
    highlighter.sceneChanged();
    assert.deepEqual(ids(draws), ["late"]);
    assert.equal(lastDraw(draws)[0].kept, true);
  }
  {
    const { clock, scene, draws, events, highlighter } = setup();
    highlighter.show({ blockID: "never", emphasis: "highlight", keep: true });
    clock.advance(KEEP_PENDING_MS);
    assert.deepEqual(events.at(-1), ["dropped", { blockIDs: ["never"], emphasis: "highlight", waitedMs: KEEP_PENDING_MS }]);
    scene.elements = [rect("never", 0, 0)];
    highlighter.sceneChanged();
    assert.deepEqual(lastDraw(draws), []);
  }
});

test("a keep show does not drop the ids an earlier keep show is holding", () => {
  const { scene, draws, highlighter } = setup();
  scene.elements = [rect("c", 0, 0)];
  highlighter.show({ blockID: "late", emphasis: "highlight", keep: true });
  highlighter.show({ blockID: "c", emphasis: "highlight", keep: true });
  scene.elements = [...scene.elements, rect("late", 300, 0)];
  highlighter.sceneChanged();
  assert.deepEqual(ids(draws), ["c", "late"]);
});

test("a show without keep still replaces kept glows and their held ids, exactly as before", () => {
  const { clock, scene, draws, highlighter } = setup();
  scene.elements = [rect("c", 0, 0), rect("d", 300, 0), rect("e", 600, 0)];
  highlighter.show({ blockIDs: ["c", "held"], emphasis: "highlight", keep: true });
  highlighter.show({ blockID: "d", emphasis: "highlight", keep: true });
  highlighter.show({ blockID: "e", emphasis: "highlight" });
  assert.deepEqual(ids(draws), ["e"]);
  assert.equal(lastDraw(draws)[0].kept, false);
  scene.elements = [...scene.elements, rect("held", 900, 0)];
  highlighter.sceneChanged();
  assert.deepEqual(ids(draws), ["e"]);
  clock.advance(GLOW_MS.highlight);
  assert.deepEqual(lastDraw(draws), []);
});

test("a kept id named again with keep is not restarted", () => {
  const { clock, scene, draws, highlighter } = setup();
  scene.elements = [rect("c", 0, 0)];
  highlighter.show({ blockID: "c", emphasis: "highlight", keep: true });
  clock.advance(700);
  highlighter.show({ blockID: "c", emphasis: "highlight", keep: true });
  assert.equal(lastDraw(draws)[0].startedAt, 0);
});

test("a timed glow named with keep becomes kept without a dip", () => {
  const { clock, scene, draws, highlighter } = setup();
  scene.elements = [rect("c", 0, 0)];
  highlighter.show({ blockID: "c", emphasis: "highlight" });
  clock.advance(400);
  highlighter.show({ blockID: "c", emphasis: "highlight", keep: true });
  const [c] = lastDraw(draws);
  assert.equal(c.kept, true);
  assert.equal(c.delayMs, -fadeInMs("highlight"), "skips its fade in: it is already lit");
  clock.advance(GLOW_MS.highlight * 3);
  highlighter.refresh();
  assert.deepEqual(ids(draws), ["c"]);
});

test("keep: one-or-many is decided at the first pair and does not flip back as ids are added", () => {
  const { scene, draws, highlighter } = setup();
  // Two small glows close together: separate.
  scene.elements = [rect("a", 0, 0, 100, 100), rect("b", 200, 0, 100, 100), rect("far", 800, 600, 100, 100)];
  highlighter.show({ blockID: "a", emphasis: "highlight", keep: true });
  highlighter.show({ blockID: "b", emphasis: "highlight", keep: true });
  assert.deepEqual(ids(draws), ["a", "b"]);
  // The third widens the shared box past 60 % of the view: still separate.
  highlighter.show({ blockID: "far", emphasis: "highlight", keep: true });
  assert.deepEqual(ids(draws), ["a", "b", "far"]);
});

test("keep: reaching seven ids turns the set into one glow once, and it never splits back", () => {
  const { clock, scene, draws, highlighter } = setup();
  scene.elements = Array.from({ length: 8 }, (_, i) => rect(`n${i}`, i * 110, 0));
  for (let i = 0; i < UNION_MIN_COUNT - 1; i++) {
    highlighter.show({ blockID: `n${i}`, emphasis: "highlight", keep: true });
    clock.advance(100);
  }
  assert.equal(lastDraw(draws).length, UNION_MIN_COUNT - 1);
  highlighter.show({ blockID: `n${UNION_MIN_COUNT - 1}`, emphasis: "highlight", keep: true });
  const [union, ...rest] = lastDraw(draws);
  assert.equal(rest.length, 0);
  assert.equal(union.id, "union");
  assert.equal(union.kept, true);
  assert.equal(union.startedAt, 0, "the one glow keeps the first glow's clock, so it does not fade in again");
  highlighter.show({ blockID: "n7", emphasis: "highlight", keep: true });
  assert.deepEqual(ids(draws), ["union"]);
  assert.equal(lastDraw(draws)[0].count, 8);
  // Deleting two drops the set under seven: still one glow.
  scene.elements = scene.elements.slice(0, 5);
  highlighter.sceneChanged();
  assert.deepEqual(ids(draws), ["union"]);
  clock.advance(GLOW_MS.highlight * 5);
  highlighter.refresh();
  assert.deepEqual(ids(draws), ["union"], "a kept one glow stays lit");
  highlighter.clearShow();
  assert.equal(lastDraw(draws)[0].phase, "out");
  clock.advance(fadeOutMs("highlight"));
  assert.deepEqual(lastDraw(draws), []);
});

test("a keep show during a clear's fade out lights the new id fresh and relights a fading one", () => {
  const { clock, scene, draws, highlighter } = setup();
  scene.elements = [rect("c", 0, 0), rect("d", 300, 0)];
  highlighter.show({ blockIDs: ["c", "d"], emphasis: "highlight", keep: true });
  clock.advance(1000);
  highlighter.clearShow();
  clock.advance(100);
  highlighter.show({ blockID: "d", emphasis: "highlight", keep: true });
  const boxes = lastDraw(draws);
  assert.deepEqual(boxes.map((b) => `${b.id}:${b.phase}`), ["c:out", "d:in"], "d is not drawn twice");
  clock.advance(fadeOutMs("highlight"));
  assert.deepEqual(ids(draws), ["d"]);
});

test("keep and clearShow never change the scene", () => {
  const { clock, scene, highlighter } = setup();
  const before = [rect("a", 0, 0, 100, 50, { strokeColor: "#000" })];
  scene.elements = before;
  const snapshot = JSON.stringify(before);
  highlighter.show({ blockIDs: ["a", "missing"], emphasis: "highlight", keep: true });
  highlighter.sceneChanged();
  clock.advance(KEEP_PENDING_MS);
  highlighter.clearShow();
  clock.advance(1000);
  assert.equal(JSON.stringify(scene.elements), snapshot);
  assert.equal(scene.elements, before);
});

// ── The element a person just changed ───────────────────────────────────
// After a whiteboard edit the host shows the changed element through `show`. A person's shape is
// `user-<elementID>` until a model push stamps it; a deleted element is never shown.

function arrow(id, x, y, points, extra = {}) {
  const xs = points.map((p) => p[0]);
  const ys = points.map((p) => p[1]);
  return {
    id,
    type: "arrow",
    x,
    y,
    width: Math.max(...xs) - Math.min(...xs),
    height: Math.max(...ys) - Math.min(...ys),
    angle: 0,
    isDeleted: false,
    points,
    ...extra,
  };
}

test("a just-added arrow named user-<elementID> glows around its points", () => {
  const { scene, draws, highlighter } = setup();
  scene.elements = [rect("a", 0, 0), rect("f", 300, 200), arrow("xyz", 100, 25, [[0, 0], [200, 175]])];
  assert.equal(highlighter.show({ blockID: "user-xyz", emphasis: "highlight" }), true);
  const [box] = lastDraw(draws);
  assert.equal(box.id, "user-xyz");
  assert.deepEqual(
    { left: box.left, top: box.top, width: box.width, height: box.height },
    { left: 100 - GLOW_PAD, top: 25 - GLOW_PAD, width: 200 + 2 * GLOW_PAD, height: 175 + 2 * GLOW_PAD },
  );
});

test("a show for an arrow not on the page yet is held and lights when the scene brings it", () => {
  const { clock, scene, draws, highlighter } = setup();
  scene.elements = [rect("a", 0, 0), rect("f", 300, 200)];
  assert.equal(highlighter.show({ blockID: "user-xyz", emphasis: "highlight" }), false);
  assert.deepEqual(lastDraw(draws) ?? [], []);
  clock.advance(PENDING_MS - 500);
  scene.elements = [...scene.elements, arrow("xyz", 100, 25, [[0, 0], [200, 175]])];
  highlighter.sceneChanged();
  assert.deepEqual(lastDraw(draws).map((b) => b.id), ["user-xyz"]);
});

test("after a model push re-renders the arrow under its host id, the same show finds it", () => {
  const { scene, draws, highlighter } = setup();
  scene.elements = [arrow("user-xyz", 100, 25, [[0, 0], [200, 175]], { customData: { id: "user-xyz" } })];
  assert.equal(highlighter.show({ blockID: "user-xyz", emphasis: "highlight" }), true);
  assert.deepEqual(lastDraw(draws).map((b) => b.id), ["user-xyz"]);
});

test("the glow of a node the person moved is drawn where the node is now and follows a further move", () => {
  const { scene, draws, highlighter } = setup();
  scene.elements = [rect("c", 400, 300, 100, 50, { customData: { id: "c" } })];
  highlighter.show({ blockID: "c", emphasis: "highlight" });
  assert.equal(lastDraw(draws)[0].left, 400 - GLOW_PAD);
  scene.elements = [rect("c", 450, 320, 100, 50, { customData: { id: "c" } })];
  highlighter.sceneChanged();
  const [box] = lastDraw(draws);
  assert.equal(box.left, 450 - GLOW_PAD);
  assert.equal(box.top, 320 - GLOW_PAD);
});

test("a show for a deleted element draws no glow and is dropped after the hold", () => {
  const { clock, scene, draws, events, highlighter } = setup();
  scene.elements = [rect("c", 0, 0, 100, 50, { isDeleted: true })];
  assert.equal(highlighter.show({ blockID: "c", emphasis: "highlight" }), false);
  clock.advance(PENDING_MS + 1);
  highlighter.sceneChanged();
  assert.deepEqual(lastDraw(draws) ?? [], []);
  assert.ok(events.some(([event, fields]) => event === "dropped" && fields.blockIDs[0] === "c"));
});

// ── A label on a kept glow ──────────────────────────────────────────────

test("a show's label rides on the glow of its first id, and nowhere else", () => {
  const { scene, draws, highlighter } = setup();
  scene.elements = [rect("c", 0, 0), rect("d", 300, 0)];
  highlighter.show({ blockID: "c", emphasis: "highlight", keep: true });
  highlighter.show({ blockIDs: ["d", "c"], emphasis: "highlight", keep: true, label: " queued from A,  distance 1 " });
  const boxes = lastDraw(draws);
  const byID = Object.fromEntries(boxes.map((b) => [b.id, b]));
  assert.equal(byID.d.label, "queued from A, distance 1");
  assert.equal(byID.c.label ?? null, null);
});

test("a show without a label draws no label, and a label over 40 characters is dropped", () => {
  const { scene, draws, highlighter } = setup();
  scene.elements = [rect("c", 0, 0)];
  highlighter.show({ blockID: "c", emphasis: "highlight", keep: true });
  assert.equal(lastDraw(draws)[0].label ?? null, null);
  highlighter.clearShow();
  highlighter.show({ blockID: "c", emphasis: "highlight", keep: true, label: "x".repeat(41) });
  assert.equal(lastDraw(draws)[0].label ?? null, null);
});

test("a held id's label is drawn when the element arrives", () => {
  const { scene, draws, highlighter } = setup();
  highlighter.show({ blockID: "late", emphasis: "highlight", keep: true, label: "arrives later" });
  scene.elements = [rect("late", 0, 0)];
  highlighter.sceneChanged();
  assert.equal(lastDraw(draws)[0].label, "arrives later");
});

test("one glow around a large set keeps the label", () => {
  const { scene, draws, highlighter } = setup();
  const ids = Array.from({ length: UNION_MIN_COUNT }, (_, i) => `n${i}`);
  scene.elements = ids.map((id, i) => rect(id, i * 120, 0));
  highlighter.show({ blockIDs: ids, emphasis: "highlight", keep: true, label: "all of these" });
  const boxes = lastDraw(draws);
  assert.equal(boxes.length, 1);
  assert.equal(boxes[0].id, "union");
  assert.equal(boxes[0].label, "all of these");
});

test("clearShow takes the label off with its glow", () => {
  const { clock, scene, draws, highlighter } = setup();
  scene.elements = [rect("c", 0, 0)];
  highlighter.show({ blockID: "c", emphasis: "highlight", keep: true, label: "here" });
  highlighter.clearShow();
  clock.advance(fadeOutMs("highlight") + 1);
  assert.deepEqual(lastDraw(draws), []);
});
