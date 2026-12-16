import test from "node:test";
import assert from "node:assert/strict";
import vm from "node:vm";
import { createExampleExperiment, experimentWorkerSource } from "./example-experiment.js";

const config = () => ({
  key: "lesson-a", title: "Try a different starting point",
  inputs: [
    { id: "start", label: "Start", kind: "number", value: 2, min: 0, max: 10, step: 1 },
    { id: "order", label: "Order", kind: "choice", value: "first", options: [
      { value: "first", label: "First" }, { value: "last", label: "Last" },
    ] },
  ], values: {}, compute: "base.answer = i.start; return base;", form: { steps: [], things: [] },
});

function setup(options = {}) {
  const workers = [], posts = [], states = [];
  const spawn = () => {
    const worker = { killed: false, handler: null, request: null,
      onMessage(fn) { this.handler = fn; if (options.ready !== false) fn({ ready: true }); },
      postMessage(request) { this.request = request; },
      terminate() { this.killed = true; },
      answer(form = { steps: [], things: [] }) {
        this.handler({ id: this.request.id, ok: true, form });
      },
    };
    workers.push(worker);
    return worker;
  };
  const controller = createExampleExperiment({ spawn, debounceMs: 0,
    post: (message) => posts.push(message), onChange: (state) => states.push(state), ...options });
  return { controller, workers, posts, states };
}
const tick = () => new Promise((resolve) => setTimeout(resolve, 5));

test("native envelope installs controls without recomputing the initial picture", () => {
  const { controller, workers, posts } = setup();
  const original = config();
  controller.set({ v: 1, type: "setExampleExperiment", configJSON: JSON.stringify(original) });
  assert.equal(workers.length, 0);
  assert.equal(posts.length, 0);
  assert.deepEqual(controller.state().values, { start: 2, order: "first" });
  controller.set({ configJSON: null });
  assert.equal(controller.state(), null);
});

test("rapid input changes coalesce, clamp to declared values, and clone the original form", async () => {
  const { controller, workers, posts } = setup();
  const original = config();
  controller.set(original);
  original.form.things.push({ id: "changed-after-install" });
  controller.change("start", 3);
  controller.change("start", 50);
  controller.change("order", "last");
  await tick();
  assert.equal(workers.length, 1);
  assert.deepEqual(workers[0].request.values, { start: 10, order: "last" });
  assert.deepEqual(workers[0].request.base, { steps: [], things: [] });
  workers[0].answer({ steps: [], answer: 10 });
  assert.equal(workers[0].killed, true);
  assert.deepEqual(posts, [{ type: "exampleExperiment", key: "lesson-a",
    values: { start: 10, order: "last" }, form: { steps: [], answer: 10 } }]);
  controller.dispose();
});

test("new input immediately invalidates an older worker result", async () => {
  const { controller, workers, posts } = setup();
  controller.set(config());
  controller.change("start", 3);
  await tick();
  controller.change("start", 4);
  assert.equal(workers[0].killed, true);
  workers[0].answer({ steps: [], answer: 3 });
  await tick();
  assert.equal(posts.length, 0);
  workers[1].answer({ steps: [], answer: 4 });
  assert.equal(posts.length, 1);
  assert.equal(posts[0].form.answer, 4);
  controller.dispose();
});

test("replacement and disposal reject late results belonging to another lesson", async () => {
  const { controller, workers, posts } = setup();
  controller.set(config());
  controller.change("start", 3);
  await tick();
  controller.set({ ...config(), key: "lesson-b" });
  workers[0].answer();
  assert.equal(posts.length, 0);
  controller.change("start", 4);
  await tick();
  controller.dispose();
  workers[1].answer();
  assert.equal(posts.length, 0);
});

