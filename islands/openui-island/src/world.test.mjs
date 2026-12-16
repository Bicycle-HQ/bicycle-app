import test from "node:test";
import assert from "node:assert/strict";
import vm from "node:vm";
import { Worker as NodeWorker } from "node:worker_threads";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { Renderer } from "@openuidev/react-lang";
import { canvasIslandLibrary, canvasIslandComponentGroups } from "./library.js";
import { createDocumentState } from "./document.js";
import {
  NO_READING,
  SANDBOX_UNAVAILABLE,
  SUPERSEDED,
  TIMED_OUT,
  TIMEOUT_MS,
  World,
  WorldChart,
  WorldInput,
  WorldReadout,
  WorldChartView,
  WorldView,
  clampValue,
  createWorld,
  defaultValues,
  figureProps,
  formatReading,
  nextValues,
  reconcileValues,
  readingsById,
  readoutCells,
  substitute,
  visibleAnswer,
  workerSource,
} from "./components/World.js";

// A small simulation from the real code: dragging a knob moves the readouts and the figure's
// labels. The function runs where it cannot reach the page.

const __dirname = dirname(fileURLToPath(import.meta.url));
const OVEN = readFileSync(join(__dirname, "..", "fixtures", "voi138-world.openui-lang"), "utf8");

/** Every element in a React element tree, depth first. */
function elements(node, out = []) {
  if (Array.isArray(node)) {
    node.forEach((n) => elements(n, out));
  } else if (React.isValidElement(node)) {
    out.push(node);
    elements(node.props.children, out);
  }
  return out;
}

const propOrder = (component) => Object.keys(component.props.shape);

const INPUTS = [
  { id: "trays", label: "Trays", min: 1, max: 8, step: 1, value: 4, unit: "trays" },
  { id: "heat", label: "Temperature", min: 180, max: 260, step: 5, value: 220, unit: "°C" },
];
const READOUTS = [
  { id: "loaves", label: "Loaves an hour", unit: "loaves" },
  { id: "bake", label: "Bake time", unit: "min" },
];
const FN = "const bake = 60 - (i.heat - 180) / 4; return { loaves: i.trays * 60 / bake, bake };";

/**
 * The worker's own source, run as a worker runs it: `self` is the global, so the preamble must take
 * away the context's `fetch` and `document`.
 */
function runWorkerSource(source, data) {
  const context = vm.createContext({});
  vm.runInContext(
    [
      "var self = globalThis;",
      "globalThis.fetch = function () { return 'the page'; };",
      "globalThis.document = { title: 'the island' };",
      "globalThis.XMLHttpRequest = function () {};",
      "globalThis.importScripts = function () {};",
      "globalThis.window = globalThis;",
      "globalThis.__posted = null;",
      "self.postMessage = function (message) { globalThis.__posted = message; };",
    ].join("\n"),
    context,
  );
  vm.runInContext(source, context);
  vm.runInContext(`self.onmessage({ data: ${JSON.stringify(data)} })`, context);
  // Back across the realm boundary: an object built inside a vm context has
  // that context's own Object prototype, which `deepStrictEqual` counts as a
  // difference. A worker's `postMessage` structured-clones for the same reason.
  return context.__posted == null ? context.__posted : JSON.parse(JSON.stringify(context.__posted));
}

/** A sandbox that answers with whatever `answer` returns, on the next tick. */
function fakeSandbox(answer) {
  const sandbox = {
    posted: [],
    terminated: 0,
    handler: null,
    onMessage(handler) {
      sandbox.handler = handler;
    },
    postMessage(data) {
      sandbox.posted.push(data);
      const message = answer(data);
      if (message === undefined) return;
      setTimeout(() => sandbox.handler?.(message), 0);
    },
    terminate() {
      sandbox.terminated += 1;
    },
  };
  return sandbox;
}

// ── The statements ──────────────────────────────────────────────────────────

