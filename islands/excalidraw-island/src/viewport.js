/**
 * The page's viewport defence. A non-finite scroll makes Excalidraw render nothing and refuse to
 * pan, so the page refuses to apply such a viewport (`usableAppState`)
 * and checks itself after applying one (`healedViewport`), since the NaN can also come from inside
 * Excalidraw.
 */

/** Excalidraw's own zoom clamp — `MIN_ZOOM`/`MAX_ZOOM`, @excalidraw/excalidraw@0.18.1. */
export const MIN_ZOOM = 0.1;
export const MAX_ZOOM = 30;

function scalarZoom(zoom) {
  if (typeof zoom === "number") return zoom;
  if (zoom && typeof zoom.value === "number") return zoom.value;
  return undefined;
}

/**
 * The incoming viewport, if it is one Excalidraw can actually draw at —
 * otherwise `null`, meaning "leave the viewport alone". `zoom` comes back in
 * Excalidraw's own `{ value }` shape whichever shape it arrived in.
 */
export function usableAppState(appState) {
  if (!appState) return null;
  const { scrollX, scrollY } = appState;
  const zoom = scalarZoom(appState.zoom);
  if (!Number.isFinite(scrollX) || !Number.isFinite(scrollY)) return null;
  if (!Number.isFinite(zoom) || zoom < MIN_ZOOM || zoom > MAX_ZOOM) return null;
  return { scrollX, scrollY, zoom: { value: zoom } };
}

/**
 * What to push back into `updateScene` to repair a live appState that has
 * gone non-finite — `null` when there is nothing wrong (or nothing to look
 * at). Only the broken halves are named, so a healthy zoom is never reset
 * alongside a broken scroll.
 */
export function healedViewport(liveState) {
  if (!liveState) return null;
  const patch = {};
  if (!Number.isFinite(liveState.scrollX) || !Number.isFinite(liveState.scrollY)) {
    patch.scrollX = 0;
    patch.scrollY = 0;
  }
  const zoom = scalarZoom(liveState.zoom);
  if (!Number.isFinite(zoom) || zoom < MIN_ZOOM || zoom > MAX_ZOOM) {
    patch.zoom = { value: 1 };
  }
  return Object.keys(patch).length ? patch : null;
}

/** Pixels of canvas the mobile bottom bar covers (0 when it is not showing). */
export function bottomBarInset(barTop, viewportHeight) {
  if (!Number.isFinite(barTop) || !Number.isFinite(viewportHeight)) return 0;
  return Math.max(0, Math.min(viewportHeight, viewportHeight - barTop));
}

/**
 * Pixels of canvas the top toolbar covers, from the window's top edge down
 * to the toolbar's lowest edge plus `gap` (0 when there is no toolbar).
 * Excalidraw's own `getEditorUIOffsets` uses the same `.App-toolbar` bottom
 * plus 16; the island fits to scene elements itself, so it repeats the rule.
 */
export function topBarInset(barBottom, viewportHeight, gap = 8) {
  if (!Number.isFinite(barBottom) || !Number.isFinite(viewportHeight) || barBottom <= 0) return 0;
  return Math.max(0, Math.min(viewportHeight, barBottom + gap));
}

/**
 * The zoom that fits `bounds` (`[x1, y1, x2, y2]`, scene units) into the canvas clear of `top` and
 * `bottom` pixels, covering `factor` of it.
 * Excalidraw's fit floors to 0.1 steps; passing this as `minZoom` and `maxZoom` keeps the exact
 * value. `undefined` when bounds or canvas are unusable.
 */
export function fitZoom(bounds, { width, height, top = 0, bottom = 0, factor = 0.9, maxZoom = MAX_ZOOM }) {
  const [x1, y1, x2, y2] = bounds ?? [];
  const w = x2 - x1;
  const h = y2 - y1;
  const clearHeight = height - top - bottom;
  if (![w, h, width, clearHeight].every(Number.isFinite) || width <= 0 || clearHeight <= 0) return undefined;
  const zoom = Math.min(w > 0 ? width / w : Infinity, h > 0 ? clearHeight / h : Infinity) * factor;
  if (!Number.isFinite(zoom)) return undefined;
  return Math.min(Math.max(zoom, MIN_ZOOM), maxZoom, MAX_ZOOM);
}

/**
 * The lowest edge of the bars floating over the top of the canvas, from their client rects (`{ top,
 * bottom }`).
 * A rect starting in the lower half is not a top bar: the compact layout's bottom bar is
 * `.Island.App-toolbar` too.
 */
export function topBarBottom(rects, viewportHeight) {
  let bottom = 0;
  for (const rect of rects ?? []) {
    if (!Number.isFinite(rect?.top) || !Number.isFinite(rect?.bottom)) continue;
    if (Number.isFinite(viewportHeight) && rect.top >= viewportHeight / 2) continue;
    // A column taller than it is wide (the compact misc-tools cluster at the
    // right edge) covers a strip of the side, not the top: reserving its
    // height pushed the walk down into the lower half.
    const width = rect.right - rect.left;
    if (Number.isFinite(width) && width < rect.bottom - rect.top) continue;
    bottom = Math.max(bottom, rect.bottom);
  }
  return bottom;
}

/**
 * Whether a camera (`{ scrollX, scrollY, zoom }`, zoom scalar or `{ value }`)
 * shows any of `bounds` (`[x1, y1, x2, y2]`, scene units) in the part of the
 * canvas the bars leave clear. Excalidraw draws scene point p at
 * `(p + scroll) * zoom`. A camera that shows none of the drawing is not
 * persisted or restored. With no drawing or no usable canvas there is
 * nothing to judge, and the answer is true (the camera stands).
 */
export function cameraShowsContent(camera, bounds, { width, height, top = 0, bottom = 0 }) {
  const [x1, y1, x2, y2] = bounds ?? [];
  if (![x1, y1, x2, y2].every(Number.isFinite) || x2 < x1 || y2 < y1) return true;
  if (!Number.isFinite(width) || !Number.isFinite(height) || width <= 0 || height - top - bottom <= 0) return true;
  const zoom = scalarZoom(camera?.zoom);
  const { scrollX, scrollY } = camera ?? {};
  if (![zoom, scrollX, scrollY].every(Number.isFinite) || zoom <= 0) return false;
  const left = -scrollX;
  const right = width / zoom - scrollX;
  const visibleTop = top / zoom - scrollY;
  const visibleBottom = (height - bottom) / zoom - scrollY;
  return x2 >= left && x1 <= right && y2 >= visibleTop && y1 <= visibleBottom;
}
