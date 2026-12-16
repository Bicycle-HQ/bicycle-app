/**
 * The one short label an answer may put beside what it points at, drawn by the openui island
 * (`markFrame`) and the whiteboard (`show` with `label`).
 * The host caps it at `LABEL_MAX` characters, so a longer one is a host bug: dropped, not cut
 * mid-word.
 */
export const LABEL_MAX = 40;

/** The label to draw, or null: trimmed, inner whitespace collapsed, 1–40 characters. */
export function cleanLabel(raw) {
  if (typeof raw !== "string") return null;
  const text = raw.replace(/\s+/g, " ").trim();
  if (!text || text.length > LABEL_MAX) return null;
  return text;
}