test("World prop order is pinned", () => {
  assert.deepEqual(propOrder(World), ["title", "inputs", "readouts", "fn", "figure", "leavesOut", "basis", "sources", "assumptions", "summary", "chart"]);
  assert.deepEqual(propOrder(WorldInput), ["id", "label", "min", "max", "step", "value", "unit"]);
  assert.deepEqual(propOrder(WorldReadout), ["id", "label", "unit"]);
  assert.deepEqual(propOrder(WorldChart), ["inputID", "readoutIDs"]);
});

test("world schema identity is deterministic over function and declared schema", async () => {
  const { worldSchemaKey } = await import("./components/World.js");
  assert.equal(worldSchemaKey(FN, INPUTS, READOUTS), worldSchemaKey(FN, INPUTS, READOUTS));
  assert.notEqual(worldSchemaKey(FN, INPUTS, READOUTS), worldSchemaKey(FN, [{ ...INPUTS[0], max: 9 }], READOUTS));
  assert.notEqual(worldSchemaKey(FN, INPUTS, READOUTS), worldSchemaKey(`${FN} `, INPUTS, READOUTS));
});

test("a scenario sweep samples 21 bounded points and retains other current controls", async () => {
  const { scenarioSweep } = await import("./components/World.js");
  const samples = scenarioSweep(INPUTS, { trays: 6, heat: 215 }, "heat");
  assert.equal(samples.length, 17, "the declared step is respected across the full legal range");
  assert.equal(samples[0].inputs.heat, 180);
  assert.equal(samples.at(-1).inputs.heat, 260);
  assert.ok(samples.every((sample) => sample.inputs.trays === 6));
  assert.ok(samples.every((sample) => (sample.inputs.heat - 180) % 5 === 0));
});

test("a dense range is sampled at most 21 legal distinct slider values", async () => {
  const { scenarioSweep } = await import("./components/World.js");
  const samples = scenarioSweep([{ id: "x", min: 0, max: 100, step: 1 }], { x: 33 }, "x");
  assert.equal(samples.length, 21);
  assert.equal(samples[0].inputs.x, 0);
  assert.equal(samples.at(-1).inputs.x, 100);
  assert.ok(samples.every((sample) => Number.isInteger(sample.inputs.x)));
});

test("restored scenario values reconcile, clamp, and drop unknown ids", async () => {
  const { restoreScenarioValues } = await import("./components/World.js");
  assert.deepEqual(restoreScenarioValues({ trays: 40, gone: 2, heat: "bad" }, INPUTS), { trays: 8, heat: 220 });
});

test("a World's figure array offers a Flow or a Sequence, and nothing else", async () => {
  const { Flow } = await import("./components/Flow.js");
  const { Sequence } = await import("./components/Sequence.js");
  const options = World.props.shape.figure.unwrap().element.options;
  assert.equal(options.length, 2);
  assert.ok(options.includes(Flow.ref));
  assert.ok(options.includes(Sequence.ref));
});

// ── The document ────────────────────────────────────────────────────────────

test("the oven fixture parses clean, and its figure is not in root", () => {
  const meta = createDocumentState().setDocument(OVEN, false, { maxWidth: 560 });
  assert.deepEqual(meta.errors, []);
  assert.deepEqual(meta.unresolved, []);
  assert.equal((OVEN.match(/^\w+ = World\(/gm) ?? []).length, 1);
  assert.ok(!/^root = Card\(\[[^\]]*bakes/m.test(OVEN), "the figure is named only in the world");
});

// ── Render errors ───────────────────────────────────────────────────────────

const errorsOf = (doc) => createDocumentState().setDocument(doc, false).errors;

const withWorld = (line, ...extra) =>
  [
    "root = Card([w1])",
    'in1 = WorldInput("trays", "Trays", 1, 8, 1, 4, "trays")',
    'ro1 = WorldReadout("loaves", "Loaves an hour", "loaves")',
    ...extra,
    line,
  ].join("\n");

test("a world with no inputs is one render error", () => {
  const errors = errorsOf(withWorld('w1 = World("The oven", [], [ro1], "return { loaves: 1 };")'));
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /w1/);
  assert.match(errors[0], /at least one input/);
});

test("a world with no readouts is one render error", () => {
  const errors = errorsOf(withWorld('w1 = World("The oven", [in1], [], "return { loaves: 1 };")'));
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /at least one readout/);
});

