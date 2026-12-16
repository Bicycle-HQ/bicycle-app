import React from "react";
import { markLabelChip } from "./Flow.js";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";
import { CHAR_W, TITLE_CHAR_W, LINE_H, fitTwoLines } from "./diagram-text.js";
import { tipProps } from "../tooltip.js";
import { flattenOnce } from "./args.js";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;

export { CHAR_W, TITLE_CHAR_W, LINE_H, fitTwoLines };

/*
 * A sequence view: time, not boxes in a row. Structure stays on the whiteboard, which has no time
 * primitive.
 * 1. Messages run top to bottom in array order; vertical position means time.
 * 2. A stated `duration` is a bracketed band on the receiving lane, taking real vertical room.
 * 3. When any message states a duration, a right-hand time column shows the summed clock. An
 * unparseable duration is printed as written and does not move the clock.
 * The schema has no coordinates (`src/contract.test.mjs`); `layOutSequence` places everything.
 * Lane spacing comes from the widest text that must fit, and the figure renders at natural size.
 * Names and labels wrap to two lines; nothing is clipped.
 */

/**
 * One message from one lane to another. `duration` is a required string, `""` when no wait is
 * stated, so a diagram never implies a wait it was not told about.
 */
export const SequenceMessage = defineComponent({
  name: "SequenceMessage",
  props: z.object({
    from: z.string(),
    to: z.string(),
    label: z.string(),
    duration: z.string(),
    lost: z.boolean().optional(),
  }),
  description:
    'One message between two participants, drawn in array order. `duration` is how long the receiving side then waited or worked — a string with its unit ("40 ms", "two days"), or "" when the material states none. `lost` is optional: true when the message never arrives, drawn as an arrow that stops half way with a cross; leave it off for a message that is delivered. Never used on its own — list it in Sequence.',
  component: () => null,
});

/** Lane names, left to right in the order given, and the messages between them. */
export const Sequence = defineComponent({
  name: "Sequence",
  props: z.object({
    participants: z.array(z.string()),
    messages: z.array(SequenceMessage.ref),
  }),
  description:
    "What happens in time between named parties: lanes left to right, messages top to bottom, and each stated wait drawn as a span on the lane that waited.",
  component: ({ props, statementId }) => {
    const participants = flattenOnce(props.participants).items.map((p) => String(p ?? ""));
    const messages = flattenOnce(props.messages).items.map((m) => m?.props ?? {});
    if (!participants.length) return null;
    return h(SequenceFigure, { participants, messages, blockId: statementId });
  },
});

// ── Duration arithmetic ─────────────────────────────────────────────────────

const UNITS = {
  ms: 0.001,
  millisecond: 0.001,
  milliseconds: 0.001,
  s: 1,
  sec: 1,
  secs: 1,
  second: 1,
  seconds: 1,
  m: 60,
  min: 60,
  mins: 60,
  minute: 60,
  minutes: 60,
  h: 3600,
  hr: 3600,
  hrs: 3600,
  hour: 3600,
  hours: 3600,
  d: 86400,
  day: 86400,
  days: 86400,
};

/**
 * Seconds, or `null` when the string is not a duration this can add. Compound strings work ("4 h 20
 * m"); unknown words ("a while") return null.
 */
export function parseDuration(text) {
  const s = String(text ?? "")
    .trim()
    .toLowerCase();
  if (!s) return null;
  const token = /([0-9]+(?:\.[0-9]+)?)\s*([a-z]+)/g;
  let total = 0;
  let seen = false;
  let match;
  while ((match = token.exec(s)) !== null) {
    const multiplier = UNITS[match[2]];
    if (multiplier === undefined) return null;
    total += Number(match[1]) * multiplier;
    seen = true;
  }
  if (!seen) return null;
  // Nothing but whitespace may be left over: "90 s or so" is not 90 seconds.
  if (s.replace(/[0-9.]+\s*[a-z]+/g, "").trim() !== "") return null;
  return total;
}

