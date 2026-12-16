import { cleanLabel } from "../../shared/mark-label.js";
import { CHAR_W, LINE_H } from "./components/diagram-text.js";

/*
 * Frame marks: answering on the same picture. While a Loop walk is paused (or ended) and the person
 * asks about it, the host sends `markFrame`
 * as the voice names a part; that part gets an answer-coloured ring, distinct from the frame's lit
 * ink, with at most one short label.
 *
 * Wire (host → page, `window.islandAPI.markFrame(message)`):
 *   {v:1, type:"markFrame", statementID, frame, nodes, edges, readouts,
 *    carries, style, label, lifetime, adds}
 * and `window.islandAPI.clearFrameMarks(statementID | null)`.
 *
 * DOM-free, so `node --test` drives it. A mark is view state of one mounted Loop, mirrored in
 * `hostMarks` (Loop.js) for remounts.
 */

/** The window events main.jsx dispatches for the two host calls. */
export const MARK_FRAME_EVENT = "cm-loop-mark";
export const CLEAR_FRAME_MARKS_EVENT = "cm-loop-mark-clear";

/** A mark comes off by itself this long after its latest message: a backstop for a lost clear. */
export const MARK_CAP_MS = 60000;

const STYLES = new Set(["answer"]);
const LIFETIMES = new Set(["untilResume", "untilNextReply"]);

function strings(list) {
  if (!Array.isArray(list)) return [];
  return list.filter((item) => typeof item === "string").map((item) => item.trim()).filter(Boolean);
}

/** `"  A > C "` and `"A>C"` are the same pair. */
export function normalisePair(text) {
  const parts = String(text ?? "").split(">");
  if (parts.length !== 2) return String(text ?? "").trim();
  return `${parts[0].trim()}>${parts[1].trim()}`;
}

/** The first element a mark names, in the order node, edge, readout, carries. */
function firstOf(nodes, edges, readouts, carries) {
  for (const id of nodes) return { kind: "node", id };
  for (const id of edges) return { kind: "edge", id };
  for (const id of readouts) return { kind: "readout", id };
  if (carries) return { kind: "carries", id: "" };
  return null;
}

/**
 * One wire message as a mark, or null when it has no statement or no whole
 * frame index (0-based, the same count as `setFrame`'s `index`). An unknown
 * `style` reads as `answer`, an unknown `lifetime` as `untilNextReply`. A
 * label with nothing to sit beside is dropped.
 */
export function normaliseMark(raw, now = Date.now()) {
  if (!raw || typeof raw !== "object") return null;
  const statementID = typeof raw.statementID === "string" ? raw.statementID : "";
  if (!statementID) return null;
  const frame = typeof raw.frame === "number" ? raw.frame : Number.NaN;
  if (!Number.isInteger(frame) || frame < 0) return null;
  const nodes = new Set(strings(raw.nodes));
  const edges = new Set(strings(raw.edges).map(normalisePair).filter((pair) => pair && pair !== ">"));
  const readouts = new Set(strings(raw.readouts));
  const carries = raw.carries === true;
  const labelAt = firstOf(nodes, edges, readouts, carries);
  const label = labelAt ? cleanLabel(raw.label) : null;
  return {
    statementID,
    frame,
    nodes,
    edges,
    readouts,
    carries,
    style: STYLES.has(raw.style) ? raw.style : "answer",
    label,
    labelAt: label ? labelAt : null,
    lifetime: LIFETIMES.has(raw.lifetime) ? raw.lifetime : "untilNextReply",
    adds: raw.adds === true,
    at: now,
  };
}

/**
 * What one `markFrame` does to a loop's mark. Another loop's, a malformed, or another frame's
 * message returns the mark by identity.
 * `adds` joins the mark on screen; otherwise it replaces it. An added label moves to that message's
 * first element; an add without one keeps it.
 */
export function applyFrameMark(current, raw, { blockId, index, now = Date.now() } = {}) {
  const mark = normaliseMark(raw, now);
  if (!mark || mark.statementID !== blockId || mark.frame !== index) return current;
  if (!mark.adds || !current || current.frame !== mark.frame) return mark;
  return {
    ...mark,
    nodes: new Set([...current.nodes, ...mark.nodes]),
    edges: new Set([...current.edges, ...mark.edges]),
    readouts: new Set([...current.readouts, ...mark.readouts]),
    carries: current.carries || mark.carries,
    label: mark.label ?? current.label,
    labelAt: mark.label ? mark.labelAt : current.labelAt,
  };
}

/** `clearFrameMarks`: no id (null, missing, "") clears every loop; an id clears that loop only. */
export function clearFrameMarks(current, detail, blockId) {
  const id = detail?.statementID;
  if (id == null || id === "" || id === blockId) return null;
  return current;
}

/** The mark while the loop is on its frame; null once the loop has moved to another. */
export function markForFrame(mark, index) {
  return mark && mark.frame === index ? mark : null;
}

/** True once `MARK_CAP_MS` has passed since the mark's latest message. */
export function markExpired(mark, now = Date.now()) {
  return Boolean(mark) && now - mark.at >= MARK_CAP_MS;
}

