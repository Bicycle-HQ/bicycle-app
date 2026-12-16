import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";
import { CHAR_W, TITLE_CHAR_W, LINE_H, fitTwoLines } from "./diagram-text.js";
import { useChartWidth, finite, formatNumber, niceTicks, parseClockTime, clockTicks, formatClock } from "./chart-shared.js";
import { formatDuration } from "./Sequence.js";
import { tipProps } from "../tooltip.js";
import { flattenOnce } from "./args.js";

// Plain JS rather than JSX for the reason spelled out at the top of
// Prose.js: one library, importable by Vite and by bare `node` alike.
const h = React.createElement;

/**
 * One row of the working island's timeline, never rendered on its own: `Timeline` reads its fields
 * off `props`.
 * Every field is a string, as `WorkingDocumentBuilder.swift` emits them, since openui-lang has no
 * confirmed numeric-literal syntax.
 */
export const TimelineStep = defineComponent({
  name: "TimelineStep",
  props: z.object({
    id: z.string(),
    title: z.string(),
    tool: z.string(),
    status: z.string(),
    timestamp: z.string(),
    thought: z.string(),
    commandPreview: z.string(),
    command: z.string(),
    resultSummary: z.string(),
  }),
  description:
    "One row of the working timeline: a tool call, a permission ask, or a folded '… N earlier steps' note. Emitted by WorkingDocumentBuilder, never authored directly.",
  component: () => null,
});

/*
 * The lanes form, which the authoring model writes: each lane acts over time; a span is a stretch
 * on a lane, an event one moment; all lanes share one clock.
 * `Timeline(items)` with only TimelineStep items is still the rail; the new props are trailing and
 * optional.
 */

/** The kinds a span or an event may be, each with its own mark. */
export const TIMELINE_KINDS = ["deploy", "config", "alert", "call", "wait", "error", "neutral"];
const KIND_SET = new Set(TIMELINE_KINDS);
export const kindOf = (value) => (KIND_SET.has(value) ? value : "neutral");

/** A stretch of time on one lane. Read by Timeline; renders nothing on its own. */
export const TimelineSpan = defineComponent({
  name: "TimelineSpan",
  props: z.object({
    lane: z.string(),
    label: z.string(),
    start: z.union([z.number(), z.string()]),
    end: z.union([z.number(), z.string()]).optional(),
    kind: z.enum(TIMELINE_KINDS).optional(),
  }),
  description:
    'A stretch of time on one lane of a Timeline: `start` and `end` on the Timeline\'s shared clock, in its `unit` — numbers, or clock strings ("15:56:37", an ISO date-time) as the source writes them. With clock-string times, `end` null means still running. `lane` is spelled exactly as in the lanes array. `kind` says what the mark is, not who did it: "deploy", "config", "alert", "call", "wait", "error" or "neutral" (default). Never used on its own — list it in Timeline.',
  component: () => null,
});

/** One moment on one lane. Read by Timeline; renders nothing on its own. */
export const TimelineEvent = defineComponent({
  name: "TimelineEvent",
  props: z.object({
    lane: z.string(),
    label: z.string(),
    at: z.union([z.number(), z.string()]),
    kind: z.enum(TIMELINE_KINDS).optional(),
  }),
  description:
    'One moment on one lane of a Timeline: `at` on the shared clock, in its `unit` — a number, or a clock string as the source writes it. `kind` is the same as on TimelineSpan, and each kind has its own mark. Never used on its own — list it in Timeline.',
  component: () => null,
});

const LANE_TYPES = new Set(["TimelineSpan", "TimelineEvent"]);
const isLaneItem = (item) => LANE_TYPES.has(item?.typeName);

const TIMELINE_DESCRIPTION =
  "Several things acting on ONE shared clock, side by side: each lane is one actor or one stream, a TimelineSpan is a stretch of time on a lane and a TimelineEvent is one moment on a lane. Use it when the answer turns on what overlapped, what came just before what, or how long each part took, on one clock with stated times; usually two or more lanes, one lane when the durations are the point. `lanes` names the lanes top to bottom (a lane an item names that is not listed is added after them); `unit` is the clock's unit (\"ms\", \"s\", \"min\", \"day\"), or the time zone (\"UTC\") when the times are clock strings; `title` names the figure.";

