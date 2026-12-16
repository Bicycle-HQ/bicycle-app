/**
 * Walk token motion, as pure functions: `main.jsx` runs the frames; the plan of who moves, when and
 * along what path lives here.
 * A move lasts `TOKEN_MOVE_MS`, lifts along an arc, and several items go `STAGGER_MS` apart in
 * scene order, so the eye can follow each.
 * When an item changes container and its new siblings must make room, the siblings slide first
 * (`SIBLING_MS`) and the item starts `SETTLE_MS` later, so two items never share a spot.
 */

export const TOKEN_MOVE_MS = 900;
export const STAGGER_MS = 150;
/** The arc lifts by this share of the distance travelled, clamped to the range below (scene units). */
export const ARC_SHARE = 0.18;
export const ARC_MIN = 14;
export const ARC_MAX = 48;
/** How long siblings take to shift out of the way, and the pause before the item travels. */
export const SIBLING_MS = 450;
export const SETTLE_MS = 80;
/** A walk `move` with `travel` (customData.motion "travel"): a straight slide this long. */
export const TRAVEL_MS = 400;
/** A `fade`: how long an opacity change eases. */
export const FADE_MS = 400;

export function travels(element) {
  return element?.customData?.motion === "travel";
}

export function isToken(element) {
  return element?.customData?.role === "token";
}

/**
 * A token, or a shape (and its label) that sits inside another node. Arrows
 * and lines are never interpolated; they land with the final scene.
 */
/**
 * A readout badge ("d=1") goes where its item goes. It names the item as `customData.item` or
 * `customData.attachedTo`, or by an `<item>_ro` id. `null` when it is not a readout or names
 * nothing.
 */
export function readoutOwner(element) {
  const data = element?.customData;
  if (data?.role !== "readout") return null;
  for (const named of [data.item, data.attachedTo]) if (typeof named === "string" && named) return named;
  return typeof data.id === "string" && data.id.endsWith("_ro") && data.id.length > 3 ? data.id.slice(0, -3) : null;
}

export function slides(element) {
  if (element?.customData?.role === "plot-point") return true;
  if (travels(element)) return true;
  if (isToken(element)) return true;
  if (element?.customData?.role === "readout") return true;
  if (element?.type === "arrow" || element?.type === "line") return false;
  return typeof element?.customData?.parent === "string" && element.customData.parent.length > 0;
}

export function ease(t) {
  return t < 0.5 ? 2 * t * t : 1 - Math.pow(-2 * t + 2, 2) / 2;
}

/**
 * Who moves, and when. `current` is a Map of the live elements by id, `next`
 * the scene's elements. An item and its bound label are one group (the label
 * names the item as its `containerId`), so they start together; groups start
 * `staggerMs` apart in the order they first appear in `next`. The arc's lift
 * is fixed per group from the group's first element, so a chip and its label
 * rise together.
 *
 * Returns `{ moves: Map(id -> move), groups, totalMs }`; `moves` is empty and
 * `totalMs` 0 when nothing moves.
 */
