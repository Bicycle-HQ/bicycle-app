import React from "react";
import katex from "katex";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";

// Plain JS, not JSX, for the reason spelled out at the top of Prose.js: one
// library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;

// Every equation gets three things, in order: the equation as math, each symbol named in a short
// list, and one plain sentence of what it means.
// KaTeX renders MathML only, which WebKit draws itself, so no stylesheet or math fonts are fetched.
// `mathvariant` letter styles are rewritten to Unicode math letters.
// LaTeX that KaTeX cannot parse is shown as written, in a code line, with the symbols and sentence
// still under it.

const OFFSETS = {
  bold: { upper: 0x1d400, lower: 0x1d41a, digit: 0x1d7ce },
  "bold-italic": { upper: 0x1d468, lower: 0x1d482 },
  script: { upper: 0x1d49c, lower: 0x1d4b6 },
  "bold-script": { upper: 0x1d4d0, lower: 0x1d4ea },
  fraktur: { upper: 0x1d504, lower: 0x1d51e },
  "bold-fraktur": { upper: 0x1d56c, lower: 0x1d586 },
  "double-struck": { upper: 0x1d538, lower: 0x1d552, digit: 0x1d7d8 },
  "sans-serif": { upper: 0x1d5a0, lower: 0x1d5ba, digit: 0x1d7e2 },
  monospace: { upper: 0x1d670, lower: 0x1d68a, digit: 0x1d7f6 },
};

// Letters that Unicode placed in the Letterlike Symbols block instead.
const HOLES = {
  script: { B: 0x212c, E: 0x2130, F: 0x2131, H: 0x210b, I: 0x2110, L: 0x2112, M: 0x2133, R: 0x211b, e: 0x212f, g: 0x210a, o: 0x2134 },
  fraktur: { C: 0x212d, H: 0x210c, I: 0x2111, R: 0x211c, Z: 0x2128 },
  "double-struck": { C: 0x2102, H: 0x210d, N: 0x2115, P: 0x2119, Q: 0x211a, R: 0x211d, Z: 0x2124 },
};

function styledChar(ch, variant) {
  const table = OFFSETS[variant];
  if (!table) return null;
  const hole = HOLES[variant]?.[ch];
  if (hole) return String.fromCodePoint(hole);
  const code = ch.codePointAt(0);
  if (code >= 65 && code <= 90) return String.fromCodePoint(table.upper + code - 65);
  if (code >= 97 && code <= 122 && table.lower) return String.fromCodePoint(table.lower + code - 97);
  if (code >= 48 && code <= 57 && table.digit) return String.fromCodePoint(table.digit + code - 48);
  return null;
}

/** `<mi mathvariant="double-struck">E</mi>` → `<mi mathvariant="normal">𝔼</mi>`. */
export function withMathLetters(markup) {
  return markup.replace(
    /<(mi|mn|mtext)([^>]*?) mathvariant="([a-z-]+)"([^>]*)>([^<]*)<\/\1>/g,
    (whole, tag, before, variant, after, text) => {
      if (!OFFSETS[variant]) return whole;
      let out = "";
      for (const ch of text) {
        const styled = styledChar(ch, variant);
        if (styled == null) return whole;
        out += styled;
      }
      return `<${tag}${before} mathvariant="normal"${after}>${out}</${tag}>`;
    },
  );
}

/**
 * A backslash the writer wrote once ("\frac", "\theta", "\nu") reaches the
 * component as a string escape: a form feed, a tab, a newline. Put the
 * command back (a local repair, before any model is asked to fix it).
 */
export function repairedEscapes(text) {
  return text
    .replace(/\f/g, "\\f")
    .replace(/\u0008/g, "\\b")
    .replace(/\r(?=[A-Za-z])/g, "\\r")
    .replace(/\t(?=[A-Za-z])/g, "\\t")
    .replace(/\n(?=[A-Za-z])/g, "\\n");
}

/** The LaTeX without the delimiters a writer may wrap it in. */
export function bareLatex(latex) {
  let text = repairedEscapes(String(latex ?? "")).trim();
  for (const [open, close] of [["$$", "$$"], ["\\[", "\\]"], ["\\(", "\\)"], ["$", "$"]]) {
    if (text.length > open.length + close.length && text.startsWith(open) && text.endsWith(close)) {
      text = text.slice(open.length, text.length - close.length).trim();
      break;
    }
  }
  return text;
}

/** MathML for `latex`, or `null` when KaTeX cannot parse it. */
export function mathMarkup(latex, display) {
  const text = bareLatex(latex);
  if (!text) return null;
  try {
    const markup = katex.renderToString(text, {
      displayMode: display,
      output: "mathml",
      throwOnError: true,
      strict: "ignore",
      trust: false,
    });
    return withMathLetters(markup);
  } catch {
    return null;
  }
}

/** `"x_0: the clean text"` → `["x_0", "the clean text"]`. */
export function splitSymbol(entry) {
  const text = String(entry ?? "").trim();
  const at = text.search(/:\s/);
  if (at <= 0) return [text, ""];
  return [text.slice(0, at).trim(), text.slice(at + 1).trim()];
}

function MathSpan({ latex, display, className }) {
  const markup = React.useMemo(() => mathMarkup(latex, display), [latex, display]);
  if (markup == null) {
    return h("code", { className: `${className} cm-equation-raw` }, bareLatex(latex));
  }
  return h("span", { className, dangerouslySetInnerHTML: { __html: markup } });
}

export const Equation = defineComponent({
  name: "Equation",
  props: z.object({
    latex: z.string(),
    symbols: z.array(z.string()),
    plain: z.string(),
    label: z.string().optional(),
  }),
  description:
    "One equation, shown three ways in this order: the equation drawn as math from LaTeX, each symbol named in a short list, and one plain sentence saying what it means. Use it for every equation or formula on an island.",
  component: ({ props, statementId }) => {
    const symbols = (props.symbols ?? []).map(splitSymbol).filter(([symbol]) => symbol);
    const label = props.label ? String(props.label) : "";
    const parsed = React.useMemo(() => mathMarkup(props.latex, true) != null, [props.latex]);
    return h(
      "div",
      { className: "cm-equation", "data-block-id": statementId },
      h(
        "div",
        { className: "cm-equation-row" },
        h(MathSpan, { latex: props.latex, display: true, className: "cm-equation-math" }),
        label ? h("span", { className: "cm-equation-label" }, label) : null,
      ),
      parsed ? null : h("p", { className: "cm-equation-note" }, "Shown as written: this formula could not be drawn."),
      symbols.length
        ? h(
            "dl",
            { className: "cm-equation-symbols" },
            symbols.flatMap(([symbol, meaning], i) => [
              h("dt", { key: `s-${i}` }, h(MathSpan, { latex: symbol, display: false, className: "cm-equation-symbol" })),
              h("dd", { key: `m-${i}` }, meaning),
            ]),
          )
        : null,
      props.plain ? h("p", { className: "cm-equation-plain" }, String(props.plain)) : null,
    );
  },
});
