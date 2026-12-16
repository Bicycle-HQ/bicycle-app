import React from "react";
import { defineComponent, useTriggerAction } from "@openuidev/react-lang";
import { z } from "zod/v4";
import { Flow, FlowFigure, FlowNode, flowParts } from "./Flow.js";
import { Sequence, SequenceFigure, stateRoom } from "./Sequence.js";
import { flattenOnce } from "./args.js";
import { markCodeLine } from "./CodeLines.js";
import {
  applyFrameMark,
  listenForFrameMarks,
  markExpired,
  markForFrame,
  markSets,
  readoutParts,
  MARK_CAP_MS,
} from "../frame-marks.js";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;

/*
 * Loop: one figure and a script for reading it. The figure (a Flow or Sequence) is drawn once and
 * listed in `figure`;
 * frames light one part at a time with one sentence each, so the eye stays on one diagram while the
 * emphasis moves.
 * No autoplay. One speaker button posts `speak_line` and starts playback: pressing it is the turn.
 * The slider and resting the pointer are reading controls.
 * The schema carries no timings, coordinates or per-frame drawing; frames name existing ids, and
 * the frame interval is this file's.
 */

/** The host action a press posts. Bridged in `main.jsx` via `Renderer.onAction`. */
export const SPEAK_LINE = "speak_line";
/**
 * The host action a Pause press posts: stop saying this loop's captions.
 * Same path as `speak_line` (`trigger` → `Renderer.onAction` → main.jsx).
 */
export const STOP_LINE = "stop_line";
/** The reader scrubbed a narrated loop and took control of its frame. */
export const HOLD_NARRATED_LOOP = "hold_loop";

/**
 * The trigger for transport presses. Play, Pause and scrub control the voice, so they must not wait
 * for the document:
 * openui's `triggerAction` drops actions while the document streams, so they post straight to the
 * native bridge. Without a bridge they go through `trigger`.
 */
export function hostTransport(trigger, target = typeof window === "undefined" ? undefined : window) {
  return (message, formName, action) => {
    const handler = target?.webkit?.messageHandlers?.island;
    if (!handler || typeof handler.postMessage !== "function" || !action?.type) {
      return trigger(message, formName, action);
    }
    handler.postMessage({
      type: "action",
      actionType: action.type,
      params: JSON.stringify(action.params ?? {}),
      message: String(message ?? ""),
    });
    return undefined;
  };
}

/** How long one frame is held before the next, once playing. */
export const FRAME_MS = 1500;

/**
 * The two window events the host drives a narrated loop with:
 * `{v:1,type:"setFrame",statementID,index}` and `{v:1,type:"holdLoop",statementID}`, turned into
 * CustomEvents by `main.jsx`.
 * Named here because the names and detail fields are the contract with the host.
 */
export const SET_FRAME_EVENT = "cm-loop-setframe";

/**
 * The walk's last host frame, kept outside React so a redraw that remounts the Loop keeps its
 * statement, frame and tab. `main.jsx` sets it on each frame and hold.
 */
export const hostWalk = { statementID: null, index: 0, playing: false };

/**
 * The answer marks on each Loop, by statement id, kept outside React like `hostWalk` so a remount
 * picks them up. main.jsx writes here too, for marks that arrive with no Loop mounted.
 */
export const hostMarks = new Map();

/** How many Loops are mounted per statement id, for the frame trace. */
export const mountedLoops = new Map();

/** One trace line in the host's log (the page's `debug` message). */
export function debugToHost(text) {
  const handler = typeof window === "undefined" ? null : window.webkit?.messageHandlers?.island;
  if (handler && typeof handler.postMessage === "function") handler.postMessage({ type: "debug", text });
}
export const HOLD_LOOP_EVENT = "cm-loop-hold";

/**
 * What one host frame message does to a loop's state. A message for another loop, or none, returns
 * the state by identity.
 * An index that is not a whole number at or above zero reads as zero.
 */
export function applyHostFrame(state, detail, blockId) {
  if (!detail || detail.statementID !== blockId) return state;
  const index = Math.max(0, Math.floor(Number(detail.index) || 0));
  return { ...state, index };
}

/**
 * Listens for one loop's host frames and holds on `target` (`window` in the page) and returns the
 * function that removes both listeners.
 */
