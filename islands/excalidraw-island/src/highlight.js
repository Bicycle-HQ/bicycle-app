/**
 * "Show this part" for the whiteboard: `islandAPI.show({blockID | blockIDs, emphasis})`, the openui
 * island's call with Excalidraw element ids.
 * The elements are scrolled into view and, unless `emphasis` is `"none"`, glowed by an HTML overlay
 * that fades over `GLOW_MS[emphasis]` and follows pan and zoom.
 * A large draw gets one glow around all of it (`glowBoxes`). Under reduced motion the glow is a
 * still outline and the scroll jumps.
 * The only outputs are `scrollTo` and `draw`: a show never selects, changes the scene, writes the
 * journal or adds an undo step.
 * An id not drawn yet is held for `PENDING_MS` and shown when `sceneChanged()` finds it, else
 * dropped. A new `show()` replaces every glow and held id.
 * `show({..., keep: true})` adds to the glows on screen; they hold until `clearShow()` fades them
 * out. Kept held ids wait `KEEP_PENDING_MS`. The openui island has no `keep`.
 * A show may carry `label` (web/shared/mark-label.js): a chip on the glow of its first id that goes
 * with that glow.
 * Every Excalidraw, DOM and timer dependency is passed in, so `node --test` can drive it.
 */

import { SHOW_MS, glowRun, fadeOutMs } from "../../shared/show-timing.js";
import { cleanLabel } from "../../shared/mark-label.js";

/**
 * How long each glow stays on: the timing shared with the openui island
 * (web/shared/show-timing.js), which the animations in index.css match.
 */
export const GLOW_MS = SHOW_MS;

/**
 * Above this many glowing elements, one glow is drawn around all of them
 * instead of one each: a large draw lit element by element is a field of
 * boxes, not a pointer.
 */
export const UNION_MIN_COUNT = 7;

/**
 * Two or more glows whose shared box covers at least this share of the
 * viewport's area are also drawn as one: the boxes would overlap and stack.
 */
export const UNION_VIEWPORT_SHARE = 0.6;

/** How long a request for an element that is not drawn yet is kept. */
export const PENDING_MS = 3000;

/** How long a held id of a `keep` show is kept. */
export const KEEP_PENDING_MS = 8000;

/** Screen pixels between an element's edge and its glow. */
export const GLOW_PAD = 6;

/** Content wider or taller than this share of the viewport is zoomed to fit. */
const FIT_SHARE = 0.9;

/**
 * Below this zoom, labels are too small to read. A show at a lower zoom whose target covers less
 * than `ZOOM_IN_SHARE` of the viewport both ways zooms in on it.
 */
export const READABLE_ZOOM = 0.8;
const ZOOM_IN_SHARE = 0.4;
/** A zoom-in fits the target to this share of the viewport, so neighbours stay in view. */
export const ZOOM_IN_VIEWPORT_FACTOR = 0.6;
/** A zoom-in never goes past this zoom, so one small node does not fill the screen. */
export const ZOOM_IN_MAX = 1.2;

function scalarZoom(zoom) {
  if (typeof zoom === "number" && Number.isFinite(zoom)) return zoom;
  if (zoom && typeof zoom.value === "number" && Number.isFinite(zoom.value)) return zoom.value;
  return 1;
}

/**
 * The live element a host id names, tried in this order:
 * 1. the Excalidraw id itself;
 * 2. `user-<elementID>`, the host id of a shape the person drew, until the
 *    next model push stamps it;
 * 3. the host's `customData.id` stamp. Swift stamps a node's bound label and
 *    an edge's label with the same id as the shape, so a stamped element
 *    with no `containerId` is preferred over a label.
 */
function lookUp(live, id) {
  const exact = live.find((element) => element.id === id);
  if (exact) return exact;
  if (id.startsWith("user-")) {
    const drawn = live.find((element) => `user-${element.id}` === id);
    if (drawn) return drawn;
  }
  const stamped = live.filter((element) => element.customData?.id === id);
  return stamped.find((element) => !element.containerId) ?? stamped[0] ?? null;
}

/**
 * The live elements named by `ids` (see `lookUp`). `found` and `foundIDs`
 * are in `ids` order; `missing` holds the ids with no live element.
 */
