/*
 * Reveal an anchor (presentation skills). The voice names a section of the
 * answer, and the host calls `window.islandAPI.revealAnchor(id)`. The page
 * scrolls that Part (`<section data-anchor="id">`, components/Part.js) into
 * view and highlights it for REVEAL_MS.
 *
 * The DOM work takes its document and window as arguments, the same pattern
 * as show.js, so the logic does not need a page to load.
 */
import { anchorSlug } from "./components/Part.js";

export const REVEAL_MS = 1200;
export const REVEAL_CLASS = "cm-anchor-reveal";

/**
 * Scrolls the Part with anchor `id` into view and highlights it. Returns
 * true when the Part is on the page. An unknown id does nothing, logs one
 * line through `log`, and returns false.
 */
export function revealAnchor(id, { doc, win, log = () => {} } = {}) {
  const anchor = anchorSlug(id);
  if (!doc || !anchor) {
    log(`anchor reveal id=${String(id ?? "")} found=false reason=empty`);
    return false;
  }
  const element = doc.querySelector(`[data-anchor="${anchor}"]`);
  if (!element) {
    const known = Array.from(doc.querySelectorAll("[data-anchor]"), (el) => el.getAttribute("data-anchor"));
    log(`anchor reveal id=${anchor} found=false known=[${known.join(",")}]`);
    return false;
  }
  const reduce = win?.matchMedia?.("(prefers-reduced-motion: reduce)").matches ?? false;
  element.scrollIntoView?.({ block: "start", behavior: reduce ? "auto" : "smooth" });
  // Remove and add the class again, so a second reveal of the same Part
  // starts the highlight from the beginning.
  element.classList.remove(REVEAL_CLASS);
  void element.offsetWidth;
  element.classList.add(REVEAL_CLASS);
  const previous = element.__cmRevealTimer;
  if (previous) win?.clearTimeout?.(previous);
  element.__cmRevealTimer = win?.setTimeout?.(() => {
    element.classList.remove(REVEAL_CLASS);
    element.__cmRevealTimer = null;
  }, REVEAL_MS);
  log(`anchor reveal id=${anchor} found=true reducedMotion=${reduce}`);
  return true;
}