test("a world with an empty function is one render error", () => {
  const errors = errorsOf(withWorld('w1 = World("The oven", [in1], [ro1], "   ")'));
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /function/);
});

test("a world drawing two figures is one render error", () => {
  const errors = errorsOf(
    withWorld(
      'w1 = World("The oven", [in1], [ro1], "return { loaves: 1 };", [fig, fig2])',
      'n1 = FlowNode("oven", "Oven")',
      "fig = Flow([n1], [])",
      'm1 = FlowNode("oven", "Oven")',
      "fig2 = Flow([m1], [])",
    ),
  );
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /exactly one Flow or Sequence/);
});

test("a world whose figure is not a figure is one render error", () => {
  const errors = errorsOf(
    withWorld(
      'w1 = World("The oven", [in1], [ro1], "return { loaves: 1 };", [p1])',
      'p1 = Prose("Not a figure.", [])',
    ),
  );
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /exactly one Flow or Sequence/);
  assert.match(errors[0], /Prose/);
});

test("a figure token naming no readout is one render error", () => {
  const errors = errorsOf(
    withWorld(
      'w1 = World("The oven", [in1], [ro1], "return { loaves: 1 };", [fig])',
      'n1 = FlowNode("oven", "Oven", "{depth} of them")',
      "fig = Flow([n1], [])",
    ),
  );
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /depth/);
});

test("a world with no figure at all is no render error", () => {
  assert.deepEqual(errorsOf(withWorld('w1 = World("The oven", [in1], [ro1], "return { loaves: 1 };")')), []);
});

// ── The knobs ───────────────────────────────────────────────────────────────

test("a value is clamped into the input's own range before the call", () => {
  const input = INPUTS[0];
  assert.equal(clampValue(input, 4), 4);
  assert.equal(clampValue(input, 99), 8);
  assert.equal(clampValue(input, -3), 1);
  assert.equal(clampValue(input, "6"), 6);
  // Nothing readable as a number falls back to the input's own default.
  assert.equal(clampValue(input, "hot"), 4);
});

test("the defaults are the declared values, clamped", () => {
  assert.deepEqual(defaultValues(INPUTS), { trays: 4, heat: 220 });
  assert.deepEqual(defaultValues([{ id: "trays", min: 1, max: 8, step: 1, value: 40 }]), { trays: 8 });
});

test("moving one knob changes that one value and clamps it", () => {
  const values = defaultValues(INPUTS);
  assert.deepEqual(nextValues(values, INPUTS, "heat", 240), { trays: 4, heat: 240 });
  assert.deepEqual(nextValues(values, INPUTS, "heat", 900), { trays: 4, heat: 260 });
  // The object the caller held is not the object it gets back.
  assert.deepEqual(values, { trays: 4, heat: 220 });
});

test("a changed input schema preserves shared values, clamps them, adds defaults, and drops removed ids", () => {
  const next = [
    { id: "trays", min: 2, max: 5, step: 1, value: 3 },
    { id: "steam", min: 0, max: 1, step: 1, value: 0 },
  ];
  assert.deepEqual(reconcileValues({ trays: 8, heat: 220 }, next), { trays: 5, steam: 0 });
});

// ── The sandbox ─────────────────────────────────────────────────────────────

test("the worker source blinds the page's objects before the function runs", () => {
  const source = workerSource("return { seen: typeof fetch === 'undefined' ? 1 : 0 };");
  for (const name of ["window", "document", "fetch", "importScripts", "XMLHttpRequest"]) {
    assert.match(source, new RegExp(`self\\.${name}\\s*=\\s*undefined`), `${name} must be blinded`);
  }
  const posted = runWorkerSource(source, { requestId: "blind", values: { trays: 4 } });
  assert.deepEqual(posted, { requestId: "blind", ok: true, out: { seen: 1 } });
});

