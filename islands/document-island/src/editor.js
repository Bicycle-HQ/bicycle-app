// The Lexical editor for a document island: its nodes, its markdown
// transformers, and loading and exporting the block list. One block is one
// top-level node; `keyToId` maps each top-level node key to its block id.

import * as lexical from "lexical";
import {
  $addUpdateTag,
  $createTextNode,
  $getNodeByKey,
  $getRoot,
  $getSelection,
  $isElementNode,
  $isLineBreakNode,
  $isRangeSelection,
  $isTextNode,
  $setSelection,
  CLEAR_HISTORY_COMMAND,
  createEditor,
} from "lexical";
import { CodeNode } from "@lexical/code";
import { createHeadlessEditor } from "@lexical/headless";
import { createEmptyHistoryState, registerHistory } from "@lexical/history";
import { LinkNode } from "@lexical/link";
import { ListItemNode, ListNode, registerList } from "@lexical/list";
import { $convertFromMarkdownString, $convertToMarkdownString, TRANSFORMERS } from "@lexical/markdown";
import { HeadingNode, QuoteNode, registerRichText } from "@lexical/rich-text";
import { TableCellNode, TableNode, TableRowNode } from "@lexical/table";
import { mergeRegister } from "@lexical/utils";
import { kindOfMarkdown, newBlockId, normaliseBlockMarkdown } from "./blocks.js";
import { IMAGE, ImageNode, imageSource, $createImageNode } from "./image-node.js";
import { TABLE } from "./table-transformer.js";

export { $createImageNode, $isImageNode, IMAGE, ImageNode } from "./image-node.js";

if (typeof process !== "undefined" && process.env?.NODE_TEST_CONTEXT) globalThis.__lexical = lexical;

export const DOCUMENT_NODES = [
  HeadingNode, QuoteNode, ListNode, ListItemNode, LinkNode, CodeNode, TableNode, TableRowNode, TableCellNode, ImageNode,
];

export const DOCUMENT_TRANSFORMERS = [...TRANSFORMERS, TABLE, IMAGE];

/**
 * A Lexical editor with rich text, lists, tables and history. History is
 * always registered (a `history` option is accepted and ignored). Headless
 * when there is no DOM (node --test); the page itself builds its editor
 * through LexicalComposer with the same nodes.
 */
export function createDocumentEditor({ namespace, onError }) {
  const config = { namespace, nodes: DOCUMENT_NODES, onError };
  const editor = typeof document === "undefined" ? createHeadlessEditor(config) : createEditor(config);
  mergeRegister(
    registerRichText(editor),
    registerList(editor),
    registerHistory(editor, createEmptyHistoryState(), 300),
  );
  return editor;
}

/**
 * The top-level node for one block's markdown. Throws when the markdown makes
 * more than one node: a block never holds a blank line.
 */
export function $nodeFromBlockMarkdown(markdown) {
  // Import image blocks directly. Markdown's inline link parser is not a
  // filesystem-path parser and truncates spaces and parentheses.
  const src = imageSource(markdown);
  if (src != null) return $createImageNode(src);
  // The container is attached to the root while the import runs: Lexical
  // only joins adjacent paragraph lines (with a line break) into one
  // paragraph when the paragraph is attached. The returned node is detached.
  const container = lexical.$createParagraphNode();
  $getRoot().append(container);
  $convertFromMarkdownString(markdown, DOCUMENT_TRANSFORMERS, container, true);
  const children = container.getChildren();
  if (children.length !== 1) {
    container.remove();
    throw new Error(`a block must be one node; got ${children.length} from ${JSON.stringify(markdown)}`);
  }
  const node = children[0];
  node.remove();
  container.remove();
  return node;
}

/**
 * The markdown of each top-level node that `markdown` makes, leaving out
 * empty paragraphs. A well-formed block is returned as it is; one with a
 * blank line, or a heading with text under it, comes back in pieces.
 */
