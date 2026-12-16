// Run with: node --test src/motion.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { planMoves, positionAt, TOKEN_MOVE_MS, STAGGER_MS, ARC_MIN, ARC_MAX } from "./motion.js";

const token = (id, x, y, extra = {}) => ({ id, x, y, customData: { role: "token" }, ...extra });
const live = (...els) => new Map(els.map((e) => [e.id, e]));

test("the move lasts 900 ms and groups start 150 ms apart", () => {
  assert.equal(TOKEN_MOVE_MS, 900);
  assert.equal(STAGGER_MS, 150);
});

test("one moving item: no stagger, total is one move", () => {
  const plan = planMoves(live(token("a", 0, 0)), [token("a", 100, 0)]);
  assert.equal(plan.groups, 1);
  assert.equal(plan.totalMs, 900);
  assert.equal(plan.moves.get("a").delayMs, 0);
});

test("several items stagger in the order given, a label moves with its item", () => {
  const was = live(token("a", 0, 0), token("b", 100, 0), token("c", 200, 0), { id: "a-label", x: 5, y: 5, customData: { parent: "a" }, containerId: "a" });
  const next = [
    token("c", 100, 0), token("a", 200, 0),
    { id: "a-label", x: 205, y: 5, customData: { parent: "a" }, containerId: "a" },
    token("b", 0, 0),
  ];
  const plan = planMoves(was, next);
  assert.equal(plan.groups, 3);
  assert.equal(plan.moves.get("c").delayMs, 0);
  assert.equal(plan.moves.get("a").delayMs, 150);
  assert.equal(plan.moves.get("a-label").delayMs, 150);
  assert.equal(plan.moves.get("b").delayMs, 300);
  assert.equal(plan.totalMs, 900 + 2 * 150);
});

test("elements that do not move, or are not tokens or members, are not planned", () => {
  const was = live(token("a", 0, 0), { id: "box", x: 0, y: 0 }, { id: "arr", type: "arrow", x: 0, y: 0, customData: { parent: "a" } });
  const plan = planMoves(was, [token("a", 0, 0), { id: "box", x: 50, y: 0 }, { id: "arr", type: "arrow", x: 9, y: 9, customData: { parent: "a" } }]);
  assert.equal(plan.moves.size, 0);
  assert.equal(plan.totalMs, 0);
});

test("the path rises, peaks mid-way and lands exactly", () => {
  const plan = planMoves(live(token("a", 0, 0)), [token("a", 200, 0)]);
  const move = plan.moves.get("a");
  assert.ok(move.lift >= ARC_MIN && move.lift <= ARC_MAX);
  const start = positionAt(move, 0);
  const mid = positionAt(move, 450);
  const end = positionAt(move, 900);
  assert.deepEqual([start.x, start.y], [0, 0]);
  assert.ok(mid.y < -ARC_MIN + 1, `mid y ${mid.y}`);
  assert.equal(mid.x, 100);
  assert.deepEqual([end.x, end.y], [200, 0]);
});

test("before its delay an item sits at its old place; arc false is a straight line", () => {
  const was = live(token("a", 0, 0), token("b", 0, 50));
  const plan = planMoves(was, [token("a", 100, 0), token("b", 100, 50)]);
  const b = plan.moves.get("b");
  assert.deepEqual(positionAt(b, 100), { x: 0, y: 50 });
  assert.equal(positionAt(b, 150 + 450, { arc: false }).y, 50);
});