export function listenForHostFrames(target, blockId, { onFrame, onHold } = {}) {
  if (!target || typeof target.addEventListener !== "function") return () => {};
  const frame = (event) => {
    const detail = event?.detail;
    if (!detail || detail.statementID !== blockId) return;
    onFrame?.(applyHostFrame({ index: 0 }, detail, blockId).index);
  };
  const hold = (event) => {
    if (event?.detail?.statementID !== blockId) return;
    onHold?.();
  };
  target.addEventListener(SET_FRAME_EVENT, frame);
  target.addEventListener(HOLD_LOOP_EVENT, hold);
  return () => {
    target.removeEventListener(SET_FRAME_EVENT, frame);
    target.removeEventListener(HOLD_LOOP_EVENT, hold);
  };
}

/**
 * The caption lines a loop sends with its press, one per frame in order. A captionless frame is an
 * empty line, so `captions[n]` is always frame `n`; the host decides whether to say blanks.
 */
export function loopCaptions(frames, from = 0) {
  // `from` is the frame a Resume continues at. The frames before it are sent
  // as empty lines, so the list stays one-for-one with the frames and the host
  // keeps each caption's frame number when it drops the blanks.
  const start = Math.max(0, Math.floor(Number(from) || 0));
  return (frames ?? []).map((frame, i) => (i < start ? "" : String(frame?.caption ?? "")));
}

/**
 * The frame a Play press starts at: after Pause, the paused frame (the last included). Any other
 * press on the last frame starts over; elsewhere it continues.
 */
export function resumeFrom(pausedAt, index, count) {
  const last = Math.max(0, count - 1);
  if (pausedAt != null && Number.isFinite(Number(pausedAt))) {
    return Math.min(Math.max(0, Math.floor(Number(pausedAt))), last);
  }
  return index >= last ? 0 : index;
}

/**
 * Posts `speak_line` for one statement through openui's action trigger.
 * `captions` names the lines to say (one per Loop frame, or a Reveal's question): one utterance
 * each, with the loop moved to frame n as caption n starts.
 * With no captions the key is left off, which routes the island to the host's one-line path.
 */
export function speakLine(trigger, statementId, captions = []) {
  const lines = (captions ?? []).map((line) => String(line ?? ""));
  const params = lines.length ? { statementId, captions: lines } : { statementId };
  trigger("", undefined, { type: SPEAK_LINE, params });
}

/** Posts `stop_line` for one statement: the reader pressed Pause. */
export function stopLine(trigger, statementId) {
  trigger("", undefined, { type: STOP_LINE, params: { statementId } });
}

/** Tell the host to cancel narration after the reader manually selects a frame. */
export function holdNarratedLoop(trigger, statementId) {
  trigger("", undefined, { type: HOLD_NARRATED_LOOP, params: { statementId } });
}

/**
 * One frame of a loop: what is lit, what is said, and what the clock reads.
 * Every prop is required, `readout` included: "nothing to read" and "nobody wrote one" must not
 * look alike. `litNodes`/`litEdges` may be empty (a caption over the whole figure).
 * `litNodes` also takes FlowNode statements, `[run1]` for `["run1"]`.
 * `carries` is optional: the thing in flight at this frame ("chunk #1, 126 chars"), drawn as a chip
 * under the figure.
 */
export const Frame = defineComponent({
  name: "Frame",
  props: z.object({
    caption: z.string(),
    litNodes: z.array(z.union([z.string(), FlowNode.ref])),
    litEdges: z.array(z.string()),
    readout: z.string(),
    carries: z.string().optional(),
    line: z.number().optional(),
    states: z.array(z.string()).optional(),
  }),
  description:
    'One frame of a Loop. `caption` is the single sentence said at this frame. `litNodes` are FlowNode ids — or, for a Sequence, participant names spelled exactly as in the participants array — drawn at full ink while everything else dims. `litEdges` are "from>to" pairs naming FlowEdge ends or SequenceMessage ends; every message that runs that way lights. `readout` is a short value shown beside the caption ("t = 48 ms"), "" when there is none. `carries` names what is in flight at this frame ("chunk #1, 126 chars") and is drawn as a chip under the figure; leave it off when nothing is moving. `line` is the pseudocode line the frame runs in the island\'s CodeBlock, marked as the frame plays; leave it off when the island has no CodeBlock. `states` is optional and for a Loop over a Sequence: one short string per participant, in the participants order ("CLOSED", "SYN_SENT"), drawn under each lane header and updated as the frames play; a frame that leaves it off keeps the states of the frame before. When a frame has `carries` and lights a message, a chip with that text travels along the message from sender to receiver. Never used on its own — list it in Loop.',
  component: () => null,
});

