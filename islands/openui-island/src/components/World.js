import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";
import { Flow, FlowFigure } from "./Flow.js";
import { Sequence, SequenceFigure } from "./Sequence.js";
import { flattenOnce } from "./args.js";
import { currentScenarioDocument, getScenarioValues, scenarioChangeMessage, subscribeScenarioValues } from "../scenario-state.js";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;
const list = (value) => Array.isArray(value) ? value : [];

/*
 * World: a small calculation grounded in observed data, a named source, or visibly illustrative
 * assumptions. Named inputs with ranges, readouts, and one pure relation between them.
 * The island binds inputs to sliders, shows the readouts, and rewrites the figure's labels from the
 * outputs. Dragging a slider is the reader's turn.
 * The function arrives in the document and runs in a blob worker with selected page globals hidden:
 * a containment boundary, not a safety claim.
 */

/** What a readout shows when there is no number to show. */
export const NO_READING = "—";

/** How long the function gets before the sandbox is terminated. */
export const TIMEOUT_MS = 50;

/** Said under the block when the function did not return in time. */
export const TIMED_OUT = "world timed out";

/** Said under the block when no sandbox could be started at all. */
export const SANDBOX_UNAVAILABLE = "world sandbox unavailable";

/** A newer slider state or disposal replaced this request before it answered. */
export const SUPERSEDED = "world request superseded";

/** The page's own objects, taken away before the function is compiled. */
export const BLINDED = ["window", "document", "fetch", "importScripts", "XMLHttpRequest"];

// ── The statements ──────────────────────────────────────────────────────────

/** One knob: what it is called, how far it goes, and where it starts. */
export const WorldInput = defineComponent({
  name: "WorldInput",
  props: z.object({
    id: z.string(),
    label: z.string(),
    min: z.number(),
    max: z.number(),
    step: z.number(),
    value: z.number(),
    unit: z.string(),
  }),
  description:
    'One input of a World, drawn as a slider. `id` is the key the function reads off its argument (`i.trays`); `label` is what the reader sees beside it; `min`, `max` and `step` are the range it may be dragged through and `value` is where it starts; `unit` is shown after the number ("°C", "trays", "") . Never used on its own — list it in World.',
  component: () => null,
});

/** One number the function returns, named so the figure can quote it. */
export const WorldReadout = defineComponent({
  name: "WorldReadout",
  props: z.object({ id: z.string(), label: z.string(), unit: z.string() }),
  description:
    'One readout of a World. `id` is the key the function returns it under, and the token `{id}` anywhere in the figure\'s text is replaced by the live value; `label` names the tile; `unit` is shown after the number ("ms", "loaves", ""). Never used on its own — list it in World.',
  component: () => null,
});

/** One independently scaled sensitivity curve for each readout. */
export const WorldChart = defineComponent({
  name: "WorldChart",
  props: z.object({ inputID: z.string(), readoutIDs: z.array(z.string()) }),
  description:
    "A bounded sensitivity sweep for one World input. `inputID` names a declared WorldInput and `readoutIDs` names one or more WorldReadouts. Each readout is plotted on its own scale against the input range, with both the declared starting settings and current settings shown. Never used on its own — pass it as World's final argument.",
  component: () => null,
});

/**
 * A small simulation the reader can drive.
 * `fn` is the body of a JavaScript function taking `i` (inputs by id) and returning readouts by id,
 * copied from the researcher's report.
 * `figure` is an optional one-element array holding a Flow or Sequence, like `Loop.figure`.
 */