function renderTimeline({ props, statementId }) {
  return h(TimelineBody, { props, statementId });
}

const timelineProps = (items) =>
  z.object({
    items: z.array(items),
    lanes: z.array(z.string()).optional(),
    unit: z.string().optional(),
    title: z.string().optional(),
  });

/**
 * The timeline. Two forms share the name.
 * The rail: one rail down the left threading each TimelineStep's state icon, written by
 * WorkingDocumentBuilder. The newest row opens automatically until a person opens another.
 * The lanes: TimelineSpan and TimelineEvent items on a shared clock, drawn by `LanesFigure`. The
 * authoring model writes this form.
 */
export const Timeline = defineComponent({
  name: "Timeline",
  props: timelineProps(z.union([TimelineStep.ref, TimelineSpan.ref, TimelineEvent.ref])),
  description: TIMELINE_DESCRIPTION,
  component: renderTimeline,
});

/**
 * The same Timeline as the authoring model is shown it: the lanes form only.
 * A TimelineStep is a record of a tool call that ran, which the author cannot
 * know, so the prompt never offers it. The parser reads `Timeline` above.
 */
export const AuthoredTimeline = defineComponent({
  name: "Timeline",
  props: timelineProps(z.union([TimelineSpan.ref, TimelineEvent.ref])),
  description: TIMELINE_DESCRIPTION,
  component: renderTimeline,
});

function TimelineBody({ props, statementId }) {
  const all = flattenOnce(props.items).items;
  const items = all.filter((item) => item && !isLaneItem(item));
  const laneItems = all.map((item, index) => ({ item, index })).filter(({ item }) => isLaneItem(item));
  const [openId, setOpenId] = React.useState("");
  const userHasInteracted = React.useRef(false);
  const prevCount = React.useRef(0);

  if (!userHasInteracted.current && items.length > prevCount.current) {
    const newest = items[items.length - 1];
    if (newest) setOpenId(newest.props.id);
  }
  prevCount.current = items.length;

  if (!items.length && !laneItems.length) return null;

  const lanes = laneItems.length
    ? h(LanesFigure, {
        items: laneItems,
        lanes: props.lanes,
        unit: props.unit,
        title: props.title,
        blockId: items.length ? undefined : statementId,
        statementId,
      })
    : null;
  if (!items.length) return lanes;

  const rail = h(
    "div",
    { className: "cm-timeline", "data-block-id": statementId },
    items.map((item, index) =>
      h(Row, {
        key: item.props.id,
        partId: statementId ? `${statementId}:i${index + 1}` : undefined,
        step: item.props,
        open: openId === item.props.id,
        onToggle: () => {
          userHasInteracted.current = true;
          setOpenId((current) => (current === item.props.id ? "" : item.props.id));
        },
      }),
    ),
  );
  return lanes ? h(React.Fragment, null, lanes, rail) : rail;
}

// ── The lanes figure ────────────────────────────────────────────────────────

const ROW_H = 22; // one sub-row of a lane
const BAR_H = 14;
const MARK_R = 5;
const LANE_PAD = 5;
const AXIS_H = 30;
const LABEL_GAP = 6;
const LANE_LABEL_MAX = 132;

/**
 * Lanes, items and the clock, laid out (exported for DOM-free tests). Bad data is drawn as far as
 * it parses: items with no finite time go to `skipped`,
 * a reversed span is drawn the right way round, and an end-only span is an event.
 * An open span (start, no end) runs to the figure's last time, or 5 % of the range past its start
 * when it starts there.
 * Clock mode: when any time is a clock string ("15:56:37" or ISO 8601), all times are seconds on
 * one scale and a bare number goes to `skipped`.
 * A bare HH:MM:SS more than 12 h from the reference is moved a day toward it (a run across
 * midnight).
 */
