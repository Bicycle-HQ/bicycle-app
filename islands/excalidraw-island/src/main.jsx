// Browser host bridge (iframe + postMessage); a no-op inside the Mac WKWebView. Imported first.
import "../../shared/host-shim.js";
import React, { useCallback, useEffect, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import { Excalidraw, exportToBlob, getCommonBounds, restoreElements, THEME } from "@excalidraw/excalidraw";
import "@excalidraw/excalidraw/index.css";
import "./index.css";
import { usableAppState, healedViewport, bottomBarInset, topBarInset, fitZoom, topBarBottom, cameraShowsContent } from "./viewport.js";
import { planMoves, positionAt, STAGGER_MS } from "./motion.js";
import { styleCodeRows, codeBandBox } from "./code-rows.js";
import { styleRoles, decorations } from "./role-styles.js";
import { selectionIds, selectedElementIds, sameSelectionIds } from "./selection.js";
import { createWhiteboardHighlighter, findElements, ZOOM_IN_MAX, ZOOM_IN_VIEWPORT_FACTOR } from "./highlight.js";
import { createExampleExperiment } from "./example-experiment.js";

const ONCHANGE_DEBOUNCE_MS = 300;

// While a walk plays, the host fits the whole drawing once and holds the camera there; every later
// show only glows.
let walkCameraHeld = false;
let walkCameraIDs = new Set();
let walkRefitTimer = null;
let walkRefitCount = -1;
// How many held elements were on the page at the last walk fit, and whether the person moved the
// view since the host's last walk camera call.
let walkFittedNamed = 0;
let walkPersonMoved = false;

// The elements the walk camera holds: the named ones and their bound labels.
function walkTarget(api) {
  const all = api.getSceneElements();
  // On a phone the walk's later parts land beside the first diagram, off
  // screen, so the camera keeps the whole drawing in view instead.
  const named = walkCameraIDs.size && !phoneFit
    ? all.filter((el) => walkCameraIDs.has(el.customData?.id) || walkCameraIDs.has(el.id)) : all;
  const namedIDs = new Set(named.map((el) => el.id));
  return { all, named, target: all.filter((el) => namedIDs.has(el.id) || namedIDs.has(el.containerId)) };
}

// The host owns the fit's scope. A later diagram or an old example arriving
// in the same scene must not expand a readable held view to the whole board.
// Bound labels travel with their named shapes. Missing targets wait for the
// next scene push instead of briefly fitting unrelated content.
function walkFit(api, reason) {
  const { all, named, target } = walkTarget(api);
  walkFittedNamed = named.length;
  if (!named.length) return 0;
  walkRefitCount = all.length;
  return fitToElements(api, target, `walk camera ${reason}`);
}

// Whether every held element is inside the clear canvas now.
function walkTargetInView(api) {
  const { target } = walkTarget(api);
  const live = target.filter((el) => !el.isDeleted);
  const viewport = viewportNow();
  if (!live.length || !usableViewport(viewport)) return true;
  const state = api.getAppState();
  const zoom = state?.zoom?.value;
  if (!(zoom > 0) || !Number.isFinite(state.scrollX) || !Number.isFinite(state.scrollY)) return false;
  const [x1, y1, x2, y2] = getCommonBounds(live);
  const offsets = canvasOffsets();
  return x1 >= -state.scrollX && x2 <= viewport.width / zoom - state.scrollX
    && y1 >= offsets.top / zoom - state.scrollY && y2 <= (viewport.height - offsets.bottom) / zoom - state.scrollY;
}

// The person's pan or zoom wins over the walk camera until the host's next walk camera call.
function notePersonMoved(kind) {
  if (!walkCameraHeld || walkPersonMoved) return;
  walkPersonMoved = true;
  clearTimeout(walkRefitTimer);
  walkRefitTimer = null;
  postToHost({ type: "debug", text: `walk camera person moved the view (${kind}); refit waits for the next step` });
}

function watchPersonMoves(region) {
  if (!region?.addEventListener) return () => {};
  let down = null;
  const onWheel = () => notePersonMoved("wheel");
  const onGesture = () => notePersonMoved("pinch");
  const onDown = (event) => { down = { x: event.clientX, y: event.clientY }; };
  const onMove = (event) => {
    if (!down || !event.buttons) return;
    if (Math.hypot(event.clientX - down.x, event.clientY - down.y) >= 4) {
      down = null;
      notePersonMoved("drag");
    }
  };
  const onUp = () => { down = null; };
  const options = { capture: true, passive: true };
  region.addEventListener("wheel", onWheel, options);
  region.addEventListener("gesturestart", onGesture, options);
  region.addEventListener("pointerdown", onDown, options);
  region.addEventListener("pointermove", onMove, options);
  region.addEventListener("pointerup", onUp, options);
  return () => {
    region.removeEventListener("wheel", onWheel, options);
    region.removeEventListener("gesturestart", onGesture, options);
    region.removeEventListener("pointerdown", onDown, options);
    region.removeEventListener("pointermove", onMove, options);
    region.removeEventListener("pointerup", onUp, options);
  };
}

// Fits `target` in the page's view with a margin, centred, never zooming in
// past 1. The walk camera and the resize refit share it, so a drawing looks
// the same after the island changes size as when it was first fitted.
function fitToElements(api, target, label, animate = !prefersReducedMotion()) {
  if (!target.length) return 0;
  // Cap at zoom 1: content that fits at 1 is centred at 1, not blown up.
  const options = fitOptions(target, 1);
  const vp = viewportNow();
  if (!options) {
    // No clear canvas to fit into (not laid out, minimized): a fit now would
    // pin Excalidraw's minimum zoom and park the drawing off screen. The
    // resize refit fits once the page has a usable size.
    postToHost({ type: "debug", text: `${label} skipped: no clear canvas viewport=${vp.width}x${vp.height}` });
    return 0;
  }
  api.scrollToContent(target, { ...options, animate });
  postToHost({
    type: "debug",
    text: `${label} elements=${target.length} zoom=${options.maxZoom.toFixed(3)} viewport=${vp.width}x${vp.height}`
      + ` insets=${Math.round(options.canvasOffsets.top)},${Math.round(options.canvasOffsets.bottom)}`,
  });
  return target.length;
}

// When the page's own size changes (full screen, restore, resize), the drawing is fitted and
// centred again once the size settles.
// A pan or zoom never changes the page size, so it is never undone here. During a walk only the
// walk's elements are fitted.
const RESIZE_SETTLE_MS = 250;
// Below this the page is not showing a drawing (minimized, or not laid out).
const MIN_FIT_SIDE = 80;
let lastViewport = { width: 0, height: 0 };
let resizeRefitTimer = null;

function viewportNow() {
  const canvas = document.getElementById("wb-canvas-region");
  return { width: canvas?.clientWidth ?? window.innerWidth, height: canvas?.clientHeight ?? window.innerHeight };
}

function usableViewport(size) {
  return size.width >= MIN_FIT_SIDE && size.height >= MIN_FIT_SIDE;
}

function viewportResized() {
  clearTimeout(resizeRefitTimer);
  resizeRefitTimer = setTimeout(() => {
    resizeRefitTimer = null;
    const before = lastViewport;
    const now = viewportNow();
    const changed = Math.abs(now.width - before.width) >= 2 || Math.abs(now.height - before.height) >= 2;
    if (!changed) return;
    lastViewport = now;
    const api = liveAPI;
    if (!usableViewport(now) || !api) return;
    // The first real layout (from nothing or from a minimized strip) is not
    // a resize of a fitted drawing: the restored or initial view stands,
    // except a walk's camera, whose fit was skipped while there was no canvas.
    if (!usableViewport(before)) {
      if (walkCameraHeld && api.getSceneElements().length) walkFit(api, `first layout ${now.width}x${now.height} fit`);
      else schedulePhoneFit(`first layout ${now.width}x${now.height}`, true);
      return;
    }
    const all = api.getSceneElements();
    if (!all.length) return;
    if (walkCameraHeld) {
      walkFit(api, `resize ${before.width}x${before.height}->${now.width}x${now.height} refit`);
    } else {
      fitToElements(api, all, `resize ${before.width}x${before.height}->${now.width}x${now.height} fit`);
    }
  }, RESIZE_SETTLE_MS);
}

if (typeof window !== "undefined" && typeof window.addEventListener === "function") {
  lastViewport = viewportNow();
  window.addEventListener("resize", viewportResized);
}

// Phone web host (setViewOnly(true)) only: the island is a phone-wide slot, so a camera saved on a
// wide screen shows a corner of the drawing. Fit the whole drawing when view-only turns on, at the
// first layout, and whenever new elements arrive, unless a walk holds the camera (the walk fits its
// own elements). A pan or pinch by the person stands until the drawing changes. Never on the Mac.
let phoneFit = false;
let phoneFitCount = -1;
let phoneFitTimer = null;

function schedulePhoneFit(reason, force = false) {
  if (!phoneFit) return;
  clearTimeout(phoneFitTimer);
  phoneFitTimer = setTimeout(() => {
    phoneFitTimer = null;
    const api = liveAPI;
    if (!phoneFit || !api || walkCameraHeld) return;
    const all = api.getSceneElements();
    if (!all.length || (!force && all.length === phoneFitCount)) return;
    if (!usableViewport(viewportNow())) return;
    phoneFitCount = all.length;
    fitToElements(api, all, `phone fit ${reason}`, false);
  }, RESIZE_SETTLE_MS);
}

// The host owns the walk camera (`walkCamera`). A scene push refits only to catch up: when a held
// element newly appeared or is out of view. Never after the person moved the view.
function scheduleWalkRefit(api) {
  if (!walkCameraHeld || walkPersonMoved) return;
  if (api.getSceneElements().length <= walkRefitCount) return;
  clearTimeout(walkRefitTimer);
  walkRefitTimer = setTimeout(() => {
    walkRefitTimer = null;
    const live = liveAPI;
    if (!walkCameraHeld || walkPersonMoved || !live || live.getSceneElements().length <= walkRefitCount) return;
    const { named } = walkTarget(live);
    if (named.length > walkFittedNamed) {
      walkFit(live, "refit reason=held element drawn");
    } else if (!walkTargetInView(live)) {
      walkFit(live, "refit reason=held element out of view");
    } else {
      walkRefitCount = live.getSceneElements().length;
    }
  }, 250);
}

// A moving token or container member slides to its new place, slowly along an arc, one item after
// another (TOKEN_MOVE_MS, STAGGER_MS). The plan and path are in motion.js.
let tokenMotion = null;

function prefersReducedMotion() {
  return window.matchMedia?.("(prefers-reduced-motion: reduce)").matches ?? false;
}

/**
 * One `motion` message per applied scene: `moved` counts elements, `groups` items (an item and its
 * label are one group).
 */
function postMotion(moved, groups, durationMs, reduced, siblings = 0, travellers = 0) {
  postToHost({
    type: "motion",
    moved,
    groups,
    durationMs,
    staggerMs: groups > 1 ? STAGGER_MS : 0,
    reduced,
  });
  postToHost({
    type: "debug",
    text: `walk token motion elements=${moved} groups=${groups} ms=${durationMs} reduced=${reduced}`
      + (siblings ? ` siblings_first=${siblings} travellers=${travellers}` : ""),
  });
}

/**
 * Applies `scene` to `api`, moving every token, and every container member,
 * already on the page from where it is to where the scene puts it (see
 * motion.js), then applying the final scene. Only those elements (with their
 * labels) are interpolated; the rest of the scene lands at once. The glow
 * follows the moving element: every frame the highlighter is told the scene
 * changed, so its box is recomputed from the element's current place.
 * Returns false, applying nothing, when nothing moves or motion is reduced.
 */
function applyWithTokenMotion(api, scene) {
  if (tokenMotion) {
    cancelAnimationFrame(tokenMotion.frame);
    tokenMotion = null;
  }
  if (!Array.isArray(scene?.elements)) return false;
  const current = new Map(api.getSceneElements().map((el) => [el.id, el]));
  const { moves, groups, totalMs, siblings, travellers } = planMoves(current, scene.elements);
  const reduced = prefersReducedMotion();
  if (!moves.size) {
    postMotion(0, 0, 0, reduced);
    return false;
  }
  if (reduced || typeof requestAnimationFrame !== "function") {
    postMotion(moves.size, groups, 0, true);
    return false;
  }
  postMotion(moves.size, groups, totalMs, false, siblings, travellers);
  const start = performance.now();
  const step = (now) => {
    const elapsed = now - start;
    if (elapsed >= totalMs) {
      tokenMotion = null;
      api.updateScene(scene);
      highlighter.refresh();
      return;
    }
    api.updateScene({
      elements: scene.elements.map((el) => {
        const move = moves.get(el.id);
        if (!move) return el;
        return { ...el, ...positionAt(move, elapsed) };
      }),
    });
    highlighter.refresh();
    tokenMotion = { frame: requestAnimationFrame(step) };
  };
  tokenMotion = { frame: requestAnimationFrame(step) };
  // Anything else the scene carries (a viewport restore) applies now.
  if (scene.appState) api.updateScene({ appState: scene.appState });
  return true;
}

/**
 * `theme` is a controlled prop on `<Excalidraw>` (@excalidraw/excalidraw@0.18.1); changing it flips
 * the live instance.
 * `theme="dark"` adds `.excalidraw.theme--dark`, whose canvas filter darkens the sketch, so
 * `viewBackgroundColor` needs no change.
 */
function getSystemTheme() {
  return window.matchMedia?.("(prefers-color-scheme: dark)").matches
    ? THEME.DARK
    : THEME.LIGHT;
}

/**
 * Posts to the native bridge (`window.webkit.messageHandlers.island`) when present, else
 * `console.log` for `npm run dev`.
 */
function postToHost(message) {
  const handler = window.webkit?.messageHandlers?.island;
  if (handler && typeof handler.postMessage === "function") {
    handler.postMessage(message);
  } else {
    // eslint-disable-next-line no-console
    console.log("[island] change", message);
  }
}

/**
 * "Show this part": the logic lives in highlight.js; this is the Excalidraw and DOM it runs
 * against. The glow is an HTML overlay (`#wb-show-layer`) and never writes the scene.
 */
let liveAPI = null;
let glowFrame = 0;

/** Every step is posted as a `debug` message whose text starts `show `, like the openui island. */
function showDebug(text) {
  postToHost({ type: "debug", text: `show ${text}` });
}

/** How many live elements the board has, and up to the first 30 of their ids. */
function sceneElementIDs() {
  const live = (liveAPI?.getSceneElements?.() ?? []).filter((el) => !el.isDeleted);
  return { count: live.length, ids: live.slice(0, 30).map((el) => el.id) };
}

function logShowStep(event, fields) {
  const head = `${event} block=${fields.blockIDs.join(",")} emphasis=${fields.emphasis}${fields.keep ? " keep=true" : ""}`;
  if (event === "queued" || event === "dropped") {
    const { count, ids } = sceneElementIDs();
    const waited = event === "dropped" ? ` waitedMs=${fields.waitedMs}` : "";
    showDebug(`${head}${waited} apiReady=${!!liveAPI} sceneElements=${count} [${ids.join(",")}]`);
  } else if (event === "applied-later") {
    showDebug(`${head} waitedMs=${fields.waitedMs}`);
  } else if (event === "emphasis") {
    showDebug(`${head} glow=${fields.glow}`);
  } else {
    showDebug(head);
  }
}

const SVG_NS = "http://www.w3.org/2000/svg";
let strokeMaskCount = 0;

/**
 * Draws (or removes) an arrow's stroke glow inside `glow`, so it fades and goes with it. The label
 * box is cut out of the stroke and gets a light underlay.
 */
function drawStroke(glow, stroke) {
  let svg = glow.querySelector(":scope > svg.wb-show-stroke");
  if (!stroke) {
    svg?.remove();
    return;
  }
  if (!svg) {
    strokeMaskCount += 1;
    const maskID = `wb-show-stroke-mask-${strokeMaskCount}`;
    svg = document.createElementNS(SVG_NS, "svg");
    svg.setAttribute("class", "wb-show-stroke");
    svg.setAttribute("aria-hidden", "true");
    const mask = document.createElementNS(SVG_NS, "mask");
    mask.setAttribute("id", maskID);
    mask.setAttribute("maskUnits", "userSpaceOnUse");
    const all = document.createElementNS(SVG_NS, "rect");
    for (const [attr, value] of [["x", -1e5], ["y", -1e5], ["width", 2e5], ["height", 2e5]]) {
      mask.setAttribute(attr, String(value));
      all.setAttribute(attr, String(value));
    }
    all.setAttribute("fill", "white");
    const hole = document.createElementNS(SVG_NS, "rect");
    hole.setAttribute("class", "wb-show-stroke-hole");
    hole.setAttribute("fill", "black");
    mask.append(all, hole);
    const underlay = document.createElementNS(SVG_NS, "rect");
    underlay.setAttribute("class", "wb-show-stroke-label");
    underlay.setAttribute("rx", "4");
    const line = document.createElementNS(SVG_NS, "path");
    line.setAttribute("class", "wb-show-stroke-line");
    line.setAttribute("mask", `url(#${maskID})`);
    svg.append(mask, underlay, line);
    glow.insertBefore(svg, glow.firstChild);
  }
  const line = svg.querySelector(".wb-show-stroke-line");
  line.setAttribute("d", stroke.d);
  line.setAttribute("stroke-width", String(stroke.width));
  // The same box is the hole in the stroke and the light underlay.
  for (const rect of [svg.querySelector(".wb-show-stroke-hole"), svg.querySelector(".wb-show-stroke-label")]) {
    const label = stroke.label ?? { left: 0, top: 0, width: 0, height: 0 };
    rect.setAttribute("x", String(label.left));
    rect.setAttribute("y", String(label.top));
    rect.setAttribute("width", String(label.width));
    rect.setAttribute("height", String(label.height));
  }
}

/** Puts one absolutely placed glow per box in the overlay layer, keyed by id and start time. */
function drawGlows(boxes) {
  if (typeof document === "undefined") return;
  const layer = document.getElementById("wb-show-layer");
  if (!layer) return;
  const keep = new Set();
  const sceneElements = liveAPI?.getSceneElements?.() ?? [];
  for (const rawBox of boxes) {
    // The glow on a code row is a full-width soft band; a union glow stays a glow.
    const row = rawBox.id === "union" ? null : findElements(sceneElements, [rawBox.id]).found[0];
    const codeRow = row && row.containerId ? sceneElements.find((el) => el.id === row.containerId) ?? row : row;
    const isCode = codeRow?.customData?.role === "code-line";
    const box = isCode ? codeBandBox(rawBox, codeRow, sceneElements) : rawBox;
    // A new start time is a new element, so its CSS fade starts at 0%; a
    // pan or zoom only moves the existing one and its fade carries on.
    const key = `${box.id}|${box.startedAt}`;
    keep.add(key);
    let glow = Array.from(layer.children).find((child) => child.dataset.key === key);
    if (!glow) {
      glow = document.createElement("div");
      glow.className = "wb-show-glow";
      glow.dataset.key = key;
      glow.dataset.emphasis = box.emphasis;
      if (isCode) glow.dataset.role = "code-line";
      // Reduced motion: a still outline, no fade (index.css).
      if (box.still) glow.dataset.still = "";
      // Start the fade where this glow's clock has got to: a glow that
      // replaces one on screen skips its fade in (`delayMs` < 0), and a
      // union box that takes over from per-element glows keeps their phase.
      const elapsed = Math.max(0, performance.now() - box.startedAt);
      glow.style.animationDelay = `${Math.round((box.delayMs ?? 0) - elapsed)}ms`;
      layer.appendChild(glow);
    }
    // A kept glow (`keep` show) fades in and holds; once `clearShow()` runs
    // it switches to the fade out, started where its clock has got to. A
    // still outline (reduced motion) takes neither: it is removed at once.
    const kept = box.kept && !box.still;
    const out = kept && box.phase === "out";
    if (kept !== (glow.dataset.kept !== undefined)) {
      if (kept) glow.dataset.kept = "";
      else delete glow.dataset.kept;
    }
    if (out && glow.dataset.phase !== "out") {
      glow.dataset.phase = "out";
      glow.style.animationDelay = `${-Math.round(Math.max(0, performance.now() - box.fadeStartedAt))}ms`;
    }
    // An arrow glows as a stroke along its points (`data-shape="stroke"`); the box stays as the
    // fading frame that holds the label chip.
    const stroke = isCode ? null : box.stroke ?? null;
    if (stroke) glow.dataset.shape = "stroke";
    else delete glow.dataset.shape;
    drawStroke(glow, stroke);
    // Group context stays readable; only the operation's row or cell gets
    // a filled active cue. This also covers a single table-frame element.
    const outlineOnly = box.outlineOnly && !stroke;
    glow.style.background = outlineOnly ? "transparent" : "";
    glow.style.boxShadow = outlineOnly ? "none" : "";
    glow.style.border = outlineOnly ? "1px solid rgba(113, 132, 151, 0.65)" : "";
    // The voice's short label for this part, as a chip on the glow's top edge; it moves, fades and
    // goes with the glow.
    const label = box.label || "";
    let chip = glow.querySelector(".wb-show-label");
    if (label && !chip) {
      chip = document.createElement("span");
      chip.className = "wb-show-label";
      glow.appendChild(chip);
    }
    if (chip && !label) chip.remove();
    else if (chip && chip.textContent !== label) chip.textContent = label;
    // A glow at the top of the board takes its label under it, so it is not cut off.
    if (chip && label) chip.classList.toggle("wb-show-label-below", box.top < 26);
    glow.style.left = `${box.left}px`;
    glow.style.top = `${box.top}px`;
    glow.style.width = `${box.width}px`;
    glow.style.height = `${box.height}px`;
  }
  for (const child of Array.from(layer.children)) {
    if (!keep.has(child.dataset.key)) child.remove();
  }
  // While a glow shows, follow the viewport every frame: scrollToContent's
  // animation and a trackpad pan move it between onChange calls.
  if (boxes.length && !glowFrame && typeof requestAnimationFrame === "function") {
    glowFrame = requestAnimationFrame(() => {
      glowFrame = 0;
      highlighter.refresh();
    });
  }
}

/**
 * What the roles draw over the canvas (a cross on a contrast, a pill behind a readout, a frame
 * round the legend), as an HTML overlay redrawn on every `onChange` and token-move frame.
 */
function drawDecor(elements, appState) {
  if (typeof document === "undefined") return;
  const layer = document.getElementById("wb-decor-layer");
  if (!layer) return;
  const boxes = decorations(elements, appState);
  const keep = new Set();
  for (const box of boxes) {
    keep.add(box.key);
    let node = Array.from(layer.children).find((child) => child.dataset.key === box.key);
    if (!node) {
      node = document.createElement("div");
      node.dataset.key = box.key;
      node.dataset.kind = box.kind;
      if (box.kind === "contrast-x") node.textContent = "\u2717";
      layer.appendChild(node);
    }
    node.className = `wb-decor wb-decor-${box.kind}`;
    if (box.kind === "contrast-x") {
      // The cross sits on the top-right corner of the ghost, half outside it.
      node.style.left = `${box.left + box.width - 11}px`;
      node.style.top = `${box.top - 11}px`;
    } else {
      node.style.left = `${box.left}px`;
      node.style.top = `${box.top}px`;
      node.style.width = `${box.width}px`;
      node.style.height = `${box.height}px`;
    }
  }
  for (const child of Array.from(layer.children)) {
    if (!keep.has(child.dataset.key)) child.remove();
  }
}

/**
 * The top toolbar and the mobile bottom bar float over the canvas. Passed to
 * every fit as Excalidraw's own `canvasOffsets`, so the fit sizes and centres
 * in the part of the canvas the two leave clear and a fitted drawing is never
 * hidden under either. The bottom bar is `.App-bottom-bar > .Island`
 * (`.App-bottom-bar` itself is a full-height overlay). The top is the lowest
 * edge of the shape toolbar (`.App-toolbar`, the row Excalidraw's own
 * `getEditorUIOffsets` measures) and of the misc-tools cluster beside it.
 */
function canvasOffsets() {
  const viewport = viewportNow();
  const barRect = document.querySelector(".App-bottom-bar > .Island")?.getBoundingClientRect();
  // The compact layout's bottom bar is `.App-toolbar` too; topBarBottom
  // counts only bars that start in the top half.
  const topBottom = topBarBottom(
    Array.from(document.querySelectorAll(".App-toolbar, .mobile-misc-tools-container"))
      .filter((el) => !el.closest(".App-bottom-bar"))
      .map((el) => el.getBoundingClientRect()),
    viewport.height,
  );
  return {
    top: topBarInset(topBottom, viewport.height),
    // A hidden bar (the phone's view-only whiteboard hides it) measures top 0 and would cover all.
    bottom: bottomBarInset(barRect && barRect.height > 0 ? barRect.top : undefined, viewport.height),
  };
}

/**
 * `scrollToContent` options that fit `elements` between the bars at their
 * exact zoom (`fitZoom`), at most `maxZoom`, instead of Excalidraw's floored
 * one. Every element passed counts (deleted ones do not), so a code block
 * beside the example is inside the fit.
 *
 * `null` when there is no clear canvas to fit into (the page is not laid out
 * or is minimized, or the bars cover it): Excalidraw's own fit would then
 * compute a negative size, pin its minimum zoom and centre the drawing off
 * the canvas, and that camera would be saved with the board.
 */
function fitOptions(elements, maxZoom = MAX_FIT_ZOOM) {
  const viewport = viewportNow();
  if (!usableViewport(viewport)) return null;
  const offsets = canvasOffsets();
  const zoom = fitZoom(getCommonBounds(elements.filter((el) => !el.isDeleted)), {
    width: viewport.width, height: viewport.height, top: offsets.top, bottom: offsets.bottom, maxZoom,
  });
  if (zoom === undefined) return null;
  return { fitToViewport: true, viewportZoomFactor: 0.9, canvasOffsets: offsets, minZoom: zoom, maxZoom: zoom };
}

const MAX_FIT_ZOOM = 30;

/** Whether `camera` shows any of the live drawing in the clear canvas (see cameraShowsContent). */
function cameraOnDrawing(camera, elements) {
  const live = elements.filter((el) => !el.isDeleted);
  if (!live.length) return true;
  const viewport = viewportNow();
  if (!usableViewport(viewport)) return true;
  const offsets = canvasOffsets();
  return cameraShowsContent(camera, getCommonBounds(live), { ...viewport, ...offsets });
}

const highlighter = createWhiteboardHighlighter({
  getElements: () => liveAPI?.getSceneElements?.() ?? [],
  getViewport: () => liveAPI?.getAppState?.() ?? {},
  scrollTo(elements, { animate, fit, zoomIn = false }) {
    if (walkCameraHeld) {
      showDebug(`scroll held block=${elements.map((el) => el.id).join(",")} reason=walk camera`);
      return;
    }
    const before = liveAPI?.getAppState?.();
    liveAPI?.scrollToContent(
      elements,
      zoomIn
        ? { fitToViewport: true, viewportZoomFactor: ZOOM_IN_VIEWPORT_FACTOR, maxZoom: ZOOM_IN_MAX, animate }
        : fit && fitOptions(elements)
          ? { ...fitOptions(elements), animate }
          : { animate },
    );
    showDebug(
      `scroll block=${elements.map((el) => el.id).join(",")} fit=${fit} zoomIn=${zoomIn} animate=${animate}`
        + ` scrollBefore=(${Math.round(before?.scrollX ?? 0)},${Math.round(before?.scrollY ?? 0)})`
        + ` zoomBefore=${before?.zoom?.value ?? "?"}`,
    );
  },
  draw: drawGlows,
  prefersReducedMotion() {
    return window.matchMedia?.("(prefers-reduced-motion: reduce)").matches ?? false;
  },
  isHidden: () => typeof document !== "undefined" && document.hidden === true,
  log: logShowStep,
});

// A show that lands while the board is not visible keeps its glow until the
// page is seen, so the fade is not spent on a hidden page.
if (typeof document !== "undefined") {
  document.addEventListener("visibilitychange", () => highlighter.visibilityChanged());
}

function blobToDataURL(blob) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onloadend = () => resolve(reader.result);
    reader.onerror = () => reject(reader.error);
    reader.readAsDataURL(blob);
  });
}

