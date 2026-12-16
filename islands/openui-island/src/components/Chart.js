import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";
import { CHAR_W } from "./diagram-text.js";
import { useChartWidth, finite, formatNumber, niceTicks } from "./chart-shared.js";
import { flattenOnce } from "./args.js";
import { tipProps } from "../tooltip.js";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;

/*
 * Chart: one generic chart for measured numbers on two numeric axes.
 * Both axes are real number scales with units; it draws named series of [x, y] points and labelled
 * vertical or horizontal reference lines.
 * Nothing is refused silently: bad points, empty series and value-less marks are counted or named
 * in a line under the chart.
 * Colour follows the one-hue chart ramp (`--cm-bar-*`); later series also differ by dash and
 * marker, carry a direct label (four or fewer), and appear in a legend.
 */

export const CHART_KINDS = ["line", "bar", "scatter", "area"];

/** One named series of [x, y] points. Read by Chart; renders nothing on its own. */
export const ChartSeries = defineComponent({
  name: "ChartSeries",
  props: z.object({
    name: z.string(),
    points: z.array(z.array(z.number())),
  }),
  description:
    "One named series of a Chart: `points` is a list of [x, y] pairs of numbers, in the units of the Chart's axes. Never used on its own — list it in Chart.",
  component: () => null,
});

/** A labelled reference line. Read by Chart; renders nothing on its own. */
export const ChartMark = defineComponent({
  name: "ChartMark",
  props: z.object({
    axis: z.enum(["x", "y"]),
    value: z.number(),
    label: z.string(),
  }),
  description:
    'A labelled reference line on a Chart: axis "x" draws a vertical line at that x value, axis "y" a horizontal line at that y value. `label` says what the line is ("knee at 64", "limit 200 ms"). Never used on its own — list it in Chart.',
  component: () => null,
});

const axisSchema = z.object({
  label: z.string(),
  unit: z.string().optional(),
  min: z.number().optional(),
  max: z.number().optional(),
  log: z.boolean().optional(),
});

// Five steps of the one chart hue, in a fixed order: the accent first, then
// steps away from it. A series keeps its slot by its position in `series`.
export const SERIES_INK = ["var(--cm-bar-3)", "var(--cm-bar-5)", "var(--cm-bar-1)", "var(--cm-bar-4)", "var(--cm-bar-2)"];
const SERIES_DASH = ["", "6 3", "2 3", "8 3 2 3", "1 2"];
const MARKERS = ["circle", "square", "triangle", "diamond", "circle"];
const MAX_MARKERS = 40; // above this many points a line draws no markers
const MAX_TABLE_ROWS = 400;

/** Plain, parsed parts of a Chart's props: what is drawn, and what is not and why. */
export function chartData(props) {
  const p = props ?? {};
  const notes = [];
  const series = [];
  const raw = flattenOnce(p.series).items;
  raw.forEach((s, i) => {
    const sp = s?.props ?? s ?? {};
    const name = String(sp.name ?? `Series ${i + 1}`);
    const points = [];
    let bad = 0;
    for (const pt of Array.isArray(sp.points) ? sp.points : []) {
      const x = finite(Array.isArray(pt) ? pt[0] : pt?.x);
      const y = finite(Array.isArray(pt) ? pt[1] : pt?.y);
      if (x === undefined || y === undefined) bad += 1;
      else points.push([x, y]);
    }
    if (bad) notes.push(`${name}: ${bad} point${bad === 1 ? "" : "s"} not drawn (each point is two numbers, [x, y])`);
    if (!points.length) {
      if (!bad) notes.push(`${name}: no points`);
      return;
    }
    series.push({ name, points, slot: i });
  });
  const marks = [];
  for (const m of flattenOnce(p.marks).items) {
    const mp = m?.props ?? m ?? {};
    const value = finite(mp.value);
    const axis = mp.axis === "y" ? "y" : "x";
    const label = String(mp.label ?? "");
    if (value === undefined) notes.push(`${label || "a mark"}: not drawn, no value`);
    else marks.push({ axis, value, label });
  }
  const axis = (a) => ({
    label: String(a?.label ?? ""),
    unit: String(a?.unit ?? ""),
    min: finite(a?.min),
    max: finite(a?.max),
    log: a?.log === true,
  });
  const kind = CHART_KINDS.includes(p.kind) ? p.kind : "line";
  if (p.kind !== undefined && !CHART_KINDS.includes(p.kind)) notes.push(`kind "${p.kind}" is not one of ${CHART_KINDS.join(", ")}; drawn as a line`);
  return { kind, x: axis(p.x), y: axis(p.y), series, marks, notes, title: String(p.title ?? "") };
}