export function layOutLanes({ items, lanes: laneNames, width }) {
  const order = [];
  const seen = new Set();
  for (const name of Array.isArray(laneNames) ? laneNames : []) {
    const n = String(name ?? "");
    if (!seen.has(n)) {
      seen.add(n);
      order.push(n);
    }
  }
  const timesOf = (item) => {
    const p = item?.props ?? {};
    return item?.typeName === "TimelineSpan" ? [p.start, p.end] : [p.at];
  };
  const clocks = items.flatMap(({ item }) => timesOf(item)).map(parseClockTime).filter(Boolean);
  const clockMode = clocks.length > 0;
  const firstIso = clocks.find((c) => c.iso);
  // The figure reads in the first ISO time's zone: times are kept as that zone's wall clock, so
  // ticks fall on its hours. An HH:MM among ISO times is on the first ISO time's day.
  const zone = firstIso?.offset ?? 0;
  const local = (c) => (c.offset === undefined ? c.seconds : c.seconds + zone);
  const base = firstIso ? Math.floor(local(firstIso) / 86400) * 86400 : 0;
  // A bare HH:MM(:SS) goes on the day nearest the reference (the first ISO time, else the median
  // bare time), so midnight runs read the same in any order.
  const bare = clocks.filter((c) => !c.iso).map((c) => c.seconds).sort((a, b) => a - b);
  const ref = firstIso ? local(firstIso) : bare.length ? base + bare[Math.floor((bare.length - 1) / 2)] : 0;
  const readTime = clockMode
    ? (value) => {
        const c = parseClockTime(value);
        if (!c) return undefined;
        if (c.iso) return local(c);
        let t = base + c.seconds;
        while (t - ref > 43200) t -= 86400;
        while (ref - t > 43200) t += 86400;
        return t;
      }
    : finite;
  const parsed = [];
  const skipped = [];
  for (const { item, index } of items) {
    const p = item?.props ?? {};
    // Number mode: a string time or a missing start or at drops the item, not listed.
    if (!clockMode) {
      const own = item.typeName === "TimelineSpan" ? [p.start, p.end] : [p.at];
      if (own.some((v) => typeof v === "string") || own[0] === undefined || own[0] === null) continue;
      // A null end failed the old schema too, so the span is dropped.
      if (item.typeName === "TimelineSpan" && p.end === null) continue;
    }
    const lane = String(p.lane ?? "");
    const label = String(p.label ?? "");
    const kind = kindOf(p.kind);
    let start;
    let end;
    let open = false;
    if (item.typeName === "TimelineSpan") {
      // A span is open only when its end is absent (or null in clock mode). An end that does not
      // parse is bad data, listed in skipped.
      const endGiven = p.end !== undefined && p.end !== null;
      start = readTime(p.start);
      end = endGiven ? readTime(p.end) : undefined;
      if (clockMode && endGiven && end === undefined) {
        skipped.push(label || lane || `item ${index + 1}`);
        continue;
      }
      if (start === undefined && end !== undefined) [start, end] = [end, undefined];
      else if (start !== undefined && !endGiven) open = true;
      if (start !== undefined && end !== undefined && end < start) [start, end] = [end, start];
    } else {
      start = readTime(p.at);
    }
    if (start === undefined) {
      skipped.push(label || lane || `item ${index + 1}`);
      continue;
    }
    if (!seen.has(lane)) {
      seen.add(lane);
      order.push(lane);
    }
    parsed.push({ index, lane, label, kind, start, end, open, span: open || end !== undefined });
  }

  // The lane label column: as wide as the widest name, on up to two lines.
  const laneFits = new Map(order.map((n) => [n, fitTwoLines(n, TITLE_CHAR_W, LANE_LABEL_MAX)]));
  const labelW = Math.min(LANE_LABEL_MAX + 20, Math.max(44, ...[...laneFits.values()].map((f) => f.width)));
  const padL = labelW + 14;
  const padR = 14;
  const plotW = Math.max(120, width - padL - padR);

  const times = parsed.flatMap((it) => (it.span && !it.open ? [it.start, it.end] : [it.start]));
  const lo0 = times.length ? Math.min(...times) : 0;
  const last = times.length ? Math.max(...times) : 1;
  // An open span runs to the last time, or past it when it starts there.
  const tail = last > lo0 ? 0.05 * (last - lo0) : clockMode ? 30 : 1;
  for (const it of parsed) {
    if (!it.open) continue;
    it.end = last > it.start ? last : it.start + tail;
    it.lastSeen = last;
  }
  const hi0 = Math.max(last, ...parsed.filter((it) => it.open).map((it) => it.end));
  // A clock's ticks are wider than a number's ("15:56:37", "30 Nov 15:00").
  const multiDay = Boolean(firstIso) && Math.floor(lo0 / 86400) !== Math.floor(hi0 / 86400);
  // The step makes the rounded-out ticks fit: each label is its characters plus a gap, at most 7
  // intervals.
  const tickRoom = (step) => ((multiDay ? 7 : 0) + (step < 60 ? 8 : 5)) * CHAR_W + 18;
  const clock = clockMode
    ? clockTicks(lo0, hi0, (step) => Math.min(7, Math.floor(plotW / tickRoom(step))))
    : niceTicks(lo0, hi0, Math.max(2, Math.min(8, Math.floor(plotW / 70))));
  const tickLabel = clockMode
    ? (t) => formatClock(t, { withSeconds: clock.step < 60, withDate: multiDay })
    : formatNumber;
  const sx = (t) => padL + ((t - clock.lo) / (clock.hi - clock.lo)) * plotW;
  const right = padL + plotW;

  // Each item, with the room its label takes, packed into sub-rows of its
  // lane so no mark and no label is drawn over another.
  const rows = new Map(order.map((n) => [n, []]));
  const laid = [];
  for (const it of [...parsed].sort((a, b) => a.start - b.start || a.index - b.index)) {
    const textW = it.label.length * CHAR_W;
    let x0;
    let x1;
    let text;
    if (it.span) {
      x0 = sx(it.start);
      x1 = Math.max(x0 + 3, sx(it.end));
      if (x1 - x0 >= textW + 10) text = { x: (x0 + x1) / 2, anchor: "middle", inside: true };
      else if (x1 + LABEL_GAP + textW <= right) text = { x: x1 + LABEL_GAP, anchor: "start" };
      else text = { x: x0 - LABEL_GAP, anchor: "end" };
    } else {
      x0 = sx(it.start) - MARK_R;
      x1 = sx(it.start) + MARK_R;
      if (x1 + LABEL_GAP + textW <= right) text = { x: x1 + LABEL_GAP - 2, anchor: "start" };
      else text = { x: x0 - LABEL_GAP + 2, anchor: "end" };
    }
    const lo = Math.min(x0, text.inside || !it.label ? x0 : text.anchor === "end" ? text.x - textW : x0);
    const hi = Math.max(x1, text.inside || !it.label ? x1 : text.anchor === "start" ? text.x + textW : x1);
    // Two spans that touch share a sub-row; a mark or an outside label keeps
    // a little air after it.
    const subRows = rows.get(it.lane);
    const reach = hi + (it.span && (text.inside || !it.label) ? 0 : 6);
    let row = subRows.findIndex((end) => end <= lo + 0.5);
    if (row < 0) {
      row = subRows.length;
      subRows.push(reach);
    } else subRows[row] = reach;
    laid.push({ ...it, x0, x1, text, row });
  }

  let y = 4;
  const laneBoxes = order.map((name) => {
    const fit = laneFits.get(name);
    const count = Math.max(1, rows.get(name).length, fit.lines.length > 1 ? 2 : 1);
    const height = count * ROW_H + LANE_PAD * 2;
    const box = { name, lines: fit.lines.length ? fit.lines : [""], y, height };
    y += height;
    return box;
  });
  const laneOf = new Map(laneBoxes.map((b) => [b.name, b]));
  for (const it of laid) {
    const box = laneOf.get(it.lane);
    it.cy = box.y + LANE_PAD + it.row * ROW_H + ROW_H / 2;
  }
  const plotBottom = y;
  return {
    width: padL + plotW + padR,
    height: plotBottom + AXIS_H,
    padL,
    plotW,
    plotTop: 4,
    plotBottom,
    labelW,
    lanes: laneBoxes,
    items: laid,
    skipped,
    clock,
    sx,
    clockMode,
    multiDay,
    first: lo0,
    tickLabel,
  };
}

