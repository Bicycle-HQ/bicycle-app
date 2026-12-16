// Pure builders and validators for the Swift <-> document page messages.
// The contract is in .superpowers/sdd/2026-10-08-editable-component/shared-context.md.

export const CONTRACT_VERSION = 1;
export const SAVE_REASONS = ["typing", "structure", "undo", "settled", "image"];

export function ready() {
  return { type: "ready", v: CONTRACT_VERSION };
}

export function docSaved({ base, blocks, changed, reason, pendingID }) {
  const message = { type: "docSaved", v: CONTRACT_VERSION, base, blocks, changed, reason };
  if (pendingID != null) message.pendingID = pendingID;
  return message;
}

/** An empty selection is sent as null; a non-empty one is a highlight. */
export function docCaret(blockID, selectedText) {
  return {
    type: "docCaret",
    v: CONTRACT_VERSION,
    blockID: blockID ?? null,
    selectedText: selectedText ? selectedText : null,
  };
}

export function docEscape() {
  return { type: "docEscape", v: CONTRACT_VERSION };
}

function isBlock(b) {
  return b != null && typeof b === "object" &&
    typeof b.id === "string" && typeof b.kind === "string" && typeof b.markdown === "string";
}

function isVersion(n) {
  return Number.isInteger(n);
}

export function validLoadDocument(p) {
  return p != null && typeof p === "object" &&
    p.v === CONTRACT_VERSION &&
    typeof p.docID === "string" &&
    isVersion(p.version) &&
    Array.isArray(p.blocks) && p.blocks.every(isBlock);
}

export function validApplyBlock(p) {
  return p != null && typeof p === "object" &&
    p.v === CONTRACT_VERSION &&
    isVersion(p.version) &&
    typeof p.blockID === "string" &&
    typeof p.kind === "string" &&
    typeof p.markdown === "string" &&
    (p.insertAfter === null || p.insertAfter === undefined || typeof p.insertAfter === "string");
}

export function validRemoveBlock(p) {
  return p != null && typeof p === "object" &&
    p.v === CONTRACT_VERSION &&
    isVersion(p.version) &&
    typeof p.blockID === "string";
}

/** Swift -> page after it stores a docSaved: the page's base becomes `version`. */
export function validSetVersion(p) {
  return p != null && typeof p === "object" &&
    p.v === CONTRACT_VERSION &&
    isVersion(p.version);
}

export function debug(text) {
  return { type: "debug", v: CONTRACT_VERSION, text };
}

export function docUndoBlock(blockID) {
  return { type: "docUndoBlock", v: CONTRACT_VERSION, blockID };
}

export function docAction(action) {
  return { type: "docAction", v: CONTRACT_VERSION, action };
}

export function docTyping(blockID) {
  return { type: "docTyping", v: CONTRACT_VERSION, blockID };
}

function isMessage(p) {
  return p != null && typeof p === "object" && p.v === CONTRACT_VERSION;
}

function isTextOrNull(t) {
  return t === null || t === undefined || typeof t === "string";
}

function isAction(a) {
  return a != null && typeof a === "object" && typeof a.id === "string" && typeof a.label === "string";
}

export function validInsertPending(p) {
  return isMessage(p) &&
    typeof p.pendingID === "string" &&
    typeof p.blockID === "string" &&
    typeof p.text === "string" &&
    (p.at === "caret" || p.at === "end");
}

export function validSettlePending(p) {
  return isMessage(p) && typeof p.pendingID === "string" && isTextOrNull(p.text);
}

export function validSetStrip(p) {
  return isMessage(p) && isTextOrNull(p.text);
}

export function validSetStatus(p) {
  return isMessage(p) && isTextOrNull(p.text);
}

export function validSetFocus(p) {
  return isMessage(p) && typeof p.active === "boolean" && isTextOrNull(p.blockID);
}

export function validSetActions(p) {
  return isMessage(p) && Array.isArray(p.actions) && p.actions.every(isAction);
}

export function validClearMarks(p) {
  return isMessage(p);
}
