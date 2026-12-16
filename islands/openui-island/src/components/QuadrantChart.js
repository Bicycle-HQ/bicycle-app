import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";
import { CHAR_W, TITLE_CHAR_W, LINE_H } from "./diagram-text.js";
import { flattenOnce } from "./args.js";
import { useChartWidth, finite, clipText } from "./chart-shared.js";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;

/**
 * One item placed on a QuadrantChart. Read by its parent the way FlowNode is,
 * so it renders nothing on its own.
 */
export const QuadrantPoint = defineComponent({
  name: "QuadrantPoint",
  props: z.object({
    label: z.string(),
    x: z.number(),
    y: z.number(),
  }),
  description: "One item on a QuadrantChart: its label and its x and y values. Never used on its own — list it in QuadrantChart.",
  component: () => null,
});

/** A 0-100 scale is the common case: team estimates, scores, percentages. */
const onPercentScale = (values) => values.every((v) => v >= 0 && v <= 100);

function axisScale(values, given) {
  const percent = onPercentScale(values);
  let mid = finite(given);
  if (mid === undefined) {
    if (percent) mid = 50;
    else mid = (Math.min(...values) + Math.max(...values)) / 2;
  }
  if (percent && mid >= 0 && mid <= 100) return { mid, domain: [0, 100] };
  // Centred on the midpoint, so the midline sits in the middle of the plot and
  // the four regions are the same size.
  let half = Math.max(...values.map((v) => Math.abs(v - mid))) * 1.12;
  if (!(half > 0)) half = Math.max(Math.abs(mid) * 0.1, 1);
  return { mid, domain: [mid - half, mid + half] };
}

/**
 * Midpoints and domains for both axes. A midpoint the author gave wins;
 * otherwise it is 50 when every value on that axis lies in 0-100, and the
 * middle of the data range when not. No points at all is a 0-100 plot.
 */
export function quadrantScale(points, xMid, yMid) {
  const xs = [];
  const ys = [];
  for (const p of points ?? []) {
    const x = finite(p?.x);
    const y = finite(p?.y);
    if (x === undefined || y === undefined) continue;
    xs.push(x);
    ys.push(y);
  }
  const x = axisScale(xs, xMid);
  const y = axisScale(ys, yMid);
  return { xMid: x.mid, yMid: y.mid, xDomain: x.domain, yDomain: y.domain };
}

const overlap = (a, b) =>
  Math.max(0, Math.min(a.x + a.w, b.x + b.w) - Math.max(a.x, b.x)) *
  Math.max(0, Math.min(a.y + a.h, b.y + b.h) - Math.max(a.y, b.y));

/**
 * Put each dot's label beside it: right, left, above, below, then right and
 * left one line up or down. The first spot inside the plot that touches no
 * placed label, dot or corner name wins; failing that, the least-overlapping
 * one. Greedy and cheap, which is enough for the dozen points a 2x2 holds.
 */
export function placeLabels(dots, plot, obstacles = []) {
  const taken = [...obstacles, ...dots.map((d) => ({ x: d.cx - 5, y: d.cy - 5, w: 10, h: 10 }))];
  const placed = [];
  for (const d of dots) {
    const w = d.text.length * CHAR_W;
    const hgt = LINE_H;
    const spots = [
      { anchor: "start", x: d.cx + 8, y: d.cy - hgt / 2 },
      { anchor: "end", x: d.cx - 8 - w, y: d.cy - hgt / 2 },
      { anchor: "middle", x: d.cx - w / 2, y: d.cy - 7 - hgt },
      { anchor: "middle", x: d.cx - w / 2, y: d.cy + 7 },
      { anchor: "start", x: d.cx + 6, y: d.cy - 4 - hgt },
      { anchor: "start", x: d.cx + 6, y: d.cy + 4 },
      { anchor: "end", x: d.cx - 6 - w, y: d.cy - 4 - hgt },
      { anchor: "end", x: d.cx - 6 - w, y: d.cy + 4 },
    ];
    let best = null;
    for (const s of spots) {
      const box = { x: s.x, y: s.y, w, h: hgt };
      const outside =
        Math.max(0, plot.x - box.x) + Math.max(0, box.x + box.w - (plot.x + plot.w)) +
        Math.max(0, plot.y - box.y) + Math.max(0, box.y + box.h - (plot.y + plot.h));
      const cost = outside * 40 + taken.reduce((sum, t) => sum + overlap(box, t), 0);
      if (!best || cost < best.cost) best = { ...s, box, cost };
      if (cost <= 0) break;
    }
    taken.push(best.box);
    const textX = best.anchor === "start" ? best.box.x : best.anchor === "end" ? best.box.x + w : best.box.x + w / 2;
    placed.push({ ...d, anchor: best.anchor, tx: textX, ty: best.box.y + hgt - 3.5 });
  }
  return placed;
}

