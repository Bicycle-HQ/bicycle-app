/**
 * "Show this block": `islandAPI.show({blockID, emphasis})` scrolls the block with `data-block-id
 * === blockID` into view and, unless `emphasis` is `"none"`,
 * adds a fading tint class (`.cm-show-highlight` / `.cm-show-pulse`).
 * A block not rendered yet is held for `PENDING_MS` and shown when `documentChanged()` finds it,
 * else dropped (logged). One pending request and one emphasised block; a new `show()` replaces
 * both.
 * Every DOM and timer dependency is passed in, so `node --test` can drive it. A show never touches
 * the Selection or focus.
 */

export const SHOW_CLASS = { highlight: "cm-show-highlight", pulse: "cm-show-pulse" };

/**
 * The same emphasis for an element inside an SVG diagram: outline and background do not paint on
 * SVG, so these set a stroke and a glow.
 */
export const SHOW_SVG_CLASS = { highlight: "cm-show-svg-highlight", pulse: "cm-show-svg-pulse" };

const SVG_NS = "http://www.w3.org/2000/svg";

/**
 * A kept show (`keep: true`, a flowchart box the voice walks) holds its glow. Kept shows within
 * `KEEP_GROUP_MS` of the last are one step and stay lit together;
 * a later one starts the next step. A plain show or `clearShow` ends them; none outlasts
 * `KEEP_MAX_MS`.
 */
export const KEEP_CLASS = "cm-show-hold";
export const KEEP_SVG_CLASS = "cm-show-svg-hold";
export const KEEP_GROUP_MS = 600;
export const KEEP_MAX_MS = 30000;

/**
 * A part id: table row n is `<table>:r<n>`, list, steps or timeline item n is `<list>:i<n>`, both
 * 1-based. `{ parent, kind: "r" | "i", index }`, or null.
 */
export function parsePartId(blockID) {
  const match = /^(.+):([ri])([1-9][0-9]*)$/.exec(blockID ?? "");
  return match ? { parent: match[1], kind: match[2], index: Number(match[3]) } : null;
}

/**
 * The element for `part` inside its rendered parent block, or null. Covers shipped components:
 * Table rows (`tbody tr`) and Steps items (`.openui-step-item`).
 */
export function findPartElement(parentElement, part) {
  if (!parentElement || !part) return null;
  const at = (list) => list?.[part.index - 1] ?? null;
  if (part.kind === "r") return at(parentElement.querySelectorAll?.("tbody tr"));
  const steps = parentElement.querySelectorAll?.(".openui-step-item");
  if (steps?.length) return at(steps);
  return at(parentElement.children);
}

import { SHOW_MS, glowRun } from "../../shared/show-timing.js";

/**
 * How long each emphasis class stays on: the timing shared with the
 * whiteboard (web/shared/show-timing.js), which the animations in index.css
 * match.
 */
export const EMPHASIS_MS = SHOW_MS;

/** How long a request for a block that has not rendered yet is kept. */
export const PENDING_MS = 3000;

/**
 * The statements in `documentText` whose expression names `blockID`, in
 * document order. openui statements reference their children by name
 * (`parent = Card([child, …])`), so these are the blocks `blockID` sits in.
 * String literals are ignored so a word in a sentence is not a reference.
 */