/** Seconds back into the unit a reader would have used for that magnitude. */
export function formatDuration(seconds) {
  const s = Math.max(0, Number(seconds) || 0);
  if (s < 1) return `${Math.round(s * 1000)} ms`;
  if (s < 60) return `${Math.round(s * 10) / 10} s`;
  if (s < 3600) {
    const min = Math.floor(s / 60);
    const rest = Math.round(s - min * 60);
    return rest ? `${min} min ${rest} s` : `${min} min`;
  }
  if (s < 86400) {
    const hours = Math.floor(s / 3600);
    const rest = Math.round((s - hours * 3600) / 60);
    return rest ? `${hours} h ${rest} min` : `${hours} h`;
  }
  const days = Math.floor(s / 86400);
  const rest = Math.round((s - days * 86400) / 3600);
  return rest ? `${days} d ${rest} h` : `${days} d`;
}

// ── Geometry ────────────────────────────────────────────────────────────────
//
// Real pixels.

const PAD_X = 12;
const HEAD_PAD_X = 10;
const HEAD_PAD_Y = 6;
const HEAD_MIN_W = 64;
const HEAD_TARGET_W = 140; // a lane name prefers this width before it wraps
const HEAD_AIR = 10; // clear space between two adjacent header boxes
const LANE_MIN_GAP = 74;
const LABEL_TARGET_W = 190;
const LABEL_AIR = 12; // a label never fills its gap edge to edge
const ROW_AIR = 14; // between one row's last mark and the next row's label
const LABEL_LIFT = 6; // baseline gap between a label and its arrow
const BAND_H = 28; // the height a stated duration adds to its row
const SELF_DROP = 18; // a lane messaging itself loops down by this much
const SELF_OUT = 26;
const WARN_H = 30;
const FOOT = 14;
const TIME_MIN_W = 54;
const TIME_AIR = 16;
const STATE_H = 22; // the strip of per-lane state pills under the headers
const STATE_CHAR_W = 6.2;
const STATE_PAD_X = 7;
const STATE_MAX_CHARS = 18; // a longer state is clipped with an ellipsis
/** The chip that travels with a message: its height and the width of one character. */
export const TRAVEL_H = 14;
export const TRAVEL_CHAR_W = 6.3;
export const TRAVEL_PAD_X = 7;
/** How long the chip takes from the sender's lane to the receiver's, in ms. */
export const TRAVEL_MS = 700;
const LOST_MARK = 5; // half the size of the cross on a lost message

/** A lane state, clipped to `STATE_MAX_CHARS` with an ellipsis; "" when there is none. */
export function clipState(text) {
  const t = String(text ?? "").trim();
  return t.length > STATE_MAX_CHARS ? `${t.slice(0, STATE_MAX_CHARS - 1)}…` : t;
}

function statePillWidth(text) {
  return text.length * STATE_CHAR_W + STATE_PAD_X * 2;
}

/**
 * The widest state each lane shows over a list of frames' `states` arrays:
 * what `layOutSequence` reserves room for, so the figure does not change width
 * from one frame to the next. `null` when no frame has any.
 */
export function stateRoom(participants, statesPerFrame) {
  const lists = (statesPerFrame ?? []).filter((list) => Array.isArray(list) && list.length);
  if (!lists.length) return null;
  return participants.map((_, i) =>
    lists.map((list) => clipState(list[i])).reduce((wide, t) => (t.length > wide.length ? t : wide), ""),
  );
}

/**
 * Participants and messages to pure geometry; exported and tested directly
 * (`src/contract.test.mjs`).
 * A `from` or `to` naming no participant stays as a warning row in place, never dropped.
 * Lane spacing is solved: each gap starts wide enough for its two headers, then messages, shortest
 * span first, widen the gaps they span until their label fits.
 * `scale` is pixels per second for duration bands, 0 for the fixed `BAND_H`. `Variants`'
 * side-by-side view passes one shared scale. A band never shrinks below `BAND_H`.
 */