export const World = defineComponent({
  name: "World",
  props: z.object({
    title: z.string(),
    inputs: z.array(WorldInput.ref),
    readouts: z.array(WorldReadout.ref),
    fn: z.string(),
    figure: z.array(z.union([Flow.ref, Sequence.ref])).optional(),
    leavesOut: z.string().optional(),
    basis: z.enum(["observed", "sourced", "illustrative"]).optional(),
    sources: z.array(z.string()).optional(),
    assumptions: z.array(z.string()).optional(),
    summary: z.string().optional(),
    chart: WorldChart.ref.optional(),
  }),
  description:
    "A reader-driven what-if calculation grounded in material or visibly labelled illustrative. `basis` is observed, sourced or illustrative; `sources` names supporting material; `assumptions` lists what an illustrative calculation assumes; `summary` is the essential text equivalent of the result. `chart` optionally names a WorldChart that sweeps one input across its declared range. Existing arguments remain title, inputs, readouts, fn, figure, leavesOut, followed by basis, sources, assumptions, summary and chart.",
  component: ({ props, statementId }) => {
    const inputs = list(props.inputs).map((i) => i?.props ?? {});
    const readouts = list(props.readouts).map((r) => r?.props ?? {});
    const fn = String(props.fn ?? "");
    if (!inputs.length || !readouts.length || !fn.trim()) return null;
    return h(WorldBlock, {
      title: String(props.title ?? ""),
      inputs,
      readouts,
      fn,
      figure: list(props.figure)[0] ?? null,
      leavesOut: String(props.leavesOut ?? ""),
      basis: String(props.basis ?? ""),
      sources: list(props.sources),
      assumptions: list(props.assumptions),
      summary: String(props.summary ?? ""),
      chart: props.chart ?? null,
      blockId: statementId,
    });
  },
});

// ── The knobs ───────────────────────────────────────────────────────────────

/** A number, or `null` when there is nothing readable as one. */
function asNumber(value) {
  const n = typeof value === "number" ? value : Number(value);
  return Number.isFinite(n) ? n : null;
}

/**
 * One slider's value, clamped to its declared range before every call; a non-number falls back to
 * the input's default.
 */
export function clampValue(input, value) {
  const min = asNumber(input?.min) ?? 0;
  const max = asNumber(input?.max) ?? min;
  const fallback = asNumber(input?.value) ?? min;
  const n = asNumber(value) ?? fallback;
  const low = Math.min(min, max);
  const high = Math.max(min, max);
  return Math.min(Math.max(n, low), high);
}

/** Every input at its declared starting value, clamped. */
export function defaultValues(inputs) {
  const values = {};
  for (const input of list(inputs)) {
    const id = String(input?.id ?? "");
    if (!id) continue;
    values[id] = clampValue(input, input?.value);
  }
  return values;
}

/** The values after one knob moved, clamped, as a new object. */
export function nextValues(values, inputs, id, raw) {
  const input = list(inputs).find((i) => String(i?.id ?? "") === String(id));
  if (!input) return { ...values };
  return { ...values, [String(id)]: clampValue(input, raw) };
}

/**
 * Move values across an input-schema replacement without retaining ghost ids.
 * Shared inputs retain the reader's value inside their new range; new inputs
 * start at their declared default.
 */
export function reconcileValues(values, inputs) {
  const next = {};
  for (const input of list(inputs)) {
    const id = String(input?.id ?? "");
    if (!id) continue;
    next[id] = clampValue(input, Object.prototype.hasOwnProperty.call(values ?? {}, id) ? values[id] : input?.value);
  }
  return next;
}

/** The exact schema identity native persists alongside reader-selected values. */
export function worldSchemaKey(fn, inputs, readouts) {
  const definitions = (items) => (items ?? []).map((item) =>
    item?.props ? item.props : item,
  );
  return JSON.stringify([String(fn ?? ""), definitions(inputs), definitions(readouts)]);
}

/** Drop stale, non-numeric keys and clamp every restored value to this schema. */
export function restoreScenarioValues(values, inputs) {
  const finite = {};
  for (const input of inputs ?? []) {
    const id = String(input?.id ?? "");
    if (!id || !Object.prototype.hasOwnProperty.call(values ?? {}, id)) continue;
    const value = asNumber(values[id]);
    if (value !== null) finite[id] = clampValue(input, value);
  }
  return reconcileValues(finite, inputs);
}

/** Exactly 21 bounded samples, with the other live controls held fixed. */
export function scenarioSweep(inputs, values, inputID, count = 21) {
  const input = list(inputs).find((item) => String(item?.id ?? "") === String(inputID ?? ""));
  if (!input) return [];
  const requested = Math.max(2, Math.min(21, Math.floor(Number(count) || 21)));
  const low = Number(input.min);
  const high = Number(input.max);
  const step = Number(input.step);
  if (![low, high, step].every(Number.isFinite) || step <= 0 || high < low) return [];
  const legalIntervals = Math.floor((high - low) / step + 1e-9);
  const legalCount = legalIntervals + 1;
  const steps = Math.min(requested, legalCount);
  return Array.from({ length: steps }, (_, index) => {
    const legalIndex = Math.round((legalIntervals * index) / Math.max(1, steps - 1));
    const value = low + legalIndex * step;
    return { inputs: { ...values, [input.id]: value }, x: value };
  });
}