export function findElements(elements, ids) {
  const live = (elements ?? []).filter((element) => element && !element.isDeleted);
  const found = [];
  const foundIDs = [];
  const missing = [];
  for (const id of ids) {
    const element = lookUp(live, id);
    if (element) {
      found.push(element);
      foundIDs.push(id);
    } else {
      missing.push(id);
    }
  }
  return { found, foundIDs, missing };
}

/** The scene-space corners of one element, rotated by its `angle`. */
function corners(element) {
  const x = element.x ?? 0;
  const y = element.y ?? 0;
  let points;
  if (Array.isArray(element.points) && element.points.length) {
    points = element.points.map(([px, py]) => [x + px, y + py]);
  } else {
    const w = element.width ?? 0;
    const h = element.height ?? 0;
    points = [[x, y], [x + w, y], [x, y + h], [x + w, y + h]];
  }
  const angle = element.angle ?? 0;
  if (!angle) return points;
  const xs = points.map((p) => p[0]);
  const ys = points.map((p) => p[1]);
  const cx = (Math.min(...xs) + Math.max(...xs)) / 2;
  const cy = (Math.min(...ys) + Math.max(...ys)) / 2;
  const cos = Math.cos(angle);
  const sin = Math.sin(angle);
  return points.map(([px, py]) => {
    const dx = px - cx;
    const dy = py - cy;
    return [cx + dx * cos - dy * sin, cy + dx * sin + dy * cos];
  });
}

/** The scene-space box around every element given. */
export function elementBounds(elements) {
  let minX = Infinity;
  let minY = Infinity;
  let maxX = -Infinity;
  let maxY = -Infinity;
  for (const element of elements) {
    for (const [px, py] of corners(element)) {
      minX = Math.min(minX, px);
      minY = Math.min(minY, py);
      maxX = Math.max(maxX, px);
      maxY = Math.max(maxY, py);
    }
  }
  return { minX, minY, maxX, maxY };
}

/**
 * Scene bounds to a window-space box, padded by `GLOW_PAD`. The same mapping
 * as Excalidraw's `sceneCoordsToViewportCoords`:
 * `(sceneX + scrollX) * zoom + offsetLeft`.
 */
export function screenBox(bounds, viewport, pad = GLOW_PAD) {
  const zoom = scalarZoom(viewport?.zoom);
  const scrollX = viewport?.scrollX ?? 0;
  const scrollY = viewport?.scrollY ?? 0;
  return {
    left: (bounds.minX + scrollX) * zoom + (viewport?.offsetLeft ?? 0) - pad,
    top: (bounds.minY + scrollY) * zoom + (viewport?.offsetTop ?? 0) - pad,
    width: (bounds.maxX - bounds.minX) * zoom + 2 * pad,
    height: (bounds.maxY - bounds.minY) * zoom + 2 * pad,
  };
}

/** Element types that glow as a stroke along their points, not as a box. */
const STROKE_TYPES = new Set(["arrow", "line"]);

/** Screen pixels that an arrow's glow stroke is wider than the arrow's own stroke. */
export const STROKE_GLOW_EXTRA = 8;

/** Screen pixels between a label's text and its light underlay box. */
const LABEL_UNDERLAY_PAD = 3;

function round1(n) {
  return Math.round(n * 10) / 10;
}

/**
 * An SVG path through `points`. A straight or elbow arrow gets straight
 * segments. A curved arrow gets a smooth curve through every point
 * (Catmull-Rom, written as cubic Bezier segments). This stays close to the
 * curve Excalidraw draws through the same points.
 */
function pathThrough(points, curved) {
  const [first, ...rest] = points;
  let d = `M${round1(first[0])} ${round1(first[1])}`;
  if (!curved) {
    for (const [x, y] of rest) d += ` L${round1(x)} ${round1(y)}`;
    return d;
  }
  for (let i = 0; i < points.length - 1; i += 1) {
    const p0 = points[Math.max(0, i - 1)];
    const p1 = points[i];
    const p2 = points[i + 1];
    const p3 = points[Math.min(points.length - 1, i + 2)];
    const c1 = [p1[0] + (p2[0] - p0[0]) / 6, p1[1] + (p2[1] - p0[1]) / 6];
    const c2 = [p2[0] - (p3[0] - p1[0]) / 6, p2[1] - (p3[1] - p1[1]) / 6];
    d += ` C${round1(c1[0])} ${round1(c1[1])} ${round1(c2[0])} ${round1(c2[1])} ${round1(p2[0])} ${round1(p2[1])}`;
  }
  return d;
}