export function layOutSequence(participants, messages, { scale = 0, states = null, chipWidth = 0 } = {}) {
  const laneFits = participants.map((name) =>
    fitTwoLines(name, TITLE_CHAR_W, HEAD_TARGET_W - HEAD_PAD_X * 2),
  );
  const headerWidths = laneFits.map((fit) => Math.max(HEAD_MIN_W, fit.width + HEAD_PAD_X * 2));
  // The widest state each lane will show: a lane is as wide as the wider of its header and its
  // widest state pill. Without `states` these are the header widths.
  const stateTexts = Array.isArray(states) ? participants.map((_, i) => clipState(states[i])) : null;
  const stateWidths = participants.map((_, i) => (stateTexts?.[i] ? statePillWidth(stateTexts[i]) : 0));
  const laneWidths = headerWidths.map((w, i) => Math.max(w, stateWidths[i]));
  const stateStrip = stateTexts ? STATE_H : 0;
  const headerLines = Math.max(1, ...laneFits.map((fit) => fit.lines.length));
  const headerH = HEAD_PAD_Y * 2 + headerLines * LINE_H;

  const indexOf = new Map(participants.map((name, i) => [name, i]));

  // Wrap every label once, before any spacing is decided.
  const prepared = messages.map((message) => {
    const from = String(message.from ?? "");
    const to = String(message.to ?? "");
    const label = String(message.label ?? "");
    return {
      from,
      to,
      label,
      duration: String(message.duration ?? ""),
      lost: message.lost === true,
      fromLane: indexOf.get(from),
      toLane: indexOf.get(to),
      fit: fitTwoLines(label, CHAR_W, LABEL_TARGET_W),
    };
  });

  const gapCount = Math.max(0, participants.length - 1);
  const gaps = Array.from({ length: gapCount }, (_, j) =>
    Math.max(LANE_MIN_GAP, (laneWidths[j] + laneWidths[j + 1]) / 2 + HEAD_AIR),
  );

  const spanning = prepared
    .filter((m) => m.fromLane !== undefined && m.toLane !== undefined && m.fromLane !== m.toLane)
    // a lane gap is also wide enough for the chip that travels along it.
    .map((m) => ({
      lo: Math.min(m.fromLane, m.toLane),
      hi: Math.max(m.fromLane, m.toLane),
      need: Math.max(m.fit.width + LABEL_AIR, chipWidth > 0 ? chipWidth + LABEL_AIR : 0),
    }))
    .sort((a, b) => a.hi - a.lo - (b.hi - b.lo));
  for (const { lo, hi, need } of spanning) {
    let span = 0;
    for (let j = lo; j < hi; j += 1) span += gaps[j];
    if (need <= span) continue;
    const share = (need - span) / (hi - lo);
    for (let j = lo; j < hi; j += 1) gaps[j] += share;
  }

  const laneX = [];
  let cursor = PAD_X + laneWidths[0] / 2;
  for (let i = 0; i < participants.length; i += 1) {
    laneX[i] = cursor;
    cursor += gaps[i] ?? 0;
  }

  const lanes = participants.map((name, i) => ({
    name,
    x: laneX[i],
    lines: laneFits[i].lines.length ? laneFits[i].lines : [name],
    box: { x: laneX[i] - headerWidths[i] / 2, y: 0, width: headerWidths[i], height: headerH },
    // where the lane's state pill sits, and the widest text it will hold.
    state: stateTexts ? { y: headerH + 5, height: STATE_H - 8, text: stateTexts[i] } : null,
  }));

  // Rows, top to bottom, with the clock running alongside.
  const rows = [];
  let y = headerH + 18 + stateStrip;
  let contentRight = laneX[participants.length - 1] + laneWidths[participants.length - 1] / 2;
  let clock = 0;
  let anyDuration = false;

  for (const message of prepared) {
    if (message.fromLane === undefined || message.toLane === undefined) {
      const unknown = [message.fromLane === undefined ? message.from : null, message.toLane === undefined ? message.to : null]
        .filter((n) => n !== null)
        .join(" and ");
      rows.push({
        kind: "warning",
        y: y + WARN_H / 2,
        top: y,
        height: WARN_H,
        text: `${message.label || "this message"} — no lane named ${unknown || "(blank)"}`,
      });
      y += WARN_H + 6;
      continue;
    }

    const lines = message.fit.lines.length ? message.fit.lines : [""];
    y += LABEL_LIFT + lines.length * LINE_H;
    const arrowY = y;
    const self = message.fromLane === message.toLane;
    const from = laneX[message.fromLane];
    const to = laneX[message.toLane];

    const labelBox = self
      ? { x: from + SELF_OUT + 6, y: arrowY - LABEL_LIFT - lines.length * LINE_H, width: message.fit.width, height: lines.length * LINE_H }
      : {
          x: (from + to) / 2 - message.fit.width / 2,
          y: arrowY - LABEL_LIFT - lines.length * LINE_H,
          width: message.fit.width,
          height: lines.length * LINE_H,
        };
    if (self) contentRight = Math.max(contentRight, labelBox.x + labelBox.width);

    let elapsed = null;
    let seconds = null;
    if (message.duration) {
      anyDuration = true;
      seconds = parseDuration(message.duration);
      if (seconds === null) {
        elapsed = { parsed: false, text: message.duration, seconds: clock };
      } else {
        clock += seconds;
        elapsed = { parsed: true, text: formatDuration(clock), seconds: clock };
      }
    }

    const row = {
      kind: "message",
      y: arrowY,
      fromLane: message.fromLane,
      toLane: message.toLane,
      // A message that never arrives. A lane messaging itself has no span to stop half way along,
      // so `lost` is ignored there.
      lost: message.lost && !self,
      label: message.label,
      lines,
      labelBox,
      self,
      band: null,
      elapsed,
    };
    if (self) y += SELF_DROP;
    if (message.duration) {
      const height = scale > 0 && seconds !== null ? Math.max(BAND_H, seconds * scale) : BAND_H;
      row.band = { lane: message.toLane, top: y + 6, height, text: message.duration };
      y += 6 + height;
    }
    y += ROW_AIR;
    rows.push(row);
  }

  const bodyBottom = Math.max(headerH + 40 + stateStrip, y) + FOOT;

  let timeColumn = null;
  if (anyDuration) {
    const widest = rows
      .filter((r) => r.elapsed)
      .reduce((wide, r) => Math.max(wide, r.elapsed.text.length * CHAR_W), 0);
    timeColumn = {
      x: contentRight + TIME_AIR,
      width: Math.max(TIME_MIN_W, widest + 12),
      label: "elapsed",
    };
    contentRight = timeColumn.x + timeColumn.width;
  }

  const width = contentRight + PAD_X;

  return {
    width,
    // Where the lanes end. The warning band stops here rather than at the
    // figure's edge, so it never runs under the time column.
    laneRight: timeColumn ? timeColumn.x - TIME_AIR : contentRight,
    height: bodyBottom,
    headerHeight: headerH,
    // Where the lifelines start: under the header, and under the state strip when there is one.
    lifelineTop: headerH + 2 + stateStrip,
    stateStrip,
    lanes,
    rows,
    gaps,
    timeColumn,
  };
}