/** The mark an event of each kind is drawn with, centred on (x, y). */
function eventMark(kind, x, y) {
  const r = MARK_R + 0.5;
  switch (kind) {
    case "deploy":
      return h("path", { className: "cm-lanes-mark", d: `M ${x} ${y - r - 1} L ${x + r + 0.5} ${y + r - 1} L ${x - r - 0.5} ${y + r - 1} Z` });
    case "config":
      return h("rect", { className: "cm-lanes-mark", x: x - r + 1, y: y - r + 1, width: 2 * r - 2, height: 2 * r - 2, rx: 1 });
    case "alert":
      return h("path", { className: "cm-lanes-mark", d: `M ${x} ${y - r - 1} L ${x + r + 1} ${y} L ${x} ${y + r + 1} L ${x - r - 1} ${y} Z` });
    case "error":
      return h("path", {
        className: "cm-lanes-mark cm-lanes-mark-cross",
        d: `M ${x - r + 1} ${y - r + 1} L ${x + r - 1} ${y + r - 1} M ${x + r - 1} ${y - r + 1} L ${x - r + 1} ${y + r - 1}`,
      });
    case "wait":
      return h("circle", { className: "cm-lanes-mark cm-lanes-mark-hollow", cx: x, cy: y, r: r - 1 });
    case "call":
      return h("circle", { className: "cm-lanes-mark", cx: x, cy: y, r: r - 0.5 });
    default:
      return h("circle", { className: "cm-lanes-mark", cx: x, cy: y, r: r - 2 });
  }
}

