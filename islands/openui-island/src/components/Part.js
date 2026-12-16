import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";
import { flattenOnce } from "./args.js";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite and by bare `node` alike.
const h = React.createElement;

/*
 * Part — one section of an answer (presentation skills).
 *
 * The author wraps each section of an answer in a Part with a short anchor.
 * The voice names that anchor, the host calls `islandAPI.revealAnchor(id)`,
 * and the page scrolls the Part into view and highlights it (main.jsx,
 * src/anchors.js). A Part draws no chrome of its own: no heading, no border.
 * A heading comes only from its children.
 */

/** An anchor as the author wrote it, reduced to a lowercase slug. */
export function anchorSlug(raw) {
  return String(raw ?? "")
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
}

/**
 * Builds the Part component over the children union it may hold. The union
 * is passed in from library.js, because it is the Card's own children union
 * and that file is where the union is built.
 */
export function definePart(childOptions) {
  return defineComponent({
    name: "Part",
    props: z.object({
      anchor: z.string(),
      children: z.array(z.union(childOptions)),
      // Bicycle holds the Part lit while the voice walks it, with the kept walk step's glow
      // (show.js KEEP_CLASS), until the document says otherwise.
      lit: z.boolean().optional(),
    }),
    description:
      "One section of an answer; the voice names its anchor to move the view to it. lit is set by Bicycle only; leave it off.",
    component: ({ props, renderNode, statementId }) => {
      const anchor = anchorSlug(props.anchor);
      const children = flattenOnce(props.children).items;
      return h(
        "section",
        {
          className: props.lit === true ? "cm-part cm-show-hold" : "cm-part",
          "data-anchor": anchor,
          "data-block-id": statementId,
        },
        children.map((child, i) => h(React.Fragment, { key: i }, renderNode(child))),
      );
    },
  });
}