/**
 * The glow of an arrow or line is a stroke along its points, not the box around them.
 * `box` is the glow's window-space box (`screenBox`). The result is in pixels from its top-left
 * corner:
 * - `d`: the SVG path along the arrow's points (x/y and angle applied);
 * - `width`: the arrow's own stroke width at this zoom plus `STROKE_GLOW_EXTRA`;
 * - `label`: the box of the arrow's bound text, or null; the stroke skips it and it gets a light underlay.
 * Null when `element` is not an arrow or a line with at least two points.
 */
export function strokeGlow(element, elements, viewport, box) {
  if (!STROKE_TYPES.has(element?.type)) return null;
  if (!Array.isArray(element.points) || element.points.length < 2) return null;
  const zoom = scalarZoom(viewport?.zoom);
  const scrollX = viewport?.scrollX ?? 0;
  const scrollY = viewport?.scrollY ?? 0;
  const offsetLeft = viewport?.offsetLeft ?? 0;
  const offsetTop = viewport?.offsetTop ?? 0;
  const points = corners(element).map(([sx, sy]) => [
    (sx + scrollX) * zoom + offsetLeft - box.left,
    (sy + scrollY) * zoom + offsetTop - box.top,
  ]);
  // Excalidraw draws an arrow with `roundness` as a curve through its points.
  // An elbow arrow keeps its right angles. Two points are always a line.
  const curved = !!element.roundness && !element.elbowed && points.length > 2;
  const width = round1(Math.max(1, (element.strokeWidth ?? 2) * zoom) + STROKE_GLOW_EXTRA);
  const text = (elements ?? []).find(
    (el) => el && !el.isDeleted && el.type === "text" && el.containerId === element.id,
  );
  let label = null;
  if (text) {
    const rect = screenBox(elementBounds([text]), viewport, LABEL_UNDERLAY_PAD);
    label = {
      left: round1(rect.left - box.left),
      top: round1(rect.top - box.top),
      width: round1(rect.width),
      height: round1(rect.height),
    };
  }
  return { d: pathThrough(points, curved), width, label };
}

/**
 * Whether scene `bounds` lie wholly inside the visible viewport (for `stayIfVisible`). False when
 * the viewport has no size yet.
 */
export function isInViewport(bounds, viewport) {
  const width = viewport?.width ?? 0;
  const height = viewport?.height ?? 0;
  if (!(width > 0 && height > 0)) return false;
  const zoom = scalarZoom(viewport?.zoom);
  const scrollX = viewport?.scrollX ?? 0;
  const scrollY = viewport?.scrollY ?? 0;
  const left = (bounds.minX + scrollX) * zoom;
  const top = (bounds.minY + scrollY) * zoom;
  const right = (bounds.maxX + scrollX) * zoom;
  const bottom = (bounds.maxY + scrollY) * zoom;
  return left >= 0 && top >= 0 && right <= width && bottom <= height;
}

/**
 * The glows to draw for `boxes` (one per element, in window pixels): the
 * boxes themselves, or one box around all of them (id `"union"`) when there
 * are at least `UNION_MIN_COUNT`, or when two or more together cover
 * `UNION_VIEWPORT_SHARE` of the viewport. The union keeps the earliest start
 * time, so it does not restart its fade when a held element joins it (the
 * highlighter then ends the joiner with it).
 * `union` true or false overrides the viewport test (the count rule stands).
 */
export function glowBoxes(boxes, viewport, { union = null } = {}) {
  const area = (viewport?.width ?? 0) * (viewport?.height ?? 0);
  if (boxes.length < 2) return boxes.map((box) =>
    area > 0 && box.width * box.height / area >= UNION_VIEWPORT_SHARE
      ? { ...box, outlineOnly: true } : box);
  const left = Math.min(...boxes.map((b) => b.left));
  const top = Math.min(...boxes.map((b) => b.top));
  const right = Math.max(...boxes.map((b) => b.left + b.width));
  const bottom = Math.max(...boxes.map((b) => b.top + b.height));
  const covers = union ?? (area > 0 && ((right - left) * (bottom - top)) / area >= UNION_VIEWPORT_SHARE);
  if (boxes.length < UNION_MIN_COUNT && !covers) return boxes;
  const first = boxes.reduce((a, b) => (b.startedAt < a.startedAt ? b : a));
  const label = boxes.find((b) => b.label)?.label ?? null;
  // A whole picture is context, not an active operation. A yellow wash over
  // it hides the very states being explained. Keep only a subtle boundary;
  // a later individual row/cell cue retains its ordinary active emphasis.
  // The union is one box around all the glows, so it has no arrow stroke.
  return [{ ...first, id: "union", count: boxes.length, left, top, width: right - left, height: bottom - top, label,
    outlineOnly: true, stroke: null }];
}