/**
 * Kinds that need the key under the figure: a figure of only calls and neutral marks has no key.
 */
const KEYED_KINDS = new Set(["deploy", "config", "alert", "error", "wait"]);

/** Kinds that mark a moment the other lanes are read against: a guide runs down every lane. */
const GUIDE_KINDS = new Set(["deploy", "config", "alert", "error"]);

/**
 * An item's time for its tooltip and the figure's summary. A clock time
 * says how far it is from the earliest time ("15:57:12 (+35 s)"), and a
 * span says how long it took.
 */
const span = (it, unit, laid) => (laid?.clockMode ? clockSpan(it, laid) : numberSpan(it, unit));

function clockSpan(it, laid) {
  const clock = (t) => formatClock(t, { withDate: laid.multiDay });
  const offset = (t) => `(+${t - laid.first > 0 ? formatDuration(t - laid.first) : "0 s"})`;
  if (it.open) return `${clock(it.start)} ${offset(it.start)}, still running at ${clock(it.lastSeen)}`;
  return it.span
    ? `${clock(it.start)} ${offset(it.start)} – ${clock(it.end)}, ${formatDuration(it.end - it.start)}`
    : `at ${clock(it.start)} ${offset(it.start)}`;
}

const numberSpan = (it, unit) =>
  it.open
    ? `${formatNumber(it.start)}${unit ? ` ${unit}` : ""}, still running at ${formatNumber(it.lastSeen)}${unit ? ` ${unit}` : ""}`
    : it.span
    ? `${formatNumber(it.start)}–${formatNumber(it.end)}${unit ? ` ${unit}` : ""} (${formatNumber(it.end - it.start)}${unit ? ` ${unit}` : ""})`
    : `at ${formatNumber(it.start)}${unit ? ` ${unit}` : ""}`;

/**
 * A span still running: no right edge, and its fill and outline fade out to the right. Gradients
 * take the kind's ink from `--k`.
 */
function openBar(it, id) {
  const y0 = it.cy - BAR_H / 2;
  const y1 = it.cy + BAR_H / 2;
  const stops = (cls) => [
    h("stop", { key: "a", className: cls, offset: "0.55" }),
    h("stop", { key: "b", className: `${cls} is-end`, offset: "1" }),
  ];
  return h(
    React.Fragment,
    null,
    h(
      "defs",
      null,
      h("linearGradient", { id: `${id}-f`, x1: 0, x2: 1, y1: 0, y2: 0 }, stops("cm-lanes-tail-fill")),
      h("linearGradient", { id: `${id}-s`, x1: 0, x2: 1, y1: 0, y2: 0 }, stops("cm-lanes-tail-stroke")),
    ),
    h("rect", {
      className: "cm-lanes-bar-open",
      x: it.x0,
      y: y0,
      width: it.x1 - it.x0,
      height: BAR_H,
      style: { fill: `url(#${id}-f)` },
    }),
    h("path", {
      className: "cm-lanes-bar-edge",
      d: `M ${it.x1} ${y0} H ${it.x0} V ${y1} H ${it.x1}`,
      style: { stroke: `url(#${id}-s)` },
    }),
  );
}