export function statementParents(documentText, blockID) {
  if (!documentText || !blockID) return [];
  const escaped = blockID.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const reference = new RegExp(`(^|[^A-Za-z0-9_$])${escaped}(?![A-Za-z0-9_$])`);
  const parents = [];
  for (const line of documentText.split("\n")) {
    const match = /^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=(.*)$/.exec(line);
    if (!match || match[1] === blockID) continue;
    const code = match[2].replace(/"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'/g, '""');
    if (reference.test(code)) parents.push(match[1]);
  }
  return parents;
}

/** How many statements up a fallback may climb. */
const MAX_FALLBACK_DEPTH = 12;

/**
 * @param {object} deps
 * @param {(blockID: string) => any} deps.findBlock  the rendered element, or null.
 *   A part id (`t1:r2`, `l1:i3`) that has no element of its own is looked up
 *   inside its parent block with `findPart`, and falls back to that parent.
 * @param {(parent: any, part: object) => any} [deps.findPart]  defaults to findPartElement
 * @param {(blockID: string) => string[]} [deps.parentsOf]  statements that
 *   reference `blockID` (statementParents over the current document)
 * @param {() => boolean} [deps.isSettled]  true when the page has rendered
 *   the current document and it is not streaming: a block still missing then
 *   has no element of its own, and its nearest ancestor on the page is shown
 *   instead ("fallback")
 * @param {() => number} deps.viewportHeight  height of the visible scroll area
 * @param {() => boolean} deps.prefersReducedMotion
 * @param {(element: any) => void} [deps.onScroll]  called each time a block is scrolled to
 * @param {(element: any) => void} [deps.beforeScroll]  called just before each scroll
 * @param {(event: string, fields: object) => void} [deps.log]  diagnostics:
 *   "received", "found", "fallback", "queued", "applied-later", "dropped", "emphasis"
 * @param {() => number} [deps.now]  milliseconds, for how far a fade has run
 * @param {typeof setTimeout} [deps.setTimeout]
 * @param {typeof clearTimeout} [deps.clearTimeout]
 */
export function createBlockShower({
  findBlock: findOwn,
  findPart = findPartElement,
  parentsOf: statementParentsOf = () => [],
  isSettled = () => false,
  viewportHeight,
  prefersReducedMotion,
  onScroll = () => {},
  beforeScroll = () => {},
  log = () => {},
  now = () => globalThis.performance?.now() ?? Date.now(),
  setTimeout: later = globalThis.setTimeout,
  clearTimeout: cancel = globalThis.clearTimeout,
}) {
  function findBlock(blockID) {
    const own = findOwn(blockID);
    if (own) return own;
    const part = parsePartId(blockID);
    if (!part) return null;
    const parent = findOwn(part.parent);
    return parent ? findPart(parent, part) ?? null : null;
  }

  // A part's parent is its block; a statement's parents are the statements
  // that name it.
  function parentsOf(blockID) {
    const part = parsePartId(blockID);
    return part ? [part.parent] : statementParentsOf(blockID);
  }

  // { blockID, emphasis, timer, queuedAt }
  let pending = null;
  // { blockID, className, element, timer, startedAt, delayMs }
  let active = null;
  // Kept glows: { blockID, element, className }, the step's boxes.
  let kept = [];
  let keptAt = -Infinity;
  let keptTimer = null;

  function keepClass(element) {
    return element.namespaceURI === SVG_NS ? KEEP_SVG_CLASS : KEEP_CLASS;
  }

  function clearKept() {
    for (const held of kept) held.element.classList.remove(held.className);
    kept = [];
    keptAt = -Infinity;
    if (keptTimer !== null) cancel(keptTimer);
    keptTimer = null;
  }

  /** A kept show: the glow holds; one within KEEP_GROUP_MS joins the step. */
  function keep(element, blockID) {
    const at = now();
    const sameStep = at - keptAt <= KEEP_GROUP_MS;
    if (!sameStep) {
      clearKept();
      clearActive();
      scrollTo(element);
    }
    keptAt = at;
    const className = keepClass(element);
    element.classList.add(className);
    kept.push({ blockID, element, className });
    if (keptTimer !== null) cancel(keptTimer);
    keptTimer = later(() => {
      keptTimer = null;
      clearKept();
    }, KEEP_MAX_MS);
    log("emphasis", { blockID, emphasis: "keep", className, added: true });
  }

  function clearPending() {
    if (!pending) return;
    cancel(pending.timer);
    pending = null;
  }

  function unmark(element, className) {
    element.classList.remove(className);
    if (element.style) element.style.animationDelay = "";
  }

  function clearActive() {
    if (!active) return;
    cancel(active.timer);
    unmark(active.element, active.className);
    active = null;
  }

  function scrollTo(element) {
    const height = element.getBoundingClientRect().height;
    const fits = height < (viewportHeight() || 0);
    beforeScroll(element);
    element.scrollIntoView({
      behavior: prefersReducedMotion() ? "auto" : "smooth",
      block: fits ? "center" : "start",
    });
    onScroll(element);
  }

  /** The nearest statement above `blockID` that is on the page, or null. */
  function nearestAncestor(blockID) {
    const seen = new Set([blockID]);
    let level = [blockID];
    for (let depth = 0; depth < MAX_FALLBACK_DEPTH && level.length; depth++) {
      const next = [];
      for (const id of level) {
        for (const parent of parentsOf(id) ?? []) {
          if (seen.has(parent)) continue;
          seen.add(parent);
          const element = findBlock(parent);
          if (element) return { id: parent, element };
          next.push(parent);
        }
      }
      level = next;
    }
    return null;
  }

  /** Shows the nearest ancestor of a block with no element; false when none is on the page. */
  function fallBack(blockID, emphasis) {
    const ancestor = nearestAncestor(blockID);
    if (!ancestor) return false;
    clearPending();
    log("fallback", { blockID, to: ancestor.id, emphasis });
    apply(ancestor.element, ancestor.id, emphasis);
    return true;
  }

  function apply(element, blockID, emphasis) {
    // An emphasis still on screen hands over to the new one without a dip:
    // the new one skips its fade in (see glowRun). Reduced motion has no fade.
    const carried = active !== null && !prefersReducedMotion();
    clearActive();
    scrollTo(element);
    const className = (element.namespaceURI === SVG_NS ? SHOW_SVG_CLASS : SHOW_CLASS)[emphasis];
    if (!className) {
      log("emphasis", { blockID, emphasis, className: null, added: false });
      return;
    }
    // Removing and re-adding restarts the animation when the same element is
    // shown twice in a row; the layout read in between is what makes the
    // browser see two separate changes.
    element.classList.remove(className);
    const { delayMs, durationMs } = glowRun(emphasis, { carried });
    if (element.style) element.style.animationDelay = delayMs ? `${delayMs}ms` : "";
    void element.offsetWidth;
    element.classList.add(className);
    log("emphasis", { blockID, emphasis, className, added: element.classList.contains(className) });
    const timer = later(() => {
      if (active?.timer !== timer) return;
      // `active.element`, not `element`: a re-render may have moved it.
      unmark(active.element, className);
      active = null;
    }, durationMs);
    active = { blockID, className, element, timer, startedAt: now(), delayMs };
  }

  return {
    /** True when the block was on the page and has been shown; false when queued. */
    show(request) {
      const blockID = request?.blockID;
      if (typeof blockID !== "string" || !blockID) return false;
      const emphasis = request.emphasis in SHOW_CLASS ? request.emphasis : "none";
      log("received", { blockID, emphasis });
      clearPending();
      const element = findBlock(blockID);
      if (request.keep === true && element) {
        log("found", { blockID, emphasis });
        keep(element, blockID);
        return true;
      }
      clearKept();
      if (element) {
        log("found", { blockID, emphasis });
        apply(element, blockID, emphasis);
        return true;
      }
      // The page already shows the whole document, so this block has no
      // element of its own: show the statement it sits in.
      if (isSettled() && fallBack(blockID, emphasis)) return true;
      // The new target is not on the page yet; the old one stops being shown
      // now rather than when the new one turns up.
      clearActive();
      const timer = later(() => {
        if (pending?.timer !== timer) return;
        if (fallBack(blockID, emphasis)) return;
        log("dropped", { blockID, emphasis, waitedMs: Math.round(now() - pending.queuedAt) });
        pending = null;
      }, PENDING_MS);
      pending = { blockID, emphasis, timer, queuedAt: now() };
      log("queued", { blockID, emphasis });
      return false;
    },

    /** The host's "the reply that pointed at it is over": every glow goes. */
    clear() {
      clearPending();
      clearKept();
      clearActive();
    },

    /**
     * Call after every render of a new document. Shows a pending block that
     * has now appeared, and carries the active emphasis over to the block's
     * new element, or clears it when the block is gone.
     */
    documentChanged() {
      // A re-render may replace a kept box's element or drop its class.
      kept = kept.flatMap((held) => {
        const element = findBlock(held.blockID);
        if (!element) return [];
        if (element !== held.element) held.element.classList.remove(held.className);
        element.classList.add(held.className);
        return [{ ...held, element }];
      });
      if (active) {
        const element = findBlock(active.blockID);
        if (!element) {
          clearActive();
        } else {
          if (element !== active.element) {
            unmark(active.element, active.className);
            active.element = element;
          }
          // React rewrites `className` wholesale when a block's own classes
          // change, which drops ours; put it back. Adding the class again
          // starts the CSS animation at 0% while the removal timer keeps its
          // original time, so a negative delay starts it where it had got to.
          if (!element.classList.contains(active.className)) {
            if (element.style) element.style.animationDelay = `${Math.round(active.delayMs - (now() - active.startedAt))}ms`;
            element.classList.add(active.className);
          }
        }
      }
      if (pending) {
        const element = findBlock(pending.blockID);
        if (element) {
          const { blockID, emphasis, queuedAt } = pending;
          clearPending();
          log("applied-later", { blockID, emphasis, waitedMs: Math.round(now() - queuedAt) });
          apply(element, blockID, emphasis);
        } else if (isSettled()) {
          fallBack(pending.blockID, pending.emphasis);
        }
      }
    },
  };
}