/**
 * Which lanes and rows stay at full ink while the pointer is somewhere.
 *
 * Hovering a message raises that message and the two lane headers it connects.
 * Hovering a lane header raises every message that touches that lane. Nothing
 * here is clickable; leaving restores the figure.
 */
export function litByHover(laid, hover) {
  if (!hover) return null;
  const lanes = new Set();
  const rows = new Set();
  if (hover.kind === "message") {
    const row = laid.rows[hover.key];
    if (row && row.kind === "message") {
      rows.add(hover.key);
      lanes.add(row.fromLane);
      lanes.add(row.toLane);
    }
  } else if (hover.kind === "lane") {
    lanes.add(hover.key);
    laid.rows.forEach((row, i) => {
      if (row.kind === "message" && (row.fromLane === hover.key || row.toLane === hover.key)) rows.add(i);
    });
  }
  return { lanes, rows };
}

/**
 * Which lanes and messages a Loop's frame lights, in the same `{ lanes, rows }` shape as
 * `litByHover`.
 * A frame names participants and `"from>to"` pairs, so every message that runs that way lights
 * (`"from>to#n"` lights message n alone).
 */
export function litByFrame(laid, sets) {
  const lanes = new Set();
  const rows = new Set();
  laid.lanes.forEach((lane, i) => {
    if (sets.nodes.has(lane.name)) lanes.add(i);
  });
  let position = 0;
  laid.rows.forEach((row, i) => {
    if (row.kind !== "message") return;
    position += 1;
    const from = laid.lanes[row.fromLane]?.name ?? "";
    const to = laid.lanes[row.toLane]?.name ?? "";
    // `"from>to#n"` lights message n alone; a plain pair lights every
    // message that runs that way.
    if (sets.edges.has(`${from}>${to}`) || sets.messages?.has(position)) rows.add(i);
  });
  return { lanes, rows };
}