function App() {
  const apiRef = useRef(null);
  const debounceHandle = useRef(null);
  // Our own sequence number per batched `change` sent to the host, so the host can detect drops and
  // reordering.
  const appStateVersion = useRef(0);
  // `window.islandAPI` can be installed before Excalidraw hands over its API ref; `updateScene`
  // calls in that window are queued and flushed in order when the ref lands.
  const pendingScenes = useRef([]);
  const readySent = useRef(false);
  // The last `selection` posted; `onChange` fires constantly, so a repeat set of ids is never
  // posted twice in a row.
  const lastSelection = useRef(null);
  // The OS preference until Swift's first `setTheme`, which arrives only after `ready`, so there is
  // no white flash.
  const [theme, setThemeState] = useState(getSystemTheme);
  // Phone web host only (`setViewOnly(true)`); the Mac never calls it, so it stays false there.
  const [viewOnly, setViewOnlyState] = useState(false);
  const [experiment, setExperiment] = useState(null);
  const experimentRef = useRef(null);
  const canvasRegionRef = useRef(null);

  const flush = useCallback((elements) => {
    appStateVersion.current += 1;
    // The host stores where the person was looking: `zoom` (`{ value }` on appState) is flattened
    // to a scalar for Swift. Guarded: an early flush may lack the API ref.
    // Only a drawable viewport travels: a non-finite scroll would fail the whole `change` to decode
    // in Swift. A camera taken with no usable page size, or showing none of the drawing, is omitted
    // too.
    const usable = usableAppState(apiRef.current?.getAppState?.());
    const keep = usable && usableViewport(viewportNow()) && cameraOnDrawing(usable, elements);
    const appState = keep
      ? { scrollX: usable.scrollX, scrollY: usable.scrollY, zoom: usable.zoom.value }
      : undefined;
    postToHost({
      type: "change",
      elements,
      appStateVersion: appStateVersion.current,
      ...(appState ? { appState } : {}),
    });
    debounceHandle.current = null;
  }, []);

  const handleChange = useCallback(
    (elements, appState) => {
      // A held show whose element has just been drawn is shown now, and any glow moves with this
      // pan or zoom.
      highlighter.sceneChanged();
      drawDecor(elements, appState);

      if (debounceHandle.current) {
        clearTimeout(debounceHandle.current);
      }
      // Trailing debounce: only the last onChange in any 300ms burst is
      // sent, carrying the full current element array.
      debounceHandle.current = setTimeout(() => flush(elements), ONCHANGE_DEBOUNCE_MS);

      // Selection is posted immediately, not debounced: a person picking a shape wants it named at
      // once.
      // `elementIds` carries every selected element's own id, stamped or not, so a hand-drawn
      // workflow is still read.
      const ids = selectionIds(elements, appState?.selectedElementIds);
      const elementIds = selectedElementIds(elements, appState?.selectedElementIds);
      const last = lastSelection.current;
      if (!last || !sameSelectionIds(last.ids, ids) || !sameSelectionIds(last.elementIds, elementIds)) {
        lastSelection.current = { ids, elementIds };
        postToHost({ type: "selection", ids, elementIds });
      }
    },
    [flush],
  );

  useEffect(() => {
    return () => {
      if (debounceHandle.current) {
        clearTimeout(debounceHandle.current);
      }
    };
  }, []);

  useEffect(() => {
    const controller = createExampleExperiment({ post: postToHost, onChange: setExperiment });
    experimentRef.current = controller;
    // A footer changes the drawing's viewport without resizing the window.
    // Keep the same camera fit contract, measured above the controls.
    const resize = typeof ResizeObserver === "function" ? new ResizeObserver(viewportResized) : null;
    if (canvasRegionRef.current) resize?.observe(canvasRegionRef.current);
    const stopWatchingMoves = watchPersonMoves(canvasRegionRef.current);
    window.islandAPI = {
      setExampleExperiment(config) {
        controller.set(config);
      },
      /**
       * Applies a scene (elements/appState, object or JSON string) via `updateScene`. A scene
       * `appState` ({scrollX, scrollY, zoom}) restores the viewport, re-wrapping `zoom` as `{ value
       * }`.
       * Queued, not dropped, while the API ref is not set yet (see `handleExcalidrawAPI`).
       */
      updateScene(sceneJSON) {
        const scene = typeof sceneJSON === "string" ? JSON.parse(sceneJSON) : sceneJSON;
        // Only a viewport Excalidraw can draw at (finite scroll, zoom in bounds) is applied;
        // installing anything else freezes the canvas.
        if (scene && scene.appState) {
          const usable = usableAppState(scene.appState);
          if (usable) {
            scene.appState = usable;
          } else {
            postToHost({
              type: "debug",
              text: `refused an unusable appState: ${JSON.stringify(scene.appState)}`,
            });
            delete scene.appState;
          }
        }
        // Every incoming element goes through Excalidraw's own normaliser: `updateScene` fills no
        // missing fields, and one absent field renders as NaN and an invisible element.
        // `null` for localAppState: there are only elements to reconcile.
        if (scene && Array.isArray(scene.elements)) {
          scene.elements = restoreElements(scene.elements, null);
          // Code rows are monospace and left-aligned, whatever the host drew.
          scene.elements = styleCodeRows(scene.elements);
          // Contrast, readout and legend elements read as such.
          scene.elements = styleRoles(scene.elements);
        }
        const api = apiRef.current;
        if (!api) {
          pendingScenes.current.push(scene);
          return;
        }
        // View-only: the fit owns the camera, so a camera saved on another screen is not restored.
        if (phoneFit && scene?.appState) delete scene.appState;
        // A restored camera that shows none of the drawing is dropped and the drawing fitted
        // instead.
        let refitRestored = false;
        if (scene?.appState && Array.isArray(scene.elements) && !walkCameraHeld
          && !cameraOnDrawing(scene.appState, scene.elements)) {
          postToHost({ type: "debug", text: `refused a camera off the drawing: ${JSON.stringify(scene.appState)}` });
          delete scene.appState;
          refitRestored = true;
        }
        if (!applyWithTokenMotion(api, scene)) api.updateScene(scene);
        if (refitRestored) fitToElements(api, api.getSceneElements(), "restore refit");
        scheduleWalkRefit(api);
        schedulePhoneFit("scene");

        // Self-heal: the NaN can also come from inside Excalidraw. If the live viewport is unusable
        // after applying, put it back somewhere drawable.
        const patch = healedViewport(api.getAppState());
        if (patch) {
          api.updateScene({ appState: patch });
          postToHost({ type: "debug", text: `viewport healed: ${JSON.stringify(patch)}` });
        }

        // Report what landed in the live scene. `getSceneElements()` returns only non-deleted
        // elements, so a lower count means Excalidraw dropped or merged something.
        const appliedCount = Array.isArray(scene?.elements) ? scene.elements.length : 0;
        const nowElements = api.getSceneElements();
        const nowState = api.getAppState();
        const scrollX = nowState?.scrollX ?? 0;
        const scrollY = nowState?.scrollY ?? 0;
        const zoom = nowState?.zoom?.value ?? 1;
        postToHost({
          type: "debug",
          text:
            `applied ${appliedCount} elements; scene now ${nowElements.length} non-deleted; ` +
            `appState scroll=(${scrollX},${scrollY}) zoom=${zoom}; ` +
            `viewport ${window.innerWidth}x${window.innerHeight}`,
        });
      },

      /**
       * Returns the current scene's elements, JSON-serialisable as-is, so the host can re-ground
       * without waiting for the debounced `onChange`.
       */
      getScene() {
        const api = apiRef.current;
        if (!api) {
          return [];
        }
        return api.getSceneElements();
      },

      /**
       * Renders the current scene to a `data:image/png;base64,...` URL with the package's
       * exportToBlob.
       */
      async exportSnapshot() {
        const api = apiRef.current;
        if (!api) {
          return null;
        }
        const blob = await exportToBlob({
          elements: api.getSceneElements(),
          appState: api.getAppState(),
          files: api.getFiles(),
          mimeType: "image/png",
        });
        return blobToDataURL(blob);
      },

      /**
       * Flips the live instance's theme. `dark` is the boolean `setTheme(dark:)` sends, translated
       * here to Excalidraw's `"light"/"dark"`.
       */
      setTheme(dark) {
        setThemeState(dark ? THEME.DARK : THEME.LIGHT);
      },

      /**
       * View-only whiteboard (the web app at phone width): Excalidraw's own
       * `viewModeEnabled` hides the tools and blocks editing; pan/zoom and
       * scene updates (walks) still render. Never sent by the Mac.
       */
      setViewOnly(on) {
        setViewOnlyState(Boolean(on));
        phoneFit = Boolean(on);
        if (phoneFit) schedulePhoneFit("view-only on", true);
      },

      /**
       * "Show this part": `{ blockID, emphasis }` or `{ blockIDs, emphasis }`, emphasis "highlight"
       * | "pulse" | "none". True when at least one element was shown, false when all are held (up
       * to 3 s).
       * With `keep: true` the ids join the glows on screen until `clearShow()`; held ids wait up to
       * 8 s.
       */
      show(request) {
        return highlighter.show(request);
      },

      /**
       * Ends a reply's whiteboard cues: every glow of a `keep: true` show
       * fades out (instantly under reduced motion) and held ids are dropped.
       */
      clearShow() {
        highlighter.clearShow();
      },

      /**
       * Walk camera: `{ hold: true, blockIDs }` fits the named elements once and keeps later shows
       * from scrolling or zooming; `{ hold: false }` lets the camera go.
       */
      walkCamera(request) {
        walkCameraHeld = request?.hold === true;
        // Each host call is the walk's next frame; it takes the view back from a person's pan.
        walkPersonMoved = false;
        const api = apiRef.current;
        if (!walkCameraHeld || !api) {
          postToHost({ type: "debug", text: `walk camera hold=${walkCameraHeld}` });
          return;
        }
        walkCameraIDs = new Set(Array.isArray(request.blockIDs) ? request.blockIDs : []);
        clearTimeout(walkRefitTimer);
        walkRefitCount = -1;
        const fitted = walkFit(api, "hold=true fit");
        if (!fitted) postToHost({ type: "debug", text: `walk camera hold=true fit elements=0` });
      },
    };

    return () => {
      controller.dispose();
      experimentRef.current = null;
      resize?.disconnect();
      stopWatchingMoves();
      delete window.islandAPI;
    };
  }, []);

  // Drain any queued `updateScene` calls in order, then announce readiness once. Excalidraw calls
  // this synchronously when ready, so nothing can interleave.
  const handleExcalidrawAPI = useCallback((api) => {
    apiRef.current = api;
    liveAPI = api;

    const queued = pendingScenes.current;
    pendingScenes.current = [];
    for (const scene of queued) {
      api.updateScene(scene);
    }

    if (!readySent.current) {
      readySent.current = true;
      postToHost({ type: "ready", v: 1 });
    }
  }, []);

  return (
    <div className="excalidraw-island-root" style={{ display: "flex", flexDirection: "column" }}>
      <div id="wb-canvas-region" ref={canvasRegionRef} style={{ position: "relative", flex: "1 1 auto", minHeight: 80, overflow: "hidden" }}>
      <Excalidraw
        excalidrawAPI={handleExcalidrawAPI}
        onChange={handleChange}
        theme={theme}
        viewModeEnabled={viewOnly}
        // The island's glass card is the ground, so the canvas paints none.
        initialData={{ appState: { viewBackgroundColor: "transparent" } }}
        UIOptions={{
          // The only tool UIOptions can switch off (@excalidraw/excalidraw@0.18.1). The freedraw
          // tool is hidden in ./index.css.
          tools: { image: false },
        }}
        // Off: the default AI trigger fetches Excalidraw's hosted backend, and this island must
        // stay offline.
        aiEnabled={false}
      />
      <div id="wb-decor-layer" className="wb-decor-layer" aria-hidden="true" data-theme={theme} style={{ position: "absolute" }} />
      {/* `data-theme` lets the label chip follow the board's theme. */}
      <div id="wb-show-layer" className="wb-show-layer" aria-hidden="true" data-theme={theme} style={{ position: "absolute" }} />
      </div>
      {experiment && !viewOnly && <ExampleExperimentControls experiment={experiment} theme={theme}
        onChange={(id, value) => experimentRef.current?.change(id, value)}
        onAction={(action) => experimentRef.current?.action(action)} />}
    </div>
  );
}

