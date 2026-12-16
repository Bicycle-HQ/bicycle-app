import test from "node:test";
import assert from "node:assert/strict";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { Renderer } from "@openuidev/react-lang";
import { canvasIslandLibrary } from "./library.js";
import { createDocumentState } from "./document.js";
import { shortName, evidenceEntries, EvidenceView, openEvidence } from "./components/Evidence.js";

// The files and lines a block was read from, as one quiet line of short names. A click opens the
// file through the host.

test("a short name is the last path segment with its line suffix", () => {
  assert.equal(shortName("Sources/CanvasMac/VoicePipelineFactory.swift"), "VoicePipelineFactory.swift");
  assert.equal(shortName("Sources/CanvasCore/VoiceReply.swift:81"), "VoiceReply.swift:81");
  assert.equal(shortName("Sources/CanvasMac/VoicePipelineFactory.swift:686-726"), "VoicePipelineFactory.swift:686-726");
  assert.equal(shortName("README.md"), "README.md");
  assert.equal(shortName("  Package.swift:12  "), "Package.swift:12");
});

test("paths with the same short name collapse to the first", () => {
  const entries = evidenceEntries([
    "Sources/A/Loader.swift:40-58",
    "Tests/A/Loader.swift:40-58",
    "Sources/A/Loader.swift:12",
    "",
    "docs/design.md",
  ]);
  assert.deepEqual(entries, [
    { name: "Loader.swift:40-58", path: "Sources/A/Loader.swift:40-58" },
    { name: "Loader.swift:12", path: "Sources/A/Loader.swift:12" },
    { name: "design.md", path: "docs/design.md" },
  ]);
});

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

test("a click on a name posts open_evidence with the full path as given", () => {
  const opened = [];
  const tree = EvidenceView({
    paths: ["Sources/CanvasCore/VoiceReply.swift:81-100", "docs/adr/0001-voice.md"],
    onOpen: (path) => opened.push(path),
    blockId: "ev",
  });
  const buttons = elements(tree).filter((el) => el.type === "button");
  assert.equal(buttons.length, 2);
  assert.equal(buttons[0].props.title, "Sources/CanvasCore/VoiceReply.swift:81-100");
  buttons[1].props.onClick({ preventDefault() {} });
  buttons[0].props.onClick({ preventDefault() {} });
  assert.deepEqual(opened, ["docs/adr/0001-voice.md", "Sources/CanvasCore/VoiceReply.swift:81-100"]);

  const calls = [];
  openEvidence((...args) => calls.push(args), "Sources/CanvasCore/VoiceReply.swift:81-100");
  assert.deepEqual(calls, [
    ["", undefined, { type: "open_evidence", params: { path: "Sources/CanvasCore/VoiceReply.swift:81-100" } }],
  ]);
});

test("Evidence renders one line of focusable short names, the full path in each tooltip", () => {
  const doc = [
    "root = Card([p, ev])",
    'p = TextContent("The pipeline is built in one factory.")',
    'ev = Evidence(["Sources/CanvasMac/VoicePipelineFactory.swift:686-726", "Sources/CanvasCore/VoiceRequest.swift:396"])',
  ].join("\n");
  const meta = createDocumentState().setDocument(doc, false);
  assert.deepEqual(meta.errors, []);
  const markup = renderToStaticMarkup(
    React.createElement(Renderer, { response: doc, library: canvasIslandLibrary, isStreaming: false }),
  );
  assert.match(markup, /<p[^>]*class="cm-evidence"[^>]*data-block-id="ev"/);
  assert.match(markup, /<button type="button" class="cm-evidence-link" title="Sources\/CanvasMac\/VoicePipelineFactory.swift:686-726">VoicePipelineFactory.swift:686-726<\/button>/);
  assert.match(markup, />VoiceRequest.swift:396<\/button>/);
  assert.match(markup, /·/);
});

test("the prompt offers Evidence in a Card, with its catalogue description", () => {
  const prompt = canvasIslandLibrary.prompt();
  const cardLine = prompt.split("\n").find((l) => l.startsWith("Card(children:"));
  assert.ok(cardLine.includes("Evidence"), `Card must offer Evidence — got:\n${cardLine}`);
  assert.ok(
    prompt.includes(
      "The files and lines a block was read from, as one quiet line of short names under that block. Click opens the file. Never used for anything but evidence.",
    ),
  );
  assert.match(prompt, /Evidence\(paths/);
});