const state = (lit, on) => (!lit ? "" : on ? " is-lit" : " is-dim");

/** the gap between a marked lane header and the answer's ring around it. */
const MARK_RING_GAP = 4;

/**
 * The box the answer's label chip sits beside: a participant's header box, or the label of the
 * first message that runs the named way.
 */
function markAnchor(laid, frameMark) {
  const at = frameMark?.labelAt;
  if (!at) return null;
  if (at.kind === "node") {
    const lane = laid.lanes.find((l) => l.name === at.id);
    return lane ? { ...lane.box } : null;
  }
  if (at.kind === "edge") {
    const row = laid.rows.find((r) => {
      if (r.kind !== "message") return false;
      return `${laid.lanes[r.fromLane]?.name ?? ""}>${laid.lanes[r.toLane]?.name ?? ""}` === at.id;
    });
    return row?.labelBox ? { ...row.labelBox } : null;
  }
  return null;
}

/**
 * `frameLit` is a Loop driving this figure; while given, hover has no say. `scale` is pixels per
 * second for duration bands, passed to `layOutSequence`.
 */
export function SequenceFigure({
  participants,
  messages,
  blockId,
  frameLit,
  frameMark,
  scale,
  laneStates,
  laneStatesRoom,
  laneStatesChanged,
  travel,
  travelRoom,
}) {
  const laid = layOutSequence(participants, messages, {
    scale: Number(scale) || 0,
    chipWidth: travelRoom ? travelWidth(travelRoom) : 0,
    // room for the widest state of every frame, not only this one.
    states: laneStatesRoom ?? laneStates ?? null,
  });
  const { width, height, lanes, rows, timeColumn } = laid;
  const [hover, setHover] = React.useState(null);
  const lit = frameLit ? litByFrame(laid, frameLit) : litByHover(laid, hover);
  // what the answer points at, resolved the same way a frame's lit set is.
  const marked = frameMark ? litByFrame(laid, frameMark) : null;
  const leave = () => setHover(null);
  // the chip rides the first message the frame lights.
  const flight = frameLit && travel?.chip ? travelPlan(laid, lit, travel.chip) : null;

  return h(
    "div",
    { className: "cm-diagram", "data-block-id": blockId },
    h(
      "div",
      { className: "cm-diagram-scroll" },
      h(
        "div",
        { className: "cm-diagram-canvas" },
        h(
          "svg",
          {
            className: "cm-seq",
            // Natural size: the viewBox is the same box as the attributes, so the scale is 1.
            width,
            height,
            viewBox: `0 0 ${width} ${height}`,
            // The figure is a picture of a process, not a control: one label
            // for the whole thing beats a screen reader walking 40 unlabelled
            // paths.
            role: "img",
            "aria-label": `Sequence: ${participants.join(", ")}`,
          },
          timeColumn
            ? h(
                "g",
                { className: "cm-seq-time-col" },
                h("line", {
                  className: "cm-seq-time-rule",
                  x1: timeColumn.x - TIME_AIR / 2,
                  x2: timeColumn.x - TIME_AIR / 2,
                  y1: laid.headerHeight,
                  y2: height - 6,
                }),
                h(
                  "text",
                  { className: "cm-seq-time-head", x: timeColumn.x, y: laid.headerHeight - HEAD_PAD_Y - 2 },
                  timeColumn.label,
                ),
              )
            : null,
          lanes.map((lane, i) =>
            h(Lane, {
              key: `lane-${i}`,
              lane,
              top: laid.lifelineTop,
              state: laneStates ? clipState(laneStates[i]) : "",
              stateChanged: Boolean(laneStatesChanged?.[i]),
              bottom: height - 6,
              marked: Boolean(marked?.lanes.has(i)),
              className: `cm-seq-lane-g${state(lit, lit?.lanes.has(i))}${marked?.lanes.has(i) ? " is-marked" : ""}`,
              onEnter: () => setHover({ kind: "lane", key: i }),
              onLeave: leave,
            }),
          ),
          rows.map((row, i) =>
            row.kind === "warning"
              ? h(WarningRow, { key: `row-${i}`, row, right: laid.laneRight })
              : h(MessageRow, {
                  key: `row-${i}`,
                  row,
                  lanes,
                  timeColumn,
                  marked: Boolean(marked?.rows.has(i)),
                  className: `cm-seq-msg-g${state(lit, lit?.rows.has(i))}${marked?.rows.has(i) ? " is-marked" : ""}`,
                  onEnter: () => setHover({ kind: "message", key: i }),
                  onLeave: leave,
                }),
          ),
          flight ? h(TravelChip, { key: `travel-${travel.key ?? ""}`, flight }) : null,
          frameMark
            ? markLabelChip(markAnchor(laid, frameMark), frameMark.label, frameMark.style, width, height)
            : null,
        ),
      ),
    ),
  );
}