/**
 * One figure, played frame by frame. `figure` is a one-element array holding the Flow or Sequence
 * statement; anything else is a render error (`src/document.js`).
 */
export const Loop = defineComponent({
  name: "Loop",
  props: z.object({
    title: z.string(),
    figure: z.array(z.union([Flow.ref, Sequence.ref])),
    frames: z.array(Frame.ref),
    failsAt: z.number().optional(),
    failure: z.string().optional(),
  }),
  description:
    "One Flow or Sequence, walked frame by frame: each frame lights part of the figure, says one sentence about it and shows a short reading beside it. Use it for elapsed time, for a journey that accumulates time, or for stages in order. The figure is written once as its own statement and named in `figure`; nothing plays until the reader presses the speaker button. `failsAt` is optional: the number of the frame where the flow fails, from 1, drawn in the error colour with `failure` (a short sentence) under its caption. Leave both off, or write 0 and \"\", for a flow that does not fail.",
  component: ({ props, statementId }) => {
    const trigger = hostTransport(useTriggerAction());
    const figure = flattenOnce(props.figure).items[0] ?? null;
    const frames = flattenOnce(props.frames).items.map((f) => f?.props ?? {});
    if (!figure || !frames.length) return null;
    return h(LoopPlayer, {
      title: String(props.title ?? ""),
      figure,
      frames,
      failsAt: failingFrame(props.failsAt, frames.length),
      failure: String(props.failure ?? ""),
      blockId: statementId,
      onSpeak: (from = 0) => speakLine(trigger, statementId, loopCaptions(frames, from)),
      onStop: () => stopLine(trigger, statementId),
      onHold: () => holdNarratedLoop(trigger, statementId),
      // The host speaks one caption at a time and names its frame, so this loop keeps no clock.
      narrated: true,
    });
  },
});

/**
 * The index of the failing frame, from the author's 1-based `failsAt`, or -1 when none or out of
 * range.
 */
export function failingFrame(failsAt, count) {
  const n = Math.floor(Number(failsAt));
  if (!Number.isFinite(n) || n < 1 || n > count) return -1;
  return n - 1;
}

// ── What a frame can light ──────────────────────────────────────────────────

/**
 * A Flow or Sequence reduced to the ids (or participant names) and `"from>to"` pairs a frame may
 * name.
 * `document.js` reports render errors off this same list, so the check and the drawing cannot
 * disagree.
 */
export function figureIndex(element) {
  if (!element || typeof element !== "object" || element.type !== "element") return null;
  const props = element.props ?? {};
  if (element.typeName === "Flow") {
    return {
      kind: "Flow",
      nodes: flattenOnce(props.nodes).items.map((n) => String(n?.props?.id ?? "")),
      edges: flattenOnce(props.edges).items.map((e) => `${e?.props?.from ?? ""}>${e?.props?.to ?? ""}`),
    };
  }
  if (element.typeName === "Sequence") {
    return {
      kind: "Sequence",
      nodes: flattenOnce(props.participants).items.map((p) => String(p ?? "")),
      edges: flattenOnce(props.messages).items.map((m) => `${m?.props?.from ?? ""}>${m?.props?.to ?? ""}`),
    };
  }
  return null;
}

/**
 * The id a `litNodes` entry names: the string itself, or a FlowNode
 * element's `id` (its first argument).
 */
export function litNodeId(raw) {
  if (raw && typeof raw === "object") return String(raw.props?.id ?? "").trim();
  return String(raw ?? "").trim();
}

/**
 * `"from>to#3"`: the third message of a Sequence, so a frame can light one
 * message where two run the same way. `null` for a plain pair.
 */
function pairPosition(text) {
  const m = /^(.*)#(\d+)\s*$/.exec(String(text ?? ""));
  return m ? { pair: normalisePair(m[1]), position: Number(m[2]) } : null;
}

/** `"  silo > mill "` and `"silo>mill"` are the same pair. */
function normalisePair(text) {
  const parts = String(text ?? "").split(">");
  if (parts.length !== 2) return String(text ?? "").trim();
  return `${parts[0].trim()}>${parts[1].trim()}`;
}

/**
 * What one frame lights, resolved against its figure, and what it could not. `unknown` is reported,
 * never ignored: a frame that lights nothing looks like a valid frame.
 */