/** A scale for one axis: domain, ticks and a mapping to pixels. */
export function axisScale(values, axis, { zero = false, count = 5 } = {}) {
  const usable = axis.log ? values.filter((v) => v > 0) : values;
  let lo = axis.min ?? (usable.length ? Math.min(...usable) : 0);
  let hi = axis.max ?? (usable.length ? Math.max(...usable) : 1);
  if (axis.log && lo > 0 && hi > 0) {
    // The axis runs from the data's own ends (or the given min and max),
    // padded a little, with ticks at 1, 2 and 5 times each power of ten when
    // the range is three decades or less, and at the powers alone above that.
    const a = Math.log10(lo) - (axis.min === undefined ? 0.04 : 0);
    const b = Math.max(a + 0.3, Math.log10(hi) + (axis.max === undefined ? 0.04 : 0));
    const steps = b - a <= 3.2 ? [1, 2, 5] : [1];
    const ticks = [];
    for (let e = Math.floor(a); e <= Math.ceil(b); e += 1) {
      for (const m of steps) {
        const v = m * 10 ** e;
        const lv = Math.log10(v);
        if (lv >= a - 1e-9 && lv <= b + 1e-9) ticks.push(v);
      }
    }
    return { lo: 10 ** a, hi: 10 ** b, ticks, log: true, t: (v) => (Math.log10(v) - a) / (b - a) };
  }
  if (zero && axis.min === undefined) lo = Math.min(lo, 0);
  if (zero && axis.max === undefined) hi = Math.max(hi, 0);
  // A range that starts near zero reads better from zero.
  if (axis.min === undefined && lo > 0 && lo < hi * 0.25) lo = 0;
  const nice = niceTicks(lo, hi, count);
  const from = axis.min ?? nice.lo;
  const to = axis.max ?? nice.hi;
  const ticks = nice.ticks.filter((v) => v >= from - 1e-9 && v <= to + 1e-9);
  const span = to - from || 1;
  return { lo: from, hi: to, ticks, log: false, t: (v) => (v - from) / span };
}

const axisTitle = (a) => (a.label && a.unit ? `${a.label} (${a.unit})` : a.label || a.unit);
const withUnit = (v, unit) => `${formatNumber(v)}${unit ? ` ${unit}` : ""}`;

function marker(shape, x, y, r, props) {
  switch (shape) {
    case "square":
      return h("rect", { ...props, x: x - r * 0.85, y: y - r * 0.85, width: r * 1.7, height: r * 1.7, rx: 1 });
    case "triangle":
      return h("path", { ...props, d: `M ${x} ${y - r * 1.1} L ${x + r} ${y + r * 0.75} L ${x - r} ${y + r * 0.75} Z` });
    case "diamond":
      return h("path", { ...props, d: `M ${x} ${y - r * 1.15} L ${x + r * 1.15} ${y} L ${x} ${y + r * 1.15} L ${x - r * 1.15} ${y} Z` });
    default:
      return h("circle", { ...props, cx: x, cy: y, r });
  }
}