// ── The sandbox ─────────────────────────────────────────────────────────────

/** The blinding preamble, shared by both sandboxes. */
function blinding(scope) {
  return BLINDED.map((name) => `try { ${scope}.${name} = undefined; } catch (e) {}`).join("\n");
}

/**
 * The worker's program: blind the page's objects, compile the body once, answer every message with
 * readouts or the failure.
 * `new Function` so the body sees no local names; the text is embedded through `JSON.stringify` so
 * it cannot end the literal.
 */
export function workerSource(fn) {
  return [
    blinding("self"),
    `var run = new Function("i", ${JSON.stringify(String(fn ?? ""))});`,
    "self.onmessage = function (event) {",
    "  var request = event.data || {};",
    "  try {",
    "    var out = run(request.values);",
    "    var baseline = request.baseline ? run(request.baseline) : null;",
    "    var curves = null;",
    "    if (request.sweep) {",
    "      curves = { current: {}, baseline: {} };",
    "      for (var s = 0; s < request.sweep.samples.length; s++) {",
    "        var currentSample = request.sweep.samples[s];",
    "        var baselineSample = request.sweep.baselineSamples[s];",
    "        var currentOut = run(currentSample.inputs);",
    "        var baselineOut = run(baselineSample.inputs);",
    "        for (var r = 0; r < request.sweep.readoutIds.length; r++) {",
    "          var id = request.sweep.readoutIds[r];",
    "          (curves.current[id] || (curves.current[id] = [])).push([currentSample.x, currentOut && currentOut[id]]);",
    "          (curves.baseline[id] || (curves.baseline[id] = [])).push([baselineSample.x, baselineOut && baselineOut[id]]);",
    "        }",
    "      }",
    "    }",
    "    var answer = { requestId: request.requestId, ok: true, out: out };",
    "    if (request.baseline) answer.baseline = baseline;",
    "    if (request.sweep) answer.curves = curves;",
    "    self.postMessage(answer);",
    "  }",
    "  catch (error) { self.postMessage({ requestId: request.requestId, ok: false, message: String((error && error.message) || error) }); }",
    "};",
  ].join("\n");
}

/**
 * A blob-URL Web Worker, or `null` where one cannot be started.
 *
 * A sandbox is `{ postMessage(data), onMessage(handler), terminate() }` — our
 * own three-call shape so the suite's fake can present the same one.
 */
export function spawnWorker(fn) {
  if (typeof Worker !== "function" || typeof Blob !== "function") return null;
  if (typeof URL === "undefined" || typeof URL.createObjectURL !== "function") return null;
  try {
    const url = URL.createObjectURL(new Blob([workerSource(fn)], { type: "text/javascript" }));
    const worker = new Worker(url);
    return {
      postMessage: (data) => worker.postMessage(data),
      onMessage: (handler) => {
        worker.onmessage = (event) => handler(event?.data);
        worker.onerror = () => handler({ ok: false, message: SANDBOX_UNAVAILABLE });
      },
      terminate: () => {
        worker.terminate();
        URL.revokeObjectURL(url);
      },
    };
  } catch (error) {
    return null;
  }
}

/** A worker where one starts; an unavailable world is safer than UI-thread JS. */
export function spawnSandbox(fn) {
  return spawnWorker(fn);
}

/**
 * The function, ready to run on every slider move. One sandbox is kept across runs and replaced
 * only when it misses `timeoutMs`, so an infinite loop costs one timeout per move.
 */
