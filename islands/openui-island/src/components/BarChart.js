import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { openuiChatLibrary } from "@openuidev/react-ui/genui-lib";
import { z } from "zod/v4";
import { CHAR_W, LINE_H } from "./diagram-text.js";
import { useChartWidth, finite, niceTicks } from "./chart-shared.js";
import { SERIES_INK } from "./Chart.js";
import { flattenOnce } from "./args.js";
import { tipProps } from "../tooltip.js";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;

/*
 * BarChart and HorizontalBarChart, re-defined for Canvas with the stock props, drawing their own
 * SVG as Chart.js and ParetoChart.js do:
 *
 * - Orientation comes from the labels: ordered labels (times, dates, steps, ranges) are columns unless they cannot fit;
 *   other labels are a ranked horizontal list, largest first. HorizontalBarChart is always horizontal.
 * - Category labels are always outside the plot.
 * - Every bar carries its value at its end, in a unit chosen from the magnitude (29876 ms is 29.9 s); the data table keeps the values as written.
 * - A single series has no legend. The category axis title is drawn only for bare-number labels.
 * - `counts` gives the samples behind each label; a bar on fewer than SMALL_SAMPLE is lighter and says its n.
 *
 * Marks follow the dataviz skill: bars at most 24 px thick, a 4 px rounded data end, 2 px gaps, no
 * stroke, text in text inks. Every colour is a theme token.
 */

/**
 * With fewer samples than this, a percentile or mean is not stable: the bar is lighter and shows
 * its n. The author prompt says the same number.
 */
export const SMALL_SAMPLE = 20;

const BAR_MAX = 24;
const RADIUS = 4;
const GAP = 2;
const VALUE_CHAR_W = 5.9; // 10 px numbers
const NOTE_CHAR_W = 5.4; // 9.5 px "n=4"
const OTHER_INK = "var(--openui-text-neutral-secondary)";

// ── label width ────────────────────────────────────────────────────────────

// A CJK, Hangul, full-width or emoji character is about twice as wide as a
// Latin letter, so it counts as two when a label is measured.
const WIDE = /[\u1100-\u115f\u2e80-\ua4cf\uac00-\ud7a3\uf900-\ufaff\ufe30-\ufe4f\uff00-\uff60\uffe0-\uffe6\u{1f300}-\u{1faff}\u{20000}-\u{3fffd}]/u;

/** The width of a label in Latin character widths. */
export function textUnits(text) {
  let n = 0;
  for (const ch of String(text ?? "")) n += WIDE.test(ch) ? 2 : 1;
  return n;
}

const widthOf = (text) => textUnits(text) * CHAR_W;

/** Cut a label to `maxUnits` character widths, ending in an ellipsis when cut. */
function clipUnits(text, maxUnits) {
  const s = String(text ?? "");
  if (textUnits(s) <= maxUnits) return s;
  let out = "";
  let used = 0;
  for (const ch of s) {
    const w = WIDE.test(ch) ? 2 : 1;
    if (used + w > Math.max(1, maxUnits - 1)) break;
    out += ch;
    used += w;
  }
  return `${out.trimEnd()}…`;
}

/**
 * A label on at most two lines, split between words where the two lines are
 * most even. Text with no spaces and wide characters (CJK) may split between
 * any two characters. Returns the lines and the width of the wider one.
 */
function fitLabel(text, targetW) {
  const s = String(text ?? "").trim();
  if (!s) return { lines: [], width: 0 };
  const full = widthOf(s);
  if (full <= targetW) return { lines: [s], width: full };
  const words = s.split(/\s+/);
  const chars = [...s];
  const pieces = words.length > 1 ? words : chars.some((ch) => WIDE.test(ch)) ? chars : null;
  if (!pieces) return { lines: [s], width: full };
  const sep = words.length > 1 ? " " : "";
  let best = null;
  for (let i = 1; i < pieces.length; i += 1) {
    const first = pieces.slice(0, i).join(sep);
    const second = pieces.slice(i).join(sep);
    const width = Math.max(widthOf(first), widthOf(second));
    if (!best || width < best.width) best = { lines: [first, second], width };
  }
  return best;
}

const Series = openuiChatLibrary.components.Series;

// ── units ──────────────────────────────────────────────────────────────────

const TIME = {
  ns: 1e-9, "µs": 1e-6, us: 1e-6, ms: 1e-3,
  s: 1, sec: 1, secs: 1, second: 1, seconds: 1,
  min: 60, mins: 60, minute: 60, minutes: 60,
  h: 3600, hr: 3600, hrs: 3600, hour: 3600, hours: 3600,
};
const TIME_STEPS = [["ns", 1e-9], ["µs", 1e-6], ["ms", 1e-3], ["s", 1], ["min", 60], ["h", 3600]];
// Seconds stay seconds up to two minutes, minutes up to two hours.
const TIME_FROM = { ns: 0, "µs": 1e-6, ms: 1e-3, s: 1, min: 120, h: 7200 };

// No bare "b": a title such as "Ward (B)" names a group, not bytes.
const SIZE = { byte: 1, bytes: 1, kb: 1e3, mb: 1e6, gb: 1e9, tb: 1e12 };
const SIZE_STEPS = [["B", 1], ["KB", 1e3], ["MB", 1e6], ["GB", 1e9], ["TB", 1e12]];
const BINARY = { kib: 1024, mib: 1024 ** 2, gib: 1024 ** 3, tib: 1024 ** 4 };
const BINARY_STEPS = [["B", 1], ["KiB", 1024], ["MiB", 1024 ** 2], ["GiB", 1024 ** 3], ["TiB", 1024 ** 4]];