export function litSets(frame, index) {
  const knownNodes = new Set(index?.nodes ?? []);
  const knownEdges = new Set((index?.edges ?? []).map(normalisePair));
  const nodes = new Set();
  const edges = new Set();
  const messages = new Set();
  const unknown = [];

  for (const raw of frame?.litNodes ?? []) {
    const id = litNodeId(raw);
    if (!id) continue;
    if (knownNodes.has(id)) nodes.add(id);
    else unknown.push(`nothing in the figure is named ${id}`);
  }
  for (const raw of frame?.litEdges ?? []) {
    const at = pairPosition(raw);
    if (at) {
      const edgeList = (index?.edges ?? []).map(normalisePair);
      if (edgeList[at.position - 1] === at.pair) messages.add(at.position);
      else unknown.push(`the figure has no edge ${at.pair} at message ${at.position}`);
      continue;
    }
    const pair = normalisePair(raw);
    if (!pair || pair === ">") continue;
    if (knownEdges.has(pair)) edges.add(pair);
    else unknown.push(`the figure has no edge ${pair}`);
  }
  return { nodes, edges, messages, unknown };
}

/**
 * The trace line for one host frame: `walk lit statement=<id> frame=<n>
 * nodes=<ids> edges=<ids> unknown=<ids or none>`. The ids are the ones
 * `litSets` resolved against the figure; `unknown` lists the raw ids it could
 * not find. An empty set is written as `none`.
 */
export function walkLitLine(statementID, index, frame, figure) {
  const lit = litSets(frame, figureIndex(figure));
  const list = (items) => (items.length ? items.join(",") : "none");
  const unknown = [];
  const knownNodes = lit.nodes;
  const knownEdges = lit.edges;
  for (const raw of frame?.litNodes ?? []) {
    const id = litNodeId(raw);
    if (id && !knownNodes.has(id)) unknown.push(id);
  }
  for (const raw of frame?.litEdges ?? []) {
    if (pairPosition(raw)) continue;
    const pair = normalisePair(raw);
    if (pair && pair !== ">" && !knownEdges.has(pair)) unknown.push(pair);
  }
  unknown.push(...lit.unknown.filter((line) => line.includes(" at message ")));
  const edgeIDs = [...lit.edges, ...[...(lit.messages ?? [])].map((n) => `#${n}`)];
  return (
    `walk lit statement=${statementID} frame=${index + 1}`
    + ` nodes=${list([...lit.nodes])} edges=${list(edgeIDs)} unknown=${list(unknown)}`
  );
}

/**
 * The frame after `index`, clamped. A loop stops at its last frame; the button then says "Play
 * again".
 */
export function nextFrame(index, count, wrap = false) {
  const n = Math.max(0, Math.floor(Number(count) || 0));
  if (n <= 0) return 0;
  const i = Math.min(Math.max(0, Math.floor(Number(index) || 0)), n - 1);
  if (i + 1 < n) return i + 1;
  return wrap ? 0 : i;
}

// ── The view ────────────────────────────────────────────────────────────────

/** Pause, as two bars drawn as paths so they take `currentColor`. */
export function pauseIcon() {
  return h(
    "svg",
    { className: "cm-loop-play-icon", viewBox: "0 0 16 16", "aria-hidden": "true", focusable: "false" },
    h("path", { d: "M4.2 2.5h2.2a.7.7 0 0 1 .7.7v9.6a.7.7 0 0 1-.7.7H4.2a.7.7 0 0 1-.7-.7V3.2a.7.7 0 0 1 .7-.7z" }),
    h("path", { d: "M9.6 2.5h2.2a.7.7 0 0 1 .7.7v9.6a.7.7 0 0 1-.7.7H9.6a.7.7 0 0 1-.7-.7V3.2a.7.7 0 0 1 .7-.7z" }),
  );
}

/**
 * What the one button says. While the loop plays it is Pause. After a
 * pause in the middle of the walk it is Resume. At the last frame of a loop
 * that has played it is Play again. Before any play it is Play.
 */
export function buttonLabel({ playing, played, atEnd }) {
  if (playing) return "Pause";
  if (played && atEnd) return "Play again";
  if (played) return "Resume";
  return "Play";
}