test("a function reaching for document or fetch finds undefined, not the page's objects", () => {
  const source = workerSource(
    "return { doc: typeof document === 'undefined' ? 1 : 0, win: typeof window === 'undefined' ? 1 : 0 };",
  );
  assert.deepEqual(runWorkerSource(source, { requestId: "blind", values: {} }).out, { doc: 1, win: 1 });
});

test("the worker source runs the function over the input object and posts the readouts", () => {
  const posted = runWorkerSource(workerSource(FN), { requestId: "oven", values: { trays: 4, heat: 220 } });
  assert.equal(posted.ok, true);
  assert.equal(posted.out.bake, 50);
  assert.equal(Math.round(posted.out.loaves * 100) / 100, 4.8);
});

test("the worker returns a starting baseline and two bounded sensitivity curves", () => {
  const message = runWorkerSource(workerSource("return { y: i.x * 2 };"), {
    requestId: "sweep-1",
    values: { x: 4 },
    baseline: { x: 2 },
    sweep: {
      readoutIds: ["y"],
      samples: [{ x: 1, inputs: { x: 1 } }, { x: 4, inputs: { x: 4 } }],
      baselineSamples: [{ x: 1, inputs: { x: 1 } }, { x: 4, inputs: { x: 4 } }],
    },
  });
  assert.deepEqual(message, {
    requestId: "sweep-1", ok: true, out: { y: 8 }, baseline: { y: 4 },
    curves: { current: { y: [[1, 2], [4, 8]] }, baseline: { y: [[1, 2], [4, 8]] } },
  });
});

test("a function that throws is reported, not swallowed", () => {
  const posted = runWorkerSource(workerSource("throw new Error('no oven');"), { requestId: "throw", values: {} });
  assert.equal(posted.ok, false);
  assert.match(posted.message, /no oven/);
});

test("the worker protocol correlates its reply with the request that caused it", () => {
  const posted = runWorkerSource(workerSource(FN), { requestId: "r-7", values: { trays: 4, heat: 220 } });
  assert.equal(posted.requestId, "r-7");
  assert.equal(posted.out.bake, 50);
});

// ── The runner ──────────────────────────────────────────────────────────────

test("a run posts the clamped inputs and resolves with the readouts", async () => {
  const sandbox = fakeSandbox((data) => ({ ok: true, requestId: data.requestId, out: { loaves: data.values.trays * 2 } }));
  const world = createWorld(FN, { spawn: () => sandbox });
  assert.deepEqual(await world.run({ trays: 4 }), { ok: true, out: { loaves: 8 } });
  assert.deepEqual(sandbox.posted[0].values, { trays: 4 });
  assert.match(sandbox.posted[0].requestId, /^world-/);
  // The same sandbox answers the next move; a slider does not respawn one.
  assert.deepEqual(await world.run({ trays: 6 }), { ok: true, out: { loaves: 12 } });
  assert.equal(sandbox.terminated, 0);
  world.dispose();
  assert.equal(sandbox.terminated, 1);
});

test("a function that never returns is terminated, and the run says so", async () => {
  // `while (true) {}` never answers, so the sandbox never posts back. The test
  // does not run it — the runner's own clock is what is under test.
  const sandbox = fakeSandbox(() => undefined);
  const world = createWorld("while (true) {}", { spawn: () => sandbox, timeoutMs: 5 });
  const result = await world.run({ trays: 4 });
  assert.equal(result.ok, false);
  assert.equal(result.message, TIMED_OUT);
  assert.equal(TIMED_OUT, "world timed out");
  assert.equal(sandbox.terminated, 1, "the timed-out sandbox is terminated");
  assert.equal(TIMEOUT_MS, 50);
});

