import test from "node:test";
import assert from "node:assert/strict";
import { layOutFlow } from "./components/Flow.js";
import { CYCLIC_DOC, flowOf } from "./flow-fixture.mjs";

// An authored Flow with 11 nodes, 17 edges and five two-way pairs, which once laid out ~16,000 px
// wide. Kept verbatim (minus its SPOKEN line) in fixtures/voi133-cyclic-flow.openui-lang.

test("the hand-run flow lays out in at most six columns, every box inside the figure", () => {
  const { nodes, edges, title } = flowOf(CYCLIC_DOC);
  assert.equal(nodes.length, 11);
  assert.equal(edges.length, 17);
  const laid = layOutFlow(nodes, edges, title);
  assert.ok(laid.layers <= 6, `expected at most 6 layers, got ${laid.layers}`);
  assert.equal(laid.nodes.length, 11);
  for (const node of laid.nodes) {
    assert.ok(node.layer < nodes.length, `${node.id} sits in layer ${node.layer}`);
    assert.ok(node.x >= 0 && node.x + node.width <= laid.width, `${node.id} runs past the figure's width`);
    assert.ok(node.y >= 0 && node.y + node.height <= laid.height, `${node.id} runs past the figure's height`);
  }
  assert.deepEqual(laid.warnings, []);
  // Five two-way pairs, each drawn once: 17 edges become 12.
  assert.equal(laid.edges.length, 12);
  assert.equal(laid.edges.filter((e) => e.twoWay).length, 5);
});

test("a cyclic graph never takes more columns than it has nodes", () => {
  const ids = ["a", "b", "c", "d", "e"];
  const nodes = ids.map((id) => ({ id, label: id.toUpperCase() }));
  const edges = [];
  for (const from of ids) for (const to of ids) if (from !== to) edges.push({ from, to, carries: `${from}${to}` });
  const laid = layOutFlow(nodes, edges);
  assert.ok(laid.layers <= nodes.length, `got ${laid.layers} layers for ${nodes.length} nodes`);
});

test("a pure two-node cycle is two columns and one edge with both labels", () => {
  const laid = layOutFlow(
    [
      { id: "a", label: "A" },
      { id: "b", label: "B" },
    ],
    [
      { from: "a", to: "b", carries: "the request" },
      { from: "b", to: "a", carries: "the reply" },
    ],
  );
  assert.equal(laid.layers, 2);
  assert.equal(laid.edges.length, 1, "a two-way pair is drawn as one edge");
  const [edge] = laid.edges;
  assert.equal(edge.twoWay, true);
  assert.equal(edge.from, "a");
  assert.equal(edge.to, "b");
  const chip = edge.label.lines.join(" ");
  assert.ok(chip.includes("the request"), `the chip must carry the forward label — got: ${chip}`);
  assert.ok(chip.includes("the reply"), `the chip must carry the reverse label — got: ${chip}`);
  // Arrowheads at both ends.
  assert.equal(edge.heads.length, 2);
});

test("a remaining back edge routes below the row, its chip on the lower curve", () => {
  const laid = layOutFlow(
    [
      { id: "a", label: "Intake" },
      { id: "b", label: "Wash" },
      { id: "c", label: "Inspect" },
    ],
    [
      { from: "a", to: "b", carries: "crates" },
      { from: "b", to: "c", carries: "washed crates" },
      { from: "c", to: "a", carries: "rejects, to wash again" },
    ],
  );
  assert.equal(laid.layers, 3);
  const back = laid.edges.find((e) => e.from === "c" && e.to === "a");
  assert.ok(back, "the back edge is drawn, not dropped");
  assert.equal(back.route, "below");
  const lowestBox = Math.max(...laid.nodes.map((n) => n.y + n.height));
  assert.ok(back.label.y >= lowestBox, `the back edge's chip (y=${back.label.y}) must sit below the boxes (${lowestBox})`);
  assert.ok(back.label.y + back.label.height <= laid.height, "the chip is inside the figure");
  for (const node of laid.nodes) {
    const n = { x: node.x, y: node.y, width: node.width, height: node.height };
    const l = back.label;
    const overlaps = l.x < n.x + n.width && n.x < l.x + l.width && l.y < n.y + n.height && n.y < l.y + l.height;
    assert.ok(!overlaps, `the back edge's chip is drawn over ${node.id}`);
  }
});

// The acyclic kitchen-sink quay flow's layout: an acyclic flow must come out unchanged by the cycle
// handling.
test("an acyclic flow's layout is unchanged", () => {
  const nodes = [
    { id: "quay", label: "Quay" },
    { id: "yard", label: "Yard stack", detail: "dry boxes wait here", tone: "accent" },
    { id: "chill", label: "Chilled row" },
    { id: "gate", label: "Gate" },
    { id: "rail", label: "Rail head" },
  ];
  const edges = [
    { from: "quay", to: "yard", carries: "dry boxes" },
    { from: "quay", to: "chill", carries: "boxes still plugged in" },
    { from: "yard", to: "gate", carries: "road-bound boxes" },
    { from: "chill", to: "gate", carries: "chilled, on a genset" },
    { from: "yard", to: "rail", carries: "block-train loads" },
  ];
  const laid = layOutFlow(nodes, edges, "The quay, end to end");
  assert.deepEqual(
    laid.nodes.map((n) => [n.id, n.layer, n.x, n.y]),
    [
      ["quay", 0, 15, 69],
      ["yard", 1, 271.4, 36],
      ["chill", 1, 271.4, 102],
      ["gate", 2, 561.2, 36],
      ["rail", 2, 561.2, 102],
    ],
  );
  assert.equal(laid.width, 672.2);
  assert.equal(laid.height, 161);
  assert.ok(laid.edges.every((e) => !e.twoWay && e.route === "forward"));
});
