// Run with: node --test src/restore.test.mjs
//
// `updateScene` does not normalise elements; a missing opacity, strokeWidth or angle renders as
// NaN, an invisible element, and NaN bounds.
// `restoreElements` is Excalidraw's own normaliser, which main.jsx runs on every incoming element.
// This pins what it buys, against the real library.
import test from "node:test";
import assert from "node:assert/strict";
import { restoreElements } from "./excalidraw-in-node.mjs";

/** An element missing fields the renderer reads. */
function asWeUsedToRenderIt() {
  return {
    id: "n1",
    type: "rectangle",
    x: 0,
    y: 0,
    width: 160,
    height: 80,
    strokeColor: "#1e1e1e",
    backgroundColor: "#6741d9",
    customData: { id: "n1", kind: "node", author: "model" },
    version: 1,
    versionNonce: 5863588,
    seed: 2353832808,
    updated: 1700000000000,
    isDeleted: false,
  };
}

test("the element we used to emit really is missing what the renderer reads", () => {
  const legacy = asWeUsedToRenderIt();
  for (const key of ["opacity", "strokeWidth", "angle", "groupIds", "fillStyle"]) {
    assert.equal(legacy[key], undefined, `${key} should be absent — this is the bug`);
  }
  // …and that is exactly what NaN comes from.
  assert.ok(Number.isNaN(legacy.opacity / 100));
  assert.ok(Number.isNaN(legacy.angle + 0));
});

test("restoreElements fills every field the renderer reads", () => {
  const [restored] = restoreElements([asWeUsedToRenderIt()], null);
  assert.equal(restored.opacity, 100);
  assert.ok(Number.isFinite(restored.strokeWidth));
  assert.ok(Number.isFinite(restored.angle));
  assert.ok(Number.isFinite(restored.roughness));
  assert.deepEqual(restored.groupIds, []);
  assert.equal(typeof restored.fillStyle, "string");
  assert.equal(typeof restored.strokeStyle, "string");
  assert.equal(restored.locked, false);
  assert.equal(restored.isDeleted, false);
  assert.equal(restored.frameId, null);
  assert.equal(restored.link, null);
});

test("restoreElements keeps the identity the app stamped on the element", () => {
  const [restored] = restoreElements([asWeUsedToRenderIt()], null);
  assert.deepEqual(restored.customData, { id: "n1", kind: "node", author: "model" });
  assert.equal(restored.id, "n1");
  assert.equal(restored.backgroundColor, "#6741d9");
  assert.equal(restored.width, 160);
  assert.equal(restored.height, 80);
});
