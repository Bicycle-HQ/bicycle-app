/*
 * The island's own tooltip. WKWebView draws an SVG <title> as a system tooltip outside the island;
 * this one is a page element, so it stays inside.
 * `tipProps(text)` marks an element; one document listener (`installTooltips`) shows the text near
 * the pointer, or under the element on focus.
 * The text is also the element's `aria-label`.
 */

export const TIP_ATTR = "data-cm-tip";

/** Props that give an element a tooltip and the same accessible name. */
export function tipProps(text) {
  const value = String(text ?? "").trim();
  if (!value) return null;
  return { [TIP_ATTR]: value, "aria-label": value };
}

/**
 * Where a tooltip of size `w`×`h` goes so that it stays inside a viewport of
 * `vw`×`vh`, with `margin` clear on every side. It goes below and to the right
 * of the anchor point (`x`, `y`) when it fits, and above or to the left when
 * it does not.
 */
export function placeTip({ x, y, w, h, vw, vh, gap = 12, margin = 8 }) {
  let left = x + gap;
  let top = y + gap;
  if (left + w > vw - margin) left = x - gap - w;
  if (top + h > vh - margin) top = y - gap - h;
  left = Math.min(Math.max(margin, left), Math.max(margin, vw - margin - w));
  top = Math.min(Math.max(margin, top), Math.max(margin, vh - margin - h));
  return { left: Math.round(left), top: Math.round(top) };
}

/** Installs the one tooltip element and its listeners. Returns the uninstaller. */
export function installTooltips(doc = typeof document !== "undefined" ? document : null, win = typeof window !== "undefined" ? window : null) {
  if (!doc || !win) return () => {};
  const tip = doc.createElement("div");
  tip.className = "cm-tip";
  tip.setAttribute("role", "tooltip");
  tip.hidden = true;
  doc.body.appendChild(tip);
  let current = null;

  const targetOf = (node) => (node && typeof node.closest === "function" ? node.closest(`[${TIP_ATTR}]`) : null);

  const showAt = (element, x, y) => {
    const text = element.getAttribute(TIP_ATTR) || "";
    if (!text) return hide();
    current = element;
    if (tip.textContent !== text) tip.textContent = text;
    tip.hidden = false;
    const rect = tip.getBoundingClientRect();
    const { left, top } = placeTip({ x, y, w: rect.width, h: rect.height, vw: win.innerWidth, vh: win.innerHeight });
    tip.style.left = `${left}px`;
    tip.style.top = `${top}px`;
  };

  const hide = () => {
    current = null;
    tip.hidden = true;
  };

  const onMove = (event) => {
    const element = targetOf(event.target);
    if (!element) {
      if (current && current !== doc.activeElement) hide();
      return;
    }
    showAt(element, event.clientX, event.clientY);
  };
  const onLeaveDoc = (event) => {
    if (!event.relatedTarget) hide();
  };
  const onFocus = (event) => {
    const element = targetOf(event.target);
    if (!element) return;
    const rect = element.getBoundingClientRect();
    showAt(element, rect.left, rect.bottom);
  };
  const onBlur = (event) => {
    if (targetOf(event.target) === current) hide();
  };
  const onKey = (event) => {
    if (event.key === "Escape") hide();
  };

  doc.addEventListener("pointermove", onMove, { passive: true });
  doc.addEventListener("pointerout", onLeaveDoc);
  doc.addEventListener("focusin", onFocus);
  doc.addEventListener("focusout", onBlur);
  doc.addEventListener("keydown", onKey);
  win.addEventListener("scroll", hide, true);
  return () => {
    doc.removeEventListener("pointermove", onMove);
    doc.removeEventListener("pointerout", onLeaveDoc);
    doc.removeEventListener("focusin", onFocus);
    doc.removeEventListener("focusout", onBlur);
    doc.removeEventListener("keydown", onKey);
    win.removeEventListener("scroll", hide, true);
    tip.remove();
  };
}