/** The ids a request names: `blockIDs` when it is a non-empty list, else `blockID`. */
function requestedIDs(request) {
  const raw = Array.isArray(request?.blockIDs) && request.blockIDs.length ? request.blockIDs : [request?.blockID];
  return [...new Set(raw.filter((id) => typeof id === "string" && id.length > 0))];
}

/**
 * @param {object} deps
 * @param {() => any[]} deps.getElements  the scene's elements (`getSceneElements()`)
 * @param {() => object} deps.getViewport  `{scrollX, scrollY, zoom, offsetLeft, offsetTop, width, height}`
 *   (Excalidraw's appState carries all of these)
 * @param {(elements: any[], options: {animate: boolean, fit: boolean, zoomIn?: true}) => void} deps.scrollTo
 *   `fit` alone zooms out to fit; `fit` with `zoomIn` fits a small target at
 *   `ZOOM_IN_VIEWPORT_FACTOR`, clamped to `ZOOM_IN_MAX`.
 * @param {(boxes: {id, emphasis, startedAt, delayMs, still, kept, phase, fadeStartedAt, left, top, width, height}[]) => void} deps.draw
 *   the glows to show now, in window pixels; `[]` clears them. `delayMs` is
 *   the CSS animation delay (negative when the fade in is skipped), `still`
 *   is true under reduced motion, and a large draw comes as one box with id
 *   `"union"` (see `glowBoxes`). `kept` is true for a glow of a `keep` show:
 *   it fades in and stays. `phase` is `"in"`, or `"out"` from the moment
 *   `clearShow()` started its fade out (at `fadeStartedAt`). A glow on one
 *   arrow or line also has `stroke` (`strokeGlow`): draw that path, not the box.
 * @param {() => boolean} deps.prefersReducedMotion
 * @param {() => boolean} [deps.isHidden]  true while the page cannot be seen
 *   (`document.hidden`); a glow started then waits, undrawn, for
 *   `visibilityChanged()` so its fade is not spent unseen
 * @param {(event: string, fields: object) => void} [deps.log]  diagnostics:
 *   "received", "found", "queued", "applied-later", "dropped", "emphasis", "cleared"
 * @param {() => number} [deps.now]
 * @param {typeof setTimeout} [deps.setTimeout]
 * @param {typeof clearTimeout} [deps.clearTimeout]
 */