test("a real worker stuck in user code can be terminated without hanging the test process", async () => {
  const source = [
    'const { parentPort } = require("node:worker_threads");',
    "globalThis.self = globalThis;",
    "self.postMessage = (message) => parentPort.postMessage(message);",
    "parentPort.on('message', (data) => self.onmessage({ data }));",
    workerSource("while (true) {}"),
  ].join("\n");
  const worker = new NodeWorker(source, { eval: true });
  await new Promise((resolve, reject) => {
    // Parallel test workers can take longer than a second to acquire their
    // own Node isolate. This bounds startup without confusing scheduler load
    // with an uninterruptible user function.
    const outer = setTimeout(() => reject(new Error("worker did not become ready")), 10_000);
    worker.once("online", () => {
      worker.postMessage({ requestId: "infinite", values: {} });
      setTimeout(() => {
        worker.terminate().then(() => {
          clearTimeout(outer);
          resolve();
        }, reject);
      }, 25);
    });
    worker.once("error", reject);
  });
});

test("a newer run settles the older promise and cannot accept its reply", async () => {
  const sandboxes = [];
  const world = createWorld(FN, {
    spawn: () => {
      const sandbox = fakeSandbox(() => undefined);
      sandboxes.push(sandbox);
      return sandbox;
    },
  });
  const old = world.run({ trays: 4 });
  const current = world.run({ trays: 6 });
  assert.deepEqual(await old, { ok: false, message: SUPERSEDED });
  assert.equal(sandboxes[0].terminated, 1);
  const currentRequest = sandboxes[1].posted[0];
  sandboxes[0].handler?.({ ok: true, requestId: sandboxes[0].posted[0].requestId, out: { loaves: 8 } });
  sandboxes[1].handler?.({ ok: true, requestId: currentRequest.requestId, out: { loaves: 12 } });
  assert.deepEqual(await current, { ok: true, out: { loaves: 12 } });
});

test("dispose settles an outstanding request instead of leaving its promise hanging", async () => {
  const sandbox = fakeSandbox(() => undefined);
  const world = createWorld(FN, { spawn: () => sandbox });
  const pending = world.run({ trays: 4 });
  world.dispose();
  assert.deepEqual(await pending, { ok: false, message: SUPERSEDED });
  assert.equal(sandbox.terminated, 1);
});

test("a sandbox that cannot start is said in words, not silence", async () => {
  const world = createWorld(FN, { spawn: () => null });
  assert.deepEqual(await world.run({ trays: 4 }), { ok: false, message: SANDBOX_UNAVAILABLE });
});

test("a sandbox that throws while starting or posting is reported as unavailable", async () => {
  const startFailure = createWorld(FN, { spawn: () => { throw new Error("blocked"); } });
  assert.deepEqual(await startFailure.run({}), { ok: false, message: SANDBOX_UNAVAILABLE });
  const postFailure = createWorld(FN, {
    spawn: () => ({ onMessage: () => {}, postMessage: () => { throw new Error("closed"); }, terminate: () => {} }),
  });
  assert.deepEqual(await postFailure.run({}), { ok: false, message: SANDBOX_UNAVAILABLE });
});

test("a thrown function resolves as a failure carrying its message", async () => {
  const world = createWorld(FN, {
    spawn: () => fakeSandbox((data) => ({ requestId: data.requestId, ok: false, message: "no oven" })),
  });
  assert.deepEqual(await world.run({}), { ok: false, message: "no oven" });
});

// ── The readouts ────────────────────────────────────────────────────────────

test("a reading is the number and its unit", () => {
  assert.equal(formatReading(363, "ms"), "363 ms");
  assert.equal(formatReading(4.8125, "loaves"), "4.81 loaves");
  assert.equal(formatReading(12, ""), "12");
});

test("the readouts are filled from the outputs, by id", () => {
  const { cells, errors } = readoutCells(READOUTS, { loaves: 4.8, bake: 50 });
  assert.deepEqual(errors, []);
  assert.deepEqual(
    cells.map((c) => [c.label, c.text]),
    [
      ["Loaves an hour", "4.8 loaves"],
      ["Bake time", "50 min"],
    ],
  );
});

