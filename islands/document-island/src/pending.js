// Bookkeeping for pending (grey) dictated words. State is a
// Map<pendingID, {blockID, text}>; every function returns a new Map.

export function addPending(state, { pendingID, blockID, text }) {
  const next = new Map(state);
  next.set(pendingID, { blockID, text });
  return next;
}

/** Returns the entry for `pendingID` (null when unknown) and a state without it. */
export function settle(state, pendingID) {
  if (!state.has(pendingID)) return { state, entry: null };
  const next = new Map(state);
  const entry = next.get(pendingID);
  next.delete(pendingID);
  return { state: next, entry };
}