export function markdownPieces(markdown) {
  if (imageSource(markdown) != null) return [markdown];
  let pieces = [markdown];
  scratch().update(() => {
    const root = $getRoot();
    root.clear();
    const container = lexical.$createParagraphNode();
    root.append(container);
    $convertFromMarkdownString(markdown, DOCUMENT_TRANSFORMERS, container, true);
    const children = container.getChildren();
    if (children.length > 1) pieces = joinLists(children.map($blockMarkdown).filter(piece => piece !== ""));
    root.clear();
  }, { discrete: true });
  return pieces.length > 0 ? pieces : [markdown];
}

const ORDERED_ITEM = /^\s*\d+\.\s/;

/** Joins neighbouring lists of the same type, which the editor would merge into one node anyway. */
function joinLists(pieces) {
  const joined = [];
  for (const piece of pieces) {
    const previous = joined.at(-1);
    const sameList = previous != null && kindOfMarkdown(previous) === "list" && kindOfMarkdown(piece) === "list" &&
      ORDERED_ITEM.test(previous) === ORDERED_ITEM.test(piece);
    if (sameList) joined[joined.length - 1] = previous + "\n" + piece;
    else joined.push(piece);
  }
  return joined;
}

/**
 * The blocks with each multi-node block split into one block per node. The
 * first piece keeps the block's id; the rest get new ones.
 */
export function splitBlocks(blocks, mintId = newBlockId) {
  return blocks.flatMap(block => {
    const pieces = markdownPieces(block.markdown);
    if (pieces.length === 1 && pieces[0] === block.markdown) return [block];
    return pieces.map((markdown, i) => ({ id: i === 0 ? block.id : mintId(), kind: kindOfMarkdown(markdown), markdown }));
  });
}

/**
 * Replaces the content with one top-level node per block; clears history.
 * Throws when the load fails, also when the editor's onError does not throw:
 * Lexical then discards the update, and the returned map would be partial.
 */
export function loadBlocks(editor, blocks) {
  const keyToId = new Map();
  let done = false;
  editor.update(() => {
    $setSelection(null);
    const root = $getRoot();
    root.clear();
    for (const block of blocks) {
      const node = $nodeFromBlockMarkdown(block.markdown);
      root.append(node);
      keyToId.set(node.getKey(), block.id);
    }
    done = true;
  }, { discrete: true, tag: "history-merge" });
  if (!done) throw new Error("loadBlocks: the editor update failed");
  editor.dispatchCommand(CLEAR_HISTORY_COMMAND, undefined);
  // A cleared history has no current entry, so the first change after a load
  // would have no state to undo back to. This update records the loaded state
  // as the current entry; it changes nothing on screen.
  editor.update(() => {
    $getRoot().markDirty();
  }, { discrete: true, tag: "history-merge" });
  return keyToId;
}

/** The top-level node whose block id is `blockID`, or null. */
export function $nodeForId(keyToId, blockID) {
  for (const node of $getRoot().getChildren()) {
    if (keyToId.get(node.getKey()) === blockID) return node;
  }
  return null;
}

function $selectEndOf(node) {
  if ($isElementNode(node)) node.selectEnd();
  else node.selectNext();
}

/**
 * Replaces block `blockID` (insertAfter null) or inserts it after block
 * `insertAfter`, as one history step. A caret outside the replaced block stays
 * where it was; a caret inside it moves to the end of the new block. The old
 * node's key stays in keyToId, so an undo that brings it back keeps its id.
 * Returns false when the target block is missing or the update fails.
 */
