import React from "react";
import { createPortal } from "react-dom";
import { defineComponent } from "@openuidev/react-lang";
import { MarkDownRenderer } from "@openuidev/react-ui";
import { z } from "zod/v4";
import { Term } from "./Term.js";

// This file is plain JS, not JSX, on purpose. `src/library.js` is imported by
// three consumers: Vite (the browser bundle), `src/document.js` under
// `node --test`, and `scripts/generate-prompt.mjs` under plain `node`. Only
// Vite can compile JSX, so a `.jsx` renderer would force two libraries — one
// with renderers for the browser, one with stubs for Node — that could drift
// apart silently. One library, `React.createElement`, no build step in Node.
const h = React.createElement;

// ── Finding the terms in the rendered markdown ──────────────────────────────

const escapeRegExp = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/**
 * One case-insensitive alternation over every term, longest first so that
 * "vector index" wins over "index" when both are defined. The lookarounds are
 * a whole-word guard that, unlike `\b`, also works for multi-word terms and
 * terms containing punctuation.
 */
function buildMatcher(terms) {
  const usable = [];
  for (const node of terms ?? []) {
    const text = String(node?.props?.text ?? "").trim();
    const explanation = String(node?.props?.explanation ?? "").trim();
    // `node.statementId` is the Term's own statement name ("t1"), so the underlined mark reports
    // its own block id on selection.
    // `Term`'s renderer is never invoked, so this is the only place that id is available.
    if (text && explanation) usable.push({ text, explanation, blockId: node?.statementId ?? null });
  }
  if (!usable.length) return null;
  const entries = [...usable];
  usable.sort((a, b) => b.text.length - a.text.length);
  return {
    entries,
    regex: new RegExp(`(?<![\\p{L}\\p{N}_-])(${usable.map((t) => escapeRegExp(t.text)).join("|")})(?![\\p{L}\\p{N}_-])`, "giu"),
    byText: new Map(usable.map((t) => [t.text.toLowerCase(), { explanation: t.explanation, blockId: t.blockId }])),
  };
}

/**
 * The terms the paragraph will never underline: their text does not occur outside code, by the
 * renderer's matcher. They are shown under the paragraph instead.
 */
