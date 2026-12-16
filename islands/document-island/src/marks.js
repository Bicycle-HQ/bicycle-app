// Which blocks carry the "changed by the model" mark. Only the most recent
// change is marked. A mark stays until a newer change lands, the caret moves
// to another block, writing focus ends, or the person types in the marked
// block. Every function returns a new Set and never mutates its input.

/** After an applyBlock: with `mark`, the block is the only one marked; otherwise nothing changes. */
export function markAfterApply(marks, blockID, mark) {
  return mark ? new Set([blockID]) : new Set(marks);
}

/** After the caret moves: marks on blocks other than the caret's block are cleared. */
export function marksAfterCaret(marks, caretBlockID) {
  const next = new Set();
  if (caretBlockID != null && marks.has(caretBlockID)) next.add(caretBlockID);
  return next;
}

/** After a key in `blockID`: that block's mark is cleared. */
export function marksAfterTyping(marks, blockID) {
  const next = new Set(marks);
  next.delete(blockID);
  return next;
}
