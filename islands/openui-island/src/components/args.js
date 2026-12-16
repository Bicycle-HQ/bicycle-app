/**
 * The author sometimes writes `Flow([nodes], edges)` where `nodes` is already
 * an array. lang-core does not look inside a composite items schema, so the
 * inner array reaches the component as one element with no props. Unwrap one
 * level and say so, so the author's retry learns what it did.
 */
export function flattenOnce(value) {
  const list = Array.isArray(value) ? value : [];
  if (list.length === 1 && Array.isArray(list[0])) return { items: list[0], flattened: true };
  return { items: list, flattened: false };
}
