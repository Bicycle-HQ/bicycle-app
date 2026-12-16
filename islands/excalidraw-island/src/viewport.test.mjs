// Run with: node --test src/viewport.test.mjs
//
// A non-finite scroll leaves the canvas blank and unpannable, and every `change` carries the NaN
// on. These pure helpers guard both sides of `api.updateScene`.
import test from "node:test";
import assert from "node:assert/strict";
import { usableAppState, healedViewport, bottomBarInset, topBarInset, fitZoom, topBarBottom, cameraShowsContent } from "./viewport.js";

test("a finite viewport inside Excalidraw's zoom bounds is accepted", () => {
  assert.deepEqual(usableAppState({ scrollX: 1.5, scrollY: -2, zoom: { value: 0.25 } }), {
    scrollX: 1.5,
    scrollY: -2,
    zoom: { value: 0.25 },
  });
});

test("a scalar zoom is accepted and re-wrapped the way Excalidraw wants it", () => {
  assert.deepEqual(usableAppState({ scrollX: 0, scrollY: 0, zoom: 1 }), {
    scrollX: 0,
    scrollY: 0,
    zoom: { value: 1 },
  });
});

test("a non-finite scroll is refused outright", () => {
  assert.equal(usableAppState({ scrollX: NaN, scrollY: 0, zoom: 1 }), null);
  assert.equal(usableAppState({ scrollX: 0, scrollY: Infinity, zoom: 1 }), null);
  assert.equal(usableAppState({ scrollX: null, scrollY: null, zoom: 0.25 }), null);
});

test("a zoom outside Excalidraw's own bounds is refused", () => {
  assert.equal(usableAppState({ scrollX: 0, scrollY: 0, zoom: 0 }), null);
  assert.equal(usableAppState({ scrollX: 0, scrollY: 0, zoom: 0.05 }), null);
  assert.equal(usableAppState({ scrollX: 0, scrollY: 0, zoom: 31 }), null);
  assert.equal(usableAppState({ scrollX: 0, scrollY: 0, zoom: NaN }), null);
});

test("nothing at all is refused, not defaulted", () => {
  assert.equal(usableAppState(undefined), null);
  assert.equal(usableAppState({}), null);
});

test("a live state that is already fine needs no healing", () => {
  assert.equal(healedViewport({ scrollX: 3, scrollY: 4, zoom: { value: 2 } }), null);
});

test("a NaN scroll heals back to the origin", () => {
  assert.deepEqual(healedViewport({ scrollX: NaN, scrollY: 4, zoom: { value: 2 } }), {
    scrollX: 0,
    scrollY: 0,
  });
});

test("a NaN zoom heals too, back to 1", () => {
  assert.deepEqual(healedViewport({ scrollX: NaN, scrollY: NaN, zoom: { value: NaN } }), {
    scrollX: 0,
    scrollY: 0,
    zoom: { value: 1 },
  });
  assert.deepEqual(healedViewport({ scrollX: 1, scrollY: 2, zoom: { value: 0 } }), {
    zoom: { value: 1 },
  });
});

test("a missing live state is left alone — there is nothing to heal", () => {
  assert.equal(healedViewport(undefined), null);
});

test("bottomBarInset: strip below the bar's top edge, never negative", () => {
  assert.equal(bottomBarInset(700, 800), 100);
  assert.equal(bottomBarInset(900, 800), 0);
  assert.equal(bottomBarInset(undefined, 800), 0);
});

test("fitZoom: exact fit in the clear canvas, not floored to a 0.1 step", () => {
  // 1000 tall into (500 - 100) * 0.9 = 360 → 0.36, where Excalidraw shows 0.3.
  const zoom = fitZoom([0, 0, 100, 1000], { width: 1000, height: 500, bottom: 100 });
  assert.ok(Math.abs(zoom - 0.36) < 1e-9, `zoom ${zoom}`);
});

test("fitZoom: capped at maxZoom and floored at Excalidraw's minimum", () => {
  assert.equal(fitZoom([0, 0, 10, 10], { width: 1000, height: 500, maxZoom: 1 }), 1);
  assert.equal(fitZoom([0, 0, 10, 1e6], { width: 1000, height: 500 }), 0.1);
});

test("fitZoom: unusable bounds or no clear canvas give undefined", () => {
  assert.equal(fitZoom(undefined, { width: 1000, height: 500 }), undefined);
  assert.equal(fitZoom([0, 0, 10, 10], { width: 1000, height: 100, bottom: 100 }), undefined);
});

test("topBarInset: the toolbar's lowest edge plus a gap, never negative or past the window", () => {
  assert.equal(topBarInset(60, 800), 68);
  assert.equal(topBarInset(60, 800, 0), 60);
  assert.equal(topBarInset(0, 800), 0);
  assert.equal(topBarInset(undefined, 800), 0);
  assert.equal(topBarInset(900, 800), 800);
});

test("fitZoom: reserves the top toolbar as well as the bottom bar", () => {
  // 1000 tall into (500 - 60 - 100) * 0.9 = 306 -> 0.306.
  const zoom = fitZoom([0, 0, 100, 1000], { width: 1000, height: 500, top: 60, bottom: 100 });
  assert.ok(Math.abs(zoom - 0.306) < 1e-9, `zoom ${zoom}`);
  assert.equal(fitZoom([0, 0, 10, 10], { width: 1000, height: 100, top: 50, bottom: 50 }), undefined);
});

// The compact layout's bottom bar is `.Island.App-toolbar` too; measured rects from a 710x434
// sketch island.
test("topBarBottom: a bar in the lower half of the canvas is not a top bar", () => {
  const rects = [
    { left: 152, right: 557, top: 16, bottom: 60 },   // shape toolbar
    { left: 673, right: 710, top: 80, bottom: 182 },  // compact misc-tools: a column at the right edge, not a top bar
    { left: 560, right: 700, top: 16, bottom: 60 },   // wide misc-tools: a row beside the toolbar (counted)
    { left: 14, right: 696, top: 372, bottom: 420 }, // the bottom bar, also .App-toolbar
  ];
  assert.equal(topBarBottom(rects, 434), 60);
  assert.equal(topBarBottom([], 434), 0);
  assert.equal(topBarBottom([{ top: NaN, bottom: NaN }], 434), 0);
});

test("cameraShowsContent: a camera that shows none of the drawing in the clear canvas is not one to keep", () => {
  const bounds = [80, 80, 760, 536];
  const canvas = { width: 710, height: 434, top: 68, bottom: 62 };
  // The camera the bad fit produced: zoom 0.1, the drawing a 68x46 speck under the bottom bar.
  assert.equal(cameraShowsContent({ scrollX: 3130, scrollY: 3692, zoom: 0.1 }, bounds, canvas), false);
  assert.equal(cameraShowsContent({ scrollX: 0, scrollY: 0, zoom: 1 }, bounds, canvas), true);
  assert.equal(cameraShowsContent({ scrollX: -10, scrollY: -20, zoom: { value: 0.6 } }, bounds, canvas), true);
  // Scrolled clean off to the left.
  assert.equal(cameraShowsContent({ scrollX: -2000, scrollY: 0, zoom: 1 }, bounds, canvas), false);
  // No drawing, or no usable canvas: nothing to judge, the camera stands.
  assert.equal(cameraShowsContent({ scrollX: 3130, scrollY: 3692, zoom: 0.1 }, [Infinity, Infinity, -Infinity, -Infinity], canvas), true);
  assert.equal(cameraShowsContent({ scrollX: 3130, scrollY: 3692, zoom: 0.1 }, bounds, { width: 0, height: 0 }), true);
});
