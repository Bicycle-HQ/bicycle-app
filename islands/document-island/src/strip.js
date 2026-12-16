// The text of the strip above the editor. "Typing" is page-local: it shows
// while a key was pressed in the last TYPING_IDLE_MS and overrides Swift's text.

export const TYPING_IDLE_MS = 2000;
export const TYPING_TEXT = "Typing";

export function stripText({ swiftText, lastKeyAt, now }) {
  if (lastKeyAt != null && now - lastKeyAt <= TYPING_IDLE_MS) return TYPING_TEXT;
  return swiftText ?? null;
}
