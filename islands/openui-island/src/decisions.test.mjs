import test from "node:test";
import assert from "node:assert/strict";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createDecisionStore, decisionActionMessage } from "./decisions.js";
import { DecisionList } from "./components/Decision.js";

// The island's decision piece: `islandAPI.showDecision` and `islandAPI.closeDecision`; a press
// posts an action with a JSON `params` of `id` and `choice`.

function harness() {
  const posted = [];
  const changes = [];
  const store = createDecisionStore({ post: (m) => posted.push(m), onChange: (list) => changes.push(list) });
  return { store, posted, changes };
}

function render(store) {
  return renderToStaticMarkup(React.createElement(DecisionList, { decisions: store.list(), onChoose: () => {} }));
}

test("showDecision adds an open piece with the given question and options", () => {
  const { store, changes } = harness();
  store.show({ id: "c1", question: "Delete the build folder?", options: ["Allow", "Deny"] });
  assert.deepEqual(store.list(), [
    { id: "c1", question: "Delete the build folder?", options: ["Allow", "Deny"], status: "open", choice: null },
  ]);
  assert.equal(changes.length, 1);
});

test("showDecision defaults the options to Yes and No", () => {
  const { store } = harness();
  store.show({ id: "c1", question: "Go ahead?" });
  assert.deepEqual(store.list()[0].options, ["Yes", "No"]);
  store.show({ id: "c2", question: "Go ahead?", options: [] });
  assert.deepEqual(store.list()[1].options, ["Yes", "No"]);
});

test("showDecision without an id is ignored", () => {
  const { store } = harness();
  assert.equal(store.show({ question: "No id?" }), null);
  assert.equal(store.show(null), null);
  assert.equal(store.list().length, 0);
});

test("a second showDecision with the same id replaces the first in place", () => {
  const { store } = harness();
  store.show({ id: "a", question: "First?" });
  store.show({ id: "b", question: "Other?" });
  store.choose("a", "Yes");
  store.show({ id: "a", question: "First, reworded?", options: ["Allow", "No"] });
  assert.deepEqual(store.list().map((d) => d.id), ["a", "b"]);
  assert.deepEqual(store.list()[0], {
    id: "a",
    question: "First, reworded?",
    options: ["Allow", "No"],
    status: "open",
    choice: null,
  });
});

test("pressing a button posts the decision action with params as a JSON string", () => {
  const { store, posted } = harness();
  store.show({ id: "c1", question: "Run it?", options: ["Yes", "No"] });
  assert.equal(store.choose("c1", "Yes"), true);
  assert.deepEqual(posted, [
    { type: "action", actionType: "decision", params: JSON.stringify({ id: "c1", choice: "Yes" }), message: "Yes" },
  ]);
  assert.deepEqual(JSON.parse(posted[0].params), { id: "c1", choice: "Yes" });
  assert.deepEqual(store.list()[0], {
    id: "c1",
    question: "Run it?",
    options: ["Yes", "No"],
    status: "answered",
    choice: "Yes",
  });
});

test("a decision answers once: a second press and a press after close post nothing", () => {
  const { store, posted } = harness();
  store.show({ id: "c1", question: "Run it?" });
  store.choose("c1", "No");
  assert.equal(store.choose("c1", "Yes"), false);
  store.show({ id: "c2", question: "And this?" });
  store.close("c2");
  assert.equal(store.choose("c2", "Yes"), false);
  assert.equal(store.choose("missing", "Yes"), false);
  assert.equal(store.choose("c1", "Maybe"), false);
  assert.deepEqual(posted, [decisionActionMessage("c1", "No")]);
});

test("closeDecision marks the piece resolved, keeps the record and keeps an existing answer", () => {
  const { store, posted } = harness();
  store.show({ id: "c1", question: "Run it?" });
  assert.equal(store.close("c1"), true);
  assert.deepEqual(store.list()[0], { id: "c1", question: "Run it?", options: ["Yes", "No"], status: "closed", choice: null });
  store.show({ id: "c2", question: "Then this?" });
  store.choose("c2", "Yes");
  assert.equal(store.close("c2"), false);
  assert.equal(store.list()[1].status, "answered");
  assert.equal(store.close("missing"), false);
  assert.equal(posted.length, 1);
});

test("an open piece renders the question and one enabled button per option", () => {
  const { store } = harness();
  store.show({ id: "c1", question: "Delete the build folder?", options: ["Allow", "Deny"] });
  const html = render(store);
  assert.match(html, /role="group"/);
  assert.match(html, /aria-labelledby="cm-decision-q-c1"/);
  assert.match(html, /id="cm-decision-q-c1"[^>]*>Delete the build folder\?</);
  assert.match(html, /<button type="button" class="cm-decision-option cm-decision-primary">Allow<\/button>/);
  assert.match(html, /<button type="button" class="cm-decision-option">Deny<\/button>/);
  assert.doesNotMatch(html, /disabled/);
  assert.doesNotMatch(html, /cm-decision-status/);
});

test("an answered piece disables its buttons, marks the choice and says what was chosen", () => {
  const { store } = harness();
  store.show({ id: "c1", question: "Run it?" });
  store.choose("c1", "No");
  const html = render(store);
  assert.match(html, /disabled="" aria-pressed="false">Yes</);
  assert.match(html, /disabled="" aria-pressed="true">No</);
  assert.match(html, /role="status">Answered: No</);
});

test("a closed piece disables its buttons and says it was resolved", () => {
  const { store } = harness();
  store.show({ id: "c1", question: "Run it?" });
  store.close("c1");
  const html = render(store);
  assert.equal((html.match(/disabled=""/g) || []).length, 2);
  assert.doesNotMatch(html, /aria-pressed/);
  assert.match(html, /role="status">Resolved</);
});

test("no decisions renders nothing", () => {
  const { store } = harness();
  assert.equal(render(store), "");
});