export function planMoves(current, next, { isSliding = slides, moveMs = TOKEN_MOVE_MS, staggerMs = STAGGER_MS } = {}) {
  const moves = new Map();
  const groupIndex = new Map();
  const groupLift = new Map();
  // An element's own `customData.id` to its element id, so a readout finds its item.
  const byStamp = new Map();
  for (const el of next ?? []) if (typeof el?.customData?.id === "string") byStamp.set(el.customData.id, el.id);
  const groupKey = (el) => {
    // A compiled plot marker's transparent frame, dot and label share one
    // stamp. They travel together, without a token's decorative lift.
    if (el.customData?.role === "plot-point") return el.customData.id;
    // Every element a travelling object draws (frame, strokes, words) goes together.
    if (travels(el) && !isToken(el) && typeof el.customData?.id === "string") return el.customData.id;
    const owner = readoutOwner(el);
    const ownerId = owner ? byStamp.get(owner) : null;
    if (ownerId && ownerId !== el.id && current.has(ownerId)) return ownerId;
    return el.containerId && current.has(el.containerId) ? el.containerId : el.id;
  };
  const changedContainer = new Set();
  const straight = (el) => el.customData?.role === "plot-point" || (travels(el) && !isToken(el));
  for (const el of next ?? []) {
    if (el.isDeleted) continue;
    const was = current.get(el.id);
    // A fade eases on its own, whether or not the element moves.
    const fade = was && Number.isFinite(was.opacity) && Number.isFinite(el.opacity) && was.opacity !== el.opacity;
    if (!isSliding(el) || !was || (was.x === el.x && was.y === el.y)) {
      if (fade) {
        moves.set(el.id, {
          fromX: el.x, fromY: el.y, toX: el.x, toY: el.y, delayMs: 0, lift: 0, key: el.id, w: 0, h: 0,
          durationMs: FADE_MS, arc: false, fromOpacity: was.opacity, toOpacity: el.opacity, fadeOnly: true,
        });
      }
      continue;
    }
    const key = groupKey(el);
    if (!groupIndex.has(key)) groupIndex.set(key, groupIndex.size);
    if (!groupLift.has(key)) {
      const distance = Math.hypot(el.x - was.x, el.y - was.y);
      groupLift.set(key, straight(el) ? 0
        : Math.min(ARC_MAX, Math.max(ARC_MIN, distance * ARC_SHARE)));
    }
    const before = was.customData?.parent;
    const after = el.customData?.parent;
    if (typeof before === "string" && typeof after === "string" && before !== after) changedContainer.add(key);
    moves.set(el.id, {
      fromX: was.x, fromY: was.y, toX: el.x, toY: el.y,
      delayMs: groupIndex.get(key) * staggerMs,
      lift: groupLift.get(key),
      key,
      w: Number.isFinite(el.width) ? el.width : 0,
      h: Number.isFinite(el.height) ? el.height : 0,
      ...(travels(el) && !isToken(el) ? { durationMs: TRAVEL_MS, arc: false } : {}),
      ...(fade ? { fromOpacity: was.opacity, toOpacity: el.opacity } : {}),
    });
  }
  const groups = groupIndex.size;
  // Fades only, nothing travels: one quick ease, no stagger.
  // A group that changed container travels; groups that moved inside their container are siblings
  // making room. Two phases only when both exist.
  const travelling = [...groupIndex.keys()].filter((key) => changedContainer.has(key));
  const siblings = groups - travelling.length;
  const twoPhase = travelling.length > 0 && siblings > 0;
  if (twoPhase) {
    const order = new Map(travelling.map((key, i) => [key, i]));
    // A sibling whose new place is a place a travelling item is leaving (it
    // closes the gap) has to wait until that item has gone, or the two would
    // share the spot; the siblings that make room at the destination go first.
    const leaving = [...moves.values()].filter((m) => order.has(m.key) && m.w > 0 && m.h > 0);
    const overlaps = (a, b) => a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h;
    const travelEnd = SIBLING_MS + SETTLE_MS + (travelling.length - 1) * staggerMs + moveMs;
    for (const move of moves.values()) {
      if (order.has(move.key)) {
        move.delayMs = SIBLING_MS + SETTLE_MS + order.get(move.key) * staggerMs;
        continue;
      }
      const dest = { x: move.toX, y: move.toY, w: move.w, h: move.h };
      const closing = move.w > 0 && move.h > 0 && leaving.some((m) => overlaps(dest, { x: m.fromX, y: m.fromY, w: m.w, h: m.h }));
      move.delayMs = closing ? travelEnd + SETTLE_MS : 0;
      move.durationMs = SIBLING_MS;
      move.arc = false;
    }
  }
  let totalMs = 0;
  for (const move of moves.values()) totalMs = Math.max(totalMs, move.delayMs + (move.durationMs ?? moveMs));
  return { moves, groups, totalMs, siblings: twoPhase ? siblings : 0, travellers: twoPhase ? travelling.length : 0 };
}

/**
 * Where a move is `elapsedMs` after the step began. Before its delay it sits
 * at its old place; after `moveMs` it sits at the new one. In between it
 * eases along the line and lifts by `lift * sin(pi * t)`, so it rises, peaks
 * mid-way and lands. `arc: false` is the straight slide.
 */
export function positionAt(move, elapsedMs, { moveMs = TOKEN_MOVE_MS, arc = true } = {}) {
  const t = Math.min(1, Math.max(0, (elapsedMs - move.delayMs) / (move.durationMs ?? moveMs)));
  const fading = Number.isFinite(move.fromOpacity) && Number.isFinite(move.toOpacity);
  if (t >= 1) return fading ? { x: move.toX, y: move.toY, opacity: move.toOpacity } : { x: move.toX, y: move.toY };
  const k = ease(t);
  const lift = arc && move.arc !== false ? move.lift * Math.sin(Math.PI * t) : 0;
  const at = {
    x: move.fromX + (move.toX - move.fromX) * k,
    y: move.fromY + (move.toY - move.fromY) * k - lift,
  };
  if (fading) at.opacity = Math.round(move.fromOpacity + (move.toOpacity - move.fromOpacity) * k);
  return at;
}