export function LanesFigure({ items, lanes, unit, title, blockId, statementId }) {
  const ref = React.useRef(null);
  const gradientId = `cm-tl${React.useId().replace(/[^a-zA-Z0-9_-]/g, "")}`;
  const width = useChartWidth(ref);
  const u = String(unit ?? "");
  const laid = layOutLanes({ items, lanes, width });
  const kinds = TIMELINE_KINDS.filter((k) => laid.items.some((it) => it.kind === k));
  const summary = `${title ? `${title}. ` : ""}${laid.lanes.length} lanes on one clock${u ? ` in ${u}` : ""}. ${laid.items
    .map((it) => `${it.lane}: ${it.label} ${span(it, u, laid)}${it.kind !== "neutral" ? `, ${it.kind}` : ""}`)
    .join("; ")}.`;

  return h(
    "figure",
    { className: "cm-chart cm-lanes", "data-block-id": blockId, ref },
    title ? h("figcaption", { className: "cm-chart-title" }, String(title)) : null,
    h(
      "svg",
      { width: laid.width, height: laid.height, viewBox: `0 0 ${laid.width} ${laid.height}`, role: "img", "aria-label": summary, focusable: "false" },
      // lane bands and names
      laid.lanes.map((lane, i) =>
        h(
          "g",
          { key: `ln-${i}` },
          i % 2 === 0
            ? h("rect", { className: "cm-lanes-band", x: laid.padL, y: lane.y, width: laid.plotW, height: lane.height })
            : null,
          h(
            "text",
            {
              className: "cm-lanes-name",
              x: laid.padL - 10,
              y: lane.y + lane.height / 2 - ((lane.lines.length - 1) * LINE_H) / 2 + 3.8,
              textAnchor: "end",
            },
            lane.lines.map((line, j) => h("tspan", { key: j, x: laid.padL - 10, dy: j ? LINE_H : 0 }, line)),
          ),
        ),
      ),
      // the clock
      laid.clock.ticks.map((t, i) =>
        h(
          "g",
          { key: `t-${i}` },
          h("line", { className: "cm-chart-grid", x1: laid.sx(t), x2: laid.sx(t), y1: laid.plotTop, y2: laid.plotBottom }),
          h("text", { className: "cm-chart-tick", x: laid.sx(t), y: laid.plotBottom + 13, textAnchor: "middle" }, laid.tickLabel(t)),
        ),
      ),
      h("line", { className: "cm-chart-baseline", x1: laid.padL, x2: laid.padL + laid.plotW, y1: laid.plotBottom, y2: laid.plotBottom }),
      u
        ? h("text", { className: "cm-chart-axis-title", x: laid.padL + laid.plotW, y: laid.plotBottom + 27, textAnchor: "end" }, u)
        : null,
      // guides for the moments the other lanes are read against
      laid.items
        .filter((it) => !it.span && GUIDE_KINDS.has(it.kind))
        .map((it, i) =>
          h("line", {
            key: `g-${i}`,
            className: `cm-lanes-guide cm-lanes-kind-${it.kind}`,
            x1: laid.sx(it.start),
            x2: laid.sx(it.start),
            y1: laid.plotTop,
            y2: laid.plotBottom,
          }),
        ),
      // spans, then events, so a moment is never hidden under a stretch
      [...laid.items.filter((it) => it.span), ...laid.items.filter((it) => !it.span)].map((it) =>
        h(
          "g",
          {
            key: `i-${it.index}`,
            className: `cm-lanes-item cm-lanes-kind-${it.kind}${it.span ? " is-span" : " is-event"}`,
            ...(statementId ? { "data-block-id": `${statementId}:i${it.index + 1}`, "data-block-part": "" } : null),
            ...tipProps(`${it.label}${it.label ? " — " : ""}${it.lane}, ${span(it, u, laid)}${it.kind !== "neutral" ? ` · ${it.kind}` : ""}`),
          },
          it.open
            ? openBar(it, `${gradientId}-${it.index}`)
            : it.span
            ? h("rect", { className: "cm-lanes-bar", x: it.x0, y: it.cy - BAR_H / 2, width: it.x1 - it.x0, height: BAR_H, rx: 3 })
            : eventMark(it.kind, laid.sx(it.start), it.cy),
          it.label
            ? h(
                "text",
                {
                  className: `cm-lanes-label${it.text.inside ? " is-inside" : ""}`,
                  x: it.text.x,
                  y: it.cy + 3.6,
                  textAnchor: it.text.anchor,
                },
                it.label,
              )
            : null,
        ),
      ),
    ),
    kinds.some((k) => KEYED_KINDS.has(k))
      ? h(
          "p",
          { className: "cm-lanes-legend" },
          kinds.map((k) =>
            h(
              "span",
              { key: k, className: `cm-lanes-legend-item cm-lanes-kind-${k}` },
              h("svg", { width: 14, height: 14, viewBox: "0 0 14 14", "aria-hidden": "true" }, eventMark(k, 7, 7)),
              k,
            ),
          ),
        )
      : null,
    laid.skipped.length
      ? h(
          "p",
          { className: "cm-diagram-warning" },
          `Not drawn, no time given: ${laid.skipped.join(", ")}`,
        )
      : null,
  );
}