/** The unit a title names: the text in its last brackets, or the whole title when that is a unit. */
export function unitOf(title) {
  const s = String(title ?? "").trim();
  const bracket = /\(([^()]+)\)\s*$/.exec(s);
  const unit = (bracket ? bracket[1] : s).trim();
  const key = unit.toLowerCase();
  if (unit === "%" || (!bracket && unit.startsWith("%"))) return { unit: "%", kind: "percent", factor: 1, inBrackets: Boolean(bracket) };
  if (TIME[key] !== undefined && (bracket || key.length <= 7)) return { unit, kind: "time", factor: TIME[key], inBrackets: Boolean(bracket) };
  if (BINARY[key] !== undefined) return { unit, kind: "binary", factor: BINARY[key], inBrackets: Boolean(bracket) };
  if (SIZE[key] !== undefined && (bracket || key.length <= 5)) return { unit, kind: "size", factor: SIZE[key], inBrackets: Boolean(bracket) };
  return { unit: bracket ? unit : "", kind: "other", factor: 1, inBrackets: Boolean(bracket) };
}

/**
 * The unit values are written in, chosen from the largest magnitude: a time
 * or a size moves to the unit where that magnitude reads at a glance. Other
 * units keep the number and say the unit only in the title.
 */
export function displayUnit(parsed, maxAbs) {
  const m = Math.abs(maxAbs) * parsed.factor;
  if (m === 0 && parsed.kind !== "percent") return { unit: parsed.unit, scale: 1, suffix: parsed.kind === "other" ? "" : ` ${parsed.unit}` };
  if (parsed.kind === "time") {
    let pick = TIME_STEPS[0];
    for (const step of TIME_STEPS) if (m >= TIME_FROM[step[0]]) pick = step;
    return { unit: pick[0], scale: parsed.factor / pick[1], suffix: ` ${pick[0]}` };
  }
  if (parsed.kind === "size" || parsed.kind === "binary") {
    const steps = parsed.kind === "size" ? SIZE_STEPS : BINARY_STEPS;
    let pick = steps[0];
    for (const step of steps) if (m >= step[1]) pick = step;
    return { unit: pick[0], scale: parsed.factor / pick[1], suffix: ` ${pick[0]}` };
  }
  if (parsed.kind === "percent") return { unit: "%", scale: 1, suffix: "%" };
  return { unit: parsed.unit, scale: 1, suffix: "" };
}

/**
 * "29.9", "4.1", "0.42", "12.3K": a value short enough for a bar end, with
 * about `sig` significant digits. A value that is not zero never prints as
 * zero; a whole part longer than `sig` digits is kept whole.
 */
export function formatValue(value, sig = 3) {
  const n = Number(value);
  if (!Number.isFinite(n)) return "";
  const a = Math.abs(n);
  if (a >= 10000) return new Intl.NumberFormat("en", { notation: "compact", maximumSignificantDigits: Math.max(3, sig) }).format(n);
  if (a >= 10 ** sig) return new Intl.NumberFormat("en", { maximumFractionDigits: 0 }).format(n);
  return new Intl.NumberFormat("en", { maximumSignificantDigits: sig }).format(n);
}

/**
 * The significant digits a chart needs: 3, or more (up to 6) when 3 would
 * print two different values the same (99.95 % and 99.99 % as "100%").
 */
export function digitsFor(values) {
  const distinct = [...new Set(values.filter((v) => Number.isFinite(v)))];
  for (let sig = 3; sig < 6; sig += 1) {
    if (new Set(distinct.map((v) => formatValue(v, sig))).size === distinct.length) return sig;
  }
  return 6;
}

/**
 * The unit one small value is written in. A time or a size under 0.1 of
 * the chart's unit moves down to the first unit where it reads 0.1 or more:
 * 0.4 ms beside 29.9 s is "0.4 ms", not "0.000 s".
 */
export function ownUnit(parsed, value, shown) {
  if (parsed.kind !== "time" && parsed.kind !== "size" && parsed.kind !== "binary") return shown;
  if (value === 0 || Math.abs(value * shown.scale) >= 0.1) return shown;
  const steps = parsed.kind === "time" ? TIME_STEPS : parsed.kind === "size" ? SIZE_STEPS : BINARY_STEPS;
  let i = steps.findIndex((step) => step[0] === shown.unit);
  if (i < 0) return shown;
  const base = Math.abs(value) * parsed.factor;
  while (i > 0 && base / steps[i][1] < 0.1) i -= 1;
  return { unit: steps[i][0], scale: parsed.factor / steps[i][1], suffix: ` ${steps[i][0]}` };
}

/** A value as written in the "Show the numbers" table: every digit kept. */
const exact = (v) => new Intl.NumberFormat("en", { maximumFractionDigits: 6 }).format(v);

// ── order ──────────────────────────────────────────────────────────────────

