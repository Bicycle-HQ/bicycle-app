import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { Renderer } from "@openuidev/react-lang";
import { canvasIslandLibrary, canvasIslandComponentGroups } from "./library.js";
import { createDocumentState } from "./document.js";
import { GUESS, Reveal, RevealView, postGuess, verdict } from "./components/Reveal.js";
import { speakLine } from "./components/Loop.js";

// Ask first, let the reader commit, then show the figure.

const __dirname = dirname(fileURLToPath(import.meta.url));
const BASE_RATE = readFileSync(join(__dirname, "..", "fixtures", "voi137-base-rate.openui-lang"), "utf8");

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

// `showing` defaults to false, which is what a first render is: the question
// and nothing else. A test that needs the choices presses "Show the choices"
// the only way a hook-free view can be pressed — by rendering again with it on.
const view = (chosen, onChoose = () => {}, extra = {}) =>
  RevealView({
    question: "A test flags 5 well people in 100. Yours is positive. How likely is it you have it?",
    choices: ["About 1 in 2", "About 1 in 6", "About 1 in 20"],
    answer: "About 1 in 6",
    why: "Sixty people test positive and only ten of them have it.",
    gated: React.createElement("div", { "data-block-id": "counts" }, "1,000 people"),
    chosen,
    onChoose,
    blockId: "rv",
    showing: false,
    ...extra,
  });

/** The buttons that are choices, as opposed to the ask row's two. */
const choiceButtons = (node) =>
  elements(node).filter((el) => el.type === "button" && /cm-reveal-choice/.test(el.props.className ?? ""));

const buttonOf = (node, className) =>
  elements(node).find((el) => el.type === "button" && (el.props.className ?? "").split(" ").includes(className));

// ── The statement ───────────────────────────────────────────────────────────

test("Reveal prop order is pinned", () => {
  assert.deepEqual(propOrder(Reveal), ["question", "choices", "answer", "why", "gated"]);
});

test("a Reveal's gated array offers the blocks worth withholding, and nothing else", async () => {
  const { Flow } = await import("./components/Flow.js");
  const { Sequence } = await import("./components/Sequence.js");
  const { Loop } = await import("./components/Loop.js");
  const { Variants } = await import("./components/Variants.js");
  const { Prose } = await import("./components/Prose.js");
  const options = Reveal.props.shape.gated.element.options;
  assert.equal(options.length, 6);
  for (const component of [Flow, Sequence, Loop, Variants, Prose]) {
    assert.ok(options.includes(component.ref), `gated must offer ${component.name}`);
  }
});

// ── The document ────────────────────────────────────────────────────────────

test("the base-rate fixture parses clean, and its figure is not in root", () => {
  const meta = createDocumentState().setDocument(BASE_RATE, false, { maxWidth: 560 });
  assert.deepEqual(meta.errors, []);
  assert.deepEqual(meta.unresolved, []);
  assert.equal((BASE_RATE.match(/^\w+ = Reveal\(/gm) ?? []).length, 1);
  assert.ok(!/^root = Card\(\[[^\]]*counts/m.test(BASE_RATE), "the gated figure is named only in the reveal");
});

// ── Render errors ───────────────────────────────────────────────────────────

const withReveal = (line, ...extra) =>
  [
    "root = Card([rv])",
    'n1 = FlowNode("in", "In")',
    'n2 = FlowNode("out", "Out")',
    'e1 = FlowEdge("in", "out", "the batch")',
    "fig = Flow([n1, n2], [e1])",
    ...extra,
    line,
  ].join("\n");

const errorsOf = (doc) => createDocumentState().setDocument(doc, false).errors;

test("a reveal with one choice is one render error", () => {
  const errors = errorsOf(withReveal('rv = Reveal("How many?", ["two"], "two", "because", [fig])'));
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /rv/);
  assert.match(errors[0], /two to four choices/);
});

test("a reveal with five choices is one render error", () => {
  const errors = errorsOf(
    withReveal('rv = Reveal("How many?", ["a", "b", "c", "d", "e"], "a", "because", [fig])'),
  );
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /at most four choices/);
});