/** The speaker, as a path rather than a font glyph so it takes `currentColor`. */
export function speakerIcon() {
  return h(
    "svg",
    { className: "cm-loop-play-icon", viewBox: "0 0 16 16", "aria-hidden": "true", focusable: "false" },
    h("path", { d: "M8.6 2.2 4.9 5.1H2.4a.9.9 0 0 0-.9.9v4a.9.9 0 0 0 .9.9h2.5l3.7 2.9a.6.6 0 0 0 1-.5V2.7a.6.6 0 0 0-1-.5z" }),
    h("path", {
      d: "M11.1 5.4a.7.7 0 0 0-.2 1 3 3 0 0 1 0 3.2.7.7 0 1 0 1.2.8 4.4 4.4 0 0 0 0-4.8.7.7 0 0 0-1-.2z",
    }),
    h("path", {
      d: "M13.2 3.1a.7.7 0 0 0-.3 1 5.9 5.9 0 0 1 0 7.8.7.7 0 1 0 1.1.9 7.3 7.3 0 0 0 0-9.6.7.7 0 0 0-.8-.1z",
    }),
  );
}

/**
 * The loop itself, with no state of its own: everything is a prop, so `node --test` can call it and
 * reach the button's `onClick`. `LoopPlayer` holds the state.
 */
export function LoopView({
  title,
  figure,
  frames,
  index,
  playing,
  played,
  onPress,
  onScrub,
  onHoverChange,
  blockId,
  failsAt = -1,
  failure = "",
  mark = null,
}) {
  const list = frames ?? [];
  const count = list.length;
  const at = Math.min(Math.max(0, Math.floor(Number(index) || 0)), Math.max(0, count - 1));
  const frame = list[at] ?? {};
  const figIndex = figureIndex(figure);
  const lit = litSets(frame, figIndex);
  const atEnd = count > 0 && at >= count - 1;
  const failing = failsAt >= 0 && at === failsAt;
  // the answer's marks, only while the loop is on the marked frame.
  const shown = markForFrame(mark, at);
  const marked = shown ? markSets(shown, figIndex, frame) : null;
  const labelOn = (kind, id) =>
    marked?.label && marked.labelAt?.kind === kind && (kind === "carries" || marked.labelAt.id === id)
      ? h("span", { className: "cm-loop-mark-label", "data-mark-style": marked.style }, marked.label)
      : null;

  return h(
    "div",
    {
      className: `cm-loop${failing ? " cm-loop-failing" : ""}`,
      "data-block-id": blockId,
      ...(marked ? { "data-mark-style": marked.style } : null),
    },
    h(
      "div",
      { className: "cm-loop-frame" },
      title ? h("span", { className: "cm-loop-eyebrow" }, title) : null,
      h(
        "div",
        {
          className: "cm-loop-figure",
          // Resting the pointer on the figure holds the frame — a reader who
          // stops to look should not be moved on. Leaving resumes.
          onMouseEnter: () => onHoverChange?.(true),
          onMouseLeave: () => onHoverChange?.(false),
        },
        figureOf(figure, { nodes: lit.nodes, edges: lit.edges }, marked, flightOf(figure, list, at, frame)),
      ),
      // What is in flight at this frame, under the figure it moves across. A
      // frame that carries nothing draws no row at all, so the picture does
      // not gain an empty line for the frames where nothing is moving.
      frame.carries
        ? h(
            "div",
            { className: "cm-loop-carries-row" },
            h("span", { className: "cm-loop-carries-label" }, "in flight"),
            h("span", { className: `cm-loop-carries${marked?.carries ? " is-marked" : ""}` }, String(frame.carries)),
            labelOn("carries", ""),
          )
        : null,
      h(
        "div",
        { className: "cm-loop-bar" },
        h(
          "button",
          {
            type: "button",
            className: "cm-loop-play",
            "aria-pressed": Boolean(playing),
            onClick: (event) => {
              event?.preventDefault?.();
              onPress?.();
            },
          },
          playing ? pauseIcon() : speakerIcon(),
          h("span", { className: "cm-loop-play-label" }, buttonLabel({ playing, played, atEnd })),
        ),
        h("input", {
          type: "range",
          className: "cm-loop-slider",
          min: 0,
          max: Math.max(0, count - 1),
          step: 1,
          value: at,
          "aria-label": "frame",
          "aria-valuetext": `${at + 1} of ${count}: ${String(frame.caption ?? "")}`,
          onChange: (event) => onScrub?.(Number(event?.target?.value ?? 0)),
        }),
        h("span", { className: "cm-loop-count" }, `${at + 1} / ${count}`),
      ),
      h(
        "p",
        { className: "cm-loop-caption" },
        h("span", { className: "cm-loop-caption-text" }, String(frame.caption ?? "")),
        frame.readout ? readoutOf(String(frame.readout), marked, labelOn) : null,
      ),
      // The step where the old flow fails: its sentence, in the error colour.
      failing && failure ? h("p", { className: "cm-loop-failure" }, failure) : null,
      // Same placement and the same reason as Flow's: an id that names nothing
      // has no position in the figure, so it is said in words underneath.
      lit.unknown.map((warning, i) => h("p", { key: `w-${i}`, className: "cm-diagram-warning" }, warning)),
      (marked?.unknown ?? []).map((warning, i) => h("p", { key: `m-${i}`, className: "cm-diagram-warning" }, warning)),
    ),
  );
}

