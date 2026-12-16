import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { chatLibrary as openuiChatLibrary } from "../chat-library.js";
import { z } from "zod/v4";

const h = React.createElement;
const shipped = openuiChatLibrary.components;

// Ours, not wrappers around the shipped tool-call components (@openuidev/react-ui@0.13.10):
// - `ToolCallTimeline` needs a `ChatProvider` thread store, which this island has not, and reveals
//   rows on a timer.
// - `TimelineToolCard` has no children slot and a fixed expanded panel, so no agent-worded title or
//   nested children.
// - `ToolCallComponent` can only say "Calling…" or "Called…" and has no failed state.
// None draws a rail with dots; the rail, check and pulse are `.cm-tool*` in `src/index.css`.
//
// Prop names follow the shipped ones: `tool` is `function.name`, `request` is `function.arguments`,
// `title` is the agent's own phrase;
// ToolResult's `content`, `error` and `toolName` match `ToolResult.js`.
// Positional order is the key order of these `z.object`s (CONTRACT.md §2), pinned in
// `src/contract.test.mjs`.

/**
 * What one tool call returned: one line, plus the failure text when there was one. `error` is
 * required, empty on success, so a result always says whether it failed.
 */
export const ToolResult = defineComponent({
  name: "ToolResult",
  props: z.object({
    content: z.string(),
    error: z.string(),
    toolName: z.string(),
  }),
  description:
    'What a tool call returned, in one line. error is "" when it succeeded and the failure text when it did not — a non-empty error turns the row into a failure. Only ever a child of ToolCall.',
  component: ({ props, statementId }) => {
    const error = String(props.error ?? "").trim();
    const failed = error.length > 0;
    return h(
      "div",
      { className: "cm-tool-result", "data-failed": failed ? "true" : "false", "data-block-id": statementId },
      h("span", { className: "cm-tool-result-mark", "aria-hidden": "true" }),
      h(
        "span",
        { className: "cm-tool-result-body" },
        h("span", { className: "cm-tool-result-line" }, failed ? error : String(props.content ?? "")),
        props.toolName ? h("span", { className: "cm-tool-result-tool" }, String(props.toolName)) : null,
      ),
    );
  },
});

/**
 * One step of the work: what the agent was doing, which tool, the request, and what it produced.
 * `id` comes first as the statement's handle.
 * No `status` prop: a step is finished when it has a `ToolResult` child, failed when that result
 * has a non-empty `error`, so a document cannot claim done without a result.
 * `<details>`/`<summary>` is the collapse mechanism, as in `Diff`.
 */
export const ToolCall = defineComponent({
  name: "ToolCall",
  props: z.object({
    id: z.string(),
    title: z.string(),
    tool: z.string(),
    request: z.string(),
    children: z.array(z.union([shipped.TextContent.ref, ToolResult.ref, shipped.Callout.ref])),
  }),
  description:
    "One step of work that actually ran: title is the step in your own words, tool is the tool that ran it, request is the command or JSON it sent. children carry a TextContent thought, the ToolResult, and a Callout when the step needs a warning. Consecutive ToolCall statements read as one trail.",
  component: ({ props, renderNode, statementId }) => {
    const children = props.children ?? [];
    const results = children.filter((child) => child?.typeName === "ToolResult");
    const finished = results.length > 0;
    const failed = results.some((child) => String(child?.props?.error ?? "").trim().length > 0);
    const state = failed ? "error" : finished ? "done" : "live";
    const request = props.request == null ? "" : String(props.request);

    return h(
      "details",
      { className: "cm-tool", "data-state": state, "data-block-id": statementId },
      h(
        "summary",
        { className: "cm-tool-row" },
        h("span", { className: "cm-tool-dot", "aria-hidden": "true" }),
        h(
          "span",
          { className: "cm-tool-head" },
          h("span", { className: "cm-tool-title" }, String(props.title ?? "")),
          props.tool ? h("span", { className: "cm-tool-name" }, `· ${String(props.tool)}`) : null,
        ),
        h("span", { className: "cm-tool-caret", "aria-hidden": "true" }, "›"),
        // The request in the collapsed row: one muted mono line, clipped. The
        // same text is repeated unclipped in the body, which is what opening
        // the row is for.
        h("span", { className: "cm-tool-request cm-tool-request-peek" }, request),
      ),
      h(
        "div",
        { className: "cm-tool-body" },
        h("div", { className: "cm-tool-request cm-tool-request-full" }, request),
        children.length ? h("div", { className: "cm-tool-children" }, renderNode(children)) : null,
      ),
    );
  },
});
