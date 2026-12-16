import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import { checkDocument } from "./figure-checks.js";

// Each fixtures/sim case is a document the page drew and the findings a person would agree with.

const fixtures = join(dirname(fileURLToPath(import.meta.url)), "..", "fixtures");
const read = (name) => readFileSync(join(fixtures, name), "utf8");
const has = (findings, check, figure) => findings.some((f) => f.check === check && (!figure || f.figure === figure));

for (const file of readdirSync(join(fixtures, "sim")).filter((f) => f.endsWith(".openui-lang"))) {
  const expect = JSON.parse(read(join("sim", file.replace(/\.openui-lang$/, ".expect.json"))));
  test(`sim case ${file}: ${expect.why}`, () => {
    const { findings } = checkDocument(read(join("sim", file)));
    for (const { check, figure } of expect.fires ?? []) assert.ok(has(findings, check, figure), `${check} on ${figure} should fire: ${JSON.stringify(findings)}`);
    for (const { check, figure } of expect.quiet ?? []) assert.ok(!has(findings, check, figure), `${check} on ${figure} should stay quiet`);
    if (expect.clean) assert.deepEqual(findings, []);
  });
}

for (const file of ["voi135-request-path.openui-lang", "voi136-bytes-versus-tokens.openui-lang", "kitchen-sink.openui-lang"]) {
  test(`clean control ${file} has no figure findings`, () => {
    const { findings } = checkDocument(read(file));
    assert.deepEqual(findings.filter((f) => f.check !== "render-error"), []);
  });
}

const doc = (...lines) => lines.join("\n");
const flow = (name, nodes, edges) => [
  ...nodes.map((id) => `${name}_${id} = FlowNode("${id}", "${id.toUpperCase()}", "")`),
  ...edges.map(([a, b], i) => `${name}_e${i} = FlowEdge("${a}", "${b}", "data")`),
  `${name} = Flow([${nodes.map((id) => `${name}_${id}`).join(", ")}], [${edges.map((_, i) => `${name}_e${i}`).join(", ")}])`,
];

test("one connected flow passes", () => {
  const { findings } = checkDocument(doc("root = Card([f])", ...flow("f", ["a", "b", "c"], [["a", "b"], ["b", "c"]])));
  assert.deepEqual(findings, []);
});

test("a flow in two pieces fails flow-pieces", () => {
  const { findings } = checkDocument(doc("root = Card([f])", ...flow("f", ["a", "b", "c", "d"], [["a", "b"], ["c", "d"]])));
  assert.ok(has(findings, "flow-pieces", "f"), JSON.stringify(findings));
});

test("a shared id in another column fails variants-misaligned", () => {
  const { findings } = checkDocument(doc(
    "root = Card([v])",
    ...flow("x", ["a", "b", "c"], [["a", "b"], ["b", "c"]]),
    ...flow("y", ["a", "b", "c"], [["a", "c"], ["c", "b"]]),
    'v = Variants("T", ["one", "two"], [x, y])',
  ));
  assert.ok(has(findings, "variants-misaligned", "v"), JSON.stringify(findings));
});

test("identical states fail variants-same", () => {
  const { findings } = checkDocument(doc(
    "root = Card([v])",
    ...flow("x", ["a", "b"], [["a", "b"]]),
    ...flow("y", ["a", "b"], [["a", "b"]]),
    'v = Variants("T", ["one", "two"], [x, y])',
  ));
  assert.ok(has(findings, "variants-same", "v"), JSON.stringify(findings));
});

test("a lane no message touches fails sequence-unused-lane", () => {
  const { findings } = checkDocument(doc(
    "root = Card([s])",
    'm1 = SequenceMessage("A", "B", "hello", "")',
    's = Sequence(["A", "B", "C"], [m1])',
  ));
  assert.ok(has(findings, "sequence-unused-lane", "s"), JSON.stringify(findings));
});

test("text-only components are listed render-only and render", () => {
  const { findings, components } = checkDocument(doc("root = Card([p])", 'p = Prose("Hello there.", [])'));
  assert.deepEqual(findings, []);
  assert.ok(components.Prose === "render-only");
});