export function unmatchedTerms(text, terms) {
  const matcher = buildMatcher(terms);
  if (!matcher) return [];
  const prose = String(text ?? "")
    .replace(/```[\s\S]*?(```|$)/g, " ")
    .replace(/`[^`\n]*`/g, " ");
  const found = new Set();
  matcher.regex.lastIndex = 0;
  let match;
  while ((match = matcher.regex.exec(prose)) !== null) found.add(match[1].toLowerCase());
  const missing = [];
  const seen = new Set();
  for (const entry of matcher.entries) {
    const key = entry.text.toLowerCase();
    if (found.has(key) || seen.has(key)) continue;
    seen.add(key);
    missing.push(entry);
  }
  return missing;
}

function markUpString(str, matcher, used) {
  matcher.regex.lastIndex = 0;
  const out = [];
  let cursor = 0;
  let match;
  while ((match = matcher.regex.exec(str)) !== null) {
    const key = match[1].toLowerCase();
    // "First occurrence per paragraph is enough" — a term underlined on every
    // repeat turns a paragraph into a dotted mess.
    if (used.has(key)) continue;
    const entry = matcher.byText.get(key);
    if (!entry) continue;
    used.add(key);
    if (match.index > cursor) out.push(str.slice(cursor, match.index));
    out.push(h(TermMark, { key: `t${match.index}`, text: match[1], explanation: entry.explanation, blockId: entry.blockId }));
    cursor = match.index + match[1].length;
  }
  if (!out.length) return str;
  if (cursor < str.length) out.push(str.slice(cursor));
  return out;
}

// Inline code and code blocks are quoted source; underlining a word inside
// them would be a lie about what the code says.
const OPAQUE_TAGS = new Set(["code", "pre", "kbd", "samp"]);

function markUp(children, matcher, used) {
  return React.Children.map(children, (child) => {
    if (typeof child === "string") return markUpString(child, matcher, used);
    if (!React.isValidElement(child)) return child;
    // Only recurse into plain host elements (`<strong>`, `<em>`, `<a>`).
    // A custom component (react-ui's `CodeBlock`, `Table`, ...) owns how it
    // renders its children; cloning past it is how you break other people's
    // components.
    if (typeof child.type !== "string" || OPAQUE_TAGS.has(child.type)) return child;
    const inner = child.props?.children;
    if (inner == null) return child;
    return React.cloneElement(child, undefined, markUp(inner, matcher, used));
  });
}

/**
 * A react-markdown override for one block-level tag. Each block starts a
 * fresh `used` set, which is what makes "first occurrence per paragraph".
 */
function blockOverride(tag, matcher) {
  return function ProseBlock({ node, children, ...rest }) {
    return h(tag, rest, markUp(children, matcher, new Set()));
  };
}

const BLOCK_TAGS = ["p", "li", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6"];

// ── The hover/focus card ────────────────────────────────────────────────────

const CARD_WIDTH = 260;
const GUTTER = 8;

/**
 * The card is portalled to `document.body` and positioned `fixed` from the term's rect, so it never
 * widens the island.
 * `ThemeProvider` writes the `--openui-*` properties onto `body`, so the card gets the right tokens
 * in both themes.
 */
function TermMark({ text, explanation, blockId }) {
  const anchorRef = React.useRef(null);
  const [box, setBox] = React.useState(null);
  const id = React.useId();

  const open = React.useCallback(() => {
    const el = anchorRef.current;
    if (!el || typeof window === "undefined") return;
    const rect = el.getBoundingClientRect();
    const width = Math.min(CARD_WIDTH, window.innerWidth - GUTTER * 2);
    const left = Math.min(Math.max(GUTTER, rect.left), window.innerWidth - width - GUTTER);
    // Flip above the term in the bottom two fifths of the viewport, where a
    // card hung below would fall off the screen.
    const below = rect.bottom < window.innerHeight * 0.6;
    setBox({
      width,
      left,
      top: below ? rect.bottom + 6 : undefined,
      bottom: below ? undefined : window.innerHeight - rect.top + 6,
    });
  }, []);

  const close = React.useCallback(() => setBox(null), []);

  const card =
    box && typeof document !== "undefined"
      ? createPortal(
          h(
            "span",
            {
              id,
              role: "tooltip",
              className: "cm-term-card",
              style: { left: box.left, top: box.top, bottom: box.bottom, width: box.width },
            },
            explanation,
          ),
          document.body,
        )
      : null;

  return h(
    "span",
    {
      ref: anchorRef,
      className: "cm-term",
      "data-block-id": blockId ?? undefined,
      tabIndex: 0,
      "aria-describedby": box ? id : undefined,
      onMouseEnter: open,
      onMouseLeave: close,
      onFocus: open,
      onBlur: close,
      onKeyDown: (e) => {
        if (e.key === "Escape") close();
      },
    },
    text,
    card,
  );
}

// ── The component ───────────────────────────────────────────────────────────

export const Prose = defineComponent({
  name: "Prose",
  props: z.object({
    text: z.string(),
    terms: z.array(Term.ref).optional(),
  }),
  description:
    "Markdown text where each listed Term is underlined and explains itself on hover or keyboard focus. Use it instead of TextContent whenever the answer leans on a word the reader may not know.",
  component: ({ props, statementId }) => {
    const text = props.text == null ? "" : String(props.text);
    const matcher = React.useMemo(() => buildMatcher(props.terms), [props.terms]);
    const options = React.useMemo(() => {
      if (!matcher) return undefined;
      const components = {};
      for (const tag of BLOCK_TAGS) components[tag] = blockOverride(tag, matcher);
      return { components };
    }, [matcher]);

    const missing = React.useMemo(() => unmatchedTerms(text, props.terms), [text, props.terms]);

    return h(
      "div",
      { className: "cm-prose", "data-block-id": statementId },
      h(MarkDownRenderer, { textMarkdown: text, options }),
      missing.length
        ? h(
            "p",
            { className: "cm-prose-terms" },
            "Terms: ",
            missing.flatMap((entry, i) => [
              i ? " · " : null,
              h(TermMark, { key: `m-${i}`, text: entry.text, explanation: entry.explanation, blockId: entry.blockId }),
              ` — ${entry.explanation}`,
            ]),
          )
        : null,
    );
  },
});
