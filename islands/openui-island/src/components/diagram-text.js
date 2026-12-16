/*
 * Text metrics for the two SVG diagrams. SVG text has no layout, and `node --test` has no DOM, so
 * the figures estimate text width and size everything from that, not from the container.
 * Measured in Chrome with `-apple-system` (Inter is not bundled):
 *
 *   10.5 px / 400   5.10 per char averaged over the fixture's own strings
 *                   5.92 per char worst realistic ("Customs")
 *   11 px / 500     5.34 per char averaged
 *                   6.20 per char worst realistic ("Customs")
 *
 * The constants are the worst realistic advance rounded up, because a layout asks "will it fit".
 * (`WWWWWWWWWW` is not defended against; the wrapper scrolls.)
 */

/** 10.5 px regular — edge labels, node details, message labels, durations. */
export const CHAR_W = 6.2;

/** 11 px medium — node titles and lane names. */
export const TITLE_CHAR_W = 6.5;

/** One line of either size, with the leading a 10.5–11 px face wants. */
export const LINE_H = 13;

/**
 * Wrap to at most two lines, never truncate. `targetW` is a preference: text that will not fit
 * returns the width it needs and the column grows.
 * A single over-long word stays one over-wide line. The split balances the two lines, which is
 * narrower than greedy first-fit.
 */
export function fitTwoLines(text, charW, targetW) {
  const s = String(text ?? "").trim();
  if (!s) return { lines: [], width: 0, height: 0 };

  const full = s.length * charW;
  if (full <= targetW) return { lines: [s], width: full, height: LINE_H };

  const words = s.split(/\s+/);
  if (words.length < 2) return { lines: [s], width: full, height: LINE_H };

  let best = null;
  for (let i = 1; i < words.length; i += 1) {
    const first = words.slice(0, i).join(" ");
    const second = words.slice(i).join(" ");
    const width = Math.max(first.length, second.length) * charW;
    if (!best || width < best.width) best = { lines: [first, second], width, height: LINE_H * 2 };
  }
  return best;
}

/** Greedy wrap into lines no wider than `targetW`; a word longer than that stays one line. */
export function wrapLines(text, charW, targetW) {
  const lines = [];
  for (const word of String(text ?? "").trim().split(/\s+/).filter(Boolean)) {
    const last = lines.length ? `${lines[lines.length - 1]} ${word}` : "";
    if (last && last.length * charW <= targetW) lines[lines.length - 1] = last;
    else lines.push(word);
  }
  return lines;
}

/** The four tones `TaggedItem` already has; anything else reads as neutral. */
export const TONES = new Set(["neutral", "accent", "warning", "good"]);

export function toneOf(value) {
  return TONES.has(value) ? value : "neutral";
}