const DOT_GLYPH = { done: "✓", error: "!", waiting: "" };

function Row({ step, open, onToggle, partId }) {
  // Item n is `<timeline>:i<n>`; `data-block-part` keeps selection on the timeline.
  const part = partId ? { "data-block-id": partId, "data-block-part": "" } : null;
  if (step.status === "note") {
    return h(
      "div",
      { className: "cm-step cm-step-note", ...part },
      h("span", { className: "cm-step-dot cm-step-dot-note" }),
      h("span", { className: "cm-step-note-text" }, step.title),
    );
  }

  const hasBody = Boolean(step.thought || step.command || step.resultSummary);

  return h(
    "div",
    { className: `cm-step cm-step-${step.status}`, ...part },
    h("span", { className: `cm-step-dot cm-step-dot-${step.status}` }, DOT_GLYPH[step.status] ?? ""),
    h(
      "div",
      { className: "cm-step-body" },
      h(
        "button",
        {
          type: "button",
          className: "cm-step-header",
          "aria-expanded": open,
          disabled: !hasBody,
          onClick: onToggle,
        },
        h(
          "span",
          { className: "cm-step-title" },
          step.title,
          step.tool ? h("span", { className: "cm-step-tool" }, " · " + step.tool) : null,
        ),
        h("span", { className: "cm-step-time" }, step.timestamp),
      ),
      open && hasBody
        ? h(
            "div",
            { className: "cm-step-content" },
            step.thought ? h("p", { className: "cm-step-thought" }, step.thought) : null,
            step.command ? h(CommandBox, { preview: step.commandPreview, full: step.command }) : null,
            step.resultSummary
              ? h("div", { className: `cm-step-result cm-step-result-${step.status}` }, step.resultSummary)
              : null,
          )
        : null,
    ),
  );
}

/**
 * The command line: a one-line truncated summary when collapsed, the full command in a box when
 * expanded. `<details>`/`<summary>`, like `Diff.js`.
 * The chevron sits at the start of this summary line (`.cm-command-summary::before`).
 */
function CommandBox({ preview, full }) {
  return h(
    "details",
    { className: "cm-command" },
    h("summary", { className: "cm-command-summary" }, h("span", { className: "cm-command-preview" }, preview)),
    h("pre", { className: "cm-command-full" }, full),
  );
}

/**
 * The fold under an agent's answer: one muted line ("Explored · 3 tool calls · 1:38 · sonnet") that
 * opens to the run's `Timeline`.
 * `WorkingDocumentBuilder.renderFolded` emits it as the last child of `root`.
 * `<details>`/`<summary>`, closed by default. A run with no rows draws the line alone.
 */
export const WorkFold = defineComponent({
  name: "WorkFold",
  props: z.object({ title: z.string(), content: z.array(Timeline.ref) }),
  description:
    "The closed line under an agent's answer that opens to the steps it took. Emitted by WorkingDocumentBuilder, never authored directly.",
  component: ({ props, renderNode, statementId }) => {
    const content = (props.content ?? []).filter(Boolean);
    const title = String(props.title ?? "");
    if (!content.length) {
      return h("div", { className: "cm-fold cm-fold-static", "data-block-id": statementId }, title);
    }
    return h(
      "details",
      { className: "cm-fold", "data-block-id": statementId },
      h("summary", { className: "cm-fold-summary" }, title),
      h("div", { className: "cm-fold-body" }, content.map((node, index) => h(React.Fragment, { key: index }, renderNode(node)))),
    );
  },
});