const CORNER_INSET = 8;

/** The 2x2 itself. Sized from the width of its own box. */
function QuadrantFigure({ xLabel, yLabel, quadrants, points, xMid, yMid, blockId }) {
  const ref = React.useRef(null);
  const width = useChartWidth(ref);

  const padL = 30;
  const padR = 6;
  const padT = 4;
  const padB = 28;
  const plotW = Math.max(160, width - padL - padR);
  const plotH = Math.round(Math.min(400, Math.max(220, plotW * 0.72)));
  const W = padL + plotW + padR;
  const H = padT + plotH + padB;
  const plot = { x: padL, y: padT, w: plotW, h: plotH };

  const scale = quadrantScale(points, xMid, yMid);
  const sx = (v) => plot.x + ((v - scale.xDomain[0]) / (scale.xDomain[1] - scale.xDomain[0])) * plot.w;
  const sy = (v) => plot.y + plot.h - ((v - scale.yDomain[0]) / (scale.yDomain[1] - scale.yDomain[0])) * plot.h;
  const midX = sx(scale.xMid);
  const midY = sy(scale.yMid);

  // Region order is the author's: top-left, top-right, bottom-left, bottom-right.
  const regions = [
    { x: plot.x, y: plot.y, w: midX - plot.x, h: midY - plot.y, tone: "a" },
    { x: midX, y: plot.y, w: plot.x + plot.w - midX, h: midY - plot.y, tone: "b" },
    { x: plot.x, y: midY, w: midX - plot.x, h: plot.y + plot.h - midY, tone: "b" },
    { x: midX, y: midY, w: plot.x + plot.w - midX, h: plot.y + plot.h - midY, tone: "a" },
  ];

  const corners = regions.map((r, i) => {
    const name = clipText(quadrants[i] ?? "", Math.max(6, Math.floor((r.w - CORNER_INSET * 2) / TITLE_CHAR_W)));
    const right = i % 2 === 1;
    const bottom = i >= 2;
    const tx = right ? r.x + r.w - CORNER_INSET : r.x + CORNER_INSET;
    const ty = bottom ? r.y + r.h - CORNER_INSET : r.y + CORNER_INSET + 9;
    const w = name.length * TITLE_CHAR_W;
    return { name, full: quadrants[i] ?? "", tx, ty, anchor: right ? "end" : "start", box: { x: right ? tx - w : tx, y: ty - 10, w, h: 13 } };
  });

  const maxChars = Math.max(10, Math.floor((plot.w * 0.62) / CHAR_W));
  const dots = points.map((p, i) => ({
    key: i,
    label: p.label,
    text: clipText(p.label, maxChars),
    x: p.x,
    y: p.y,
    cx: Math.min(plot.x + plot.w, Math.max(plot.x, sx(p.x))),
    cy: Math.min(plot.y + plot.h, Math.max(plot.y, sy(p.y))),
  }));
  // The midlines count as thin obstacles, so a label stays in its own region
  // when it can and crosses a line only when every spot inside is taken.
  const midlines = [
    { x: midX - 1, y: plot.y, w: 2, h: plot.h },
    { x: plot.x, y: midY - 1, w: plot.w, h: 2 },
  ];
  const placed = placeLabels(dots, plot, [...midlines, ...corners.filter((c) => c.name).map((c) => c.box)]);

  const summary =
    `${xLabel || "x"} against ${yLabel || "y"}, split at ${scale.xMid} and ${scale.yMid}. ` +
    points.map((p) => `${p.label}: ${p.x}, ${p.y}`).join("; ");

  const yMidAxis = plot.y + plot.h / 2;
  return h(
    "figure",
    { className: "cm-chart cm-quadrant", "data-block-id": blockId, ref },
    h(
      "svg",
      { width: W, height: H, viewBox: `0 0 ${W} ${H}`, role: "img", "aria-label": summary, focusable: "false" },
      h("title", null, summary),
      regions.map((r, i) =>
        h("rect", { key: `r${i}`, x: r.x, y: r.y, width: Math.max(0, r.w), height: Math.max(0, r.h), className: `cm-chart-region is-${r.tone}` }),
      ),
      h("rect", { x: plot.x + 0.5, y: plot.y + 0.5, width: plot.w - 1, height: plot.h - 1, className: "cm-chart-frame" }),
      h("line", { x1: midX, x2: midX, y1: plot.y, y2: plot.y + plot.h, className: "cm-chart-midline" }),
      h("line", { x1: plot.x, x2: plot.x + plot.w, y1: midY, y2: midY, className: "cm-chart-midline" }),
      corners.map((c, i) =>
        c.name
          ? h("text", { key: `c${i}`, x: c.tx, y: c.ty, textAnchor: c.anchor, className: "cm-chart-corner" }, c.name, c.name !== c.full ? h("title", null, c.full) : null)
          : null,
      ),
      placed.map((d) =>
        h(
          "g",
          { key: `p${d.key}`, className: "cm-chart-point" },
          h("title", null, `${d.label}: ${d.x}, ${d.y}`),
          h("circle", { cx: d.cx, cy: d.cy, r: 4.5, className: "cm-chart-dot" }),
          d.text ? h("text", { x: d.tx, y: d.ty, textAnchor: d.anchor, className: "cm-chart-point-label" }, d.text) : null,
        ),
      ),
      // x axis: low at the left end, the name with its arrow in the middle, high at the right.
      h("text", { x: plot.x, y: H - 10, className: "cm-chart-axis-end" }, "low"),
      h("text", { x: plot.x + plot.w / 2, y: H - 10, textAnchor: "middle", className: "cm-chart-axis-title" }, xLabel ? `${xLabel} →` : ""),
      h("text", { x: plot.x + plot.w, y: H - 10, textAnchor: "end", className: "cm-chart-axis-end" }, "high"),
      // y axis, turned to read bottom to top.
      h(
        "g",
        { transform: `translate(${padL - 10}, 0) rotate(-90)` },
        h("text", { x: -(plot.y + plot.h), y: 0, className: "cm-chart-axis-end" }, "low"),
        h("text", { x: -yMidAxis, y: 0, textAnchor: "middle", className: "cm-chart-axis-title" }, yLabel ? `${yLabel} →` : ""),
        h("text", { x: -plot.y, y: 0, textAnchor: "end", className: "cm-chart-axis-end" }, "high"),
      ),
    ),
  );
}