test("a readout that is not a number shows a dash and is one render error", () => {
  const { cells, errors } = readoutCells(READOUTS, { loaves: 4.8, bake: "soon" });
  assert.deepEqual(errors, ["world readout bake is not a number"]);
  assert.equal(cells[1].text, NO_READING);
  assert.equal(NO_READING, "—");
  // NaN is not a reading either.
  assert.deepEqual(readoutCells(READOUTS, { loaves: NaN, bake: 1 }).errors, ["world readout loaves is not a number"]);
});

test("invalid input boundaries and non-finite values are diagnosed at the visible boundary", () => {
  assert.equal(clampValue({ min: 8, max: 1, value: NaN }, Infinity), 8);
  assert.equal(clampValue({ min: "no", max: "range", value: "also no" }, NaN), 0);
  const { cells, errors } = readoutCells([{ id: "answer", label: "Answer", unit: "" }], { answer: Infinity });
  assert.deepEqual(errors, ["world readout answer is not a number"]);
  assert.equal(cells[0].text, NO_READING);
});

test("before the first answer every readout is a dash, and nothing is an error", () => {
  const { cells, errors } = readoutCells(READOUTS, null);
  assert.deepEqual(errors, []);
  assert.deepEqual(
    cells.map((c) => c.text),
    [NO_READING, NO_READING],
  );
});

test("a null or falsey returned output is diagnosed rather than treated as a pending answer", () => {
  const one = [{ id: "answer", label: "Answer", unit: "" }];
  assert.deepEqual(readoutCells(one, null, true).errors, ["world readout answer is not a number"]);
  assert.deepEqual(readoutCells(one, false, true).errors, ["world readout answer is not a number"]);
  assert.deepEqual(readoutCells(one, 0, true).errors, ["world readout answer is not a number"]);
});

test("a prior answer is synchronously hidden when the current model or inputs get a new key", () => {
  const old = { key: "formula-a/input-4", out: { loaves: 8 }, error: "", pending: false, answered: true };
  assert.deepEqual(visibleAnswer(old, "formula-b/input-4"), {
    key: "formula-b/input-4", out: null, error: "", pending: true, answered: false,
  });
  assert.equal(visibleAnswer(old, old.key), old);
});

// ── The tokens in the figure ────────────────────────────────────────────────

test("a token is replaced by the reading, and an unknown one is left alone", () => {
  const byId = readingsById(READOUTS, { loaves: 4.8, bake: 50 });
  assert.deepEqual(substitute("first sample {bake}", byId), { text: "first sample 50 min", missing: [] });
  assert.deepEqual(substitute("{loaves} out of {bake}", byId), { text: "4.8 loaves out of 50 min", missing: [] });
  assert.deepEqual(substitute("depth {depth}", byId), { text: "depth {depth}", missing: ["depth"] });
  assert.deepEqual(substitute("", byId), { text: "", missing: [] });
});

test("a Flow's node detail and edge label carry the live readings", () => {
  const figure = {
    type: "element",
    typeName: "Flow",
    statementId: "bakes",
    props: {
      nodes: [{ props: { id: "oven", label: "Oven", detail: "{bake} a batch" } }],
      edges: [{ props: { from: "oven", to: "rack", carries: "{loaves} out" } }],
    },
  };
  const { kind, props, missing } = figureProps(figure, readingsById(READOUTS, { loaves: 4.8, bake: 50 }));
  assert.equal(kind, "Flow");
  assert.deepEqual(missing, []);
  assert.equal(props.nodes[0].detail, "50 min a batch");
  assert.equal(props.edges[0].carries, "4.8 loaves out");
});