export function createWorld(fn, { spawn = spawnSandbox, timeoutMs = TIMEOUT_MS } = {}) {
  let sandbox = null;
  let serial = 0;
  let active = null;

  const settle = (result) => {
    if (!active) return;
    const request = active;
    active = null;
    clearTimeout(request.timer);
    request.resolve(result);
  };

  const discardSandbox = () => {
    sandbox?.terminate();
    sandbox = null;
  };

  const startSandbox = () => {
    if (sandbox) return sandbox;
    try {
      sandbox = spawn(fn);
    } catch (error) {
      sandbox = null;
    }
    if (!sandbox) return null;
    const ours = sandbox;
    ours.onMessage((message) => {
      if (!active) return;
      // Worker errors have no request id. Every normal answer must name the
      // exact request that caused it; old workers and stray messages are inert.
      if (message?.requestId != null && message.requestId !== active.requestId) return;
      const failedToStart = message?.requestId == null && message?.message === SANDBOX_UNAVAILABLE;
      if (message?.requestId == null && !failedToStart) return;
      if (ours !== sandbox) return;
      if (message?.ok) {
        const result = { ok: true, out: message.out };
        if (Object.prototype.hasOwnProperty.call(message, "baseline")) result.baseline = message.baseline;
        if (Object.prototype.hasOwnProperty.call(message, "curves")) result.curves = message.curves;
        settle(result);
      }
      else settle({ ok: false, message: String(message?.message ?? "the world did not answer") });
    });
    return sandbox;
  };

  return {
    run(values, options = {}) {
      return new Promise((resolve) => {
        // A Worker executes one message at a time. Replacing it means a body
        // that loops forever cannot queue behind the reader's newer input.
        if (active) {
          settle({ ok: false, message: SUPERSEDED });
          discardSandbox();
        }
        const nextSandbox = startSandbox();
        if (!nextSandbox) {
          resolve({ ok: false, message: SANDBOX_UNAVAILABLE });
          return;
        }
        const requestId = `world-${++serial}`;
        const request = { requestId, resolve, timer: null };
        active = request;
        request.timer = setTimeout(() => {
          if (active !== request) return;
          discardSandbox();
          settle({ ok: false, message: TIMED_OUT });
        }, timeoutMs);
        try {
          nextSandbox.postMessage({ requestId, values, ...options });
        } catch (error) {
          discardSandbox();
          settle({ ok: false, message: SANDBOX_UNAVAILABLE });
        }
      });
    },
    dispose() {
      settle({ ok: false, message: SUPERSEDED });
      discardSandbox();
    },
  };
}

// ── The readouts ────────────────────────────────────────────────────────────

/** `4.8125` → `4.81`: two decimals at most, and no trailing zeros. */
function formatNumber(value) {
  const rounded = Math.round(value * 100) / 100;
  return String(rounded);
}

/** One reading: the number, then its unit when it has one. */
export function formatReading(value, unit) {
  const text = formatNumber(value);
  const suffix = String(unit ?? "").trim();
  return suffix ? `${text} ${suffix}` : text;
}

/**
 * The tiles, and the readouts the function did not answer with a number. `out` null means no answer
 * yet, not an error; a string or NaN is an error.
 */
export function readoutCells(readouts, out, answered = out !== null) {
  const cells = [];
  const errors = [];
  for (const readout of list(readouts)) {
    const id = String(readout?.id ?? "");
    const raw = out && typeof out === "object" ? out[id] : undefined;
    const ok = typeof raw === "number" && Number.isFinite(raw);
    if (!ok && answered) errors.push(`world readout ${id} is not a number`);
    cells.push({
            id,
            label: String(readout?.label ?? ""),
            unit: String(readout?.unit ?? ""),
            value: ok ? raw : null,
            text: ok ? formatReading(raw, readout?.unit) : NO_READING,
    });
  }
  return { cells, errors };
}

/** Readout id → the text the figure quotes for it. */
export function readingsById(readouts, out) {
  const byId = {};
  for (const cell of readoutCells(readouts, out).cells) byId[cell.id] = cell.text;
  return byId;
}

/**
 * `{readoutId}` replaced by the live reading everywhere. A token naming nothing is left as written
 * and counted as a render error.
 */
export function substitute(text, byId) {
  const missing = [];
  const out = String(text ?? "").replace(/\{([A-Za-z_][A-Za-z0-9_]*)\}/g, (token, id) => {
    if (Object.prototype.hasOwnProperty.call(byId ?? {}, id)) return byId[id];
    missing.push(id);
    return token;
  });
  return { text: out, missing };
}

/**
 * One Flow or Sequence with every string substituted, rebuilt as plain props for `FlowFigure` /
 * `SequenceFigure`, since labels change on every drag.
 */