function ExampleExperimentControls({ experiment, theme, onChange, onAction }) {
  const dark = theme === THEME.DARK;
  const control = { font: "inherit", border: `1px solid ${dark ? "#67717d" : "#b7c1cb"}`,
    borderRadius: 5, padding: "5px 10px", color: "inherit", background: dark ? "#29313b" : "#fff" };
  return <section aria-label="Example controls" style={{ flex: "0 0 auto", boxSizing: "border-box", maxHeight: "45vh", overflowY: "auto",
    padding: "10px 14px", borderTop: `1px solid ${dark ? "#49525c" : "#ccd3db"}`,
    background: dark ? "#20262e" : "#f6f8fa", color: dark ? "#f1f3f5" : "#23303e",
    font: "13px/1.4 -apple-system, BlinkMacSystemFont, sans-serif" }}>
    <div style={{ display: "flex", flexWrap: "wrap", gap: "10px 20px", alignItems: "center" }}>
      <strong style={{ maxWidth: 240 }}>{experiment.title}</strong>
      {experiment.inputs.map((input) => <label key={input.id} style={{ display: "flex", flexDirection: "column", gap: 3, minWidth: 120 }}>
        <span>{input.label}{input.kind === "number" && <output style={{ float: "right", marginLeft: 12, fontVariantNumeric: "tabular-nums" }}>{experiment.values[input.id]}</output>}</span>
        {input.kind === "number"
          ? <input type="range" aria-label={input.label} min={input.min} max={input.max} step={input.step}
            value={experiment.values[input.id]} style={{ width: 150, accentColor: dark ? "#8bc6bd" : "#087565" }}
            onChange={(event) => onChange(input.id, event.target.value)} />
          : <select aria-label={input.label} style={control}
            value={String(input.options.findIndex((option) => option.value === experiment.values[input.id]))}
            onChange={(event) => onChange(input.id, input.options[Number(event.target.value)]?.value)}>
            {input.options.map((option, index) => <option key={index} value={String(index)}>{option.label}</option>)}
          </select>}
      </label>)}
      <div role="group" aria-label="Walk controls" style={{ display: "flex", gap: 6, marginLeft: "auto" }}>
        <button type="button" style={control} disabled={experiment.busy || !!experiment.error} onClick={() => onAction("step")}>Step</button>
        <button type="button" style={control} disabled={experiment.busy || !!experiment.error} onClick={() => onAction("play")}>Play</button>
        <button type="button" style={control} onClick={() => onAction("reset")}>Reset</button>
      </div>
    </div>
    <div role="status" aria-live="polite" style={{ minHeight: 18, marginTop: 4 }}>
      {experiment.error || (experiment.busy ? "Updating example…" : "Change a value, then step through the example.")}
    </div>
  </section>;
}

createRoot(document.getElementById("root")).render(<App />);