test("a SequenceMessage's label and duration carry the live readings", () => {
  const figure = {
    type: "element",
    typeName: "Sequence",
    statementId: "bakes",
    props: {
      participants: ["Bench", "Oven"],
      messages: [{ props: { from: "Bench", to: "Oven", label: "first sample {loaves}", duration: "{bake}" } }],
    },
  };
  const { kind, props, missing } = figureProps(figure, readingsById(READOUTS, { loaves: 4.8, bake: 50 }));
  assert.equal(kind, "Sequence");
  assert.deepEqual(missing, []);
  assert.equal(props.messages[0].label, "first sample 4.8 loaves");
  assert.equal(props.messages[0].duration, "50 min");
});

// ── The view ────────────────────────────────────────────────────────────────

const view = (extra = {}) =>
  WorldView({
    title: "One oven, one morning",
    inputs: INPUTS,
    values: { trays: 4, heat: 220 },
    readouts: READOUTS,
    out: { loaves: 4.8, bake: 50 },
    error: "",
    figure: null,
    leavesOut: "proofing time, and the queue at the counter",
    onInput: () => {},
    blockId: "w1",
    ...extra,
  });

test("the world draws its title, one slider per input and one tile per readout", () => {
  const markup = renderToStaticMarkup(React.createElement(() => view()));
  assert.match(markup, /data-block-id="w1"/);
  assert.match(markup, /One oven, one morning/);
  assert.match(markup, /Trays/);
  assert.match(markup, /Temperature/);
  assert.match(markup, /Loaves an hour/);
  assert.match(markup, /4\.8 loaves/);
  assert.match(markup, /50 min/);
  assert.match(markup, /data-leaves-out="proofing time, and the queue at the counter"/);
  assert.doesNotMatch(markup, /leaves out:/);
});

test("the sensitivity figure labels both curves, endpoints, and the selected setting", () => {
  const markup = renderToStaticMarkup(React.createElement(() => view({
    basis: "observed",
    sources: ["measurements.csv:2-22"],
    summary: "At 8 cars/min, estimated wait is 16 minutes.",
    chart: { inputID: "heat", readoutIDs: ["bake"] },
    values: { trays: 4, heat: 220 },
    baseline: { loaves: 3, bake: 40 },
    curves: {
      current: { bake: [[180, 60], [220, 40], [260, 20]] },
      baseline: { bake: [[180, 60], [220, 40], [260, 20]] },
    },
  })));
  assert.match(markup, /Starting settings/);
  assert.match(markup, /Solid line: current settings/);
  assert.match(markup, /180/);
  assert.match(markup, /260/);
  assert.match(markup, /measurements\.csv:2-22/);
  assert.match(markup, /At 8 cars\/min, estimated wait is 16 minutes/);
});

test("a non-numeric sensitivity sweep is reported without invalid SVG coordinates", () => {
  const markup = renderToStaticMarkup(React.createElement(WorldChartView, {
    chart: { inputID: "heat", readoutIDs: ["bake"] },
    inputs: INPUTS, readouts: READOUTS, values: { heat: 220 }, pending: false,
    curves: { current: { bake: [[180, null], [260, Number.NaN]] }, baseline: { bake: [] } },
  }));
  assert.match(markup, /sensitivity curve unavailable/);
  assert.doesNotMatch(markup, /NaN/);
});

test("a timed-out or pending sweep points to calculation status instead of misdiagnosing data", () => {
  const markup = renderToStaticMarkup(React.createElement(WorldChartView, {
    chart: { inputID: "heat", readoutIDs: ["bake"] },
    inputs: INPUTS, readouts: READOUTS, values: { heat: 220 }, pending: false, curves: null,
  }));
  assert.match(markup, /no sensitivity samples are available/);
  assert.match(markup, /calculation status below/);
  assert.doesNotMatch(markup, /returned no finite values/);
});