/**
 * The readout beside the caption. With no readout part marked it is the one
 * span it always was; with one marked, each "·" part is its own span so the
 * marked part takes the ring, and the label (when it belongs to that part)
 * follows it.
 */
function readoutOf(readout, marked, labelOn) {
  if (!marked?.readouts.size) return h("span", { className: "cm-loop-readout" }, readout);
  const parts = readoutParts(readout);
  const children = [];
  parts.forEach((part, i) => {
    if (i > 0) children.push(h("span", { key: `s-${i}`, className: "cm-loop-readout-sep" }, " · "));
    const on = marked.readouts.has(part.name);
    children.push(
      h("span", { key: `p-${i}`, className: `cm-loop-readout-part${on ? " is-marked" : ""}` }, part.text),
    );
    const label = on ? labelOn("readout", part.name) : null;
    if (label) children.push(React.cloneElement(label, { key: `l-${i}` }));
  });
  return h("span", { className: "cm-loop-readout" }, children);
}

/**
 * The figure, handed the frame's lit sets instead of a hover, and the answer's marks when there are
 * any.
 */
function figureOf(figure, frameLit, marked = null, extra = null) {
  const index = figureIndex(figure);
  if (!index) return null;
  const props = figure.props ?? {};
  if (index.kind === "Flow") {
    const { nodes, edges, groups } = flowParts(props);
    if (!nodes.length) return null;
    return h(FlowFigure, {
      nodes,
      edges,
      groups,
      title: String(props.title ?? ""),
      // The figure keeps ITS OWN statement id, not the loop's, so a selection
      // landing on a box still resolves to the Flow the author wrote.
      blockId: figure.statementId,
      frameLit,
      frameMark: figureMark(marked),
    });
  }
  const participants = flattenOnce(props.participants).items.map((p) => String(p ?? ""));
  if (!participants.length) return null;
  return h(SequenceFigure, {
    participants,
    messages: flattenOnce(props.messages).items.map((m) => m?.props ?? {}),
    blockId: figure.statementId,
    frameLit,
    frameMark: figureMark(marked),
    ...(extra ?? {}),
  });
}

/**
 * What a Sequence figure draws beyond the lit set: the chip for this frame's `carries`, and each
 * lane's state.
 * A frame with no `states` keeps the nearest earlier frame's. `laneStatesRoom` is the widest state
 * of every frame, so the figure does not resize. All `null` for a Flow.
 */
export function flightOf(figure, frames, at, frame) {
  if (figure?.typeName !== "Sequence") return null;
  const extra = {};
  // The widest chip of any frame is the room every lane gap keeps, so the
  // figure does not change width from one frame to the next.
  const widest = (frames ?? []).map((f) => String(f?.carries ?? "").trim()).reduce((w, t) => (t.length > w.length ? t : w), "");
  if (widest) extra.travelRoom = widest;
  if (String(frame?.carries ?? "").trim()) extra.travel = { chip: String(frame.carries), key: at };
  const participants = flattenOnce(figure.props?.participants).items.map((p) => String(p ?? ""));
  const room = stateRoom(participants, (frames ?? []).map((f) => f?.states));
  if (room) {
    const resolve = (index) => {
      for (let i = Math.min(index, frames.length - 1); i >= 0; i -= 1) {
        const list = frames[i]?.states;
        if (Array.isArray(list) && list.length) return participants.map((_, k) => String(list[k] ?? ""));
      }
      return participants.map(() => "");
    };
    const now = resolve(at);
    const before = at > 0 ? resolve(at - 1) : now;
    extra.laneStates = now;
    extra.laneStatesRoom = room;
    extra.laneStatesChanged = now.map((text, k) => text !== before[k]);
  }
  return Object.keys(extra).length ? extra : null;
}

