import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";

const h = React.createElement;

const TONES = new Set(["neutral", "accent", "warning", "good"]);

/**
 * A short tag beside one line of text, inside a `ListBlock`. The list defines its tags (PASS/FAIL,
 * KEEP/CUT); `tone` colours only the tag, in four tones.
 * It renders itself; the re-defined `ListBlock` in `src/library.js` hands it to `renderNode`.
 */
export const TaggedItem = defineComponent({
  name: "TaggedItem",
  props: z.object({
    tag: z.string(),
    text: z.string(),
    tone: z.enum(["neutral", "accent", "warning", "good"]).optional(),
  }),
  description:
    'A row in a ListBlock: a short tag (1-2 words, shown uppercase) beside one line of text. tone colours the tag only — "neutral" (default), "accent", "warning", "good".',
  component: ({ props, statementId }) => {
    const tone = TONES.has(props.tone) ? props.tone : "neutral";
    return h(
      "div",
      { className: "cm-tagged", "data-block-id": statementId },
      h("span", { className: `cm-tag cm-tag-${tone}` }, String(props.tag ?? "")),
      h("span", { className: "cm-tagged-text" }, String(props.text ?? "")),
    );
  },
});