export function applyBlock(editor, keyToId, { blockID, markdown, insertAfter }) {
  let applied = false;
  editor.update(() => {
    const previous = $getSelection();
    // Markdown import moves a live selection to the start of what it imports.
    $setSelection(null);
    const target = $nodeForId(keyToId, insertAfter ?? blockID);
    if (!target) {
      if (previous) $setSelection(previous.clone());
      return;
    }
    const node = $nodeFromBlockMarkdown(markdown);
    if (insertAfter == null) target.replace(node);
    else target.insertAfter(node);
    keyToId.set(node.getKey(), blockID);
    if (previous && previous.getNodes().every(n => n.isAttached())) $setSelection(previous.clone());
    else if (previous) $selectEndOf(node);
    applied = true;
  }, { discrete: true, tag: "history-push" });
  return applied;
}

/** The name the Task 2 tests use for applyBlock. */
export const applyBlockMarkdown = applyBlock;

/** Removes block `blockID` as one history step. Returns false when it is missing. */
export function removeBlock(editor, keyToId, blockID) {
  let removed = false;
  editor.update(() => {
    const node = $nodeForId(keyToId, blockID);
    if (!node) return;
    node.remove();
    removed = true;
  }, { discrete: true, tag: "history-push" });
  return removed;
}

/** The markdown of one top-level node, normalised. */
export function $blockMarkdown(node) {
  // $convertToMarkdownString exports the children of the node it is given,
  // so a single top-level node is passed inside a parent with only it.
  const parent = { getChildren: () => [node] };
  return normaliseBlockMarkdown($convertToMarkdownString(DOCUMENT_TRANSFORMERS, parent));
}

/**
 * The current block list. Mints and records an id for any node without one.
 * Pending (grey) words are left out: they reach Swift only when they settle.
 */
export function exportBlocks(editor, keyToId, mintId = newBlockId) {
  const pendingKeys = new Set([...pendingMap(editor).values()].map(p => p.key));
  return editor.getEditorState().read(() =>
    $getRoot().getChildren().map(node => {
      const markdown = $blockMarkdownWithout(node, pendingKeys);
      let id = keyToId.get(node.getKey());
      if (id == null) {
        id = mintId();
        keyToId.set(node.getKey(), id);
      }
      return { id, kind: kindOfMarkdown(markdown), markdown };
    }),
  );
}

/** The node and its descendants as JSON, leaving out the nodes whose keys are in `skip`. */
function $nodeJSONWithout(node, skip) {
  const json = node.exportJSON();
  if ($isElementNode(node)) {
    json.children = node.getChildren().filter(c => !skip.has(c.getKey())).map(c => $nodeJSONWithout(c, skip));
  }
  return json;
}

let scratchEditor = null;

/** A headless editor for work that must not touch the live one. */
function scratch() {
  scratchEditor ??= createHeadlessEditor({ namespace: "scratch", nodes: DOCUMENT_NODES, onError: e => { throw e; } });
  return scratchEditor;
}

/**
 * The block's markdown without the pending text nodes in `pendingKeys`. A
 * block with none is exported directly; one with some is copied without them
 * into a scratch editor and exported there, so the live editor is not changed.
 */
function $blockMarkdownWithout(node, pendingKeys) {
  const hasPending = [...pendingKeys].some(key => {
    const pendingNode = $getNodeByKey(key);
    return pendingNode != null && pendingNode.isAttached() && pendingNode.getTopLevelElement()?.is(node);
  });
  if (!hasPending) return $blockMarkdown(node);
  const json = $nodeJSONWithout(node, pendingKeys);
  const editor = scratch();
  const state = editor.parseEditorState({
    root: { type: "root", version: 1, children: [json], direction: null, format: "", indent: 0 },
  });
  return state.read(() => $blockMarkdown($getRoot().getFirstChild()), { editor });
}

// Pending (grey) dictated words. Each pending span is one TextNode in token
// mode, so typing next to it makes a new node instead of growing the span,
// and Lexical does not merge it with its neighbours. The node key is kept per
// editor under its pendingID, with the separating space it starts with (if
// any): the space is part of the span, so a save that leaves the span out
// leaves the space out too, and a settle keeps it in front of the clean words.