/** The part of a resolved mark a figure draws: nodes, edges, and the label when it sits on one of them. */
function figureMark(marked) {
  if (!marked || (!marked.nodes.size && !marked.edges.size)) return null;
  const onFigure = marked.labelAt && (marked.labelAt.kind === "node" || marked.labelAt.kind === "edge");
  return {
    nodes: marked.nodes,
    edges: marked.edges,
    style: marked.style,
    label: onFigure ? marked.label : null,
    labelAt: onFigure ? marked.labelAt : null,
  };
}

/** `true` when the reader has asked their system not to animate things. */
function usePrefersReducedMotion() {
  const [reduced, setReduced] = React.useState(false);
  React.useEffect(() => {
    if (typeof window === "undefined" || typeof window.matchMedia !== "function") return undefined;
    const query = window.matchMedia("(prefers-reduced-motion: reduce)");
    const read = () => setReduced(Boolean(query.matches));
    read();
    query.addEventListener?.("change", read);
    return () => query.removeEventListener?.("change", read);
  }, []);
  return reduced;
}

/**
 * The state half: which frame, whether playing, and the clock.
 * `played` is separate from `playing`: a loop dragged to its last frame has not played, so it
 * should not offer "Play again".
 * Under `prefers-reduced-motion` the press still speaks and the slider works; only the automatic
 * advance is dropped.
 */