/** Points that have arrived whole enough to place. */
function readPoints(value) {
  return flattenOnce(value)
    .items.map((p) => p?.props ?? p ?? {})
    .map((p) => ({ label: String(p.label ?? ""), x: finite(p.x), y: finite(p.y) }))
    .filter((p) => p.x !== undefined && p.y !== undefined);
}

export const QuadrantChart = defineComponent({
  name: "QuadrantChart",
  props: z.object({
    xLabel: z.string(),
    yLabel: z.string(),
    quadrants: z.array(z.string()),
    points: z.array(QuadrantPoint.ref),
    xMid: z.number().optional(),
    yMid: z.number().optional(),
  }),
  description:
    "A 2x2 matrix: items placed by two scores, split into four named regions. quadrants names the four regions in the order top-left, top-right, bottom-left, bottom-right. xMid and yMid are where the split falls; leave them off and it falls at 50 on a 0-100 scale, otherwise at the middle of the data. Use for 2x2 prioritisation such as effort vs impact, urgent vs important, risk vs reward.",
  component: ({ props, statementId }) =>
    h(QuadrantFigure, {
      xLabel: String(props.xLabel ?? ""),
      yLabel: String(props.yLabel ?? ""),
      quadrants: (Array.isArray(props.quadrants) ? props.quadrants : []).map((q) => String(q ?? "")),
      points: readPoints(props.points),
      xMid: props.xMid,
      yMid: props.yMid,
      blockId: statementId,
    }),
});