test("the chart marks the exact selected slider value and includes its actual result in the scale", () => {
  const markup = renderToStaticMarkup(React.createElement(WorldChartView, {
    chart: { inputID: "x", readoutIDs: ["cost"] },
    inputs: [{ id: "x", label: "Trips", min: 0, max: 100, step: 1, unit: "trips" }],
    readouts: [{ id: "cost", label: "Cost", unit: "$" }], values: { x: 11 }, out: { cost: 25 }, pending: false,
    curves: { current: { cost: [[0, 0], [5, 5], [10, 10], [100, 10]] }, baseline: { cost: [[0, 0], [5, 5], [10, 10], [100, 10]] } },
  }));
  assert.match(markup, /cx="87\.28"/);
  assert.match(markup, /<text x="56" y="77" text-anchor="end"/);
  assert.match(markup, /d="M60\.0,/);
  assert.match(markup, /Current position: 11 trips gives 25 \$\./);
  assert.match(markup, />25 \$</, "the displayed y scale includes the actual current result");
});

test("each slider carries its own range, step and current value", () => {
  const ranges = elements(view()).filter((el) => el.type === "input" && el.props.type === "range");
  assert.equal(ranges.length, 2);
  assert.deepEqual(
    ranges.map((r) => [r.props.min, r.props.max, r.props.step, r.props.value]),
    [
      [1, 8, 1, 4],
      [180, 260, 5, 220],
    ],
  );
});

test("dragging a slider reports the input it belongs to and the number it reads", () => {
  const moves = [];
  const ranges = elements(view({ onInput: (id, value) => moves.push([id, value]) })).filter(
    (el) => el.type === "input" && el.props.type === "range",
  );
  ranges[1].props.onChange({ target: { value: "240" } });
  assert.deepEqual(moves, [["heat", 240]]);
});

test("the readouts show dashes and the timeout is said in words when the world times out", () => {
  const markup = renderToStaticMarkup(React.createElement(() => view({ out: null, error: TIMED_OUT })));
  assert.match(markup, /world timed out/);
  assert.match(markup, /—/);
  assert.ok(!/4\.8 loaves/.test(markup));
});

test("pending work clears old readouts and says it is updating", () => {
  const markup = renderToStaticMarkup(React.createElement(() => view({ out: null, pending: true })));
  assert.match(markup, /updating…/);
  assert.match(markup, /—/);
  assert.ok(!/4\.8 loaves/.test(markup));
});

test("a readout that is not a number is said under the block", () => {
  const markup = renderToStaticMarkup(React.createElement(() => view({ out: { loaves: 4.8, bake: "soon" } })));
  assert.match(markup, /world readout bake is not a number/);
});

test("the figure under the sliders reads out the current values", () => {
  const figure = {
    type: "element",
    typeName: "Sequence",
    statementId: "bakes",
    props: {
      participants: ["Bench", "Oven"],
      messages: [{ props: { from: "Bench", to: "Oven", label: "first sample {loaves}", duration: "{bake}" } }],
    },
  };
  const markup = renderToStaticMarkup(React.createElement(() => view({ figure })));
  assert.match(markup, /first sample 4\.8 loaves/);
  assert.match(markup, /50 min/);
  // The figure keeps its OWN statement id, so a selection over it resolves there.
  assert.match(markup, /data-block-id="bakes"/);
});

// ── The island ──────────────────────────────────────────────────────────────

test("the oven fixture renders its sliders and its figure", () => {
  const markup = renderToStaticMarkup(
    React.createElement(Renderer, { response: OVEN, library: canvasIslandLibrary, isStreaming: false }),
  );
  assert.match(markup, /data-block-id="w1"/);
  assert.match(markup, /type="range"/);
  assert.match(markup, /data-leaves-out=/);
});

// ── The catalogue the author model reads ────────────────────────────────────

test("the model-facing groups brief the model on World", () => {
  const group = canvasIslandComponentGroups.find((g) => g.components.includes("World"));
  assert.ok(group, "componentGroups must carry a group that names World");
  const notes = group.notes.join("\n");
  assert.match(notes, /what if/i);
  assert.match(notes, /content and evidence/i);
  assert.match(notes, /never from a topic name/i);
  assert.match(notes, /WorldChart\(inputID, readoutIDs\)/);
  assert.match(notes, /basis is observed, sourced or illustrative/i);
  assert.match(notes, /summary/);
});