const ORDERED = [
  /^(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?(\s+'?\d{1,4})?(,?\s+\d{2,4})?$/i,
  /^\d{1,2}\s+(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?(\s+\d{2,4})?$/i,
  /^(mon|tue|tues|wed|thu|thur|thurs|fri|sat|sun)[a-z]*\.?$/i,
  /^(q[1-4]|h[12])(\s*'?\d{2,4})?$/i,
  /^(fy\s*)?\d{4}(\s*(q[1-4]|h[12]))?$/i,
  /^\d{1,4}[-/.]\d{1,2}([-/.]\d{1,4})?$/,
  /^\d{1,2}(:\d{2}){1,2}(\s*[ap]\.?m\.?)?$/i,
  /^\d{1,2}\s*[ap]\.?m\.?$/i,
  /^(week|wk|day|month|year|sprint|step|stage|phase|round|run|release|version|v|iteration|epoch|batch|attempt|try|lesson|chapter|part)\s*#?\d+/i,
  /^#?\d+[.):]\s/,
  /^[<>≤≥~]?\s*[-+]?\d[\d,.]*\s*[a-zµ%]*\s*([-–—]|to)\s*[-+]?\d/i,
  /^[<>≤≥]\s*\d/,
  /^[-+]?\d[\d,.]*\s*[a-zµ%+]*$/i,
];

const NUMBER_WORDS = "one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth";
const STEP_WORD = new RegExp(`^(week|day|month|year|sprint|step|stage|phase|round|run|release|version|iteration|attempt|lesson|chapter|part|level|tier)\\s+(${NUMBER_WORDS})$`, "i");
// A percentile list may end in its summary values: p50, p90, p99, max.
const PERCENTILE = /^p\d+(\.\d+)?$/i;
const PERCENTILE_EXTRA = /^(min|max|mean|avg|average|median)$/i;

// Word sets whose members have an order of their own. Every label must
// belong to one set.
const ORDINAL_SETS = [
  ["none", "very low", "low", "medium", "moderate", "mid", "high", "very high", "critical"],
  ["xs", "extra small", "small", "s", "medium", "m", "large", "l", "xl", "extra large", "xxl"],
  ["tiny", "small", "medium", "large", "huge"],
  ["before", "during", "after"],
  ["pre", "post"],
  ["first", "second", "third", "fourth", "fifth", "last"],
  ["never", "rarely", "sometimes", "often", "always"],
  ["strongly disagree", "disagree", "neutral", "agree", "strongly agree"],
  ["poor", "fair", "good", "very good", "excellent"],
  ["morning", "afternoon", "evening", "night"],
  ["beginner", "intermediate", "advanced", "expert"],
  ["cold", "warm", "hot"],
  ["slow", "medium", "fast"],
];

/** True when the labels are words of one ordered set, or a percentile list. */
function namedOrder(ls) {
  if (ls.every((l) => PERCENTILE.test(l) || PERCENTILE_EXTRA.test(l)) && ls.some((l) => PERCENTILE.test(l))) return true;
  if (ls.every((l) => STEP_WORD.test(l))) return true;
  const low = ls.map((l) => l.toLowerCase().replace(/\s+/g, " "));
  return ORDINAL_SETS.some((set) => low.every((l) => set.includes(l)));
}

/**
 * True when every label is a time, a date, a numbered step, a number, a
 * percentile or a word of an ordered set (low, medium, high): an order to
 * keep.
 */
export function keepsOrder(labels) {
  const ls = labels.map((l) => String(l).trim()).filter(Boolean);
  if (ls.length < 2) return false;
  return ls.every((l) => ORDERED.some((re) => re.test(l))) || namedOrder(ls);
}

/** Three labels or fewer are read at a glance: they stay in the author's order. */
export const SORT_FROM = 4;

const bareNumbers = (labels) => labels.length > 0 && labels.every((l) => /^[-+]?\d[\d,.]*$/.test(String(l).trim()));

// ── data ───────────────────────────────────────────────────────────────────

/**
 * The parsed parts of a BarChart's props: categories, series, counts, the
 * two titles, and notes for anything not drawn. Accepts the stock forms:
 * `series` as Series(category, values) elements, or as rows of a table
 * whose first cell is the label (with `labels` then the column names).
 */
export function barData(props, horizontalStock = false) {
  const p = props ?? {};
  const notes = [];
  let labels = (Array.isArray(p.labels) ? p.labels : []).map((l) => String(l ?? ""));
  const raw = flattenOnce(p.series).items;
  let series = [];
  if (raw.length && Array.isArray(raw[0])) {
    const names = labels.slice(1);
    labels = raw.map((row) => String(row?.[0] ?? ""));
    series = names.map((name, si) => ({ name, values: raw.map((row) => finite(row?.[si + 1])), slot: si }));
  } else {
    raw.forEach((s, si) => {
      const sp = s?.props ?? s ?? {};
      const name = String(sp.category ?? sp.name ?? `Series ${si + 1}`);
      const vals = Array.isArray(sp.values) ? sp.values : [];
      let bad = 0;
      const values = labels.map((_, i) => {
        if (i >= vals.length) return undefined; // not written yet, or left off
        const v = finite(vals[i]);
        if (v === undefined && vals[i] !== null) bad += 1;
        return v;
      });
      if (bad) notes.push(`${name}: ${bad} value${bad === 1 ? " is" : "s are"} not a number and not drawn`);
      series.push({ name, values, slot: si });
    });
  }
  // counts is used only when it has one item per label and each item is a
  // number or null; any other counts may belong to other labels, so the
  // chart marks no n at all.
  const countsOk =
    Array.isArray(p.counts) &&
    p.counts.length === labels.length &&
    p.counts.every((c) => c === null || (typeof c === "number" && Number.isFinite(c)));
  const counts = labels.map((_, i) => {
    const n = countsOk ? finite(p.counts[i]) : undefined;
    return n !== undefined && n >= 0 ? Math.round(n) : undefined;
  });

  // Which title is the measure. The stock BarChart has the category on x
  // and the measure on y; the stock HorizontalBarChart the other way round.
  // Authors mix them, so a title that names a unit is taken as the measure.
  const x = String(p.xLabel ?? "").trim();
  const y = String(p.yLabel ?? "").trim();
  let measure = horizontalStock ? x : y;
  let category = horizontalStock ? y : x;
  if (!looksLikeMeasure(measure) && looksLikeMeasure(category)) [measure, category] = [category, measure];
  // A legacy island names the measure only in its one series ("p99 latency (ms)"); that name is the
  // title and gives the unit.
  if (!measure && series.length === 1 && !/^Series \d+$/.test(series[0].name)) measure = series[0].name.trim();

  return { labels, series, counts, measure, category, variant: p.variant === "stacked" ? "stacked" : "grouped", notes };
}

/** A title that names a unit: "(ms)" at its end, a currency sign, a leading "%", or a bare unit. */
function looksLikeMeasure(title) {
  const t = String(title ?? "").trim();
  if (!t) return false;
  const u = unitOf(t);
  return u.inBrackets || u.kind !== "other" || /[$€£₹¥]/.test(t);
}

/** One row per category, in drawing order, with its values and totals. */
export function barRows(data, sort) {
  const rows = data.labels.map((label, i) => {
    const values = data.series.map((s) => s.values[i]);
    const pos = values.reduce((a, v) => a + (v > 0 ? v : 0), 0);
    const neg = values.reduce((a, v) => a + (v < 0 ? v : 0), 0);
    return { label, i, values, n: data.counts[i], total: pos + neg, pos, neg };
  });
  if (sort) rows.sort((a, b) => b.total - a.total || a.i - b.i);
  return rows;
}

// ── marks ──────────────────────────────────────────────────────────────────

/** A bar from the baseline to its data end, round only at the data end. */
function barPath(x0, x1, y0, y1, horizontal) {
  // (x0, y0) is the baseline corner side; the data end is x1 (horizontal) or y1 (vertical).
  if (horizontal) {
    const left = Math.min(x0, x1);
    const right = Math.max(x0, x1);
    const w = right - left;
    const t = y1 - y0;
    const r = Math.max(0, Math.min(RADIUS, w / 2, t / 2));
    if (x1 >= x0) {
      return `M${left},${y0}H${right - r}Q${right},${y0} ${right},${y0 + r}V${y1 - r}Q${right},${y1} ${right - r},${y1}H${left}Z`;
    }
    return `M${right},${y0}H${left + r}Q${left},${y0} ${left},${y0 + r}V${y1 - r}Q${left},${y1} ${left + r},${y1}H${right}Z`;
  }
  const top = Math.min(y0, y1);
  const bottom = Math.max(y0, y1);
  const hgt = bottom - top;
  const w = x1 - x0;
  const r = Math.max(0, Math.min(RADIUS, hgt / 2, w / 2));
  if (y1 <= y0) {
    return `M${x0},${bottom}V${top + r}Q${x0},${top} ${x0 + r},${top}H${x1 - r}Q${x1},${top} ${x1},${top + r}V${bottom}Z`;
  }
  return `M${x0},${top}V${bottom - r}Q${x0},${bottom} ${x0 + r},${bottom}H${x1 - r}Q${x1},${bottom} ${x1},${bottom - r}V${top}Z`;
}

const ink = (s) => (s.slot < SERIES_INK.length ? SERIES_INK[s.slot] : OTHER_INK);
const small = (n) => n !== undefined && n < SMALL_SAMPLE;
// A small n is a lighter bar when there is one series. With more series a
// lighter bar reads as another series, so the bar keeps its series fill
// and gets a dashed outline.
const smallClass = (n, k) => (small(n) ? (k > 1 ? " is-small-n is-multi" : " is-small-n") : "");

// ── figure ─────────────────────────────────────────────────────────────────

function BarFigure({ data, horizontalStock, blockId }) {
  const ref = React.useRef(null);
  const width = useChartWidth(ref);
  const { series, variant } = data;
  const multi = series.length > 1;
  const stacked = variant === "stacked" && multi;
  const ordered = keepsOrder(data.labels);
  const hasCounts = data.counts.some((n) => n !== undefined);

  const all = series.flatMap((s) => s.values).filter((v) => v !== undefined);
  const parsed = unitOf(data.measure);
  const probeRows = barRows(data, false);
  const maxAbs = Math.max(0, ...(stacked ? probeRows.flatMap((r) => [r.pos, -r.neg]) : all.map(Math.abs)));
  const shown = displayUnit(parsed, maxAbs);
  const sig = digitsFor(all.map((v) => v * shown.scale));
  const say = (v) => {
    const u = ownUnit(parsed, v, shown);
    return `${formatValue(v * u.scale, sig)}${u.suffix}`;
  };
  // The title says the unit the values are written in.
  const converted = shown.unit && shown.unit !== parsed.unit && parsed.kind !== "other" && parsed.kind !== "percent";
  const measureTitle = !converted
    ? data.measure
    : parsed.inBrackets
      ? data.measure.replace(/\(([^()]+)\)\s*$/, `(${shown.unit})`)
      : shown.unit;
  const nText = (n) => (n === undefined ? "" : `n=${n}`);

  // Columns only for labels with an order to keep, and only when they fit.
  const n = Math.max(1, data.labels.length);
  // Measured with room kept for value ticks, so a label that fits here
  // also fits when the columns carry ticks.
  const colPlotW = Math.max(120, width - 56);
  const band = colPlotW / n;
  const colLabels = data.labels.map((l) => fitLabel(l, Math.max(8, band - 6)));
  const allFit = colLabels.every((f) => f.width <= band - 4);
  const longest = Math.max(0, ...data.labels.map(widthOf));
  const thinTo = allFit ? 1 : Math.ceil((longest + 10) / Math.max(1, band));
  const horizontal = horizontalStock || !ordered || (!allFit && (n <= 8 || thinTo > n / 2));
  const rows = barRows(data, horizontal && !ordered && n >= SORT_FROM);

  const valueOf = (r, s) => r.values[s.slot];
  const valueLabel = (v) => (v === undefined ? "" : say(v));
  const endLabel = (r) => (stacked ? say(r.total) : "");

  const summaryParts = rows.map((r) => {
    const vals = series
      .map((s) => (valueOf(r, s) === undefined ? null : `${multi ? `${s.name} ` : ""}${say(valueOf(r, s))}`))
      .filter(Boolean)
      .join(", ");
    return `${r.label}: ${vals || "no value"}${r.n !== undefined ? ` (n=${r.n})` : ""}`;
  });
  const summary = `${measureTitle ? `${measureTitle}. ` : ""}${summaryParts.join("; ")}.`;
  const tip = (r) => summaryParts[rows.indexOf(r)];

  const legend = multi
    ? h(
        "p",
        { className: "cm-xy-legend" },
        series.map((s) =>
          h(
            "span",
            { key: s.slot, className: "cm-xy-legend-item" },
            h("svg", { width: 10, height: 10, viewBox: "0 0 10 10", "aria-hidden": "true" }, h("rect", { x: 0, y: 0, width: 10, height: 10, rx: 2, style: { fill: ink(s) } })),
            s.name,
          ),
        ),
      )
    : null;

  const svg = horizontal
    ? horizontalSvg({ rows, series, stacked, width, say, valueLabel, endLabel, nText, hasCounts, tip, summary, categoryTitle: bareNumbers(data.labels) ? data.category : "" })
    : columnSvg({ rows, series, stacked, width, say, valueLabel, endLabel, nText, tip, summary, colLabels, allFit, thinTo, categoryTitle: bareNumbers(data.labels) ? data.category : "" });

  const fewRows = rows.filter((r) => small(r.n));
  const notes = [...data.notes];

  return h(
    "figure",
    { className: "cm-chart cm-bars", "data-block-id": blockId, ref },
    measureTitle ? h("p", { className: "cm-bars-measure" }, measureTitle) : null,
    legend,
    svg,
    fewRows.length
      ? h(
          "p",
          { className: "cm-chart-note" },
          `${multi ? "Bars with a dashed outline" : "Lighter bars"} have fewer than ${SMALL_SAMPLE} samples. One more sample can move such a value a lot, so read it as one case, not a stable figure.`,
        )
      : null,
    notes.map((t, i) => h("p", { key: `n${i}`, className: "cm-diagram-warning" }, t)),
    rows.length && all.length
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
              h(
                "tr",
                null,
                h("th", null, data.category || ""),
                multi ? series.map((s) => h("th", { key: s.slot }, s.name)) : h("th", null, data.measure || series[0]?.name || ""),
                hasCounts ? h("th", null, "n") : null,
              ),
            ),
            h(
              "tbody",
              null,
              rows.map((r) =>
                h(
                  "tr",
                  { key: r.i },
                  h("td", { className: "cm-bars-data-label" }, r.label),
                  series.map((s) => h("td", { key: s.slot }, valueOf(r, s) === undefined ? "" : exact(valueOf(r, s)))),
                  hasCounts ? h("td", null, r.n === undefined ? "" : String(r.n)) : null,
                ),
              ),
            ),
          ),
        )
      : null,
  );
}

/** Value text at a bar end: the value, then its n in the secondary ink. */
function endText(key, x, y, anchor, value, nLabel) {
  return h(
    "text",
    { key, x, y, textAnchor: anchor, className: "cm-bars-value" },
    value,
    nLabel ? h("tspan", { className: "cm-bars-n", dx: value ? 5 : 0 }, nLabel) : null,
  );
}

const textW = (value, nLabel) => value.length * VALUE_CHAR_W + (nLabel ? 5 + nLabel.length * NOTE_CHAR_W : 0);

function horizontalSvg({ rows, series, stacked, width, valueLabel, endLabel, nText, tip, summary, categoryTitle }) {
  const k = series.length;
  const thick = stacked || k === 1 ? 16 : k === 2 ? 12 : 9;
  const groupT = stacked ? thick : k * thick + (k - 1) * GAP;

  // The label column: as wide as the longest label, at most 42 % of the
  // figure; a longer label goes on two lines, and a label still too long is
  // cut with an ellipsis (its row's tooltip has it in full).
  const maxCol = Math.max(80, width * 0.42);
  const labelLines = rows.map((r) => {
    const f = fitLabel(r.label, maxCol);
    const fit = f.lines.map((line) => clipUnits(line, Math.floor(maxCol / CHAR_W)));
    return fit.length ? fit : [""];
  });
  const labelW = Math.min(maxCol, Math.max(24, ...labelLines.flat().map(widthOf)));

  // Room for the longest end text on the side it is drawn.
  const ends = rows.map((r) => {
    if (stacked) {
      const w = textW(endLabel(r), nText(r.n));
      return r.pos > 0 || r.neg === 0 ? { pos: w, neg: 0 } : { pos: 0, neg: w };
    }
    let pos = 0;
    let neg = 0;
    series.forEach((s, si) => {
      const v = r.values[s.slot];
      if (v === undefined) return;
      const w = textW(valueLabel(v), si === k - 1 ? nText(r.n) : "");
      if (v < 0) neg = Math.max(neg, w);
      else pos = Math.max(pos, w);
    });
    if (series.every((s) => r.values[s.slot] === undefined)) pos = textW("", nText(r.n));
    return { pos, neg };
  });
  const hasNeg = rows.some((r) => r.values.some((v) => v < 0));
  const padRight = Math.max(...ends.map((e) => e.pos), 0) + 8;
  const padLeftNeg = hasNeg ? Math.max(...ends.map((e) => e.neg), 0) + 8 : 0;

  const headH = categoryTitle ? LINE_H + 4 : 0;
  const x0 = labelW + 10 + padLeftNeg;
  const plotW = Math.max(60, width - x0 - padRight);
  const W = x0 + plotW + padRight;

  const pitch = rows.map((_, i) => Math.max(groupT + 10, labelLines[i].length * LINE_H + 8));
  const tops = [];
  let yAt = 4 + headH;
  for (const p of pitch) {
    tops.push(yAt);
    yAt += p;
  }
  const H = Math.round(yAt + 4);

  const lo = Math.min(0, ...rows.map((r) => (stacked ? r.neg : Math.min(0, ...r.values.filter((v) => v !== undefined)))));
  const hi = Math.max(0, ...rows.map((r) => (stacked ? r.pos : Math.max(0, ...r.values.filter((v) => v !== undefined)))));
  const span = hi - lo || 1;
  const sx = (v) => x0 + ((v - lo) / span) * plotW;
  const zx = sx(0);
  // A value that is not zero keeps at least 2 px, so it is still a bar.
  const endX = (v) => {
    const x = sx(v);
    if (v === 0) return zx;
    return v > 0 ? Math.max(x, zx + 2) : Math.min(x, zx - 2);
  };

  return h(
    "svg",
    { width: W, height: H, viewBox: `0 0 ${W} ${H}`, role: "img", "aria-label": summary, focusable: "false" },
    categoryTitle ? h("text", { x: 0, y: 4 + LINE_H - 3, className: "cm-chart-axis-title" }, categoryTitle) : null,
    rows.map((r, ri) => {
      const top = tops[ri];
      const mid = top + pitch[ri] / 2;
      const gTop = mid - groupT / 2;
      const lines = labelLines[ri];
      const faint = smallClass(r.n, k);
      const marks = [];
      if (stacked) {
        let posAt = 0;
        let negAt = 0;
        const segs = series
          .map((s) => ({ s, v: r.values[s.slot] }))
          .filter((x) => x.v !== undefined && x.v !== 0)
          .map(({ s, v }) => {
            const from = v > 0 ? posAt : negAt;
            const to = from + v;
            if (v > 0) posAt = to;
            else negAt = to;
            return { s, from, to };
          });
        const lastPos = segs.filter((g) => g.to > 0).at(-1);
        const lastNeg = segs.filter((g) => g.to < 0).at(-1);
        segs.forEach((g, gi) => {
          const outer = g === lastPos || g === lastNeg;
          let a = sx(g.from);
          let b = sx(g.to);
          // the 2 px surface gap between touching segments
          if (g.from !== 0) a += g.to > 0 ? GAP / 2 : -GAP / 2;
          if (!outer) b -= g.to > 0 ? GAP / 2 : -GAP / 2;
          if (Math.abs(b - a) < 1) b = a + (g.to > 0 ? 1 : -1);
          marks.push(
            outer
              ? h("path", { key: `s${gi}`, className: `cm-bars-bar${faint}`, style: { "--series": ink(g.s) }, d: barPath(a, b, gTop, gTop + thick, true) })
              : h("rect", { key: `s${gi}`, className: `cm-bars-bar${faint}`, style: { "--series": ink(g.s) }, x: Math.min(a, b), y: gTop, width: Math.abs(b - a), height: thick }),
          );
        });
        const total = endLabel(r);
        const endPos = r.pos > 0 || r.neg === 0;
        const ex = endPos ? Math.max(endX(r.pos), zx) + 5 : endX(r.neg) - 5;
        marks.push(endText("t", ex, mid + 3.5, endPos ? "start" : "end", total, nText(r.n)));
      } else {
        series.forEach((s, si) => {
          const v = r.values[s.slot];
          const y0 = gTop + si * (thick + GAP);
          const last = si === series.length - 1;
          if (v === undefined) {
            if (last && r.n !== undefined) marks.push(endText(`t${si}`, zx + 5, y0 + thick / 2 + 3.5, "start", "", nText(r.n)));
            return;
          }
          const x1 = endX(v);
          if (v !== 0) {
            marks.push(h("path", { key: `b${si}`, className: `cm-bars-bar${faint}`, style: { "--series": ink(s) }, d: barPath(zx, x1, y0, y0 + thick, true) }));
          }
          const neg = v < 0;
          marks.push(endText(`t${si}`, neg ? x1 - 5 : x1 + 5, y0 + thick / 2 + 3.5, neg ? "end" : "start", valueLabel(v), last ? nText(r.n) : ""));
        });
      }
      const labelY = mid - ((lines.length - 1) * LINE_H) / 2 + 3.5;
      return h(
        "g",
        { key: r.i, className: "cm-bars-row", ...tipProps(tip(r)) },
        // The hit target is the whole row, bigger than the mark.
        h("rect", { className: "cm-bars-hit", x: 0, y: top, width: W, height: pitch[ri] }),
        h(
          "text",
          { x: labelW, y: labelY, textAnchor: "end", className: "cm-chart-category" },
          lines.map((line, j) => h("tspan", { key: j, x: labelW, dy: j ? LINE_H : 0 }, line)),
        ),
        marks,
      );
    }),
    h("line", { x1: zx, x2: zx, y1: 4 + headH, y2: H - 4, className: "cm-chart-baseline" }),
  );
}

function columnSvg({ rows, series, stacked, width, say, valueLabel, endLabel, nText, tip, summary, colLabels, allFit, thinTo, categoryTitle }) {
  const k = series.length;
  const n = Math.max(1, rows.length);
  const plotW = Math.max(120, width - 8);
  const x0 = 4;
  const band = plotW / n;
  const groupW = Math.min(stacked || k === 1 ? BAR_MAX : k * BAR_MAX + (k - 1) * GAP, band * 0.72);
  const barW = stacked ? groupW : Math.max(1, (groupW - (k - 1) * GAP) / k);

  // A value on every column when every value fits over its own column;
  // otherwise value ticks on the left carry them and only the largest is
  // written.
  const perBar = stacked ? 1 : k;
  const fits = rows.every((r) => {
    if (stacked) return textW(endLabel(r), "") <= band - 2;
    return series.every((s) => r.values[s.slot] === undefined || textW(valueLabel(r.values[s.slot]), "") <= Math.max(barW + GAP, band / perBar) - 1);
  });
  const nFits = rows.every((r) => r.n === undefined || textW("", nText(r.n)) <= band - 2);

  const vals = rows.flatMap((r) => (stacked ? [r.pos, r.neg] : r.values.filter((v) => v !== undefined)));
  const lo0 = Math.min(0, ...vals);
  const hi0 = Math.max(0, ...vals);
  const ticks = fits ? null : niceTicks(lo0, hi0, 4);
  const lo = ticks ? ticks.lo : lo0;
  const hi = ticks ? ticks.hi : hi0;
  const tickW = ticks ? Math.max(...ticks.ticks.map((t) => say(t).length * VALUE_CHAR_W)) + 8 : 0;
  const left = x0 + tickW;
  const innerW = Math.max(100, plotW - tickW);
  const b = innerW / n;
  const gW = Math.min(groupW, b * 0.72);
  const bW = stacked ? gW : Math.max(1, (gW - (k - 1) * GAP) / k);

  const padT = 18 + (nFits && rows.some((r) => r.n !== undefined) ? 12 : 0);
  const plotH = Math.round(Math.min(260, Math.max(150, innerW * 0.45)));
  const labelLinesN = allFit ? Math.max(1, ...colLabels.map((f) => f.lines.length)) : 1;
  const labelH = labelLinesN * LINE_H + 8;
  const hasNeg = lo < 0;
  const H = Math.round(padT + plotH + (hasNeg ? 16 : 0) + labelH + (categoryTitle ? 18 : 0));
  const W = left + innerW + 4;

  const span = hi - lo || 1;
  const sy = (v) => padT + plotH - ((v - lo) / span) * plotH;
  const zy = sy(0);
  const endY = (v) => {
    const y = sy(v);
    if (v === 0) return zy;
    return v > 0 ? Math.min(y, zy - 2) : Math.max(y, zy + 2);
  };
  const cx = (i) => left + b * (i + 0.5);
  const maxRow = rows.reduce((m, r) => (m === null || Math.abs(r.total) > Math.abs(m.total) ? r : m), null);
  const labelsY = padT + plotH + (hasNeg ? 16 : 0) + LINE_H;

  return h(
    "svg",
    { width: W, height: H, viewBox: `0 0 ${W} ${H}`, role: "img", "aria-label": summary, focusable: "false" },
    ticks
      ? ticks.ticks.map((t, i) =>
          h(
            "g",
            { key: `y${i}` },
            t !== 0 ? h("line", { x1: left, x2: left + innerW, y1: sy(t), y2: sy(t), className: "cm-bars-grid" }) : null,
            h("text", { x: left - 6, y: sy(t) + 3.5, textAnchor: "end", className: "cm-chart-tick" }, say(t)),
          ),
        )
      : null,
    rows.map((r, ri) => {
      const faint = smallClass(r.n, k);
      const c = cx(ri);
      const gx = c - gW / 2;
      const marks = [];
      let topY = zy;
      if (stacked) {
        let posAt = 0;
        let negAt = 0;
        const segs = series
          .map((s) => ({ s, v: r.values[s.slot] }))
          .filter((x) => x.v !== undefined && x.v !== 0)
          .map(({ s, v }) => {
            const from = v > 0 ? posAt : negAt;
            const to = from + v;
            if (v > 0) posAt = to;
            else negAt = to;
            return { s, from, to };
          });
        const lastPos = segs.filter((g) => g.to > 0).at(-1);
        const lastNeg = segs.filter((g) => g.to < 0).at(-1);
        segs.forEach((g, gi) => {
          const outer = g === lastPos || g === lastNeg;
          let a = sy(g.from);
          let e = sy(g.to);
          if (g.from !== 0) a += g.to > 0 ? -GAP / 2 : GAP / 2;
          if (!outer) e += g.to > 0 ? GAP / 2 : -GAP / 2;
          if (Math.abs(e - a) < 1) e = a + (g.to > 0 ? -1 : 1);
          marks.push(
            outer
              ? h("path", { key: `s${gi}`, className: `cm-bars-bar${faint}`, style: { "--series": ink(g.s) }, d: barPath(gx, gx + bW, a, e, false) })
              : h("rect", { key: `s${gi}`, className: `cm-bars-bar${faint}`, style: { "--series": ink(g.s) }, x: gx, y: Math.min(a, e), width: bW, height: Math.abs(e - a) }),
          );
        });
        topY = r.pos > 0 ? endY(r.pos) : zy;
        if (fits || r === maxRow) marks.push(h("text", { key: "t", x: c, y: topY - 5, textAnchor: "middle", className: "cm-bars-value" }, endLabel(r)));
      } else {
        series.forEach((s, si) => {
          const v = r.values[s.slot];
          if (v === undefined) return;
          const bx = gx + si * (bW + GAP);
          const y1 = endY(v);
          if (v !== 0) marks.push(h("path", { key: `b${si}`, className: `cm-bars-bar${faint}`, style: { "--series": ink(s) }, d: barPath(bx, bx + bW, zy, y1, false) }));
          if (v >= 0) topY = Math.min(topY, y1);
          if (fits || (r === maxRow && si === 0)) {
            const ty = v < 0 ? y1 + 12 : y1 - 5;
            marks.push(h("text", { key: `t${si}`, x: bx + bW / 2, y: ty, textAnchor: "middle", className: "cm-bars-value" }, valueLabel(v)));
          }
        });
      }
      const nLabel = nText(r.n);
      const showLabel = ri % thinTo === 0;
      const lines = allFit ? colLabels[ri].lines : [clipUnits(r.label, Math.max(3, Math.floor((thinTo * b - 6) / CHAR_W)))];
      return h(
        "g",
        { key: r.i, className: "cm-bars-row", ...tipProps(tip(r)) },
        h("rect", { className: "cm-bars-hit", x: c - b / 2, y: 0, width: b, height: H }),
        marks,
        nLabel && nFits
          ? h("text", { x: c, y: topY - (fits || r === maxRow ? 17 : 5), textAnchor: "middle", className: "cm-bars-value" }, h("tspan", { className: "cm-bars-n" }, nLabel))
          : null,
        showLabel
          ? h(
              "text",
              { x: c, y: labelsY, textAnchor: "middle", className: "cm-chart-category" },
              lines.map((line, j) => h("tspan", { key: j, x: c, dy: j ? LINE_H : 0 }, line)),
            )
          : null,
      );
    }),
    h("line", { x1: left, x2: left + innerW, y1: zy, y2: zy, className: "cm-chart-baseline" }),
    categoryTitle ? h("text", { x: left + innerW / 2, y: H - 4, textAnchor: "middle", className: "cm-chart-axis-title" }, categoryTitle) : null,
  );
}

// ── components ─────────────────────────────────────────────────────────────

const propsSchema = z.object({
  labels: z.array(z.string()),
  series: z.array(Series.ref),
  variant: z.enum(["grouped", "stacked"]).optional(),
  xLabel: z.string().optional(),
  yLabel: z.string().optional(),
  counts: z.array(z.number()).optional(),
});

const COMMON =
  " The measure's title names its unit in brackets, such as \"wait (min)\" or \"file size (MB)\"; a time or a size is then written in the unit that reads best (2500 ms as 2.5 s). Every bar shows its value at its end. counts, when given, is the number of samples behind each label, in the order of labels: a bar on fewer than " +
  SMALL_SAMPLE +
  " samples shows its n and is drawn lighter (with more than one series, with a dashed outline). Keep sample sizes out of the labels.";

export const BarChart = defineComponent({
  name: "BarChart",
  props: propsSchema,
  description:
    "Bars for one value per named category, one or more series. Labels that are times, dates or numbered steps keep their order as columns; any other labels become horizontal bars, largest first, labels on the left. xLabel names the categories, yLabel the measure." +
    COMMON,
  component: ({ props, statementId }) => h(BarFigure, { data: barData(props, false), horizontalStock: false, blockId: statementId }),
});

const horizontalSchema = z.object({
  labels: z.array(z.string()),
  series: z.array(Series.ref),
  variant: z.enum(["grouped", "stacked"]).optional(),
  xLabel: z.string().optional(),
  yLabel: z.string().optional(),
  counts: z.array(z.number()).optional(),
});

export const HorizontalBarChart = defineComponent({
  name: "HorizontalBarChart",
  props: horizontalSchema,
  description:
    "Horizontal bars, labels on the left: for long labels or a ranked list. Labels without an order (not times, dates or numbered steps) are sorted largest first. xLabel names the measure, yLabel the categories." +
    COMMON,
  component: ({ props, statementId }) => h(BarFigure, { data: barData(props, true), horizontalStock: true, blockId: statementId }),
});
