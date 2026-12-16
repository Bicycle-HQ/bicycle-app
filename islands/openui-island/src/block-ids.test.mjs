import test from "node:test";
import assert from "node:assert/strict";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { Renderer } from "@openuidev/react-lang";
import { canvasIslandLibrary } from "./library.js";
import { nearestBlockId } from "./selection.js";
import { createBlockShower } from "./show.js";

// Every statement that renders an element carries `data-block-id`, the shipped @openuidev/react-ui
// components included, so `show`, selection and highlight reach them.

const DOC = [
  "root = Card([ch, tx, md, cb, frm])",
  'ch = CardHeader("Title", "Subtitle")',
  'tx = TextContent("hello there")',
  'md = MarkDownRenderer("**bold words**")',
  'cb = CodeBlock("js", "let a = 1")',
  'frm = Form("f", btns, [fc])',
  'fc = FormControl("Name", inp)',
  'inp = Input("name", "type a name")',
  "btns = Buttons([b1])",
  'b1 = Button("Go")',
].join("\n");

function render(doc) {
  return renderToStaticMarkup(
    React.createElement(Renderer, { response: doc, library: canvasIslandLibrary, isStreaming: false }),
  );
}

/** A minimal element tree from static markup: enough for nearestBlockId. */
function parseTree(markup) {
  const VOID = new Set(["img", "br", "hr", "input", "meta", "link", "source", "col", "wbr"]);
  const root = { dataset: {}, parentElement: null, tag: "#root" };
  const texts = [];
  let current = root;
  for (const m of markup.matchAll(/<(\/?)([a-zA-Z0-9-]+)([^>]*?)(\/?)>|([^<]+)/g)) {
    if (m[5] !== undefined) {
      texts.push({ text: m[5], parentElement: current });
    } else if (m[1]) {
      current = current.parentElement ?? root;
    } else {
      const id = /data-block-id="([^"]*)"/.exec(m[3]);
      const el = { tag: m[2], dataset: id ? { blockId: id[1] } : {}, parentElement: current };
      if (!VOID.has(m[2]) && !m[4]) current = el;
    }
  }
  return texts;
}

test("shipped components (CardHeader, TextContent, MarkDownRenderer, CodeBlock, Form, Input, Buttons) carry their statement id", () => {
  const markup = render(DOC);
  const found = new Set([...markup.matchAll(/data-block-id="([^"]*)"/g)].map((m) => m[1]));
  for (const id of ["root", "ch", "tx", "md", "cb", "frm", "inp", "btns", "b1"]) {
    assert.ok(found.has(id), `expected data-block-id="${id}"; got [${[...found].join(",")}]`);
  }
});

test("show() finds a TextContent block by its statement id", () => {
  const markup = render(DOC);
  const block = (id) =>
    markup.includes(`data-block-id="${id}"`)
      ? {
          classList: { add() {}, remove() {}, contains: () => false },
          style: {},
          getBoundingClientRect: () => ({ height: 10 }),
          scrollIntoView() {},
        }
      : null;
  const shower = createBlockShower({
    findBlock: block,
    viewportHeight: () => 600,
    prefersReducedMotion: () => false,
    setTimeout: () => 0,
    clearTimeout: () => {},
  });
  assert.equal(shower.show({ blockID: "tx", emphasis: "highlight" }), true);
});

test("a selection inside a TextContent reports the TextContent, not the Card around it", () => {
  const texts = parseTree(render(DOC));
  const hello = texts.find((t) => t.text.includes("hello there"));
  assert.ok(hello, "the text must render");
  assert.equal(nearestBlockId(hello), "tx");
});