export function figureProps(figure, byId) {
  if (!figure || typeof figure !== "object" || figure.type !== "element") return null;
  const props = figure.props ?? {};
  const missing = [];
  const swap = (text) => {
    const done = substitute(text, byId);
    missing.push(...done.missing);
    return done.text;
  };
  if (figure.typeName === "Flow") {
    return {
      kind: "Flow",
      blockId: figure.statementId,
      missing,
      props: {
        nodes: flattenOnce(props.nodes).items.map((n) => ({ ...(n?.props ?? {}), detail: swap(n?.props?.detail ?? "") })),
        edges: flattenOnce(props.edges).items.map((e) => ({ ...(e?.props ?? {}), carries: swap(e?.props?.carries ?? "") })),
        title: swap(props.title ?? ""),
        groups: flattenOnce(props.groups).items.map((g) => g?.props ?? {}),
      },
    };
  }
  if (figure.typeName === "Sequence") {
    return {
      kind: "Sequence",
      blockId: figure.statementId,
      missing,
      props: {
        participants: flattenOnce(props.participants).items.map((p) => String(p ?? "")),
        messages: flattenOnce(props.messages).items.map((m) => ({
          ...(m?.props ?? {}),
          label: swap(m?.props?.label ?? ""),
          duration: swap(m?.props?.duration ?? ""),
        })),
      },
    };
  }
  return null;
}

/** Every `{token}` in one figure statement, whether or not it names a readout. */
export function figureTokens(figure) {
  const tokens = [];
  const read = (text) => {
    for (const match of String(text ?? "").matchAll(/\{([A-Za-z_][A-Za-z0-9_]*)\}/g)) tokens.push(match[1]);
  };
  if (!figure || typeof figure !== "object" || figure.type !== "element") return tokens;
  const props = figure.props ?? {};
  if (figure.typeName === "Flow") {
    read(props.title);
    for (const node of flattenOnce(props.nodes).items) read(node?.props?.detail);
    for (const edge of flattenOnce(props.edges).items) read(edge?.props?.carries);
  } else if (figure.typeName === "Sequence") {
    for (const message of flattenOnce(props.messages).items) {
      read(message?.props?.label);
      read(message?.props?.duration);
    }
  }
  return tokens;
}

// ── The view ────────────────────────────────────────────────────────────────

/**
 * The world itself, with no state of its own, so `node --test` can drag a slider. `WorldBlock`
 * holds the values and the sandbox.
 */
export function WorldView({ title, inputs, values, readouts, out, baseline, curves, error, pending, answered, figure, leavesOut, basis, sources, assumptions, summary, chart, onInput, onReset, onCommit, blockId }) {
  const { cells, errors } = readoutCells(readouts, out, answered);
  const baselineCells = readoutCells(readouts, baseline, baseline != null).cells;
  const byId = readingsById(readouts, out);
  const drawn = figureProps(figure, byId);
  const warnings = [...(pending ? ["updating…"] : []), ...(error ? [String(error)] : []), ...errors];

  return h(
    "div",
    // `leavesOut` is a note the author writes for itself. It stays on the
    // element as data for debugging and is not shown to the reader.
    { className: "cm-world", "data-block-id": blockId, ...(leavesOut ? { "data-leaves-out": String(leavesOut) } : null) },
    h(
      "div",
      { className: "cm-world-frame" },
      title ? h("span", { className: "cm-world-eyebrow" }, String(title)) : null,
      h("p", { className: `cm-world-basis${basis === "illustrative" ? " is-illustrative" : ""}` },
        basis === "observed" ? "Observed relationship" : basis === "sourced" ? "Source-based relationship" : basis === "illustrative" ? "Illustrative scenario" : "Basis unverified"),
      h(
        "div",
        { className: "cm-world-inputs" },
        list(inputs).map((input, i) => {
          const id = String(input?.id ?? "");
          const value = clampValue(input, values?.[id]);
          return h(
            "label",
            { key: `in-${i}`, className: "cm-world-input" },
            h("span", { className: "cm-world-input-label" }, String(input?.label ?? "")),
            h("input", {
              type: "range",
              className: "cm-world-slider",
              min: Number(input?.min ?? 0),
              max: Number(input?.max ?? 0),
              step: Number(input?.step ?? 1),
              value,
              onChange: (event) => onInput?.(id, Number(event?.target?.value ?? value)),
              onPointerUp: () => onCommit?.(),
              onKeyUp: () => onCommit?.(),
            }),
            h("span", { className: "cm-world-input-value" }, formatReading(value, input?.unit)),
          );
        }),
      ),
      h(
        "div",
        { className: "cm-world-readouts" },
        cells.map((cell) =>
          h(
            "div",
            { key: `ro-${cell.id}`, className: "cm-world-readout" },
            h("span", { className: "cm-world-readout-label" }, cell.label),
            h("span", { className: "cm-world-readout-value" }, cell.text),
            cell.value === null || baselineCells.find((item) => item.id === cell.id)?.value === null
              ? h("span", { className: "cm-world-readout-delta" }, "Comparison unavailable")
              : h("span", { className: "cm-world-readout-delta" }, deltaText(cell, baselineCells.find((item) => item.id === cell.id))),
          ),
        ),
      ),
      chart ? h(WorldChartView, { chart, inputs, readouts, curves, values, out, pending }) : null,
      summary
        ? h("p", { className: "cm-world-summary" }, String(summary))
        : h("p", { className: "cm-world-summary" }, `Current result: ${cells.map((cell) => `${cell.label} ${cell.text}`).join("; ")}.`),
      h("button", { type: "button", className: "cm-world-reset", onClick: onReset }, "Reset to starting values"),
      drawn ? h("div", { className: "cm-world-figure" }, figureOf(drawn)) : null,
      // Same placement and the same reason as Flow's and Loop's: a reading
      // nobody could compute has no tile to sit in, so it is said in words.
      warnings.map((warning, i) => h("p", { key: `w-${i}`, className: "cm-diagram-warning" }, warning)),
      list(assumptions).length ? h("div", { className: "cm-world-notes" }, h("strong", null, "Assumptions"), h("ul", null, list(assumptions).map((line, i) => h("li", { key: `a-${i}` }, String(line))))) : null,
      list(sources).length ? h("div", { className: "cm-world-notes" }, h("strong", null, "Sources"), h("ul", null, list(sources).map((line, i) => h("li", { key: `s-${i}` }, String(line))))) : null,
    ),
  );
}