export function LoopPlayer({
  title,
  figure,
  frames,
  blockId,
  onSpeak,
  onStop,
  onHold,
  narrated = false,
  failsAt = -1,
  failure = "",
}) {
  const count = frames.length;
  const walked = hostWalk.statementID === blockId;
  const [index, setIndex] = React.useState(() => (walked ? Math.min(hostWalk.index, Math.max(0, count - 1)) : 0));
  // The answer's marks on this loop. A remount picks up those in `hostMarks` still for the frame
  // shown and under the cap.
  const [mark, setMark] = React.useState(() => {
    const kept = hostMarks.get(blockId);
    const start = walked ? Math.min(hostWalk.index, Math.max(0, count - 1)) : 0;
    return kept && !markExpired(kept) ? markForFrame(kept, start) : null;
  });
  const indexRef = React.useRef(index);
  indexRef.current = index;
  // The frame trace reads the frames and figure of the latest render, not the
  // ones the host listener closed over at mount.
  const framesRef = React.useRef(frames);
  framesRef.current = frames;
  const figureRef = React.useRef(figure);
  figureRef.current = figure;
  const [playing, setPlaying] = React.useState(() => walked && hostWalk.playing);
  const [played, setPlayed] = React.useState(walked);
  const [hovered, setHovered] = React.useState(false);
  const reduced = usePrefersReducedMotion();
  const acceptsHostFrames = React.useRef(true);
  // The frame the reader paused on. A Resume continues there, also on the last frame; only a press
  // after the loop ran out starts over.
  const pausedAt = React.useRef(null);

  // A narrated loop keeps no clock: the host sends the frame each caption belongs to, and an own
  // timer would drift from the voice.
  React.useEffect(() => {
    if (narrated || !playing || reduced) return undefined;
    if (index >= count - 1) {
      setPlaying(false);
      return undefined;
    }
    if (hovered) return undefined;
    const handle = setTimeout(() => setIndex((i) => nextFrame(i, count)), FRAME_MS);
    return () => clearTimeout(handle);
  }, [narrated, playing, reduced, hovered, index, count]);

  // The receiving end of the host's transport, narrated or not: a host that
  // knows which frame it is speaking can put the loop on that frame, and can
  // stop the playback when it has finished speaking.
  React.useEffect(() => {
    if (typeof window === "undefined") return undefined;
    mountedLoops.set(blockId, (mountedLoops.get(blockId) ?? 0) + 1);
    debugToHost(`loop mount statement=${blockId} walk=${hostWalk.statementID ?? "none"} frame=${hostWalk.index + 1}`);
    // A Loop mounted (or reused for another statement) while the host walks
    // it picks up the walk's frame.
    if (hostWalk.statementID === blockId) {
      setIndex(Math.min(hostWalk.index, Math.max(0, count - 1)));
      setPlaying(hostWalk.playing);
      setPlayed(true);
    }
    const off = listenForHostFrames(window, blockId, {
      // A host frame means the host is speaking this loop, so the button shows Pause and a press
      // stops the voice.
      onFrame: (next) => {
        // A host frame means the walk is moving again: the answer's marks
        // come off (the host also clears them before its first frame).
        setMark(null);
        if (!acceptsHostFrames.current) {
          debugToHost(`loop frame ignored statement=${blockId} frame=${next + 1} reason=reader paused or scrubbed`);
          return;
        }
        const shownAt = Math.min(next, Math.max(0, count - 1));
        setIndex(shownAt);
        setPlaying(true);
        setPlayed(true);
        // What this frame actually lights, resolved against the figure the
        // way `LoopView` resolves it, so a frame that lights nothing shows up
        // in the app log instead of only on screen.
        debugToHost(walkLitLine(blockId, shownAt, framesRef.current?.[shownAt], figureRef.current));
      },
      // The host stopped speaking: the next walk it starts is followed again.
      onHold: () => {
        setPlaying(false);
        acceptsHostFrames.current = true;
      },
    });
    // The answer's marks for this loop. A mark for another frame is dropped by `applyFrameMark`.
    setMark((current) => (current && current.statementID !== blockId ? null : current));
    const offMarks = listenForFrameMarks(window, blockId, {
      onMark: (detail) => {
        setMark((current) => {
          const next = applyFrameMark(current, detail, { blockId, index: indexRef.current });
          if (next === current) {
            debugToHost(`loop mark ignored statement=${blockId} frame=${Number(detail?.frame) + 1} shown=${indexRef.current + 1}`);
          }
          return next;
        });
      },
      onClear: () => setMark(null),
    });
    return () => {
      off();
      offMarks();
      mountedLoops.set(blockId, Math.max(0, (mountedLoops.get(blockId) ?? 1) - 1));
      debugToHost(`loop unmount statement=${blockId}`);
    };
  }, [blockId, count]);

  // A mark comes off when the loop moves frame, or after `MARK_CAP_MS` with no new message; it is
  // mirrored in `hostMarks` for remounts.
  React.useEffect(() => {
    setMark((current) => markForFrame(current, index));
  }, [index]);
  React.useEffect(() => {
    if (mark) hostMarks.set(blockId, mark);
    else hostMarks.delete(blockId);
    if (!mark) return undefined;
    const handle = setTimeout(() => setMark(null), Math.max(0, MARK_CAP_MS - (Date.now() - mark.at)));
    return () => clearTimeout(handle);
  }, [mark, blockId]);

  // A frame that names a pseudocode line marks it in the island's CodeBlock as it plays. Not on
  // first render.
  const hasLines = frames.some((frame) => frame?.line != null);
  const shown = React.useRef(false);
  React.useEffect(() => {
    if (!hasLines || typeof window === "undefined") return;
    if (!shown.current) {
      shown.current = true;
      return;
    }
    markCodeLine(window, frames[index]?.line);
  }, [hasLines, index]);

  return h(LoopView, {
    title,
    figure,
    frames,
    index,
    playing,
    played,
    blockId,
    failsAt,
    failure,
    mark,
    onPress: () => {
      if (playing) {
        // Pause: stop the frame clock where it is, tell the host to stop
        // speaking, and ignore any frame the host sends after that.
        acceptsHostFrames.current = false;
        pausedAt.current = index;
        setPlaying(false);
        onStop?.();
        return;
      }
      // A press that starts or resumes playback posts, because the press is the turn. On the last
      // frame it starts over; otherwise only captions from the current frame are sent.
      const from = resumeFrom(pausedAt.current, index, count);
      pausedAt.current = null;
      setMark(null);
      onSpeak?.(from);
      acceptsHostFrames.current = true;
      setPlayed(true);
      setIndex(from);
      // A narrated loop moves with the voice, not with a clock, so it stays
      // pausable under reduced motion. Only an own-clock loop drops the
      // automatic advance there.
      setPlaying(narrated || !reduced);
    },
    onScrub: (next) => {
      // Dragging is the reader taking over: the playback stops where they put it.
      pausedAt.current = null;
      setMark(null);
      setPlaying(false);
      acceptsHostFrames.current = false;
      onHold?.();
      setIndex(Math.min(Math.max(0, Math.floor(Number(next) || 0)), Math.max(0, count - 1)));
    },
    onHoverChange: setHovered,
  });
}
