/**
 * Roles that say how an element reads. The host stamps `customData.role`; this module makes each
 * role look the part whatever the host's colours and strokes,
 * and finds the small things drawn over the canvas. Pure; with no such role `styleRoles` returns
 * its input.
 *
 *   contrast  the other way of doing it, drawn beside the real one: dashed
 *             outline, muted ink, and one cross on the outer box of the ghost.
 *   readout   a small value attached to an item ("d=1"): accent ink, rounded
 *             when it is a shape, a pill drawn behind it when it is free text.
 *   legend    the key to the marks on the drawing: muted ink, one hairline
 *             frame round all of it.
 */

/** Mid grey: reads on the light canvas and, through Excalidraw's dark filter, on the dark one. */
export const MUTED_INK = "#868e96";
export const LEGEND_INK = "#6b7280";
export const READOUT_INK = "#1971c2";
/** A contrast is drawn at this opacity (Excalidraw's 0-100 scale). */
export const CONTRAST_OPACITY = 70;

const ROLES = new Set(["contrast", "readout", "legend"]);

export function roleOf(element) {
  const role = element?.customData?.role;
  return ROLES.has(role) ? role : null;
}

function patched(el, patch) {
  const changed = Object.keys(patch).filter((key) => el[key] !== patch[key] && JSON.stringify(el[key]) !== JSON.stringify(patch[key]));
  return changed.length ? { ...el, ...patch } : el;
}

/**
 * `elements` with the role styles applied. An element that already looks
 * right comes back as the same object, so applying twice changes nothing.
 */
export function styleRoles(elements) {
  if (!Array.isArray(elements) || !elements.some(roleOf)) return elements;
  return elements.map((el) => {
    const role = roleOf(el);
    if (!role || el.isDeleted) return el;
    const isText = el.type === "text";
    if (role === "contrast") {
      return patched(el, {
        strokeColor: MUTED_INK,
        opacity: CONTRAST_OPACITY,
        ...(isText ? {} : { strokeStyle: "dashed", backgroundColor: "transparent" }),
      });
    }
    if (role === "legend") {
      return patched(el, isText ? { strokeColor: LEGEND_INK } : {});
    }
    // readout
    if (isText) return patched(el, { strokeColor: READOUT_INK });
    if (el.type === "arrow" || el.type === "line") return el;
    return patched(el, { strokeColor: READOUT_INK, roundness: { type: 3 } });
  });
}

function live(elements) {
  return (elements ?? []).filter((el) => el && !el.isDeleted);
}

/**
 * The outer boxes of every contrast, one cross each: contrast shapes that are
 * not a member of another contrast (a member names its box as
 * `customData.parent`). A ghost that already carries its own "✗" text is left
 * alone. Each result is `{ id, x, y, width, height }` in scene units.
 */
export function contrastBadges(elements) {
  const all = live(elements).filter((el) => el.customData?.role === "contrast");
  const names = new Set(all.flatMap((el) => [el.id, el.customData?.id].filter((v) => typeof v === "string")));
  const drawn = new Set(
    all.filter((el) => el.type === "text" && String(el.text ?? "").trim() === "✗").map((el) => el.customData?.parent).filter(Boolean),
  );
  return all
    .filter((el) => el.type !== "text" && el.type !== "arrow" && el.type !== "line" && !el.containerId)
    .filter((el) => !names.has(el.customData?.parent))
    .filter((el) => !drawn.has(el.id) && !drawn.has(el.customData?.id))
    .map((el) => ({ id: el.id, x: el.x, y: el.y, width: el.width, height: el.height }));
}

/**
 * The pill behind each readout that is free text (a readout shape is its own
 * badge). Padded by a few scene units. `{ id, x, y, width, height }`.
 */
export function readoutPills(elements, pad = 4) {
  return live(elements)
    .filter((el) => el.customData?.role === "readout" && el.type === "text" && !el.containerId)
    .map((el) => ({ id: el.id, x: el.x - pad, y: el.y - pad / 2, width: el.width + 2 * pad, height: el.height + pad }));
}

/** The frame round all legend elements together, or `null`: `{ x, y, width, height }`. */
export function legendFrame(elements, pad = 10) {
  const items = live(elements).filter((el) => el.customData?.role === "legend" && Number.isFinite(el.x) && Number.isFinite(el.y));
  if (!items.length) return null;
  const x1 = Math.min(...items.map((el) => el.x));
  const y1 = Math.min(...items.map((el) => el.y));
  const x2 = Math.max(...items.map((el) => el.x + (el.width || 0)));
  const y2 = Math.max(...items.map((el) => el.y + (el.height || 0)));
  return { x: x1 - pad, y: y1 - pad, width: x2 - x1 + 2 * pad, height: y2 - y1 + 2 * pad };
}

function zoomOf(viewport) {
  const zoom = viewport?.zoom;
  const value = typeof zoom === "number" ? zoom : zoom?.value;
  return Number.isFinite(value) ? value : 1;
}

/** A scene-unit box in window pixels, by `(sceneX + scrollX) * zoom + offset`. */
export function toScreen(box, viewport) {
  const zoom = zoomOf(viewport);
  return {
    left: (box.x + (viewport?.scrollX ?? 0)) * zoom + (viewport?.offsetLeft ?? 0),
    top: (box.y + (viewport?.scrollY ?? 0)) * zoom + (viewport?.offsetTop ?? 0),
    width: box.width * zoom,
    height: box.height * zoom,
  };
}

/**
 * Everything the overlay draws for the current scene and viewport, in window
 * pixels: `[{ key, kind, left, top, width, height }]`. `kind` is "contrast-x"
 * (a cross at the box's top-right corner, the box being the ghost's outer
 * shape), "readout" (a pill) or "legend" (a frame). Boxes that are not on
 * screen are still returned; the layer clips.
 */
export function decorations(elements, viewport) {
  const out = [];
  for (const box of contrastBadges(elements)) out.push({ key: `x:${box.id}`, kind: "contrast-x", ...toScreen(box, viewport) });
  for (const box of readoutPills(elements)) out.push({ key: `r:${box.id}`, kind: "readout", ...toScreen(box, viewport) });
  const frame = legendFrame(elements);
  if (frame) out.push({ key: "legend", kind: "legend", ...toScreen(frame, viewport) });
  return out;
}