function deltaText(cell, baseline) {
  const delta = Math.round((cell.value - baseline.value) * 100) / 100;
  return `${delta > 0 ? "+" : ""}${formatReading(delta, cell.unit)} vs starting settings (${baseline.text})`;
}

/** One small chart per readout keeps unlike units on separate scales. */
export function WorldChartView({ chart, inputs, readouts, curves, values, out, pending }) {
  const spec = chart?.props ?? chart ?? {};
  const input = list(inputs).find((item) => String(item?.id ?? "") === String(spec.inputID ?? ""));
  if (!input) return null;
  const selected = new Set(spec.readoutIDs ?? []);
  const metrics = list(readouts).filter((item) => selected.has(String(item?.id ?? "")));
  if (!metrics.length) return null;
  return h("div", { className: "cm-world-charts" }, metrics.map((metric) => {
    const id = String(metric.id);
    const current = curves?.current?.[id] ?? [];
    const baseline = curves?.baseline?.[id] ?? [];
    if (!curves) return h("p", { key: id, className: "cm-world-chart-text" }, `${metric.label}: no sensitivity samples are available; see the calculation status below.`);
    const selectedY = out?.[id];
    const hasSelectedY = typeof selectedY === "number" && Number.isFinite(selectedY);
    const all = [...current, ...baseline].map((point) => point?.[1]).filter((value) => typeof value === "number" && Number.isFinite(value));
    if (!all.length) return h("p", { key: id, className: "cm-world-chart-text" }, `${metric.label}: sensitivity curve unavailable because the function returned no finite values for this sweep.`);
    if (hasSelectedY) all.push(selectedY);
    const low = Math.min(...all);
    const high = Math.max(...all);
    const spread = high - low || Math.abs(high) * 0.1 || 1;
    const plotLeft = 60;
    const plotRight = 308;
    const y = (value) => 76 - ((value - low) / spread) * 62;
    const xValues = [...current, ...baseline].map((point) => Number(point?.[0])).filter(Number.isFinite);
    const xLow = xValues.length ? Math.min(...xValues) : Number(input.min);
    const xHigh = xValues.length ? Math.max(...xValues) : xLow;
    const x = (value) => plotLeft + ((Number(value) - xLow) / (xHigh - xLow || 1)) * (plotRight - plotLeft);
    const pathFor = (points) => {
      const paths = [];
      let path = [];
      for (const point of points) {
        const xv = Number(point?.[0]);
        const yv = point?.[1];
        if (!Number.isFinite(xv) || typeof yv !== "number" || !Number.isFinite(yv)) {
          if (path.length > 1) paths.push(path.join(" "));
          path = [];
          continue;
        }
        path.push(`${path.length ? "L" : "M"}${x(xv).toFixed(1)},${y(yv).toFixed(1)}`);
      }
      if (path.length > 1) paths.push(path.join(" "));
      return paths.join(" ");
    };
    const currentPath = pathFor(current);
    const baselinePath = pathFor(baseline);
    const selectedX = Number(values?.[input.id]);
    const reading = (point) => typeof point?.[1] === "number" && Number.isFinite(point[1]) ? formatReading(point[1], metric.unit) : "unavailable";
    const summary = `${metric.label}: input ${input.label} from ${formatReading(xLow, input.unit)} to ${formatReading(xHigh, input.unit)}. Starting settings ${baseline.length ? `${reading(baseline[0])} to ${reading(baseline.at(-1))}` : "unavailable"}; current settings ${current.length ? `${reading(current[0])} to ${reading(current.at(-1))}` : "unavailable"}. ${hasSelectedY && Number.isFinite(selectedX) ? `Current position: ${formatReading(selectedX, input.unit)} gives ${formatReading(selectedY, metric.unit)}.` : "The current position is unavailable."}`;
    return h("figure", { key: id, className: "cm-world-chart" },
      h("figcaption", null, `${metric.label}${metric.unit ? ` (${metric.unit})` : ""} by ${input.label}`),
      h("svg", { viewBox: "0 0 320 108", role: "img", "aria-label": summary, focusable: "false" },
        h("title", null, summary),
        h("path", { d: baselinePath, className: "cm-world-chart-baseline", fill: "none" }),
        h("path", { d: currentPath, className: "cm-world-chart-current", fill: "none" }),
        h("line", { x1: plotLeft, x2: plotRight, y1: 78, y2: 78, className: "cm-world-chart-axis" }),
        hasSelectedY && Number.isFinite(selectedX) ? h("circle", { cx: x(selectedX), cy: y(selectedY), r: 3.5, className: "cm-world-chart-point" }) : null,
        h("text", { x: plotLeft, y: 94, className: "cm-world-chart-label" }, formatReading(xLow, input.unit)),
        h("text", { x: 308, y: 94, textAnchor: "end", className: "cm-world-chart-label" }, formatReading(xHigh, input.unit)),
        h("text", { x: plotLeft - 4, y: 14, textAnchor: "end", className: "cm-world-chart-label" }, formatReading(high, metric.unit)),
        h("text", { x: plotLeft - 4, y: 77, textAnchor: "end", className: "cm-world-chart-label" }, formatReading(low, metric.unit)),
      ),
      h("p", { className: "cm-world-chart-text" }, `${pending ? "Updating. " : ""}${summary} Dashed line: starting settings. Solid line: current settings.`),
    );
  }));
}

