import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";

const h = React.createElement;

/**
 * The thin progress bar and counters line under the working island's title; no shipped component
 * draws either.
 * Every field is a string, coerced to a Number here, since openui-lang has no confirmed
 * numeric-literal syntax.
 */
export const RunStatus = defineComponent({
  name: "RunStatus",
  props: z.object({
    state: z.string(), // "active" | "done" | "error"
    elapsed: z.string(), // "2:41"
    calls: z.string(), // "7"
    files: z.string(), // "3"
    sinceActivity: z.string(), // "4s", or "" once the run is finished
  }),
  description:
    "The working island's progress bar and run counters. Emitted by WorkingDocumentBuilder, never authored directly.",
  component: ({ props, statementId }) => {
    const calls = Number(props.calls) || 0;
    const files = Number(props.files) || 0;
    return h(
      "div",
      { className: "cm-run-status", "data-block-id": statementId },
      h(
        "div",
        { className: `cm-progress cm-progress-${props.state}`, role: "progressbar", "aria-label": "Working" },
        h("div", { className: "cm-progress-fill" }),
      ),
      h(
        "div",
        { className: "cm-counters" },
        h(Counter, { value: props.elapsed, label: "elapsed" }),
        h(Counter, { value: String(calls), label: calls === 1 ? "tool call" : "tool calls" }),
        h(Counter, { value: String(files), label: files === 1 ? "file read" : "files read" }),
        props.sinceActivity
          ? h(Counter, { value: props.sinceActivity, label: "since last activity", muted: true })
          : null,
      ),
    );
  },
});

function Counter({ value, label, muted }) {
  return h(
    "span",
    { className: "cm-counter" + (muted ? " cm-counter-muted" : "") },
    h("strong", null, value),
    " " + label,
  );
}