test("timeout terminates computation and leaves the previous scene untouched", async () => {
  const { controller, workers, posts } = setup({ timeoutMs: 10 });
  controller.set(config());
  controller.change("start", 3);
  await new Promise((resolve) => setTimeout(resolve, 30));
  assert.equal(workers[0].killed, true);
  assert.equal(posts.length, 0);
  assert.match(controller.state().error, /too long/);
  assert.equal(controller.state().busy, false);
  controller.dispose();
});

test("Step and Play post only native actions; Reset restores defaults and recomputes", async () => {
  const { controller, workers, posts } = setup();
  controller.set(config());
  controller.action("step"); controller.action("play");
  assert.deepEqual(posts.map((p) => p.action), ["step", "play"]);
  controller.change("start", 8);
  controller.action("step");
  assert.equal(posts.length, 2, "cannot play a prior picture while new input is pending");
  await tick(); workers[0].answer();
  controller.action("reset");
  assert.deepEqual(controller.state().values, { start: 2, order: "first" });
  assert.deepEqual(posts.at(-1), { type: "exampleExperimentAction", key: "lesson-a", action: "reset" });
  await tick();
  assert.deepEqual(workers[1].request.values, { start: 2, order: "first" });
  workers[1].answer();
  assert.equal(posts.at(-1).type, "exampleExperiment");
  controller.dispose();
});

test("worker hides network and DOM globals and catches invalid compute output", () => {
  const messages = [];
  const context = { postMessage: (message) => messages.push(message), fetch() {}, WebSocket() {},
    document: {}, navigator: {}, structuredClone };
  context.self = context;
  vm.runInNewContext(experimentWorkerSource(
    "base.hidden = [typeof fetch, typeof WebSocket, typeof document, typeof navigator]; base.answer=i.start; return base;"), context);
  messages.length = 0;
  context.onmessage({ data: { id: 1, values: { start: 4 }, base: { steps: [] } } });
  assert.equal(messages[0].ok, true);
  assert.deepEqual(Array.from(messages[0].form.hidden), ["undefined", "undefined", "undefined", "undefined"]);
  assert.equal(messages[0].form.answer, 4);
});

test("bad output reports a plain error without posting a replacement scene", async () => {
  const { controller, workers, posts } = setup();
  controller.set(config());
  controller.change("start", 3);
  await tick();
  workers[0].answer({ answer: 4 });
  assert.equal(posts.length, 0);
  assert.match(controller.state().error, /complete example/);
  controller.action("step"); controller.action("play");
  assert.equal(posts.length, 0, "a failed calculation cannot play a picture for different inputs");
  controller.dispose();
});


test("named part access changes the canonical arrays without duplicating state in JSON", () => {
  const messages = [];
  const context = { postMessage: message => messages.push(message) };
  context.self = context;
  vm.runInNewContext(experimentWorkerSource("base.rate={id:'rate',values:{value:i.rate}}; base.points.rows[0].cells[0]=i.rate*2; return base;"), context);
  messages.length = 0;
  context.onmessage({ data: { id: 2, values: { rate: 0.4 }, base: {
    steps: [], things: [{ id: "rate", values: { value: 0.2 } }],
    tables: [{ id: "points", rows: [{ cells: [0.4] }] }],
  } } });
  assert.equal(messages[0].ok, true);
  assert.equal(messages[0].form.things[0].values.value, 0.4);
  assert.equal(messages[0].form.tables[0].rows[0].cells[0], 0.8);
  assert.equal(Object.hasOwn(messages[0].form, "rate"), false);
  assert.equal(Object.hasOwn(messages[0].form, "points"), false);
});


test("worker startup has its own allowance before the calculation deadline", async () => {
  const { controller, workers } = setup({ ready: false, timeoutMs: 10 });
  controller.set(config()); controller.change("start", 3);
  await tick();
  await new Promise(resolve => setTimeout(resolve, 25));
  assert.equal(workers[0].killed, false);
  workers[0].handler({ ready: true });
  await new Promise(resolve => setTimeout(resolve, 25));
  assert.equal(workers[0].killed, true);
  assert.match(controller.state().error, /too long/);
  controller.dispose();
});