function ChartFigure({ data, blockId }) {
  const ref = React.useRef(null);
  const width = useChartWidth(ref);
  const { kind, x: xAxis, y: yAxis, series, marks, notes, title } = data;
  const multi = series.length > 1;
  const directLabels = multi && series.length <= 4 && (kind === "line" || kind === "area");

  const xs = series.flatMap((s) => s.points.map((p) => p[0]));
  const ys = series.flatMap((s) => s.points.map((p) => p[1]));
  for (const m of marks) (m.axis === "x" ? xs : ys).push(m.value);

  const yProbe = axisScale(ys, yAxis, { zero: kind === "bar" || kind === "area" });
  const tickChars = Math.max(1, ...yProbe.ticks.map((t) => formatNumber(t).length));
  const padL = Math.round(tickChars * 5.6 + 12 + (axisTitle(yAxis) ? 16 : 0));
  const labelW = directLabels ? Math.min(120, Math.max(...series.map((s) => s.name.length * CHAR_W))) + 12 : 0;
  const padR = Math.max(16, labelW);
  const padT = 14 + (marks.some((m) => m.axis === "x") ? 16 : 0);
  const plotW = Math.max(140, width - padL - padR);
  const plotH = Math.round(Math.min(300, Math.max(170, plotW * 0.55)));
  const padB = 20 + (axisTitle(xAxis) ? 18 : 0);
  const W = padL + plotW + padR;
  const H = padT + plotH + padB;

  const xScale = axisScale(xs, xAxis, { count: Math.max(2, Math.min(8, Math.floor(plotW / 70))) });
  const yScale = axisScale(ys, yAxis, { zero: kind === "bar" || kind === "area", count: Math.max(3, Math.floor(plotH / 45)) });
  const sx = (v) => padL + xScale.t(v) * plotW;
  const sy = (v) => padT + plotH - yScale.t(v) * plotH;
  const inX = (v) => v >= xScale.lo - 1e-9 && v <= xScale.hi + 1e-9 && (!xScale.log || v > 0);
  const inY = (v) => v >= yScale.lo - 1e-9 && v <= yScale.hi + 1e-9 && (!yScale.log || v > 0);
  const baseY = sy(yScale.log ? yScale.lo : Math.min(Math.max(0, yScale.lo), yScale.hi));

  // Points the axes' own min, max or log scale leave out are said, not hidden.
  let outside = 0;
  const drawn = series.map((s) => {
    const pts = [...s.points].filter((p) => {
      const ok = inX(p[0]) && inY(p[1]);
      if (!ok) outside += 1;
      return ok;
    });
    if (kind !== "scatter") pts.sort((a, b) => a[0] - b[0]);
    return { ...s, pts };
  });
  const allNotes = [...notes];
  if (outside) allNotes.push(`${outside} point${outside === 1 ? "" : "s"} outside the axes' range ${xAxis.log || yAxis.log ? "or not above zero on a log axis " : ""}not drawn`);

  // Bars: one slot per distinct x, split between the series.
  const distinctX = [...new Set(drawn.flatMap((s) => s.pts.map((p) => p[0])))].sort((a, b) => a - b);
  let slotW = plotW / Math.max(1, distinctX.length);
  for (let i = 1; i < distinctX.length; i += 1) slotW = Math.min(slotW, sx(distinctX[i]) - sx(distinctX[i - 1]));
  const barGroupW = Math.max(2, Math.min(64, slotW * 0.72));
  const barW = Math.max(1, barGroupW / Math.max(1, drawn.length) - (drawn.length > 1 ? 2 : 0));

  const ink = (s) => SERIES_INK[s.slot % SERIES_INK.length];
  const dash = (s) => SERIES_DASH[s.slot % SERIES_DASH.length];
  const shape = (s) => MARKERS[s.slot % MARKERS.length];

  const summary = [
    title,
    `${kind} chart of ${axisTitle(yAxis) || "y"} against ${axisTitle(xAxis) || "x"}.`,
    ...drawn.map((s) => {
      const yv = s.pts.map((p) => p[1]);
      return yv.length
        ? `${s.name}: ${s.pts.length} points, ${yAxis.label || "y"} from ${withUnit(Math.min(...yv), yAxis.unit)} to ${withUnit(Math.max(...yv), yAxis.unit)}.`
        : `${s.name}: no points drawn.`;
    }),
    ...marks.map((m) => `Mark at ${m.axis} = ${withUnit(m.value, m.axis === "x" ? xAxis.unit : yAxis.unit)}: ${m.label}.`),
  ]
    .filter(Boolean)
    .join(" ");

  // Direct labels at each series' last point, pushed apart so none overlap.
  const ends = directLabels
    ? drawn
        .filter((s) => s.pts.length)
        .map((s) => ({ s, y: sy(s.pts[s.pts.length - 1][1]) }))
        .sort((a, b) => a.y - b.y)
    : [];
  for (let i = 1; i < ends.length; i += 1) if (ends[i].y < ends[i - 1].y + 12) ends[i].y = ends[i - 1].y + 12;

  // X-mark labels on the band above the plot, alternating rows when close.
  const xMarks = marks.filter((m) => m.axis === "x" && inX(m.value)).sort((a, b) => a.value - b.value);
  let lastRight = -Infinity;
  let row = 0;
  const xMarkLabels = xMarks.map((m) => {
    const cx = sx(m.value);
    const w = m.label.length * CHAR_W;
    row = cx - w / 2 < lastRight + 6 ? 1 - row : 0;
    lastRight = cx + w / 2;
    return { ...m, cx, row };
  });

  const tip = (s, p) =>
    `${multi ? `${s.name}: ` : ""}${axisTitle(xAxis) || "x"} ${withUnit(p[0], xAxis.unit)}, ${axisTitle(yAxis) || "y"} ${withUnit(p[1], yAxis.unit)}`;
  const linePath = (pts) => pts.map((p, i) => `${i ? "L" : "M"}${sx(p[0]).toFixed(1)},${sy(p[1]).toFixed(1)}`).join(" ");

  const plot = drawn.map((s, si) => {
    const color = ink(s);
    const style = { "--series": color };
    if (!s.pts.length) return null;
    if (kind === "bar") {
      return h(
        "g",
        { key: `s-${si}`, className: "cm-xy-series", style },
        s.pts.map((p, i) => {
          const x = sx(p[0]) - barGroupW / 2 + si * (barW + (drawn.length > 1 ? 2 : 0));
          const y = sy(p[1]);
          return h("rect", {
            key: i,
            className: "cm-xy-bar",
            x,
            y: Math.min(y, baseY),
            width: barW,
            height: Math.max(1, Math.abs(baseY - y)),
            rx: Math.min(3, barW / 3),
            ...tipProps(tip(s, p)),
          });
        }),
      );
    }
    const showMarkers = kind === "scatter" || s.pts.length <= MAX_MARKERS;
    return h(
      "g",
      { key: `s-${si}`, className: `cm-xy-series cm-xy-${kind}`, style },
      kind === "area" && s.pts.length > 1
        ? h("path", {
            className: "cm-xy-area",
            d: `${linePath(s.pts)} L${sx(s.pts[s.pts.length - 1][0]).toFixed(1)},${baseY.toFixed(1)} L${sx(s.pts[0][0]).toFixed(1)},${baseY.toFixed(1)} Z`,
          })
        : null,
      kind !== "scatter" && s.pts.length > 1
        ? h("path", { className: "cm-xy-line", d: linePath(s.pts), strokeDasharray: dash(s) || undefined })
        : null,
      s.pts.map((p, i) =>
        h(
          "g",
          { key: i, ...tipProps(tip(s, p)) },
          // The hit target is bigger than the mark, and is the thing hovered.
          h("circle", { className: "cm-xy-hit", cx: sx(p[0]), cy: sy(p[1]), r: 7 }),
          showMarkers
            ? marker(shape(s), sx(p[0]), sy(p[1]), kind === "scatter" ? 4 : 3.25, { className: "cm-xy-dot" })
            : null,
        ),
      ),
    );
  });

  return h(
    "figure",
    { className: "cm-chart cm-xy", "data-block-id": blockId, ref },
    title ? h("figcaption", { className: "cm-chart-title" }, title) : null,
    multi
      ? h(
          "p",
          { className: "cm-xy-legend" },
          drawn.map((s, i) =>
            h(
              "span",
              { key: i, className: "cm-xy-legend-item", style: { "--series": ink(s) } },
              h(
                "svg",
                { width: 22, height: 10, viewBox: "0 0 22 10", "aria-hidden": "true" },
                kind === "bar"
                  ? h("rect", { className: "cm-xy-bar", x: 6, y: 0, width: 10, height: 10, rx: 2 })
                  : [
                      kind !== "scatter"
                        ? h("line", { key: "l", className: "cm-xy-line", x1: 0, x2: 22, y1: 5, y2: 5, strokeDasharray: dash(s) || undefined })
                        : null,
                      h(React.Fragment, { key: "m" }, marker(shape(s), 11, 5, 3.25, { className: "cm-xy-dot" })),
                    ],
              ),
              s.name,
            ),
          ),
        )
      : null,
    h(
      "svg",
      { width: W, height: H, viewBox: `0 0 ${W} ${H}`, role: "img", "aria-label": summary, focusable: "false" },
      // y grid and ticks
      yScale.ticks.map((t, i) =>
        h(
          "g",
          { key: `y${i}` },
          h("line", { x1: padL, x2: padL + plotW, y1: sy(t), y2: sy(t), className: "cm-chart-grid" }),
          h("text", { x: padL - 6, y: sy(t) + 3.5, textAnchor: "end", className: "cm-chart-tick" }, formatNumber(t)),
        ),
      ),
      // x ticks
      xScale.ticks.map((t, i) =>
        h(
          "g",
          { key: `x${i}` },
          h("line", { x1: sx(t), x2: sx(t), y1: padT + plotH, y2: padT + plotH + 4, className: "cm-chart-baseline" }),
          h("text", { x: sx(t), y: padT + plotH + 15, textAnchor: "middle", className: "cm-chart-tick" }, formatNumber(t)),
        ),
      ),
      h("line", { x1: padL, x2: padL + plotW, y1: baseY, y2: baseY, className: "cm-chart-baseline" }),
      h("line", { x1: padL, x2: padL, y1: padT, y2: padT + plotH, className: "cm-chart-baseline" }),
      plot,
      // reference marks, over the data so the line is never hidden
      marks
        .filter((m) => m.axis === "y" && inY(m.value))
        .map((m, i) =>
          h(
            "g",
            { key: `my${i}`, className: "cm-xy-mark", ...tipProps(`${m.label} (${axisTitle(yAxis) || "y"} = ${withUnit(m.value, yAxis.unit)})`) },
            h("line", { className: "cm-xy-mark-line", x1: padL, x2: padL + plotW, y1: sy(m.value), y2: sy(m.value) }),
            h("text", { className: "cm-xy-mark-label", x: padL + plotW - 4, y: sy(m.value) - 5, textAnchor: "end" }, m.label),
          ),
        ),
      xMarkLabels.map((m, i) =>
        h(
          "g",
          { key: `mx${i}`, className: "cm-xy-mark", ...tipProps(`${m.label} (${axisTitle(xAxis) || "x"} = ${withUnit(m.value, xAxis.unit)})`) },
          h("line", { className: "cm-xy-mark-line", x1: m.cx, x2: m.cx, y1: padT - 2, y2: padT + plotH }),
          h(
            "text",
            {
              className: "cm-xy-mark-label",
              x: Math.min(Math.max(m.cx, padL + (m.label.length * CHAR_W) / 2), W - (m.label.length * CHAR_W) / 2),
              y: padT - 6 - m.row * 13 + (m.row ? 0 : 0),
              textAnchor: "middle",
            },
            m.label,
          ),
        ),
      ),
      ends.map(({ s, y }, i) =>
        h(
          "text",
          { key: `d${i}`, className: "cm-xy-direct", x: padL + plotW + 6, y: y + 3.5, style: { "--series": ink(s) } },
          s.name,
        ),
      ),
      axisTitle(xAxis)
        ? h("text", { x: padL + plotW / 2, y: H - 4, textAnchor: "middle", className: "cm-chart-axis-title" }, axisTitle(xAxis))
        : null,
      axisTitle(yAxis)
        ? h(
            "text",
            { transform: `translate(11, ${padT + plotH / 2}) rotate(-90)`, textAnchor: "middle", className: "cm-chart-axis-title" },
            axisTitle(yAxis),
          )
        : null,
    ),
    allNotes.map((n, i) => h("p", { key: `n${i}`, className: "cm-diagram-warning" }, n)),
    drawn.some((s) => s.pts.length)
      ? h(
          "details",
          { className: "cm-xy-data" },
          h("summary", null, "Show the numbers"),
          h(
            "table",
            null,
            h(
              "thead",
              null,
              h("tr", null, multi ? h("th", null, "Series") : null, h("th", null, axisTitle(xAxis) || "x"), h("th", null, axisTitle(yAxis) || "y")),
            ),
            h(
              "tbody",
              null,
              drawn
                .flatMap((s) => s.pts.map((p) => ({ s, p })))
                .slice(0, MAX_TABLE_ROWS)
                .map(({ s, p }, i) =>
                  h("tr", { key: i }, multi ? h("td", null, s.name) : null, h("td", null, formatNumber(p[0])), h("td", null, formatNumber(p[1]))),
                ),
            ),
          ),
        )
      : null,
  );
}

export const Chart = defineComponent({
  name: "Chart",
  props: z.object({
    kind: z.enum(CHART_KINDS),
    x: axisSchema,
    y: axisSchema,
    series: z.array(ChartSeries.ref),
    marks: z.array(ChartMark.ref).optional(),
    title: z.string().optional(),
  }),
  description:
    'Measured numbers on two numeric axes, each with a label and a unit: `kind` is "line" (one quantity as another grows), "area" (the same, when the amount under the line matters), "bar" (one value at each of a few numeric x values) or "scatter" (separate measurements, to show spread or a relation). `x` and `y` are {label, unit?, min?, max?, log?}; `log` true puts that axis on a log scale. `series` holds one or more ChartSeries; `marks` holds ChartMark reference lines. Use it when x is a real number, not a category name.',
  component: ({ props, statementId }) => h(ChartFigure, { data: chartData(props), blockId: statementId }),
});
