/**
 * Selection reporting for the sketch island. The host stamps `customData.id` on elements it
 * renders; `selectionIds` maps Excalidraw's `selectedElementIds` to host ids, leaving out unstamped
 * elements.
 */

/** The host id for each selected element that has one, in element order. */
export function selectionIds(elements, selectedElementIds) {
  if (!selectedElementIds || typeof selectedElementIds !== "object") return [];
  const selected = (elements ?? []).filter((el) => el && selectedElementIds[el.id]);
  return selected.map((el) => el.customData?.id).filter((id) => typeof id === "string" && id.length > 0);
}

/**
 * Excalidraw's own id for every selected element, stamped or not, in element order, so the host can
 * read a drawing the person just made by hand.
 */
export function selectedElementIds(elements, selectedElementIds) {
  if (!selectedElementIds || typeof selectedElementIds !== "object") return [];
  return (elements ?? [])
    .filter((el) => el && !el.isDeleted && selectedElementIds[el.id])
    .map((el) => el.id)
    .filter((id) => typeof id === "string" && id.length > 0);
}

/** True when two selection id arrays would be the same post, in the same order. */
export function sameSelectionIds(a, b) {
  if (!Array.isArray(a) || !Array.isArray(b)) return false;
  if (a.length !== b.length) return false;
  return a.every((id, i) => id === b[i]);
}