export const PENDING_STYLE = "color: var(--pending)";
const pendingKeys = new WeakMap();

function pendingMap(editor) {
  let map = pendingKeys.get(editor);
  if (!map) {
    map = new Map();
    pendingKeys.set(editor, map);
  }
  return map;
}

/** True when the character just before the selection's anchor is not whitespace. */
function $needsSpaceBefore(selection) {
  const { anchor } = selection;
  const node = anchor.getNode();
  if ($isTextNode(node)) {
    if (anchor.offset > 0) return !/\s/.test(node.getTextContent()[anchor.offset - 1]);
    const previous = node.getPreviousSibling();
    return $isTextNode(previous) && !/\s$/.test(previous.getTextContent());
  }
  return false;
}

/**
 * Inserts the pending node at the end of `block`: after its last text, outside
 * any inline element (a link). Returns the separating space it needs (" "
 * when the block's text does not end in whitespace, else ""), or null for a
 * block with no text place (an image).
 */
function $appendToBlockEnd(block, node) {
  const last = block.getLastDescendant();
  if (last == null) {
    if (!$isElementNode(block)) return null;
    block.append(node);
    return "";
  }
  if ($isElementNode(last)) {
    // An empty element (a list item or a cell paragraph) takes the text.
    last.append(node);
    return "";
  }
  if (!$isTextNode(last) && !$isLineBreakNode(last)) return null;
  let anchor = last;
  while (anchor.getParent() && anchor.getParent().isInline()) anchor = anchor.getParent();
  anchor.insertAfter(node);
  return $isTextNode(last) && last.getTextContent().length > 0 && !/\s$/.test(last.getTextContent()) ? " " : "";
}

/**
 * Inserts grey `text` into block `blockID`. With `at: "caret"` and a range
 * selection inside that block, the text goes at the caret; otherwise at the
 * end of the block. One history step. Returns false when the block is missing.
 */
export const PENDING_INSERT_TAG = "pending-insert";

export function insertPendingText(editor, keyToId, { pendingID, blockID, text, at }) {
  let inserted = false;
  editor.update(() => {
    // The page does not schedule a save for this update.
    $addUpdateTag(PENDING_INSERT_TAG);
    const block = $nodeForId(keyToId, blockID);
    if (!block) return;
    const node = $createTextNode(text).setStyle(PENDING_STYLE).setMode("token");
    const selection = $getSelection();
    const inBlock = at === "caret" && $isRangeSelection(selection) &&
      selection.anchor.getNode().getTopLevelElement()?.is(block);
    let lead;
    if (inBlock) {
      if (!selection.isCollapsed()) selection.removeText();
      lead = $needsSpaceBefore(selection) ? " " : "";
      selection.insertNodes([node]);
    } else {
      lead = $appendToBlockEnd(block, node);
      if (lead == null) return;
    }
    if (lead) node.setTextContent(lead + text);
    pendingMap(editor).set(pendingID, { key: node.getKey(), lead });
    inserted = true;
  }, { discrete: true, tag: "history-push" });
  return inserted;
}

/**
 * Settles a pending span in one update and one history step: `text` replaces
 * its words, `null` keeps them; either way the grey goes. Returns the block's
 * top-level node key, or null when the span is unknown or no longer attached.
 */
export function settlePendingText(editor, pendingID, text) {
  const map = pendingMap(editor);
  const entry = map.get(pendingID);
  map.delete(pendingID);
  if (entry == null) return null;
  const { key, lead } = entry;
  let topKey = null;
  editor.update(() => {
    const node = $getNodeByKey(key);
    if (!$isTextNode(node) || !node.isAttached()) return;
    topKey = node.getTopLevelElement()?.getKey() ?? null;
    node.setMode("normal").setStyle("");
    if (text != null) node.setTextContent(lead + text);
  }, { discrete: true, tag: "history-push" });
  return topKey;
}
