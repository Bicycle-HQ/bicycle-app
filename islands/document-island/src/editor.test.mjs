import test from "node:test";
import assert from "node:assert/strict";
import { createDocumentEditor, loadBlocks, exportBlocks, applyBlock, removeBlock } from "./editor.js";

const brief = [
  { id: "b-task0001", kind: "heading", markdown: "## Task" },
  { id: "b-task0002", kind: "paragraph", markdown: "Let a board work **offline**." },
  { id: "b-ctx00001", kind: "heading", markdown: "## Context" },
  { id: "b-ctx00002", kind: "list", markdown: "- Newest edit wins.\n- Must work on an 8 GB Mac." },
  { id: "b-tbl00001", kind: "table", markdown: "| State | Meaning |\n| --- | --- |\n| offline | queued |" },
];

test("ids and markdown survive a load and export round trip", () => {
  const editor = createDocumentEditor({ namespace: "t", onError: e => { throw e; } });
  const keys = loadBlocks(editor, brief);
  const out = exportBlocks(editor, keys, () => { throw new Error("no new ids expected"); });
  assert.deepEqual(out, brief);
});

test("a second load of the exported blocks keeps the same ids", () => {
  const editor = createDocumentEditor({ namespace: "t", onError: e => { throw e; } });
  const first = exportBlocks(editor, loadBlocks(editor, brief));
  const again = exportBlocks(editor, loadBlocks(editor, first));
  assert.deepEqual(again.map(b => b.id), brief.map(b => b.id));
});

test("a node with no id gets a fresh one and keeps it", () => {
  const editor = createDocumentEditor({ namespace: "t", onError: e => { throw e; } });
  const keys = loadBlocks(editor, brief.slice(0, 2));
  editor.update(() => {
    const { $getRoot, $createParagraphNode, $createTextNode } = globalThis.__lexical;
    $getRoot().append($createParagraphNode().append($createTextNode("New line")));
  }, { discrete: true });
  const out = exportBlocks(editor, keys, () => "b-new00001");
  assert.equal(out.at(-1).id, "b-new00001");
  assert.equal(exportBlocks(editor, keys, () => "b-other001").at(-1).id, "b-new00001");
});

function roundTrip(blocks) {
  const editor = createDocumentEditor({ namespace: "t", onError: e => { throw e; } });
  return exportBlocks(editor, loadBlocks(editor, blocks), () => { throw new Error("no new ids expected"); });
}

test("a link and a fenced code block load and export unchanged", () => {
  const blocks = [
    { id: "b-link0001", kind: "paragraph", markdown: "See [the spec](https://example.com/spec) for details." },
    { id: "b-code0001", kind: "paragraph", markdown: "```\nlet x = 1\n```" },
  ];
  assert.deepEqual(roundTrip(blocks), blocks);
});

test("tables, images, two-line paragraphs and ordered lists load and export unchanged", () => {
  const blocks = [
    { id: "b-tbl00002", kind: "table", markdown: "| A | **B** |\n| --- | --- |\n| x \\| y | 2 |" },
    { id: "b-img00001", kind: "image", markdown: "![](/tmp/x.png)" },
    { id: "b-para0001", kind: "paragraph", markdown: "one\ntwo" },
    { id: "b-list0001", kind: "list", markdown: "1. a\n2. b" },
  ];
  assert.deepEqual(roundTrip(blocks), blocks);
});

test("a block with a blank line is refused", () => {
  const editor = createDocumentEditor({ namespace: "t", onError: e => { throw e; } });
  assert.throws(() => loadBlocks(editor, [{ id: "b-x", kind: "paragraph", markdown: "a\n\nb" }]), /one node/);
});

test("a failed load throws even when onError swallows the error", () => {
  const editor = createDocumentEditor({ namespace: "t", onError: () => {} });
  assert.throws(() => loadBlocks(editor, [{ id: "b-x", kind: "paragraph", markdown: "a\n\nb" }]));
});

function caretBlock(editor, keys) {
  return editor.getEditorState().read(() => {
    const { $getSelection } = globalThis.__lexical;
    const selection = $getSelection();
    if (!selection) return null;
    const top = selection.anchor.getNode().getTopLevelElement();
    return { id: keys.get(top.getKey()), atEnd: selection.anchor.offset === selection.anchor.getNode().getTextContentSize() &&
      selection.anchor.getNode().is(top.getLastDescendant()) };
  });
}

function placeCaretAtEnd(editor, index) {
  editor.update(() => {
    globalThis.__lexical.$getRoot().getChildAtIndex(index).selectEnd();
  }, { discrete: true });
}

