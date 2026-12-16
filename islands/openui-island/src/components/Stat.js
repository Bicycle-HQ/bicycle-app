import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";

// Plain JS, not JSX, for the reason spelled out at the top of Prose.js: one
// library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;

/**
 * One tile in a `Stats` row, drawn by its own renderer (`Stats` calls `renderNode`).
 * `value` is a string ("12 / 14", "90 min", "98%"), so the unit stays with the value. Tabular
 * numerals keep a row aligned.
 */
export const Stat = defineComponent({
  name: "Stat",
  props: z.object({
    label: z.string(),
    value: z.string(),
    detail: z.string().optional(),
  }),
  description:
    "One tile in a Stats row: a muted label, the value it measures, and an optional one-line detail. Never used on its own — list it in Stats.",
  component: ({ props, statementId }) =>
    h(
      "div",
      { className: "cm-stat", "data-block-id": statementId },
      h("div", { className: "cm-stat-label" }, String(props.label ?? "")),
      h("div", { className: "cm-stat-value" }, String(props.value ?? "")),
      props.detail ? h("div", { className: "cm-stat-detail" }, String(props.detail)) : null,
    ),
});

/**
 * A row of 2–4 `Stat` tiles: the only tinted objects in a document. A grid so tiles are equal
 * width; two columns under ~480px.
 */
export const Stats = defineComponent({
  name: "Stats",
  props: z.object({
    items: z.array(Stat.ref),
  }),
  description:
    "A row of 2-4 Stat tiles that share a baseline. Use it for the handful of numbers an answer turns on, never as a table substitute.",
  component: ({ props, renderNode, statementId }) =>
    h("div", { className: "cm-stats", "data-block-id": statementId }, renderNode(props.items)),
});