/**
 * Listens on `target` (the window) for one loop's mark and clear events and
 * returns the function that takes both listeners off.
 */
export function listenForFrameMarks(target, blockId, { onMark, onClear } = {}) {
  if (!target || typeof target.addEventListener !== "function") return () => {};
  const mark = (event) => {
    const detail = event?.detail;
    if (!detail || detail.statementID !== blockId) return;
    onMark?.(detail);
  };
  const clear = (event) => {
    if (clearFrameMarks(true, event?.detail, blockId) !== null) return;
    onClear?.();
  };
  target.addEventListener(MARK_FRAME_EVENT, mark);
  target.addEventListener(CLEAR_FRAME_MARKS_EVENT, clear);
  return () => {
    target.removeEventListener(MARK_FRAME_EVENT, mark);
    target.removeEventListener(CLEAR_FRAME_MARKS_EVENT, clear);
  };
}

/**
 * A frame's readout as named parts: split on "·", each part trimmed, empty
 * parts dropped. A part's name is the text before its first ":" ("queue" in
 * "queue: B, C"); a part with no colon is named by its whole text.
 */
export function readoutParts(readout) {
  return String(readout ?? "")
    .split("·")
    .map((part) => part.trim())
    .filter(Boolean)
    .map((text) => {
      const colon = text.indexOf(":");
      const name = colon > 0 ? text.slice(0, colon).trim() : "";
      return { name: name || text, text };
    });
}

/**
 * A mark resolved against the figure (`figureIndex`) and the frame: what to
 * ring, where the label goes, and what could not be found. An id that names
 * nothing is reported, as `litSets` reports one, rather than ignored. A
 * readout entry matches a part by name or by its whole text. When the
 * labelled element is unknown, the label moves to the first known element,
 * and is dropped when there is none.
 */
export function markSets(mark, index, frame) {
  const knownNodes = new Set(index?.nodes ?? []);
  const knownEdges = new Set((index?.edges ?? []).map(normalisePair));
  const parts = readoutParts(frame?.readout);
  const hasCarries = Boolean(String(frame?.carries ?? "").trim());
  const nodes = new Set();
  const edges = new Set();
  const readouts = new Set();
  const unknown = [];
  for (const id of mark?.nodes ?? []) {
    if (knownNodes.has(id)) nodes.add(id);
    else unknown.push(`the answer points at ${id}, which the figure does not have`);
  }
  for (const pair of mark?.edges ?? []) {
    if (knownEdges.has(pair)) edges.add(pair);
    else unknown.push(`the answer points at ${pair}, which the figure does not have`);
  }
  const readoutNames = new Map();
  for (const entry of mark?.readouts ?? []) {
    const part = parts.find((p) => p.name === entry || p.text === entry);
    if (part) {
      readouts.add(part.name);
      readoutNames.set(entry, part.name);
    } else unknown.push(`the answer points at the readout ${entry}, which this frame does not show`);
  }
  const carries = Boolean(mark?.carries) && hasCarries;
  if (mark?.carries && !hasCarries) {
    unknown.push("the answer points at what is in flight, and nothing is in flight in this frame");
  }

  let labelAt = null;
  const at = mark?.labelAt;
  if (mark?.label && at) {
    if (at.kind === "node" && nodes.has(at.id)) labelAt = at;
    else if (at.kind === "edge" && edges.has(at.id)) labelAt = at;
    else if (at.kind === "readout" && readoutNames.has(at.id)) labelAt = { kind: "readout", id: readoutNames.get(at.id) };
    else if (at.kind === "carries" && carries) labelAt = at;
    else labelAt = firstOf(nodes, edges, readouts, carries);
  }
  return {
    nodes,
    edges,
    readouts,
    carries,
    style: mark?.style ?? "answer",
    label: labelAt ? mark.label : null,
    labelAt,
    unknown,
  };
}

const CHIP_PAD_X = 7;
const CHIP_PAD_Y = 3;
const CHIP_GAP = 4;
const EDGE_AIR = 2;

/**
 * Where the label chip goes in a figure's SVG: above the element it names,
 * left-aligned with it, or under it when there is no room above; always
 * inside the figure's `width` × `height`. `anchor` is the element's box.
 * Returns the chip's box and the text's baseline origin.
 */
export function labelChipBox(anchor, text, width, height) {
  const w = Math.ceil(String(text ?? "").length * CHAR_W + 2 * CHIP_PAD_X);
  const h = LINE_H + 2 * CHIP_PAD_Y;
  const maxX = Math.max(0, width - w - EDGE_AIR);
  const x = Math.min(Math.max(EDGE_AIR, anchor.x), maxX);
  let y = anchor.y - h - CHIP_GAP;
  if (y < EDGE_AIR) y = anchor.y + anchor.height + CHIP_GAP;
  y = Math.max(0, Math.min(y, height - h - EDGE_AIR));
  return { x, y, width: w, height: h, textX: x + CHIP_PAD_X, textY: y + CHIP_PAD_Y + LINE_H * 0.74 };
}
