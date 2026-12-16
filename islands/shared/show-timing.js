/**
 * Timing of "show this part", shared by the openui island and the whiteboard so both light up the
 * same way.
 * Each emphasis fades in over FADE_IN_SHARE, holds until HOLD_UNTIL_SHARE, then fades out. The CSS
 * keyframes (`cm-show-fade`, `wb-show-fade`) use these numbers; show-timing.test.mjs checks they
 * agree.
 * Under `prefers-reduced-motion: reduce` there is no fade, and the scroll jumps.
 */

/** Total length of each emphasis, in milliseconds. */
export const SHOW_MS = Object.freeze({ highlight: 1600, pulse: 700 });

/** Share of the length spent fading in (12.5 %: 200 ms of a highlight). */
export const FADE_IN_SHARE = 0.125;

/** Share of the length at which the fade out starts (65 %: 560 ms of fade out for a highlight). */
export const HOLD_UNTIL_SHARE = 0.65;

/** Milliseconds of fade in for `emphasis`; 0 for an emphasis with no glow. */
export function fadeInMs(emphasis) {
  const total = Object.hasOwn(SHOW_MS, emphasis) ? SHOW_MS[emphasis] : 0;
  return Math.round(total * FADE_IN_SHARE);
}

/**
 * A new show replacing a visible glow skips its fade in, so the light moves with no dip; it then
 * lasts `total - fadeIn`.
 * Returns `{ delayMs, durationMs }`: the CSS `animation-delay` (≤ 0) and how long the glow stays.
 */
export function glowRun(emphasis, { carried = false } = {}) {
  const total = Object.hasOwn(SHOW_MS, emphasis) ? SHOW_MS[emphasis] : 0;
  if (!carried || !total) return { delayMs: 0, durationMs: total };
  const skip = fadeInMs(emphasis);
  return { delayMs: -skip, durationMs: total - skip };
}

/**
 * Milliseconds of fade out for `emphasis`: the share after HOLD_UNTIL_SHARE
 * (560 ms of a highlight). A kept glow that is cleared fades out over this.
 */
export function fadeOutMs(emphasis) {
  const total = Object.hasOwn(SHOW_MS, emphasis) ? SHOW_MS[emphasis] : 0;
  return Math.round(total * (1 - HOLD_UNTIL_SHARE));
}