/** The only answer a render may show is the one computed for its exact key. */
export function visibleAnswer(answer, key) {
  if (answer?.key === key) return answer;
  return { key, out: null, error: "", pending: true, answered: false };
}

/** The substituted figure, drawn by its own component. */
function figureOf(drawn) {
  if (drawn.kind === "Flow") {
    if (!drawn.props.nodes.length) return null;
    // The figure keeps ITS OWN statement id, not the world's, so a selection
    // landing on a box still resolves to the Flow the author wrote.
    return h(FlowFigure, { ...drawn.props, blockId: drawn.blockId });
  }
  if (!drawn.props.participants.length) return null;
  return h(SequenceFigure, { ...drawn.props, blockId: drawn.blockId });
}

/**
 * The state half: slider values and the sandbox's last answer. The function runs on each change;
 * reader-state writes to the host are debounced separately.
 */
export function WorldBlock({ title, inputs, readouts, fn, figure, leavesOut, basis, sources, assumptions, summary, chart, blockId, makeRunner = createWorld }) {
  const schemaKey = worldSchemaKey(fn, inputs, readouts);
  const scenarioDoc = currentScenarioDocument();
  const [valueState, setValueState] = React.useState(() => {
    const restored = getScenarioValues(blockId, schemaKey);
    return { schemaKey, revision: scenarioDoc.revision, values: restored ? restoreScenarioValues(restored, inputs) : defaultValues(inputs) };
  });
  const [answer, setAnswer] = React.useState({ key: "", out: null, error: "", pending: true, answered: false });
  const runner = React.useRef(null);
  const persistTimer = React.useRef(null);
  const stateValues = valueState.schemaKey === schemaKey && valueState.revision === scenarioDoc.revision
    ? valueState.values
    : (getScenarioValues(blockId, schemaKey)
      ? restoreScenarioValues(getScenarioValues(blockId, schemaKey), inputs)
      : defaultValues(inputs));
  const currentValues = reconcileValues(stateValues, inputs);
  const valuesKey = JSON.stringify(Object.keys(currentValues).sort().map((id) => [id, currentValues[id]]));
  const chartSpec = chart?.props ?? chart ?? null;
  const runKey = JSON.stringify([schemaKey, valuesKey, chartSpec]);
  const shown = visibleAnswer(answer, runKey);

  React.useEffect(() => subscribeScenarioValues(() => {
    if (persistTimer.current) {
      clearTimeout(persistTimer.current);
      persistTimer.current = null;
    }
    const restored = getScenarioValues(blockId, schemaKey);
    setValueState({
      schemaKey,
      revision: scenarioDoc.revision,
      values: restored ? restoreScenarioValues(restored, inputs) : defaultValues(inputs),
    });
  }), [blockId, schemaKey, scenarioDoc.revision]);

  React.useEffect(() => {
    const world = makeRunner(fn);
    runner.current = world;
    return () => {
      runner.current = null;
      world.dispose();
    };
  }, [fn, makeRunner]);

  React.useEffect(() => {
    if (persistTimer.current) clearTimeout(persistTimer.current);
    return () => {
      if (persistTimer.current) clearTimeout(persistTimer.current);
    };
  }, [scenarioDoc.revision]);

  React.useEffect(() => {
    let live = true;
    // A changed formula or schema belongs to a new model, never to the last
    // model's output. Blank first so the labels and tiles cannot lie in flight.
    setAnswer({ key: runKey, out: null, error: "", pending: true, answered: false });
    const sweepInput = chartSpec?.inputID;
    const sweepReadouts = chartSpec?.readoutIDs ?? [];
    const defaults = defaultValues(inputs);
    const sweep = sweepInput && sweepReadouts.length ? {
      readoutIds: sweepReadouts,
      samples: scenarioSweep(inputs, currentValues, sweepInput),
      baselineSamples: scenarioSweep(inputs, defaults, sweepInput),
    } : null;
    runner.current?.run(currentValues, { baseline: defaults, sweep }).then((result) => {
      if (!live) return;
      setAnswer(
        result.ok
          ? { key: runKey, out: result.out, baseline: result.baseline, curves: result.curves, error: "", pending: false, answered: true }
          : { key: runKey, out: null, error: result.message, pending: false, answered: false },
      );
    });
    return () => {
      live = false;
    };
  }, [runKey, makeRunner]);

  return h(WorldView, {
    title,
    inputs,
    values: currentValues,
    readouts,
    out: shown.out,
    baseline: shown.baseline,
    curves: shown.curves,
    error: shown.error,
    pending: shown.pending,
    answered: shown.answered,
    figure,
    leavesOut,
    basis,
    sources,
    assumptions,
    summary,
    chart: chartSpec,
    blockId,
    onInput: (id, raw) => {
      const next = nextValues(currentValues, inputs, id, raw);
      setValueState({ schemaKey, revision: scenarioDoc.revision, values: next });
      if (persistTimer.current) clearTimeout(persistTimer.current);
      persistTimer.current = setTimeout(() => {
        const message = scenarioChangeMessage(blockId, schemaKey, next, scenarioDoc.revision);
        const handler = globalThis.window?.webkit?.messageHandlers?.island;
        if (message && typeof handler?.postMessage === "function") handler.postMessage(message);
      }, 150);
    },
    onCommit: () => {
      if (persistTimer.current) {
        clearTimeout(persistTimer.current);
        persistTimer.current = null;
      }
      const message = scenarioChangeMessage(blockId, schemaKey, currentValues, scenarioDoc.revision);
      const handler = globalThis.window?.webkit?.messageHandlers?.island;
      if (message && typeof handler?.postMessage === "function") handler.postMessage(message);
    },
    onReset: () => {
      const next = defaultValues(inputs);
      setValueState({ schemaKey, revision: scenarioDoc.revision, values: next });
      if (persistTimer.current) {
        clearTimeout(persistTimer.current);
        persistTimer.current = null;
      }
      const message = scenarioChangeMessage(blockId, schemaKey, next, scenarioDoc.revision);
      const handler = globalThis.window?.webkit?.messageHandlers?.island;
      if (message && typeof handler?.postMessage === "function") handler.postMessage(message);
    },
  });
}
