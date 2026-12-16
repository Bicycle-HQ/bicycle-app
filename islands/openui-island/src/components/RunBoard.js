import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";

const h = React.createElement;

// The run board of the agent run skill pack: one card per helper with its state, what it does now
// and next, files changed, run time and latest decision.
// Status chips carry a proof tick: "done" only with the check that proved it.
// Written by code only, like ChangeMap: a card the model drew would guess at live state. Swift
// writes the statements; the author is never offered them.

/** The four helper states, and what each one is called on the card. */
export const HELPER_STATES = {
  working: "Working",
  done: "Done",
  stuck: "Stuck",
  needs_you: "Needs you",
};

/** The card controls, in the order they are drawn, with their labels. */
export const HELPER_CONTROLS = {
  tell: "Tell it",
  stop: "Stop",
  approve: "Approve",
  show: "Show",
};

function stateOf(value) {
  const key = String(value ?? "").trim().toLowerCase().replace(/[\s-]+/g, "_");
  return Object.prototype.hasOwnProperty.call(HELPER_STATES, key) ? key : "working";
}

/**
 * The message a control press sends to the host. The shape is the one
 * `Renderer.onAction` posts (`main.jsx`) and `hostTransport` copies
 * (`Loop.js`): `{type: "action", actionType, params, message}`. A press goes
 * straight to the native bridge so it is never dropped while the document
 * streams; with no bridge (a plain browser) it is logged.
 */
export function helperActionMessage(helper, control, task) {
  const label = HELPER_CONTROLS[control] ?? control;
  return {
    type: "action",
    actionType: "helper",
    params: JSON.stringify({ helper: String(helper ?? ""), control: String(control ?? "") }),
    message: `${label}: ${String(task ?? "").trim() || String(helper ?? "")}`,
  };
}

function postHelperAction(helper, control, task) {
  const message = helperActionMessage(helper, control, task);
  const handler = typeof window === "undefined" ? null : window.webkit?.messageHandlers?.island;
  if (handler && typeof handler.postMessage === "function") handler.postMessage(message);
  else console.log("[openui-island]", message);
}

/**
 * One status with a proof tick. `state` is a helper state; `proof` is the
 * check that proved it ("tests pass", "build ok"), or "" when nothing has.
 * The tick shows only when there is proof: a "done" with no proof is drawn
 * as done-unproved, so a claim never looks like a result.
 */
export const StatusChip = defineComponent({
  name: "StatusChip",
  props: z.object({
    label: z.string(),
    state: z.string(),
    proof: z.string(),
  }),
  description:
    'A status chip on the run board: label, state ("working", "done", "stuck" or "needs_you") and proof (the check that proved it, or "" when nothing has). Written by Bicycle, never authored.',
  component: ({ props, statementId }) => {
    const state = stateOf(props.state);
    const proof = String(props.proof ?? "").trim();
    const proved = proof.length > 0;
    return h(
      "span",
      {
        className: `cm-status-chip cm-status-${state}` + (proved ? " cm-status-proved" : ""),
        "data-block-id": statementId,
        title: proved ? `Proof: ${proof}` : state === "done" ? "Done, not proved yet" : HELPER_STATES[state],
      },
      proved ? h("span", { className: "cm-status-tick", "aria-label": "proved" }, "✓") : null,
      h("span", { className: "cm-status-label" }, String(props.label ?? "") || HELPER_STATES[state]),
      proved ? h("span", { className: "cm-status-proof" }, proof) : null,
    );
  },
});

/**
 * The buttons of one helper card: Tell it, Stop, Approve, Show.
 * `controls` lists which to draw, by key; an unknown key is skipped. A
 * press is a click turn: the host gets the helper id and the control.
 */
export const CardControls = defineComponent({
  name: "CardControls",
  props: z.object({
    helper: z.string(),
    task: z.string(),
    controls: z.array(z.string()),
  }),
  description:
    'The buttons of one helper card. controls lists any of "tell", "stop", "approve", "show". Written by Bicycle, never authored.',
  component: ({ props, statementId }) => {
    const wanted = (props.controls ?? []).map((c) => String(c).trim().toLowerCase());
    const keys = Object.keys(HELPER_CONTROLS).filter((key) => wanted.includes(key));
    if (!keys.length) return null;
    return h(
      "div",
      { className: "cm-card-controls", "data-block-id": statementId, role: "group", "aria-label": "Helper controls" },
      keys.map((key) =>
        h(
          "button",
          {
            key,
            type: "button",
            className: `cm-card-control cm-card-control-${key}` + (key === "approve" ? " cm-card-control-primary" : ""),
            onClick: () => postHelperAction(props.helper, key, props.task),
          },
          HELPER_CONTROLS[key],
        ),
      ),
    );
  },
});

function Row({ label, value }) {
  const text = String(value ?? "").trim();
  if (!text) return null;
  return h(
    "div",
    { className: "cm-helper-row" },
    h("span", { className: "cm-helper-row-label" }, label),
    h("span", { className: "cm-helper-row-value" }, text),
  );
}

/**
 * One helper on the run board. `children` are its StatusChips and its
 * CardControls, in that order. `files` is the files it changed, as one
 * comma-separated line; `time` is how long it has run ("2:41").
 */
export const HelperCard = defineComponent({
  name: "HelperCard",
  props: z.object({
    id: z.string(),
    task: z.string(),
    state: z.string(),
    now: z.string(),
    next: z.string(),
    files: z.string(),
    time: z.string(),
    decision: z.string(),
    children: z.array(z.union([StatusChip.ref, CardControls.ref])),
  }),
  description:
    'One helper (subagent) on the run board: id, task, state ("working", "done", "stuck" or "needs_you"), now, next, files changed, time, latest decision, and children StatusChip and CardControls. Written by Bicycle, never authored.',
  component: ({ props, renderNode, statementId }) => {
    const state = stateOf(props.state);
    const children = props.children ?? [];
    const chips = children.filter((child) => child?.typeName === "StatusChip");
    const controls = children.filter((child) => child?.typeName === "CardControls");
    return h(
      "section",
      { className: `cm-helper cm-helper-${state}`, "data-block-id": statementId, "data-helper-id": String(props.id ?? "") },
      h(
        "header",
        { className: "cm-helper-head" },
        h("span", { className: `cm-helper-state cm-status-${state}` }, HELPER_STATES[state]),
        h("span", { className: "cm-helper-task" }, String(props.task ?? "")),
        props.time ? h("span", { className: "cm-helper-time" }, String(props.time)) : null,
      ),
      h(Row, { label: "Now", value: props.now }),
      h(Row, { label: "Next", value: props.next }),
      h(Row, { label: "Files", value: props.files }),
      h(Row, { label: "Decided", value: props.decision }),
      chips.length ? h("div", { className: "cm-helper-chips" }, renderNode(chips)) : null,
      controls.length ? renderNode(controls) : null,
    );
  },
});