/**
 * A lane header and its lifeline. A box, so it is a usable hover target that raises every message
 * touching the lane.
 */
function Lane({ lane, top, state = "", stateChanged = false, bottom, className, marked = false, onEnter, onLeave }) {
  const first = lane.box.y + (lane.box.height - lane.lines.length * LINE_H) / 2 + LINE_H * 0.74;
  return h(
    "g",
    { className, onMouseEnter: onEnter, onMouseLeave: onLeave, ...tipProps(lane.name) },
    // the answer's ring, outside the header box so the frame's own ink shows.
    marked
      ? h("rect", {
          className: "cm-loop-mark-ring",
          x: lane.box.x - MARK_RING_GAP,
          y: lane.box.y - MARK_RING_GAP,
          width: lane.box.width + 2 * MARK_RING_GAP,
          height: lane.box.height + 2 * MARK_RING_GAP,
          rx: 6 + MARK_RING_GAP,
        })
      : null,
    h("rect", {
      className: "cm-seq-lane-box",
      x: lane.box.x,
      y: lane.box.y,
      width: lane.box.width,
      height: lane.box.height,
      rx: 6,
    }),
    lane.lines.map((line, i) =>
      h(
        "text",
        { key: `n-${i}`, className: "cm-seq-lane", x: lane.x, y: first + i * LINE_H, textAnchor: "middle" },
        line,
      ),
    ),
    state && lane.state
      ? h(
          "g",
          { key: `state-${state}`, className: `cm-seq-state-g${stateChanged ? " is-changed" : ""}` },
          h("rect", {
            className: "cm-seq-state-box",
            x: lane.x - statePillWidth(state) / 2,
            y: lane.state.y,
            width: statePillWidth(state),
            height: lane.state.height,
            rx: lane.state.height / 2,
          }),
          h(
            "text",
            { className: "cm-seq-state", x: lane.x, y: lane.state.y + lane.state.height / 2 + 3.5, textAnchor: "middle" },
            state,
          ),
        )
      : null,
    h("line", {
      className: "cm-seq-lifeline",
      x1: lane.x,
      x2: lane.x,
      y1: top ?? lane.box.height + 2,
      y2: bottom,
    }),
  );
}