test("an answer that is not one of the choices is one render error", () => {
  const errors = errorsOf(withReveal('rv = Reveal("How many?", ["two", "three"], "four", "because", [fig])'));
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /answer/);
  assert.match(errors[0], /four/);
});

test("a reveal gating nothing is one render error", () => {
  const errors = errorsOf(withReveal('rv = Reveal("How many?", ["two", "three"], "two", "because", [])'));
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /exactly one statement/);
});

test("a reveal gating two statements is one render error", () => {
  const errors = errorsOf(
    withReveal(
      'rv = Reveal("How many?", ["two", "three"], "two", "because", [fig, fig2])',
      'm1 = FlowNode("in", "In")',
      "fig2 = Flow([m1], [])",
    ),
  );
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /exactly one statement/);
});

test("a sixth Reveal in one document is one render error", () => {
  const ids = [1, 2, 3, 4, 5, 6];
  const doc = [
    `root = Card([${ids.map((i) => `rv${i}`).join(", ")}])`,
    ...ids.flatMap((i) => [
      `n${i} = FlowNode("in", "In")`,
      `fig${i} = Flow([n${i}], [])`,
      `rv${i} = Reveal("How many? ${i}", ["two", "three"], "two", "because", [fig${i}])`,
    ]),
  ].join("\n");
  const errors = errorsOf(doc);
  assert.equal(errors.length, 1, `got: ${JSON.stringify(errors)}`);
  assert.match(errors[0], /at most 5 Reveals/);
});

// ── The verdict ─────────────────────────────────────────────────────────────

test("verdict says plainly what was said and what it is", () => {
  assert.deepEqual(verdict("about 3", "about 3"), { correct: true, text: "You said about 3. That is right." });
  assert.deepEqual(verdict("2", "about 3"), { correct: false, text: "You said 2. The answer is about 3." });
  // Spacing is not a wrong answer.
  assert.equal(verdict("  About 1 in 6 ", "About 1 in 6").correct, true);
  // Nothing chosen is not a right answer.
  assert.equal(verdict("", "").correct, false);
});

// ── The button, and the message it posts ────────────────────────────────────

test("postGuess posts the host action with the reveal's own statement id", () => {
  const calls = [];
  postGuess((...args) => calls.push(args), { statementId: "rv", choice: "About 1 in 2", correct: false });
  assert.equal(GUESS, "guess");
  assert.deepEqual(calls, [
    ["", undefined, { type: "guess", params: { statementId: "rv", choice: "About 1 in 2", correct: false } }],
  ]);
});

test("the choices are buttons, and pressing one is one press", () => {
  const presses = [];
  const buttons = choiceButtons(view(null, (i) => presses.push(i), { showing: true }));
  assert.equal(buttons.length, 3);
  assert.deepEqual(
    buttons.map((b) => b.props["aria-pressed"]),
    [false, false, false],
  );
  assert.deepEqual(
    buttons.map((b) => Boolean(b.props.disabled)),
    [false, false, false],
  );
  buttons[0].props.onClick({ preventDefault() {} });
  assert.deepEqual(presses, [0]);
});

test("the choices lock after one press, and the chosen one is marked", () => {
  const buttons = choiceButtons(view(0, () => {}, { showing: true }));
  assert.deepEqual(
    buttons.map((b) => b.props["aria-pressed"]),
    [true, false, false],
  );
  assert.deepEqual(
    buttons.map((b) => Boolean(b.props.disabled)),
    [true, true, true],
  );
});

// ── What is hidden, and when ────────────────────────────────────────────────