test("replacing the block that holds the caret puts the caret at the end of the new block", () => {
  const editor = createDocumentEditor({ namespace: "t", onError: e => { throw e; } });
  const keys = loadBlocks(editor, brief.slice(0, 2));
  placeCaretAtEnd(editor, 1);
  applyBlock(editor, keys, { blockID: "b-task0002", markdown: "Rewritten text.", insertAfter: null });
  assert.deepEqual(caretBlock(editor, keys), { id: "b-task0002", atEnd: true });
  assert.equal(exportBlocks(editor, keys)[1].markdown, "Rewritten text.");
});

test("replacing another block leaves the caret where it was", () => {
  const editor = createDocumentEditor({ namespace: "t", onError: e => { throw e; } });
  const keys = loadBlocks(editor, brief.slice(0, 2));
  placeCaretAtEnd(editor, 0);
  applyBlock(editor, keys, { blockID: "b-task0002", markdown: "Rewritten text.", insertAfter: null });
  assert.deepEqual(caretBlock(editor, keys), { id: "b-task0001", atEnd: true });
});

test("applyBlock inserts after a block and removeBlock removes one", () => {
  const editor = createDocumentEditor({ namespace: "t", onError: e => { throw e; } });
  const keys = loadBlocks(editor, brief.slice(0, 2));
  assert.equal(applyBlock(editor, keys, { blockID: "b-ins00001", markdown: "Between.", insertAfter: "b-task0001" }), true);
  assert.deepEqual(exportBlocks(editor, keys).map(b => b.id), ["b-task0001", "b-ins00001", "b-task0002"]);
  assert.equal(removeBlock(editor, keys, "b-task0001"), true);
  assert.deepEqual(exportBlocks(editor, keys).map(b => b.id), ["b-ins00001", "b-task0002"]);
  assert.equal(removeBlock(editor, keys, "b-missing1"), false);
});

import { insertPendingText, settlePendingText, applyBlockMarkdown } from "./editor.js";

test("settled words replace the pending span and nothing else", () => {
  const editor = createDocumentEditor({ namespace: "t", onError: e => { throw e; } });
  const keys = loadBlocks(editor, [{ id: "b-c", kind: "paragraph", markdown: "Boards save." }]);
  insertPendingText(editor, keys, { pendingID: "p1", blockID: "b-c", text: "the newest edit wins", at: "end" });
  settlePendingText(editor, "p1", "The newest edit wins.");
  assert.equal(exportBlocks(editor, keys)[0].markdown, "Boards save. The newest edit wins.");
});

test("a pending span with null keeps the raw words", () => {
  const editor = createDocumentEditor({ namespace: "t", onError: e => { throw e; } });
  const keys = loadBlocks(editor, [{ id: "b-c", kind: "paragraph", markdown: "A." }]);
  insertPendingText(editor, keys, { pendingID: "p2", blockID: "b-c", text: "raw words", at: "end" });
  settlePendingText(editor, "p2", null);
  assert.equal(exportBlocks(editor, keys)[0].markdown, "A. raw words");
});

test("a model apply is one undo step", async () => {
  const { UNDO_COMMAND } = await import("lexical");
  const editor = createDocumentEditor({ namespace: "t", onError: e => { throw e; }, history: true });
  const keys = loadBlocks(editor, [{ id: "b-c", kind: "paragraph", markdown: "Old." }]);
  applyBlockMarkdown(editor, keys, { blockID: "b-c", markdown: "- New\n- List", insertAfter: null });
  assert.equal(exportBlocks(editor, keys)[0].markdown, "- New\n- List");
  editor.dispatchCommand(UNDO_COMMAND, undefined);
  // The undo lands in an update committed later; a discrete update flushes it.
  editor.update(() => {}, { discrete: true });
  assert.equal(exportBlocks(editor, keys)[0].markdown, "Old.");
});

test("a save during dictation leaves the pending words out until they settle", () => {
  const editor = createDocumentEditor({ namespace: "t", onError: e => { throw e; } });
  const keys = loadBlocks(editor, [
    { id: "b-c", kind: "paragraph", markdown: "Boards save." },
    { id: "b-d", kind: "paragraph", markdown: "Other." },
  ]);
  insertPendingText(editor, keys, { pendingID: "p3", blockID: "b-c", text: "raw words", at: "end" });
  assert.deepEqual(exportBlocks(editor, keys).map(b => b.markdown), ["Boards save.", "Other."]);
  settlePendingText(editor, "p3", "Clean words.");
  assert.deepEqual(exportBlocks(editor, keys).map(b => b.markdown), ["Boards save. Clean words.", "Other."]);
});