export function createWhiteboardHighlighter({
  getElements,
  getViewport,
  scrollTo,
  draw,
  prefersReducedMotion,
  isHidden = () => false,
  log = () => {},
  now = () => globalThis.performance?.now() ?? Date.now(),
  setTimeout: later = globalThis.setTimeout,
  clearTimeout: cancel = globalThis.clearTimeout,
}) {
  // Held requests, oldest first: { ids, requestIDs, emphasis, keep, timer, queuedAt }.
  // A show without `keep` replaces them all; a `keep` show adds one.
  let pending = [];
  // id → { emphasis, startedAt, timer, delayMs, still, kept, group }, in the
  // order the glows started; `group` is the map of glows that one timer ends
  // (a kept glow has no timer). `startedAt` and `timer` are null while the
  // glow waits for the page to be visible.
  const active = new Map();
  // Kept glows that `clearShow()` is fading out: id → entry with
  // `fadeStartedAt` and the timer that removes them. Drawn before `active`.
  const fading = new Map();
  // Whether the glows on screen are drawn as one (`glowBoxes`), fixed at first draw so a zoom does
  // not swap one glow for several mid-fade; null until decided.
  // A show without `keep` resets it. The viewport-share test runs once; the count rule can still
  // merge the glows into one as ids are added, and never splits them again.
  let union = null;
  // The one-or-many choice of the glows in `fading`, fixed when they were cleared.
  let fadingUnion = null;

  function clearPending() {
    for (const record of pending) cancel(record.timer);
    pending = [];
  }

  function clearActive() {
    for (const entry of active.values()) cancel(entry.timer);
    for (const entry of fading.values()) cancel(entry.timer);
    active.clear();
    fading.clear();
    union = null;
    fadingUnion = null;
  }

  function boxesOf(entries, elements, viewport) {
    const boxes = [];
    for (const [id, entry] of entries) {
      if (entry.startedAt === null) continue;
      const { found } = findElements(elements, [id]);
      if (!found.length) continue;
      const box = screenBox(elementBounds(found), viewport);
      // One arrow or line glows as a stroke along its points.
      const stroke = found.length === 1 ? strokeGlow(found[0], elements, viewport, box) : null;
      boxes.push({
        id,
        emphasis: entry.emphasis,
        startedAt: entry.startedAt,
        delayMs: entry.delayMs,
        still: entry.still,
        kept: entry.kept,
        phase: entry.phase,
        fadeStartedAt: entry.fadeStartedAt,
        label: entry.label ?? null,
        ...(found.some((element) => ["table-frame", "table-title"].includes(element.customData?.role))
          ? { outlineOnly: true } : {}),
        ...(stroke ? { stroke } : {}),
        ...box,
      });
    }
    return boxes;
  }

  const isUnion = (glows) => glows.length === 1 && glows[0].id === "union";

  function refresh() {
    const elements = getElements() ?? [];
    const viewport = getViewport() ?? {};
    const out = glowBoxes(boxesOf(fading, elements, viewport), viewport, { union: fadingUnion });
    const boxes = boxesOf(active, elements, viewport);
    const glows = glowBoxes(boxes, viewport, { union });
    if (isUnion(glows)) union = true;
    else if (union === null && boxes.length >= 2) union = false;
    if (isUnion(glows)) absorbIntoUnion(boxes, glows[0].startedAt);
    draw([...out, ...glows]);
  }

  /**
   * The one glow ends once: every glow inside it takes the clock and the
   * timer of the earliest, so a held element that joined late comes off with
   * the rest instead of glowing again on its own after the union has faded.
   * If any glow inside it is kept, they all are: one glow cannot partly end.
   */
  function absorbIntoUnion(boxes, startedAt) {
    const first = boxes.map((b) => active.get(b.id)).find((e) => e?.startedAt === startedAt);
    if (!first) return;
    const anyKept = boxes.some(({ id }) => active.get(id)?.kept);
    for (const { id } of boxes) {
      const entry = active.get(id);
      if (!entry) continue;
      if (anyKept) entry.kept = true;
      if (entry.group === first.group) continue;
      cancel(entry.timer);
      for (const [otherID, other] of entry.group) {
        if (active.get(otherID) !== other) continue;
        Object.assign(other, { startedAt, delayMs: first.delayMs, timer: first.timer, group: first.group });
        first.group.set(otherID, other);
      }
    }
  }

  /** True while a glow is on screen (started, not yet faded out). */
  function anyVisible() {
    for (const entry of active.values()) if (entry.startedAt !== null) return true;
    return fading.size > 0;
  }

  /**
   * Starts the fade clock for every glow in `entries` (id → entry) now. A
   * `carried` glow replaces one still on screen: it skips its fade in (a
   * negative CSS delay) and ends that much sooner, so the light moves with no
   * dip and no stacking. A `kept` glow gets no timer: it stays until
   * `clearShow()`.
   */
  function startGlows(entries, emphasis, carried = false, kept = false) {
    const startedAt = now();
    const { delayMs, durationMs: duration } = glowRun(emphasis, { carried });
    const timer = kept
      ? null
      : later(() => {
          for (const [id, entry] of entries) if (active.get(id) === entry && !entry.kept) active.delete(id);
          refresh();
        }, duration);
    for (const entry of entries.values()) {
      entry.startedAt = startedAt;
      entry.timer = timer;
      entry.delayMs = delayMs;
      entry.group = entries;
    }
  }

  function newEntry(emphasis, still, kept, label = null) {
    return { emphasis, startedAt: null, timer: null, delayMs: 0, still, kept, phase: "in", fadeStartedAt: null, label };
  }

  /** Glows `ids` (found as `elements`); scrolls so that `scrollElements` are in view. */
  function apply(ids, elements, emphasis, scrollElements = elements, carried = false, keep = false,
                 stayIfVisible = false, labelFor = null) {
    const labelOf = (id) => (labelFor && labelFor.id === id ? labelFor.label : null);
    const viewport = getViewport() ?? {};
    const bounds = elementBounds(scrollElements);
    const zoom = scalarZoom(viewport.zoom);
    const fit =
      (viewport.width > 0 && (bounds.maxX - bounds.minX) * zoom > viewport.width * FIT_SHARE) ||
      (viewport.height > 0 && (bounds.maxY - bounds.minY) * zoom > viewport.height * FIT_SHARE);
    const animate = !prefersReducedMotion();
    const small =
      viewport.width > 0 &&
      viewport.height > 0 &&
      (bounds.maxX - bounds.minX) * zoom < viewport.width * ZOOM_IN_SHARE &&
      (bounds.maxY - bounds.minY) * zoom < viewport.height * ZOOM_IN_SHARE;
    if (stayIfVisible && isInViewport(bounds, viewport)) {
      // Already on screen, so only the glow shows it.
      log("stay", { blockIDs: ids, emphasis });
    } else if (!fit && small && zoom < READABLE_ZOOM) scrollTo(scrollElements, { animate, fit: true, zoomIn: true });
    else scrollTo(scrollElements, { animate, fit });

    const duration = GLOW_MS[emphasis];
    if (!duration) {
      log("emphasis", { blockIDs: ids, emphasis, glow: false });
      refresh();
      return;
    }
    // Under reduced motion the glow is a still outline: no fade, no pulse.
    const still = prefersReducedMotion();
    if (keep) {
      // Added beside the glows on screen. A fresh one fades in as usual; one
      // that is already lit (a timed glow, or a kept one fading out after a
      // clear) becomes kept at full strength, with no dip. An id already
      // kept is left as it is, so it does not restart.
      const fresh = new Map();
      const relit = new Map();
      for (const id of ids) {
        const existing = active.get(id);
        if (existing?.kept) {
          // Already lit and kept: it does not restart, but a label for it lands.
          if (labelOf(id)) existing.label = labelOf(id);
          continue;
        }
        const wasLit = (existing && existing.startedAt !== null) || fading.has(id);
        // The fade-out timer is shared with the rest of that clear; it
        // checks identity, so it is left running for them.
        fading.delete(id);
        active.delete(id);
        const entry = newEntry(emphasis, still, true, labelOf(id));
        (wasLit ? relit : fresh).set(id, entry);
        active.set(id, entry);
      }
      if (!isHidden()) {
        if (fresh.size) startGlows(fresh, emphasis, false, true);
        if (relit.size) startGlows(relit, emphasis, !still, true);
      }
    } else {
      const entries = new Map();
      for (const id of ids) {
        // Re-inserting moves a re-shown id to the end, after older glows.
        active.delete(id);
        const entry = newEntry(emphasis, still, false, labelOf(id));
        entries.set(id, entry);
        active.set(id, entry);
      }
      union = null;
      if (!isHidden()) startGlows(entries, emphasis, carried && !still);
    }
    log("emphasis", { blockIDs: ids, emphasis, glow: true });
    refresh();
  }

  return {
    /**
     * True when at least one element was on the board and has been shown;
     * false when all are held. With `keep: true` the ids are added to the
     * glows on screen and stay lit until `clearShow()`; without it they
     * replace every glow and every held id, and fade on their timer.
     */
    show(request) {
      const ids = requestedIDs(request);
      if (!ids.length) return false;
      const emphasis = Object.hasOwn(GLOW_MS, request.emphasis) ? request.emphasis : "none";
      const keep = request.keep === true;
      const stayIfVisible = request.stayIfVisible === true;
      const label = cleanLabel(request.label);
      const labelFor = label ? { id: ids[0], label } : null;
      log("received", keep ? { blockIDs: ids, emphasis, keep } : { blockIDs: ids, emphasis });
      let carried = false;
      if (!keep) {
        clearPending();
        // A glow still on screen hands over to the new one without a dip.
        carried = anyVisible();
        clearActive();
      }
      const { found, foundIDs, missing } = findElements(getElements(), ids);
      if (found.length) {
        log("found", { blockIDs: foundIDs, emphasis });
        // Excalidraw's scrollToContent cancels a scroll still animating and
        // eases on from wherever the view is, so rapid shows never fight.
        apply(foundIDs, found, emphasis, found, carried, keep, stayIfVisible, labelFor);
      } else {
        // The old glows stop now rather than when the new target turns up.
        refresh();
      }
      if (missing.length) {
        const record = { ids: missing, requestIDs: ids, emphasis, keep, stayIfVisible, labelFor, timer: null, queuedAt: now() };
        record.timer = later(() => {
          if (!pending.includes(record)) return;
          pending = pending.filter((r) => r !== record);
          log("dropped", { blockIDs: record.ids, emphasis, waitedMs: Math.round(now() - record.queuedAt) });
        }, keep ? KEEP_PENDING_MS : PENDING_MS);
        pending.push(record);
        log("queued", { blockIDs: missing, emphasis });
      }
      return found.length > 0;
    },

    /**
     * Ends a reply's cues: every kept glow fades out over the normal fade-out
     * length (`fadeOutMs`; at once under reduced motion) and every held id is
     * dropped. Glows of a show without `keep` carry on to their own timer.
     */
    clearShow() {
      clearPending();
      const cleared = new Map();
      for (const [id, entry] of active) {
        if (!entry.kept) continue;
        active.delete(id);
        cancel(entry.timer);
        if (entry.startedAt === null || entry.still) continue;
        cleared.set(id, entry);
      }
      const ids = [...cleared.keys()];
      if (cleared.size) {
        const fadeStartedAt = now();
        const longest = Math.max(...[...cleared.values()].map((e) => fadeOutMs(e.emphasis)));
        const timer = later(() => {
          for (const [id, entry] of cleared) if (fading.get(id) === entry) fading.delete(id);
          if (!fading.size) fadingUnion = null;
          refresh();
        }, longest);
        // Glows still fading from an earlier clear keep their own shape.
        fadingUnion = fading.size ? fadingUnion : union;
        for (const [id, entry] of cleared) {
          Object.assign(entry, { phase: "out", fadeStartedAt, timer });
          fading.set(id, entry);
        }
      }
      if (!active.size) union = null;
      const first = cleared.values().next().value;
      log("cleared", { blockIDs: ids, emphasis: first?.emphasis ?? "none" });
      refresh();
    },

    /**
     * Call on every Excalidraw `onChange`: shows held ids that are now drawn,
     * drops the glow of an element that was deleted, and moves the glows to
     * the current scroll and zoom.
     */
    sceneChanged() {
      const elements = getElements() ?? [];
      for (const map of [active, fading]) {
        for (const id of [...map.keys()]) {
          if (!findElements(elements, [id]).found.length) map.delete(id);
        }
      }
      let applied = false;
      for (const record of [...pending]) {
        const { found, foundIDs, missing } = findElements(elements, record.ids);
        if (!found.length) continue;
        const { emphasis, queuedAt, requestIDs, keep, stayIfVisible, labelFor } = record;
        if (missing.length) record.ids = missing;
        else {
          cancel(record.timer);
          pending = pending.filter((r) => r !== record);
        }
        log("applied-later", { blockIDs: foundIDs, emphasis, waitedMs: Math.round(now() - queuedAt) });
        // The scroll takes in every element of the request on the board
        // now, so the ones shown first do not slide out of view.
        // A held element joins the glows already on screen rather than
        // replacing them, so it fades in like they did.
        apply(foundIDs, found, emphasis, findElements(elements, requestIDs).found, false, keep, stayIfVisible, labelFor);
        applied = true;
      }
      if (!applied) refresh();
    },

    /** Call on `visibilitychange`: glows that waited for a visible page start their fade now. */
    visibilityChanged() {
      if (isHidden()) return;
      const waiting = new Map();
      for (const [id, entry] of active) {
        if (entry.startedAt !== null) continue;
        const key = `${entry.emphasis}|${entry.kept}`;
        if (!waiting.has(key)) waiting.set(key, { emphasis: entry.emphasis, kept: entry.kept, entries: new Map() });
        waiting.get(key).entries.set(id, entry);
      }
      for (const { emphasis, kept, entries } of waiting.values()) startGlows(entries, emphasis, false, kept);
      if (waiting.size) refresh();
    },

    /** Redraws the glows at the current scroll and zoom (pan, zoom, animation frame). */
    refresh,

    /** True while any glow is showing. */
    get glowing() {
      return active.size > 0 || fading.size > 0;
    },
  };
}
