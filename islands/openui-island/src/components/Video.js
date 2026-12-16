import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";

const h = React.createElement;

// Canvas, not the authoring model, owns this block.  It is a companion to
// prose, diagrams and evidence: while rendering it shows a small, readable
// status; when ready it exposes controls and the exact narration transcript.
export const Video = defineComponent({
  name: "Video",
  props: z.object({
    title: z.string(),
    summary: z.string(),
    status: z.enum(["pending", "ready", "failed"]),
    src: z.string(),
    transcript: z.string(),
    evidence: z.array(z.string()),
  }),
  description: "A Bicycle-managed companion video. Emitted by Bicycle after JEV selects intuitionVideo; never authored directly.",
  component: ({ props, statementId }) => {
    const ready = props.status === "ready" && props.src;
    const label = props.status === "pending" ? "Creating intuition video"
      : props.status === "failed" ? "Video unavailable" : "Watch the intuition video";
    return h(
      "section",
      { className: `cm-video cm-video-${props.status}`, "data-block-id": statementId },
      h("div", { className: "cm-video-head" },
        h("span", { className: "cm-video-kicker" }, label),
        h("h3", null, props.title),
        h("p", null, props.summary),
      ),
      ready ? h("video", { className: "cm-video-player", controls: true, preload: "metadata", src: props.src }) : null,
      props.transcript ? h("details", { className: "cm-video-transcript" },
        h("summary", null, "Transcript"), h("p", null, props.transcript),
      ) : null,
      props.evidence.length ? h("p", { className: "cm-video-evidence" }, "Grounded in: ", props.evidence.join(" · ")) : null,
    );
  },
});