function MessageRow({ row, lanes, timeColumn, className, marked = false, onEnter, onLeave }) {
  const from = lanes[row.fromLane];
  const to = lanes[row.toLane];
  const band = row.band ? h(DurationBand, { band: row.band, lanes }) : null;
  const clock =
    timeColumn && row.elapsed
      ? h(
          "text",
          {
            className: `cm-seq-time${row.elapsed.parsed ? "" : " cm-seq-time-raw"}`,
            x: timeColumn.x,
            y: row.y + 3,
          },
          row.elapsed.text,
        )
      : null;
  const label = row.lines.map((line, i) =>
    h(
      "text",
      {
        key: `t-${i}`,
        className: "cm-seq-label",
        x: row.self ? row.labelBox.x : row.labelBox.x + row.labelBox.width / 2,
        y: row.labelBox.y + LINE_H * 0.74 + i * LINE_H,
        textAnchor: row.self ? "start" : "middle",
      },
      line,
    ),
  );

  if (row.self) {
    // A lane messaging itself has no horizontal span to hang a label in, so
    // it gets a small loop out to the right and the label beside it.
    const d = `M ${from.x} ${row.y} h ${SELF_OUT} v ${SELF_DROP} h ${-SELF_OUT}`;
    return h(
      "g",
      { className, onMouseEnter: onEnter, onMouseLeave: onLeave, ...tipProps(row.label) },
      h("path", { className: "cm-seq-hit", d, fill: "none" }),
      marked ? h("path", { className: "cm-loop-mark-ring", d, fill: "none" }) : null,
      h("path", { className: "cm-seq-arrow", d, fill: "none" }),
      h("path", { className: "cm-seq-head", d: `M ${from.x} ${row.y + SELF_DROP} l 7 -4 l 0 8 z` }),
      label,
      band,
      clock,
    );
  }

  const dir = to.x > from.x ? 1 : -1;
  // A lost message stops at the midpoint of its span and ends in a cross. The label stays centred
  // over the whole span.
  const mid = (from.x + to.x) / 2;
  const tip = row.lost ? mid : to.x - dir * 3;
  const d = `M ${from.x} ${row.y} L ${tip} ${row.y}`;
  return h(
    "g",
    {
      className: `${className}${row.lost ? " is-lost" : ""}`,
      onMouseEnter: onEnter,
      onMouseLeave: onLeave,
      ...tipProps(row.label),
    },
    // A 1.25 px line is not a hover target; the fat transparent twin is.
    h("path", { className: "cm-seq-hit", d, fill: "none" }),
    // the answer's halo, under the arrow.
    marked ? h("path", { className: "cm-loop-mark-ring", d, fill: "none" }) : null,
    h("line", { className: "cm-seq-arrow", x1: from.x, y1: row.y, x2: tip, y2: row.y }),
    row.lost
      ? h("path", {
          className: "cm-seq-lost",
          d: `M ${mid - LOST_MARK} ${row.y - LOST_MARK} L ${mid + LOST_MARK} ${row.y + LOST_MARK} M ${mid - LOST_MARK} ${row.y + LOST_MARK} L ${mid + LOST_MARK} ${row.y - LOST_MARK}`,
          fill: "none",
        })
      : h("path", { className: "cm-seq-head", d: `M ${tip} ${row.y} l ${-dir * 8} -4 l 0 8 z` }),
    label,
    band,
    clock,
  );
}

