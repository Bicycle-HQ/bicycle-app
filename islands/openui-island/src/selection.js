/**
 * Selection reporting for the openui island: turns a browser selection into the `{type:
 * "selection", blockID, text}` message main.jsx posts.
 * DOM-free for `node --test`: `nearestBlockId` takes a node-shaped object (`{dataset,
 * parentElement}`).
 */

const MAX_TEXT = 500;

/**
 * Walk up from `node` to the nearest ancestor with `data-block-id`, or `null`. A Text node has no
 * `dataset`, so keep walking.
 */
export function nearestBlockId(node) {
  let el = node ?? null;
  while (el) {
    const id = el.dataset?.blockId;
    // A part inside a block carries `data-block-part` too and is passed over, so a selection inside
    // it names the whole block.
    if (id && el.dataset.blockPart === undefined) return id;
    el = el.parentElement ?? null;
  }
  return null;
}

/**
 * `text` is the Selection's `toString()`; `anchorNode` is the node it is inside. A collapsed
 * selection reports `blockID: null`.
 */
export function selectionMessage(text, anchorNode) {
  const value = text == null ? "" : String(text);
  if (!value) return { type: "selection", blockID: null, text: "" };
  return { type: "selection", blockID: nearestBlockId(anchorNode), text: value.slice(0, MAX_TEXT) };
}

/** True when two selection messages would be the same post — used to dedupe. */
export function sameSelection(a, b) {
  if (!a || !b) return false;
  return a.blockID === b.blockID && a.text === b.text;
}
