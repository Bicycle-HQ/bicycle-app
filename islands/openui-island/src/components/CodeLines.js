import React from "react";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;

/*
 * Code lines: each walk step names the pseudocode line it runs, and the CodeBlock marks it while
 * the step plays.
 * The mark comes in one window event, from the host (`islandAPI.codeLine`) or a Loop frame's
 * `line`. A new mark clears the last; `null` clears it.
 * The shipped CodeBlock has no element per line, so the mark is a band over the code, one line's
 * height = code height / line count.
 */

/** The window event that marks a line: `{ line }`, line 1 first, or null. */
export const CODE_LINE_EVENT = "cm-code-line";

/** Marks `line` (a whole number from 1) in every code block on the page; anything else clears it. */
export function markCodeLine(target, line) {
  if (!target || typeof target.dispatchEvent !== "function") return;
  const n = Math.floor(Number(line));
  const detail = { line: Number.isFinite(n) && n >= 1 ? n : null };
  target.dispatchEvent(new CustomEvent(CODE_LINE_EVENT, { detail }));
}

/** The band's top and height for `line` of `count` lines, inside a box of `height` starting at `top`. */
export function lineBand(line, count, top, height) {
  const lines = Math.max(1, Math.floor(Number(count) || 1));
  const n = Math.floor(Number(line));
  if (!Number.isFinite(n) || n < 1 || n > lines || !(height > 0)) return null;
  const each = height / lines;
  return { top: top + (n - 1) * each, height: each };
}

/** The code box: the shipped CodeBlock and the band over its marked line. */
function CodeLinesBox({ blockId, codeString, children }) {
  const box = React.useRef(null);
  const [line, setLine] = React.useState(null);
  const [band, setBand] = React.useState(null);

  React.useEffect(() => {
    if (typeof window === "undefined") return undefined;
    const listen = (event) => setLine(event?.detail?.line ?? null);
    window.addEventListener(CODE_LINE_EVENT, listen);
    return () => window.removeEventListener(CODE_LINE_EVENT, listen);
  }, []);

  React.useLayoutEffect(() => {
    const root = box.current;
    const code = root?.querySelector("code") ?? root?.querySelector("pre");
    if (!root || !code || line == null) {
      setBand(null);
      return;
    }
    const outer = root.getBoundingClientRect();
    const inner = code.getBoundingClientRect();
    const count = String(codeString ?? "").replace(/\n+$/, "").split("\n").length;
    const next = lineBand(line, count, inner.top - outer.top, inner.height);
    setBand(next);
    if (next) {
      requestAnimationFrame(() => root.querySelector(".cm-code-line-mark")?.scrollIntoView?.({ block: "nearest" }));
    }
  }, [line, codeString]);

  return h(
    "div",
    { className: "cm-code-lines", "data-block-id": blockId, ref: box },
    children,
    band
      ? h("div", {
          className: "cm-code-line-mark",
          "aria-hidden": "true",
          style: { top: `${band.top}px`, height: `${band.height}px` },
        })
      : null,
  );
}

/**
 * The shipped CodeBlock with the line mark. Its name, props, description and
 * `ref` are the shipped ones, so every union that names CodeBlock still
 * points at it; only the renderer is wrapped. The box carries the block id
 * itself, as the components in this folder do.
 */
export function withCodeLines(component) {
  return {
    ...component,
    component: function CodeLinesRenderer(renderProps) {
      return h(
        CodeLinesBox,
        { blockId: renderProps.statementId, codeString: renderProps.props?.codeString },
        component.component(renderProps),
      );
    },
  };
}