/** The width of the pill that carries `text`. */
export function travelWidth(text) {
  return String(text ?? "").length * TRAVEL_CHAR_W + TRAVEL_PAD_X * 2;
}

/**
 * Where the chip of a lit message starts and stops: the first lit message that is not a
 * self-message carries it; a lost message's chip stops at the cross. `null` when none is lit.
 */
export function travelPlan(laid, lit, chip) {
  const text = String(chip ?? "").trim();
  if (!text) return null;
  const indexes = [...(lit?.rows ?? [])].sort((a, b) => a - b);
  for (const i of indexes) {
    const row = laid.rows[i];
    if (!row || row.kind !== "message" || row.self) continue;
    const from = laid.lanes[row.fromLane].x;
    const to = laid.lanes[row.toLane].x;
    return {
      text,
      y: row.y,
      fromX: from,
      toX: row.lost ? (from + to) / 2 : to,
      lost: Boolean(row.lost),
      width: travelWidth(text),
    };
  }
  return null;
}

/**
 * The chip, as a pill in the accent on the arrow's line, carried from the
 * sender's lane to the receiver's by a CSS animation (`cm-seq-travel` in
 * index.css). Under `prefers-reduced-motion` the CSS stops the animation and
 * the chip sits still at the middle of the arrow.
 */
function TravelChip({ flight }) {
  const dx = flight.toX - flight.fromX;
  return h(
    "g",
    { className: "cm-seq-travel-at", transform: `translate(${flight.fromX} ${flight.y})` },
    h(
      "g",
      {
        className: `cm-seq-travel${flight.lost ? " is-lost" : ""}`,
        style: { "--cm-travel-dx": `${dx}px`, "--cm-travel-ms": `${TRAVEL_MS}ms` },
        "aria-hidden": "true",
      },
      h("rect", {
        className: "cm-seq-travel-chip",
        x: -flight.width / 2,
        y: -TRAVEL_H / 2,
        width: flight.width,
        height: TRAVEL_H,
        rx: TRAVEL_H / 2,
      }),
      h("text", { className: "cm-seq-travel-text", x: 0, y: 3.6, textAnchor: "middle" }, flight.text),
    ),
  );
}

/**
 * The wait, drawn as a bracketed band on the lane that waited. It takes the vertical room the wait
 * cost, so a long wait reads as a long gap.
 */
function DurationBand({ band, lanes }) {
  const lane = lanes[band.lane];
  const bottom = band.top + band.height;
  return h(
    "g",
    null,
    h("rect", {
      className: "cm-seq-band",
      x: lane.x - 5,
      y: band.top,
      width: 10,
      height: band.height,
      rx: 2,
    }),
    h("line", { className: "cm-seq-tick", x1: lane.x - 9, x2: lane.x + 9, y1: band.top, y2: band.top }),
    h("line", { className: "cm-seq-tick", x1: lane.x - 9, x2: lane.x + 9, y1: bottom, y2: bottom }),
    h(
      "text",
      { className: "cm-seq-duration", x: lane.x + 12, y: band.top + band.height / 2 + 3 },
      band.text,
    ),
  );
}

/**
 * A message whose `from` or `to` names no lane: kept in its own row in alert colours, never
 * dropped.
 */
function WarningRow({ row, right }) {
  return h(
    "g",
    { className: "cm-seq-warn-g" },
    h("rect", {
      className: "cm-seq-warn-bg",
      x: PAD_X,
      y: row.top,
      width: Math.max(0, right - PAD_X),
      height: row.height,
      rx: 4,
    }),
    h("title", null, row.text),
    h("text", { className: "cm-seq-warn", x: PAD_X + 8, y: row.y + 4 }, row.text),
  );
}
