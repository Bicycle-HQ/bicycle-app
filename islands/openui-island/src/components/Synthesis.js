import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";

const h = React.createElement;

/**
 * "Found so far": a tinted callout at the top of the timeline. See `latestNarration` in
 * `WorkingDocumentBuilder.swift` for what fills it.
 */
export const Synthesis = defineComponent({
  name: "Synthesis",
  props: z.object({ text: z.string() }),
  description:
    "The 'Found so far' callout at the top of the working timeline. Emitted by WorkingDocumentBuilder, never authored directly.",
  component: ({ props, statementId }) =>
    h(
      "div",
      { className: "cm-synthesis", "data-block-id": statementId },
      h("span", { className: "cm-synthesis-label" }, "Found so far"),
      h("span", { className: "cm-synthesis-text" }, " — " + props.text),
    ),
});
