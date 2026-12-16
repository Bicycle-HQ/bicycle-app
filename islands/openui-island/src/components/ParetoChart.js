import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";
import { CHAR_W, LINE_H, fitTwoLines } from "./diagram-text.js";
import { useChartWidth, finite, formatNumber, clipText } from "./chart-shared.js";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;

/**
 * Bars largest first, each with the running share of the total.
 *
 * A bar is one of the vital few when the share BEFORE it is still under the
 * threshold, so the bar that carries the total across the line is counted.
 * A threshold of 0 marks none. Labels and values pair up to the shorter of
 * the two arrays, and a value that is missing or negative ends the pairing,
 * which is what a half-streamed `values` array looks like.
 */
export function paretoRows(labels, values, threshold = 80) {
  const ls = Array.isArray(labels) ? labels : [];
  const vs = Array.isArray(values) ? values : [];
  const rows = [];
  for (let i = 0; i < Math.min(ls.length, vs.length); i += 1) {
    const value = finite(vs[i]);
    if (value === undefined || value < 0) break;
    rows.push({ label: String(ls[i] ?? ""), value, order: i });
  }
  rows.sort((a, b) => b.value - a.value || a.order - b.order);
  const total = rows.reduce((sum, r) => sum + r.value, 0);
  const limit = finite(threshold) ?? 80;
  let running = 0;
  return rows.map(({ label, value }) => {
    const before = total > 0 ? (running / total) * 100 : 0;
    running += value;
    const cumulativePct = total > 0 ? Math.round((running / total) * 1000) / 10 : 0;
    return { label, value, cumulativePct, vital: limit > 0 && before < limit };
  });
}

/** 1, 2 or 5 times a power of ten, at or above `max`. */
function niceMax(max) {
  if (!(max > 0)) return 1;
  const power = 10 ** Math.floor(Math.log10(max));
  for (const step of [1, 2, 2.5, 5, 10]) if (step * power >= max) return step * power;
  return 10 * power;
}

const ROTATE = 40;
const SIN = Math.sin((ROTATE * Math.PI) / 180);

