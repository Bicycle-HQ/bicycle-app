import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { Renderer, createLibrary, defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";
import { canvasIslandLibrary } from "./library.js";
import { createDocumentState } from "./document.js";
import {
  Frame,
  Loop,
  LoopView,
  SPEAK_LINE,
  HOLD_NARRATED_LOOP,
  figureIndex,
  litSets,
  nextFrame,
  speakLine,
  holdNarratedLoop,
  HOLD_LOOP_EVENT,
  SET_FRAME_EVENT,
  applyHostFrame,
  listenForHostFrames,
  loopCaptions,
} from "./components/Loop.js";

// One figure, played frame by frame behind one speaker button. Nothing plays on appearance: the
// press speaks the lines and starts playback.

const __dirname = dirname(fileURLToPath(import.meta.url));
const REQUEST_PATH = readFileSync(join(__dirname, "..", "fixtures", "voi135-request-path.openui-lang"), "utf8");

const FLOW_LOOP = [
  "root = Card([lp])",
  'n1 = FlowNode("mill", "Mill")',
  'n2 = FlowNode("silo", "Silo")',
  'n3 = FlowNode("truck", "Truck")',
  'e1 = FlowEdge("mill", "silo", "flour, by the sack")',
  'e2 = FlowEdge("silo", "truck", "pallets")',
  'fl = Flow([n1, n2, n3], [e1, e2], "The mill, end to end")',
  'f1 = Frame("The mill grinds first.", ["mill"], [], "t = 0 min")',
  'f2 = Frame("The flour goes to the silo.", ["silo"], ["mill>silo"], "t = 20 min")',
  'f3 = Frame("The truck takes the pallets out.", ["truck"], ["silo>truck"], "t = 90 min")',
  "lp = Loop(\"A sack of flour, end to end\", [fl], [f1, f2, f3])",
].join("\n");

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

// ── The two statements ──────────────────────────────────────────────────────

test("Loop and Frame prop order is pinned", () => {
  assert.deepEqual(propOrder(Frame), ["caption", "litNodes", "litEdges", "readout", "carries", "line", "states"]);
  assert.deepEqual(propOrder(Loop), ["title", "figure", "frames", "failsAt", "failure"]);
});

test("a Frame's readout is a required string — \"\" is the answer for no reading", () => {
  assert.deepEqual(Frame.props.parse({ caption: "c", litNodes: ["a"], litEdges: [], readout: "" }), {
    caption: "c",
    litNodes: ["a"],
    litEdges: [],
    readout: "",
  });
  assert.throws(() => Frame.props.parse({ caption: "c", litNodes: ["a"], litEdges: [] }));
});

test("a Loop's figure array offers a Flow or a Sequence, and nothing else", async () => {
  const { Flow } = await import("./components/Flow.js");
  const { Sequence } = await import("./components/Sequence.js");
  const options = Loop.props.shape.figure.element.options;
  assert.equal(options.length, 2);
  assert.ok(options.includes(Flow.ref));
  assert.ok(options.includes(Sequence.ref));
});

// ── The document ────────────────────────────────────────────────────────────

test("a Flow, a Loop of three Frames and a root listing only the loop parse clean", () => {
  const meta = createDocumentState().setDocument(FLOW_LOOP, false);
  assert.deepEqual(meta.errors, []);
  assert.deepEqual(meta.unresolved, []);
});

test("the seven-layer request fixture parses clean, and its loop has seven frames", () => {
  const meta = createDocumentState().setDocument(REQUEST_PATH, false, { maxWidth: 560 });
  assert.deepEqual(meta.errors, []);
  assert.deepEqual(meta.unresolved, []);
  assert.equal((REQUEST_PATH.match(/^r\d+ = Frame\(/gm) ?? []).length, 7);
  assert.match(REQUEST_PATH, /t = 48 ms/);
});

// ── Render errors (the way flowErrors already counts) ───────────────────────

const withLoop = (loopLine, ...extra) =>
  [
    "root = Card([lp])",
    'n1 = FlowNode("mill", "Mill")',
    'n2 = FlowNode("silo", "Silo")',
    'e1 = FlowEdge("mill", "silo", "flour, by the sack")',
    "fl = Flow([n1, n2], [e1])",
    'f1 = Frame("The mill grinds first.", ["mill"], [], "")',
    'f2 = Frame("The flour goes to the silo.", ["silo"], ["mill>silo"], "")',
    'f3 = Frame("And that is the whole run.", ["silo"], [], "")',
    ...extra,
    loopLine,
  ].join("\n");

test("a frame lighting a node the figure does not have is one render error", () => {
  const doc = withLoop('lp = Loop("The mill", [fl], [f1, f2, ghost])', 'ghost = Frame("Nobody is here.", ["quay"], [], "")');
  const meta = createDocumentState().setDocument(doc, false);
  assert.equal(meta.errors.length, 1, `got: ${JSON.stringify(meta.errors)}`);
  assert.match(meta.errors[0], /lp/);
  assert.match(meta.errors[0], /quay/);
});

test("a frame lighting an edge the figure does not have is one render error", () => {
  const doc = withLoop('lp = Loop("The mill", [fl], [f1, f2, ghost])', 'ghost = Frame("Backwards.", [], ["silo>mill"], "")');
  const meta = createDocumentState().setDocument(doc, false);
  assert.equal(meta.errors.length, 1, `got: ${JSON.stringify(meta.errors)}`);
  assert.match(meta.errors[0], /silo>mill/);
});

test("a loop with an empty figure array is one render error", () => {
  const meta = createDocumentState().setDocument(withLoop('lp = Loop("The mill", [], [f1, f2, f3])'), false);
  assert.equal(meta.errors.length, 1, `got: ${JSON.stringify(meta.errors)}`);
  assert.match(meta.errors[0], /exactly one Flow or Sequence/);
});

test("a loop whose figure is not a Flow or a Sequence is one render error", () => {
  const doc = withLoop('lp = Loop("The mill", [bogus], [f1, f2, f3])', 'bogus = TextContent("not a figure")');
  const meta = createDocumentState().setDocument(doc, false);
  assert.equal(meta.errors.length, 1, `got: ${JSON.stringify(meta.errors)}`);
  assert.match(meta.errors[0], /exactly one Flow or Sequence/);
});

test("a loop with one frame is one render error", () => {
  const meta = createDocumentState().setDocument(withLoop('lp = Loop("The mill", [fl], [f1])'), false);
  assert.equal(meta.errors.length, 1, `got: ${JSON.stringify(meta.errors)}`);
  assert.match(meta.errors[0], /two frames/);
});

// ── The stepping, and what each frame lights ────────────────────────────────

test("nextFrame steps forward and stops at the last frame", () => {
  assert.equal(nextFrame(0, 3), 1);
  assert.equal(nextFrame(1, 3), 2);
  assert.equal(nextFrame(2, 3), 2);
  assert.equal(nextFrame(2, 3, true), 0);
  assert.equal(nextFrame(0, 1), 0);
  assert.equal(nextFrame(0, 0), 0);
  // An index outside the range is clamped into it first, then stepped.
  assert.equal(nextFrame(-4, 3), 1);
  assert.equal(nextFrame(9, 3), 2);
});

const flowElement = {
  type: "element",
  typeName: "Flow",
  props: {
    nodes: [{ props: { id: "mill" } }, { props: { id: "silo" } }],
    edges: [{ props: { from: "mill", to: "silo", carries: "flour" } }],
  },
};

const sequenceElement = {
  type: "element",
  typeName: "Sequence",
  props: {
    participants: ["Kitchen", "Pass", "Table"],
    messages: [
      { props: { from: "Kitchen", to: "Pass", label: "plates up", duration: "" } },
      { props: { from: "Pass", to: "Table", label: "service", duration: "4 min" } },
    ],
  },
};

test("figureIndex reads a Flow's node ids and its from>to pairs", () => {
  assert.deepEqual(figureIndex(flowElement), { kind: "Flow", nodes: ["mill", "silo"], edges: ["mill>silo"] });
});

test("figureIndex reads a Sequence's participants and its from>to pairs", () => {
  assert.deepEqual(figureIndex(sequenceElement), {
    kind: "Sequence",
    nodes: ["Kitchen", "Pass", "Table"],
    edges: ["Kitchen>Pass", "Pass>Table"],
  });
});

test("figureIndex refuses anything that is not a Flow or a Sequence", () => {
  assert.equal(figureIndex(null), null);
  assert.equal(figureIndex({ type: "element", typeName: "TextContent", props: {} }), null);
});

test("litSets resolves what a frame lights, and names what it could not", () => {
  const lit = litSets({ litNodes: ["mill", "quay"], litEdges: ["mill>silo", " silo > mill "] }, figureIndex(flowElement));
  assert.deepEqual(lit.nodes, new Set(["mill"]));
  assert.deepEqual(lit.edges, new Set(["mill>silo"]));
  assert.equal(lit.unknown.length, 2);
  assert.match(lit.unknown[0], /quay/);
  assert.match(lit.unknown[1], /silo>mill/);
});

test("litSets lights a Sequence by participant name, blanks ignored", () => {
  const lit = litSets({ litNodes: ["Pass", ""], litEdges: ["Pass>Table"] }, figureIndex(sequenceElement));
  assert.deepEqual(lit.nodes, new Set(["Pass"]));
  assert.deepEqual(lit.edges, new Set(["Pass>Table"]));
  assert.deepEqual(lit.unknown, []);
});

// ── The button, and the message it posts ────────────────────────────────────

test("speakLine posts the host action with the loop's own statement id", () => {
  const calls = [];
  speakLine((...args) => calls.push(args), "lp");
  assert.equal(SPEAK_LINE, "speak_line");
  assert.deepEqual(calls, [["", undefined, { type: "speak_line", params: { statementId: "lp" } }]]);
});

test("speakLine posts the loop's captions with its statement id", () => {
  // The button speaks every caption, so the press carries the lines. The host speaks them one at a
  // time and moves the loop to frame n as caption n starts.
  const calls = [];
  speakLine((m, _u, action) => calls.push(action), "play", ["First.", "Second."]);
  assert.deepEqual(calls, [{ type: "speak_line", params: { statementId: "play", captions: ["First.", "Second."] } }]);
});

test("pressing the speaker button is one press, and the button says what it does", () => {
  const presses = [];
  const view = (index, playing) =>
    LoopView({
      title: "The mill",
      figure: flowElement,
      frames: [
        { caption: "The mill grinds first.", litNodes: ["mill"], litEdges: [], readout: "t = 0 min" },
        { caption: "Then the silo.", litNodes: ["silo"], litEdges: ["mill>silo"], readout: "t = 20 min" },
      ],
      index,
      playing,
      onPress: () => presses.push(index),
      onScrub: () => {},
      blockId: "lp",
    });

  const buttons = elements(view(0, false)).filter((el) => el.type === "button");
  assert.equal(buttons.length, 1, "a loop carries exactly one button");
  assert.equal(buttons[0].props["aria-pressed"], false);
  buttons[0].props.onClick({ preventDefault() {} });
  assert.deepEqual(presses, [0]);

  const playing = elements(view(1, true)).filter((el) => el.type === "button")[0];
  assert.equal(playing.props["aria-pressed"], true);
});

test("the button reads Play again once the last frame has been reached", () => {
  const label = (index, played) =>
    renderToStaticMarkup(
      React.createElement(LoopView, {
        title: "The mill",
        figure: flowElement,
        frames: [
          { caption: "One.", litNodes: ["mill"], litEdges: [], readout: "" },
          { caption: "Two.", litNodes: ["silo"], litEdges: ["mill>silo"], readout: "" },
        ],
        index,
        playing: false,
        played,
        onPress: () => {},
        onScrub: () => {},
        blockId: "lp",
      }),
    );
  assert.match(label(0, false), /Play</);
  assert.ok(!/Play again/.test(label(0, false)));
  assert.match(label(1, true), /Play again</);
});

// ── The rendered loop ───────────────────────────────────────────────────────

test("a Loop renders its title, one speaker button, a frame slider and the first caption", () => {
  const markup = renderToStaticMarkup(
    React.createElement(Renderer, { response: FLOW_LOOP, library: canvasIslandLibrary, isStreaming: false }),
  );
  assert.match(markup, /class="cm-loop"[^>]*data-block-id="lp"|data-block-id="lp"[^>]*class="cm-loop"/);
  assert.match(markup, /A sack of flour, end to end/);
  assert.match(markup, /aria-pressed="false"/);
  assert.match(markup, /type="range"[^>]*aria-label="frame"|aria-label="frame"[^>]*type="range"/);
  assert.match(markup, /max="2"/);
  assert.match(markup, /The mill grinds first\./);
  assert.match(markup, /t = 0 min/);
  assert.match(markup, /1 \/ 3/);
  // Frame 1 only: the silo and the edge into it are dim, the mill is lit.
  assert.match(markup, /is-lit/);
  assert.match(markup, /is-dim/);
  // The figure keeps its own statement id, so a selection still resolves.
  assert.match(markup, /data-block-id="fl"/);
  // Nothing plays on appearance — exactly one button on the whole island.
  assert.equal((markup.match(/<button/g) ?? []).length, 1);
});

test("the seven-layer fixture renders its loop over the seven-node flow", () => {
  const markup = renderToStaticMarkup(
    React.createElement(Renderer, { response: REQUEST_PATH, library: canvasIslandLibrary, isStreaming: false }),
  );
  assert.match(markup, /Where the time goes/);
  assert.match(markup, /max="6"/);
  assert.match(markup, /1 \/ 7/);
  assert.match(markup, /The browser has a name, not an address\./);
  assert.match(markup, /t = 0 ms/);
  assert.ok(!/t = 48 ms/.test(markup), "frame 7's readout must not be on screen before the button is pressed");
});

test("a Loop whose frames are nested one level still plays and reports the flattening", () => {
  // The helper's root is `Card([lp])` over the flow `fl`, so the loop has to
  // carry those two names to be part of the document the error pass walks.
  const doc = withLoop('lp = Loop("t", [fl], [[f1, f2]])');
  const meta = createDocumentState().setDocument(doc, false);
  assert.ok(meta.errors.includes("lp: frames was nested one level and has been flattened"), `got: ${JSON.stringify(meta.errors)}`);
  assert.ok(!meta.errors.some((e) => /nothing in the figure is named/.test(e)));
});

// ── The host drives the frames ──────────────────────────────────────────────
//
// A narrated loop keeps no clock: the host speaks one caption at a time and names its frame through
// two window events and a reducer.
// The reducer is tested pure; the listener against a bare EventTarget.

test("applyHostFrame moves the index when the statement matches", () => {
  assert.deepEqual(applyHostFrame({ index: 0, playing: true }, { statementID: "lp", index: 2 }, "lp"), {
    index: 2,
    playing: true,
  });
});

test("applyHostFrame ignores a frame meant for another loop", () => {
  const state = { index: 0, playing: true };
  assert.equal(applyHostFrame(state, { statementID: "other", index: 2 }, "lp"), state);
  assert.equal(applyHostFrame(state, null, "lp"), state);
  assert.equal(applyHostFrame(state, undefined, "lp"), state);
});

test("applyHostFrame floors and floors-at-zero whatever index it is handed", () => {
  assert.equal(applyHostFrame({ index: 0 }, { statementID: "lp", index: "3" }, "lp").index, 3);
  assert.equal(applyHostFrame({ index: 0 }, { statementID: "lp", index: 2.7 }, "lp").index, 2);
  assert.equal(applyHostFrame({ index: 5 }, { statementID: "lp", index: -4 }, "lp").index, 0);
  assert.equal(applyHostFrame({ index: 5 }, { statementID: "lp", index: "nope" }, "lp").index, 0);
});

test("the two host event names are the ones the Swift side sends", () => {
  assert.equal(SET_FRAME_EVENT, "cm-loop-setframe");
  assert.equal(HOLD_LOOP_EVENT, "cm-loop-hold");
});

test("scrubbing a narrated loop posts its addressed hold action", () => {
  const sent = [];
  holdNarratedLoop((text, unused, action) => sent.push(action), "lp");
  assert.deepEqual(sent, [{ type: HOLD_NARRATED_LOOP, params: { statementId: "lp" } }]);
  assert.equal(HOLD_NARRATED_LOOP, "hold_loop");
});

test("listenForHostFrames reports its own loop's frames and holds, and no one else's", () => {
  const target = new EventTarget();
  const frames = [];
  let holds = 0;
  const stop = listenForHostFrames(target, "lp", {
    onFrame: (index) => frames.push(index),
    onHold: () => {
      holds += 1;
    },
  });

  target.dispatchEvent(new CustomEvent(SET_FRAME_EVENT, { detail: { statementID: "lp", index: 2 } }));
  target.dispatchEvent(new CustomEvent(SET_FRAME_EVENT, { detail: { statementID: "other", index: 1 } }));
  target.dispatchEvent(new CustomEvent(HOLD_LOOP_EVENT, { detail: { statementID: "other" } }));
  target.dispatchEvent(new CustomEvent(HOLD_LOOP_EVENT, { detail: { statementID: "lp" } }));
  assert.deepEqual(frames, [2]);
  assert.equal(holds, 1);

  stop();
  target.dispatchEvent(new CustomEvent(SET_FRAME_EVENT, { detail: { statementID: "lp", index: 1 } }));
  target.dispatchEvent(new CustomEvent(HOLD_LOOP_EVENT, { detail: { statementID: "lp" } }));
  assert.deepEqual(frames, [2], "the listener must come off on unmount");
  assert.equal(holds, 1);
});

test("Loop.component hands the player narrated: true", () => {
  // The host speaks one caption at a time and names its frame, so the page keeps no clock. Read off
  // the returned element, since `narrated` leaves no mark in the markup.
  // The component needs a Renderer for `useTriggerAction`, so it is called from a one-component
  // library.
  let player = null;
  const Probe = defineComponent({
    name: "Probe",
    props: z.object({}),
    description: "Calls Loop.component and keeps the element it returned.",
    component: () => {
      player = Loop.component({
        props: {
          title: "The mill",
          figure: [{ type: "element", typeName: "Flow", props: { nodes: [], edges: [] } }],
          frames: [{ props: { caption: "The mill grinds first." } }],
        },
        statementId: "lp",
      });
      return null;
    },
  });
  renderToStaticMarkup(
    React.createElement(Renderer, {
      response: "root = Probe()",
      library: createLibrary({ root: "Probe", components: [Probe] }),
      isStreaming: false,
    }),
  );
  assert.ok(player, "the component returned nothing");
  assert.equal(player.type.name, "LoopPlayer");
  assert.equal(player.props.narrated, true);
  assert.equal(player.props.blockId, "lp");
});

test("a loop's captions are its frames' caption lines, in frame order", () => {
  // What `Loop.component` hands `speakLine`. A captionless frame still takes its turn; dropping it
  // would shift every later frame by one.
  assert.deepEqual(
    loopCaptions([{ caption: "The mill grinds first." }, { caption: "Then the silo." }]),
    ["The mill grinds first.", "Then the silo."],
  );
  assert.deepEqual(loopCaptions([{}, null, { caption: 7 }]), ["", "", "7"]);
  assert.deepEqual(loopCaptions([]), []);
});

test("a Flow written with a nested nodes array still draws inside the Loop it is the figure of", () => {
  // `figureIndex` and `figureOf` flatten a nested Flow too, so a Loop over it lights the right ids.
  const doc = [
    "root = Card([lp])",
    'n1 = FlowNode("mill", "Mill")',
    'n2 = FlowNode("silo", "Silo")',
    "nodes = [n1, n2]",
    'e1 = FlowEdge("mill", "silo", "flour, by the sack")',
    "fl = Flow([nodes], [e1])",
    'f1 = Frame("The mill grinds first.", ["mill"], [], "")',
    'f2 = Frame("The flour goes to the silo.", ["silo"], ["mill>silo"], "")',
    'lp = Loop("The mill", [fl], [f1, f2])',
  ].join("\n");
  const meta = createDocumentState().setDocument(doc, false);
  assert.ok(
    meta.errors.includes("fl: nodes was nested one level and has been flattened"),
    `got: ${JSON.stringify(meta.errors)}`,
  );
  assert.ok(
    !meta.errors.some((e) => /nothing in the figure is named/.test(e)),
    `got: ${JSON.stringify(meta.errors)}`,
  );
  const markup = renderToStaticMarkup(
    React.createElement(Renderer, { response: doc, library: canvasIslandLibrary, isStreaming: false }),
  );
  assert.match(markup, /Mill/);
  assert.match(markup, /Silo/);
  assert.match(markup, /flour, by the sack/);
});

// ── What a frame carries ────────────────────────────────────────────────────

test("a Frame with a fifth argument keeps it as carries, and a four-argument Frame still parses", () => {
  const five = withLoop(
    'lp = Loop("The mill", [fl], [c1, f2])',
    'c1 = Frame("The mill grinds first.", ["mill"], [], "t = 1 ms", "chunk #1, 126 chars")',
  );
  const four = withLoop('lp = Loop("The mill", [fl], [f1, f2])');
  assert.deepEqual(createDocumentState().setDocument(five, false).errors, []);
  assert.deepEqual(createDocumentState().setDocument(four, false).errors, []);
  const html = renderToStaticMarkup(
    React.createElement(Renderer, { response: five, library: canvasIslandLibrary, isStreaming: false }),
  );
  assert.match(html, /cm-loop-carries[^>]*>chunk #1, 126 chars</);
  assert.match(html, /cm-loop-carries-label[^>]*>in flight</);
});

test("a frame with no carries draws no chip", () => {
  const html = renderToStaticMarkup(
    React.createElement(LoopView, {
      title: "The mill",
      figure: null,
      frames: [{ caption: "c", litNodes: [], litEdges: [], readout: "" }],
      index: 0,
    }),
  );
  assert.ok(!/cm-loop-carries/.test(html), `got: ${html}`);
});
