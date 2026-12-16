import test from "node:test";
import assert from "node:assert/strict";
import {
  getScenarioValues,
  resetScenarioDocument,
  scenarioChangeMessage,
  setScenarioValues,
  subscribeScenarioValues,
} from "./scenario-state.js";

test("document replacement clears cached scenarios and messages carry exact DSL text", () => {
  resetScenarioDocument("root = Card([w])\nw = World()", 1);
  setScenarioValues([{ statementID: "w", schemaKey: "schema-a", values: { trays: 6 } }]);
  assert.deepEqual(getScenarioValues("w", "schema-a"), { trays: 6 });
  resetScenarioDocument("root = Card([p])\np = Prose()", 2);
  assert.equal(getScenarioValues("w", "schema-a"), null);
  assert.deepEqual(scenarioChangeMessage("w", "schema-a", { trays: 7 }), {
    type: "scenarioChanged", statementID: "w", schemaKey: "schema-a", values: { trays: 7 },
    documentText: "root = Card([p])\np = Prose()",
  });
});

test("restored entries are filtered and looked up by statement and opaque schema identity", () => {
  resetScenarioDocument("doc", 1);
  setScenarioValues([
    { statementID: "w", schemaKey: "a", values: { x: 1 } },
    { statementID: "w", schemaKey: "b", values: { x: 2 } },
    { statementID: "", schemaKey: "a", values: { x: 3 } },
  ]);
  assert.deepEqual(getScenarioValues("w", "a"), { x: 1 });
  assert.deepEqual(getScenarioValues("w", "b"), { x: 2 });
  assert.equal(getScenarioValues("w", "c"), null);
});

test("a delayed interaction from a retired document cannot be stamped with the new document", () => {
  const oldRevision = resetScenarioDocument("old document", 1);
  resetScenarioDocument("new document", 2);
  assert.equal(scenarioChangeMessage("w", "schema", { x: 9 }, oldRevision), null);
});

test("late native restore values notify already-mounted Worlds without becoming edits", () => {
  resetScenarioDocument("doc", 1);
  let notified = 0;
  const unsubscribe = subscribeScenarioValues(() => { notified += 1; });
  setScenarioValues([{ statementID: "w", schemaKey: "a", values: { x: 3 } }]);
  unsubscribe();
  assert.equal(notified, 1);
  assert.deepEqual(getScenarioValues("w", "a"), { x: 3 });
});

test("document replacement and an explicit empty restore tell mounted Worlds to reset", () => {
  resetScenarioDocument("old", 1);
  setScenarioValues([{ statementID: "w", schemaKey: "a", values: { x: 9 } }]);
  let notifications = 0;
  const unsubscribe = subscribeScenarioValues(() => { notifications += 1; });
  resetScenarioDocument("new", 2);
  assert.equal(getScenarioValues("w", "a"), null);
  setScenarioValues([]);
  unsubscribe();
  assert.equal(notifications, 2);
});