function ParetoFigure({ labels, values, xLabel, yLabel, threshold, blockId }) {
  const ref = React.useRef(null);
  const width = useChartWidth(ref);
  const limit = finite(threshold) ?? 80;
  const rows = paretoRows(labels, values, limit);
  const n = Math.max(rows.length, 1);

  const padL = 34 + (yLabel ? 16 : 0);
  const padR = 36;
  const padT = 16;
  const plotW = Math.max(160, width - padL - padR);
  const plotH = Math.round(Math.min(280, Math.max(170, plotW * 0.5)));
  const band = plotW / n;
  const barW = Math.min(56, band * 0.7);

  // Category labels sit flat, on up to two lines, when every one fits its
  // band; otherwise all of them turn, so the row reads as one.
  const flat = rows.map((r) => fitTwoLines(r.label, CHAR_W, band - 6));
  const fitsFlat = flat.every((f) => f.width <= band - 2);
  const turned = rows.map((r) => clipText(r.label, 22));
  const labelH = fitsFlat
    ? Math.max(1, ...flat.map((f) => f.lines.length)) * LINE_H + 6
    : Math.max(0, ...turned.map((t) => t.length)) * 5.4 * SIN + 18;
  const H = Math.round(padT + plotH + labelH + (xLabel ? 18 : 4));
  const W = padL + plotW + padR;

  const top = niceMax(Math.max(0, ...rows.map((r) => r.value)));
  const plotBottom = padT + plotH;
  const yCount = (v) => plotBottom - (v / top) * plotH;
  const yPct = (p) => plotBottom - (p / 100) * plotH;
  const cx = (i) => padL + band * (i + 0.5);

  const line = rows.map((r, i) => `${i ? "L" : "M"}${cx(i).toFixed(1)},${yPct(r.cumulativePct).toFixed(1)}`).join(" ");
  const showThreshold = limit > 0 && limit <= 100 && rows.length > 0;
  const pctTicks = [0, 50, 100].filter((p) => !showThreshold || Math.abs(p - limit) >= 8);
  const vital = rows.filter((r) => r.vital);
  const total = rows.reduce((sum, r) => sum + r.value, 0);
  const showValues = band >= 26;

  // A value written above its bar would sit under the cumulative line where
  // the line climbs past it; there the value goes just inside the bar top.
  const valueInside = (i) => {
    const r = rows[i];
    const labelY = yCount(r.value) - 4;
    const half = (formatNumber(r.value).length * 6) / 2 + 2;
    const at = (x) => {
      if (x <= cx(0)) return yPct(rows[0].cumulativePct);
      const j = Math.min(rows.length - 1, Math.ceil((x - cx(0)) / band));
      const x0 = cx(j - 1);
      const t = (x - x0) / band;
      return yPct(rows[j - 1].cumulativePct) * (1 - t) + yPct(rows[j].cumulativePct) * t;
    };
    const tall = plotBottom - yCount(r.value) >= 18;
    return tall && [cx(i) - half, cx(i), cx(i) + half].some((x) => {
      const y = at(x);
      return y > labelY - 12 && y < labelY + 3;
    });
  };

  const summary = rows.length
    ? `${rows.map((r) => `${r.label}: ${formatNumber(r.value)} (${r.cumulativePct}% cumulative)`).join("; ")}.`
    : "No values yet.";
  const note =
    showThreshold && vital.length
      ? `The first ${vital.length} of ${rows.length} make up ${vital.at(-1).cumulativePct}% of the total (${formatNumber(
          vital.reduce((sum, r) => sum + r.value, 0),
        )} of ${formatNumber(total)}). The line is the running share; the dashed line marks ${limit}%.`
      : "Largest first. The line is the running share of the total.";

  return h(
    "figure",
    { className: "cm-chart cm-pareto", "data-block-id": blockId, ref },
    h(
      "svg",
      { width: W, height: H, viewBox: `0 0 ${W} ${H}`, role: "img", "aria-label": summary, focusable: "false" },
      h("title", null, summary),
      // left axis: counts, with a light rule at each tick
      [0, top / 2, top].map((v, i) =>
        h(
          "g",
          { key: `l${i}` },
          h("line", { x1: padL, x2: padL + plotW, y1: yCount(v), y2: yCount(v), className: i === 0 ? "cm-chart-baseline" : "cm-chart-grid" }),
          h("text", { x: padL - 6, y: yCount(v) + 3.5, textAnchor: "end", className: "cm-chart-tick" }, formatNumber(v)),
        ),
      ),
      // right axis: the running share
      pctTicks.map((p) =>
        h("text", { key: `r${p}`, x: padL + plotW + 6, y: yPct(p) + 3.5, className: "cm-chart-tick" }, `${p}%`),
      ),
      rows.map((r, i) =>
        h(
          "g",
          { key: `b${i}` },
          h("title", null, `${r.label}: ${formatNumber(r.value)}, ${r.cumulativePct}% cumulative${r.vital ? " (vital few)" : ""}`),
          h("rect", {
            x: cx(i) - barW / 2,
            y: yCount(r.value),
            width: barW,
            height: Math.max(0, plotBottom - yCount(r.value)),
            rx: 2,
            className: `cm-pareto-bar${r.vital ? " is-vital" : ""}`,
          }),
          showValues
            ? valueInside(i)
              ? h("text", { x: cx(i), y: yCount(r.value) + 12, textAnchor: "middle", className: `cm-pareto-value-inside${r.vital ? " is-vital" : ""}` }, formatNumber(r.value))
              : h("text", { x: cx(i), y: yCount(r.value) - 4, textAnchor: "middle", className: "cm-chart-tick" }, formatNumber(r.value))
            : null,
        ),
      ),
      showThreshold
        ? h(
            "g",
            null,
            h("line", { x1: padL, x2: padL + plotW, y1: yPct(limit), y2: yPct(limit), className: "cm-pareto-threshold" }),
            h("text", { x: padL + plotW + 6, y: yPct(limit) + 3.5, className: "cm-pareto-threshold-label" }, `${limit}%`),
          )
        : null,
      rows.length > 1 ? h("path", { d: line, className: "cm-pareto-line", fill: "none" }) : null,
      rows.map((r, i) => h("circle", { key: `d${i}`, cx: cx(i), cy: yPct(r.cumulativePct), r: 3, className: "cm-pareto-dot" })),
      // category labels
      rows.map((r, i) =>
        fitsFlat
          ? h(
              "text",
              { key: `t${i}`, x: cx(i), y: plotBottom + LINE_H, textAnchor: "middle", className: "cm-chart-category" },
              flat[i].lines.map((l, j) => h("tspan", { key: j, x: cx(i), dy: j ? LINE_H : 0 }, l)),
            )
          : h(
              "text",
              {
                key: `t${i}`,
                transform: `translate(${cx(i) + 3}, ${plotBottom + 10}) rotate(-${ROTATE})`,
                textAnchor: "end",
                className: "cm-chart-category",
              },
              turned[i],
            ),
      ),
      xLabel
        ? h("text", { x: padL + plotW / 2, y: H - 4, textAnchor: "middle", className: "cm-chart-axis-title" }, xLabel)
        : null,
      yLabel
        ? h(
            "text",
            { transform: `translate(12, ${padT + plotH / 2}) rotate(-90)`, textAnchor: "middle", className: "cm-chart-axis-title" },
            yLabel,
          )
        : null,
    ),
    rows.length ? h("p", { className: "cm-chart-note" }, note) : null,
  );
}

export const ParetoChart = defineComponent({
  name: "ParetoChart",
  props: z.object({
    labels: z.array(z.string()),
    values: z.array(z.number()),
    xLabel: z.string().optional(),
    yLabel: z.string().optional(),
    threshold: z.number().optional(),
  }),
  description:
    "Bars sorted largest first with a running cumulative % line on a 0-100% right axis, a dashed line at threshold (default 80; 0 hides it) and the bars inside it marked as the vital few. labels and values pair up in order; give them unsorted if you like. Use when the question is which few causes account for most of a total, such as defects by cause or revenue by customer.",
  component: ({ props, statementId }) =>
    h(ParetoFigure, {
      labels: props.labels,
      values: props.values,
      xLabel: props.xLabel ? String(props.xLabel) : "",
      yLabel: props.yLabel ? String(props.yLabel) : "",
      threshold: props.threshold,
      blockId: statementId,
    }),
});