test("the gated block is in the DOM before the press, and hidden", () => {
  const markup = renderToStaticMarkup(React.createElement(() => view(null, () => {}, { showing: true })));
  assert.match(markup, /data-block-id="rv"/);
  // Still in the document, so a selection over it resolves to its own block.
  assert.match(markup, /data-block-id="counts"/);
  assert.match(markup, /class="cm-reveal-gated"[^>]*hidden|hidden[^>]*class="cm-reveal-gated"/);
  assert.ok(!/That is right|The answer is/.test(markup), "nothing is revealed before the press");
  assert.ok(!/Sixty people test positive/.test(markup), "the why line waits for the press");
});

test("after the press the verdict, the why line and the figure are all shown", () => {
  const markup = renderToStaticMarkup(React.createElement(() => view(0, () => {}, { showing: true })));
  assert.match(markup, /You said About 1 in 2\. The answer is About 1 in 6\./);
  assert.match(markup, /Sixty people test positive/);
  assert.ok(!/class="cm-reveal-gated"[^>]*hidden/.test(markup), "the figure is shown once the reader has committed");
});

test("a right answer is said to be right", () => {
  const markup = renderToStaticMarkup(React.createElement(() => view(1, () => {}, { showing: true })));
  assert.match(markup, /You said About 1 in 6\. That is right\./);
});

test("the base-rate fixture renders its question and withholds its figure", () => {
  const markup = renderToStaticMarkup(
    React.createElement(Renderer, { response: BASE_RATE, library: canvasIslandLibrary, isStreaming: false }),
  );
  assert.match(markup, /data-block-id="rv"/);
  assert.match(markup, /About 1 in 6/);
  assert.match(markup, /data-block-id="counts"/);
  assert.match(markup, /hidden/);
  assert.ok(!/That is right|The answer is/.test(markup), "nothing is revealed before the press");
});

// ── The catalogue the author model reads ────────────────────────────────────

test("the model-facing groups brief the model on Reveal", () => {
  const group = canvasIslandComponentGroups.find((g) => g.components.includes("Reveal"));
  assert.ok(group, "componentGroups must carry a group that names Reveal");
  const notes = group.notes.join("\n");
  assert.match(notes, /likely to have wrong/i);
  assert.match(notes, /at most five/i);
  assert.match(notes, /not listed in root/i);
  assert.match(notes, /Reveal\("/);
  assert.match(notes, /About 1 in 6/);
});

// ── Recall before recognition ───────────────────────────────────────────────

test("Reveal hides its choices until asked, and offers to say the question", () => {
  const html = renderToStaticMarkup(
    React.createElement(Renderer, { response: BASE_RATE, library: canvasIslandLibrary, isStreaming: false }),
  );
  assert.match(html, /cm-reveal-say/);
  assert.match(html, /cm-reveal-show/);
  assert.match(html, /class="cm-reveal-choices"[^>]*hidden/);
});

test("the choices are hidden on a first render and shown once asked for", () => {
  const shut = renderToStaticMarkup(React.createElement(() => view(null)));
  assert.match(shut, /class="cm-reveal-choices"[^>]*hidden/);
  const open = renderToStaticMarkup(React.createElement(() => view(null, () => {}, { showing: true })));
  assert.ok(!/class="cm-reveal-choices"[^>]*hidden/.test(open), "the choices are shown once asked for");
  // The button that asked is gone once it has been pressed.
  assert.match(open, /class="cm-reveal-show"[^>]*hidden/);
});

test("pressing Say it back is one say, and pressing Show the choices is one show", () => {
  const says = [];
  const shows = [];
  const node = view(null, () => {}, { onSay: () => says.push(1), onShow: () => shows.push(1) });
  buttonOf(node, "cm-reveal-say").props.onClick({ preventDefault() {} });
  buttonOf(node, "cm-reveal-show").props.onClick({ preventDefault() {} });
  assert.deepEqual([says.length, shows.length], [1, 1]);
});

test("the reveal says its question back through speak_line", () => {
  const calls = [];
  speakLine((...args) => calls.push(args), "rv", ["How likely is it?"]);
  assert.deepEqual(calls, [
    ["", undefined, { type: "speak_line", params: { statementId: "rv", captions: ["How likely is it?"] } }],
  ]);
});
