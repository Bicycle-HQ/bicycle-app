// The document island page: a Lexical editor bridged to Swift through
// `window.webkit.messageHandlers.island` (page -> Swift) and
// `window.islandAPI` (Swift -> page). The contract is in
// .superpowers/sdd/2026-10-08-editable-component/shared-context.md.

// Browser host bridge (iframe + postMessage); a no-op inside the Mac WKWebView. Imported first.
import "../../shared/host-shim.js";
import { useEffect, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import {
  $getRoot,
  $getSelection,
  $isRangeSelection,
  BLUR_COMMAND,
  COMMAND_PRIORITY_HIGH,
  COMMAND_PRIORITY_LOW,
  DRAGOVER_COMMAND,
  DROP_COMMAND,
  KEY_DOWN_COMMAND,
  KEY_ESCAPE_COMMAND,
  PASTE_COMMAND,
  SELECTION_CHANGE_COMMAND,
} from "lexical";
import { LexicalComposer } from "@lexical/react/LexicalComposer";
import { useLexicalComposerContext } from "@lexical/react/LexicalComposerContext";
import { ContentEditable } from "@lexical/react/LexicalContentEditable";
import { LexicalErrorBoundary } from "@lexical/react/LexicalErrorBoundary";
import { HistoryPlugin } from "@lexical/react/LexicalHistoryPlugin";
import { ListPlugin } from "@lexical/react/LexicalListPlugin";
import { OnChangePlugin } from "@lexical/react/LexicalOnChangePlugin";
import { RichTextPlugin } from "@lexical/react/LexicalRichTextPlugin";
import { TablePlugin } from "@lexical/react/LexicalTablePlugin";
import { changedIds, newBlockId } from "./blocks.js";
import { BlockHandle, Header, Strip, UndoButtons, createChromeStore } from "./chrome.jsx";
import {
  debug,
  docAction,
  docCaret,
  docEscape,
  docSaved,
  docTyping,
  docUndoBlock,
  ready,
  validApplyBlock,
  validClearMarks,
  validInsertPending,
  validLoadDocument,
  validRemoveBlock,
  validSetActions,
  validSetFocus,
  validSetStatus,
  validSetStrip,
  validSetVersion,
  validSettlePending,
} from "./contract.js";
import {
  $nodeForId,
  DOCUMENT_NODES,
  PENDING_INSERT_TAG,
  applyBlock,
  exportBlocks,
  insertPendingText,
  loadBlocks,
  markdownPieces,
  removeBlock,
  settlePendingText,
  splitBlocks,
} from "./editor.js";
import {
  addAsset,
  base64OfDataURL,
  createImageChain,
  imageFiles,
  imageMediaType,
  imageMessage,
  isImageInsert,
  setAssets,
} from "./image.js";
import { setImageView } from "./image-node.js";
import { ImageView } from "./ImageView.jsx";
import { markAfterApply, marksAfterCaret, marksAfterTyping } from "./marks.js";
import { addPending, settle } from "./pending.js";
import "./index.css";

setImageView(ImageView);

const SAVE_DELAY_MS = 800;
/** At most one docTyping per block per this many ms. */
const TYPING_THROTTLE_MS = 1000;
const NO_FOCUS = { active: false, blockID: null };

function postToHost(message) {
  const handler = window.webkit?.messageHandlers?.island;
  if (handler && typeof handler.postMessage === "function") handler.postMessage(message);
  else console.log("[document-island]", message);
}

/** A key that edits text: printable, or Backspace, Delete, Enter, Tab; no ⌘ or ⌃. */
function isTypingKey(event) {
  if (event.metaKey || event.ctrlKey) return false;
  return event.key.length === 1 || ["Backspace", "Delete", "Enter", "Tab"].includes(event.key);
}

function samePlace(a, b) {
  return a === b || (a != null && b != null && a.blockID === b.blockID && a.top === b.top);
}

function sameUndoButtons(a, b) {
  return a.length === b.length && a.every((x, i) => samePlace(x, b[i]));
}

/** The top-level node key that holds the node, or null. */
function $topLevelKey(node) {
  const top = node?.getTopLevelElement?.();
  return top ? top.getKey() : null;
}

function DocumentBridge({ onTheme, store }) {
  const [editor] = useLexicalComposerContext();
  // keyToId: top-level node key -> block id. Replaced nodes keep their old
  // key in the map, so an undo that brings an old node back keeps its id.
  const keyToId = useRef(new Map());
  const base = useRef(0);
  // The block list as last loaded, applied or saved; `changed` is measured
  // against it.
  const saved = useRef([]);
  const timer = useRef(null);
  const caret = useRef({ blockID: null, selectedText: null });
  // pendingID -> {blockID, text} for grey dictated words not yet settled.
  const pending = useRef(new Map());
  // blockID -> time of the last docTyping sent for it.
  const typingSentAt = useRef(new Map());
  // The images of one paste or drop still to send, one per applied image block.
  const imageChain = useRef(createImageChain());
  // blockID -> id of the last block split off it by applyBlock, so a later
  // insert after that block lands after its pieces.
  const splitTail = useRef(new Map());

  /** The block id of a top-level node key, minting one for a node the person just made. */
  function idForKey(key) {
    if (!keyToId.current.has(key)) keyToId.current.set(key, newBlockId());
    return keyToId.current.get(key);
  }

  /** Posts docSaved when blocks changed; `force` posts even when none did (a settle). */
  function save(reason, { force = false, pendingID } = {}) {
    clearTimeout(timer.current);
    timer.current = null;
    const blocks = exportBlocks(editor, keyToId.current);
    const changed = changedIds(saved.current, blocks);
    const structure = blocks.length !== saved.current.length;
    if (!force && changed.length === 0 && !structure) return;
    const sent = reason ?? (structure ? "structure" : "typing");
    saved.current = blocks;
    postToHost(docSaved({ base: base.current, blocks, changed, reason: sent, pendingID }));
  }

  useEffect(() => {
    const action = event => {
      save("typing");
      postToHost(docAction(event.detail));
    };
    window.addEventListener("canvas-document-action", action);
    return () => window.removeEventListener("canvas-document-action", action);
  }, [editor]);

  /** The block id under the caret, minting one for a node the person just made. */
  function caretBlockID() {
    return editor.getEditorState().read(() => {
      const selection = $getSelection();
      if (!$isRangeSelection(selection)) return null;
      const key = $topLevelKey(selection.anchor.getNode());
      return key == null ? null : idForKey(key);
    });
  }

  /** The caret's block id, else the last block's, else null (an empty document). */
  function imageAfterBlockID() {
    const atCaret = caretBlockID();
    if (atCaret != null) return atCaret;
    const blocks = exportBlocks(editor, keyToId.current);
    return blocks.length > 0 ? blocks[blocks.length - 1].id : null;
  }

  /**
   * Reads the file and posts docImage. A save still inside the debounce goes
   * first, so Swift knows the block named by afterBlockID.
   */
  function imageFailed(message, afterBlockID) {
    store.set({ swiftStrip: message });
    postToHost(debug(message));
    postImage(imageChain.current.failed(afterBlockID));
  }

  function postImage(next) {
    if (next == null) return;
    const { file, afterBlockID } = next;
    const reader = new FileReader();
    reader.onload = () => {
      flushSave();
      postToHost(imageMessage({
        afterBlockID,
        filename: file.name || "image",
        mediaType: imageMediaType(file),
        base64: base64OfDataURL(String(reader.result)),
      }));
    };
    reader.onerror = () => imageFailed(`Could not read ${file.name || "image"}. Try pasting it again.`, afterBlockID);
    reader.readAsDataURL(file);
  }

  /** Sends the images of one paste or drop in order; returns false when there are none. */
  function sendImages(transfer) {
    const files = imageFiles(transfer);
    if (files.length === 0) return false;
    postImage(imageChain.current.start(files, imageAfterBlockID()));
    // Keyboard focus in the page, so ⌘Z right after the image lands undoes it here.
    editor.focus();
    return true;
  }

  function scheduleSave() {
    clearTimeout(timer.current);
    timer.current = setTimeout(() => save(), SAVE_DELAY_MS);
  }

  function flushSave() {
    if (timer.current != null) save();
  }

  /**
   * Applies one model block. Markdown that makes several nodes is applied as
   * several blocks: the first keeps the block id, the rest get new ones.
   */
  function applyPieces(p) {
    const [first, ...rest] = markdownPieces(p.markdown);
    const insertAfter = p.insertAfter == null ? p.insertAfter : splitTail.current.get(p.insertAfter) ?? p.insertAfter;
    if (!applyBlock(editor, keyToId.current, { ...p, markdown: first, insertAfter })) return false;
    recordApplied(p.blockID);
    let after = p.blockID;
    for (const markdown of rest) {
      const blockID = newBlockId();
      if (!applyBlock(editor, keyToId.current, { blockID, markdown, insertAfter: after })) break;
      // In the baseline too: a save now would drop the blocks Swift is still
      // sending. The next save brings the pieces to Swift.
      recordApplied(blockID);
      after = blockID;
    }
    if (rest.length > 0) {
      splitTail.current.set(p.blockID, after);
      postToHost(debug(`applyBlock: split ${p.blockID} into ${rest.length + 1} blocks`));
    }
    return true;
  }

  /** Selects block `blockID` as a whole and tells Swift, as a highlight of its text. */
  function selectBlock(blockID) {
    const text = editor.getEditorState().read(() => $nodeForId(keyToId.current, blockID)?.getTextContent() ?? null);
    if (text == null) return;
    store.set({ selectedBlock: blockID });
    caret.current = { blockID, selectedText: text };
    postToHost(docCaret(blockID, text));
  }

  /** Clears a block selection; returns false when there was none. */
  function clearBlockSelection() {
    if (store.get().selectedBlock == null) return false;
    store.set({ selectedBlock: null });
    reportCaret({ force: true });
    return true;
  }

  /** Posts docCaret when the caret's block or highlight changed, or always with `force`. */
  function reportCaret({ force = false } = {}) {
    editor.getEditorState().read(() => {
      const selection = $getSelection();
      let blockID = null;
      let selectedText = null;
      if ($isRangeSelection(selection)) {
        const key = $topLevelKey(selection.anchor.getNode());
        // A node the person just made has no id yet; minting it now makes
        // the caret and the next docSaved name the same block.
        if (key != null) blockID = idForKey(key);
        selectedText = selection.isCollapsed() ? null : selection.getTextContent() || null;
      }
      if (!force && blockID === caret.current.blockID && selectedText === caret.current.selectedText) return;
      // Moving to another block clears marks elsewhere. A null caret (the
      // editor lost focus) is not a move and keeps the marks. Any change
      // ends a block selection, since Swift now has this caret instead.
      const moved = blockID != null && blockID !== caret.current.blockID;
      store.set(s => ({
        caretBlock: blockID,
        selectedBlock: null,
        marks: moved ? marksAfterCaret(s.marks, blockID) : s.marks,
      }));
      caret.current = { blockID, selectedText };
      postToHost(docCaret(blockID, selectedText));
    });
  }

  useEffect(() => {
    const select = event => selectBlock(event.detail);
    window.addEventListener("canvas-document-select", select);
    return () => window.removeEventListener("canvas-document-select", select);
  }, [editor]);

  /** Records the applied block in the saved baseline, so it is not reported back as changed. */
  function recordApplied(blockID) {
    const now = exportBlocks(editor, keyToId.current);
    const applied = now.find(b => b.id === blockID);
    const rest = saved.current.filter(b => b.id !== blockID);
    if (!applied) {
      saved.current = rest;
      return;
    }
    const index = now.indexOf(applied);
    rest.splice(Math.min(index, rest.length), 0, applied);
    saved.current = rest;
  }

  useEffect(() => {
    window.islandAPI = {
      loadDocument(p) {
        if (!validLoadDocument(p)) {
          postToHost(debug("loadDocument refused: invalid payload"));
          return false;
        }
        // Previews are registered before the image blocks render.
        setAssets(p.assets ?? {});
        // A block whose markdown makes several nodes is loaded as several
        // blocks, and saved back that way, instead of failing the whole load.
        let blocks;
        let keys;
        try {
          blocks = splitBlocks(p.blocks);
          keys = loadBlocks(editor, blocks);
        } catch (error) {
          postToHost(debug(`loadDocument failed: ${error?.message ?? error}`));
          return false;
        }
        clearTimeout(timer.current);
        timer.current = null;
        // An image dropped into an empty document is answered with a load;
        // the chain goes on after its last block when that block is an image.
        const nextImage = imageChain.current.loaded(p.blocks);
        const split = blocks.length !== p.blocks.length;
        keyToId.current = keys;
        base.current = p.version;
        saved.current = split ? p.blocks : exportBlocks(editor, keyToId.current);
        pending.current = new Map();
        splitTail.current = new Map();
        // A fresh load shows no change marks (p.marked is not used): a mark
        // belongs to a change the person just watched land.
        store.set({
          marks: new Set(),
          selectedBlock: null,
          swiftStrip: p.strip ?? null,
          focus: p.focus ?? NO_FOCUS,
          status: p.status ?? null,
          actions: Array.isArray(p.actions) ? p.actions : [],
        });
        if (split) {
          postToHost(debug(`loadDocument: split ${blocks.length - p.blocks.length} extra blocks out of multi-node blocks`));
          save("structure");
        }
        postImage(nextImage);
        return true;
      },
      imageFailed(p) {
        imageFailed(p.text || "Could not save the image. Try again.", p.blockID ?? null);
        return true;
      },
      applyBlock(p) {
        if (!validApplyBlock(p)) {
          postToHost(debug("applyBlock refused: invalid payload"));
          return false;
        }
        // Typing still inside the debounce goes to Swift before the model's
        // text replaces it.
        flushSave();
        addAsset(p.asset ?? null);
        let applied = false;
        try {
          applied = applyPieces(p);
        } catch (error) {
          postToHost(debug(`applyBlock failed: ${error?.message ?? error}`));
        }
        base.current = p.version;
        if (applied) {
          // A pasted or dropped image is marked too, so it gets an Undo button.
          const mark = Boolean(p.mark) || isImageInsert(p);
          store.set(s => ({ marks: markAfterApply(s.marks, p.blockID, mark) }));
          postImage(imageChain.current.applied(p));
        } else postToHost(debug(`applyBlock: not applied to ${p.insertAfter ?? p.blockID}`));
        return applied;
      },
      removeBlock(p) {
        if (!validRemoveBlock(p)) {
          postToHost(debug("removeBlock refused: invalid payload"));
          return false;
        }
        flushSave();
        const removed = removeBlock(editor, keyToId.current, p.blockID);
        base.current = p.version;
        if (removed) recordApplied(p.blockID);
        return removed;
      },
      setVersion(p) {
        if (!validSetVersion(p)) {
          postToHost(debug("setVersion refused: invalid payload"));
          return false;
        }
        base.current = p.version;
        return true;
      },
      insertPending(p) {
        if (!validInsertPending(p)) {
          postToHost(debug("insertPending refused: invalid payload"));
          return false;
        }
        const inserted = insertPendingText(editor, keyToId.current, p);
        if (inserted) pending.current = addPending(pending.current, p);
        else postToHost(debug(`insertPending: no block ${p.blockID}`));
        return inserted;
      },
      settlePending(p) {
        if (!validSettlePending(p)) {
          postToHost(debug("settlePending refused: invalid payload"));
          return false;
        }
        const { state, entry } = settle(pending.current, p.pendingID);
        pending.current = state;
        const topKey = settlePendingText(editor, p.pendingID, p.text ?? null);
        // An unknown span (a load reset it, or the person deleted it) still
        // gets the settled save, so Swift can close the dictation.
        if (entry == null || topKey == null) {
          postToHost(debug(`settlePending: no pending span ${p.pendingID}`));
        } else {
          const blockID = keyToId.current.get(topKey) ?? entry.blockID;
          store.set(s => ({ marks: markAfterApply(s.marks, blockID, true) }));
        }
        save("settled", { force: true, pendingID: p.pendingID });
        return entry != null && topKey != null;
      },
      setStrip(p) {
        if (!validSetStrip(p)) return false;
        store.set({ swiftStrip: p.text ?? null });
        return true;
      },
      setFocus(p) {
        if (!validSetFocus(p)) return false;
        const focus = { active: p.active, blockID: p.blockID ?? null };
        // Marks last until writing focus ends.
        store.set(s => (s.focus.active && !focus.active ? { focus, marks: new Set() } : { focus }));
        return true;
      },
      setStatus(p) {
        if (!validSetStatus(p)) return false;
        store.set({ status: p.text ?? null });
        return true;
      },
      setActions(p) {
        if (!validSetActions(p)) return false;
        store.set({ actions: p.actions });
        return true;
      },
      commitDocumentAction(p) {
        if (p?.v !== 1 || typeof p.text !== "string") return false;
        save("typing");
        postToHost(docAction(p.text));
        return true;
      },
      clearMarks(p) {
        if (!validClearMarks(p)) return false;
        store.set({ marks: new Set() });
        return true;
      },
      setTheme(isDark) {
        onTheme(Boolean(isDark));
      },
    };
    postToHost(ready());
    return () => {
      clearTimeout(timer.current);
      delete window.islandAPI;
    };
  }, [editor]);

  useEffect(() => {
    const unregisterSelection = editor.registerCommand(SELECTION_CHANGE_COMMAND, () => {
      reportCaret();
      return false;
    }, COMMAND_PRIORITY_LOW);
    // Esc first clears a block selection; the next Esc leaves the document.
    const unregisterEscape = editor.registerCommand(KEY_ESCAPE_COMMAND, () => {
      if (!clearBlockSelection()) postToHost(docEscape());
      return true;
    }, COMMAND_PRIORITY_LOW);
    const unregisterBlur = editor.registerCommand(BLUR_COMMAND, () => {
      flushSave();
      return false;
    }, COMMAND_PRIORITY_LOW);
    // Never handles the key: Lexical's own handlers (undo, typing) still run.
    const unregisterKeyDown = editor.registerCommand(KEY_DOWN_COMMAND, event => {
      if (event.metaKey && !event.shiftKey && event.key.toLowerCase() === "z") {
        // Shows that ⌘Z reached the page and not the app's Edit menu.
        postToHost(debug("doc undo key"));
        return false;
      }
      if (!isTypingKey(event)) return false;
      const now = Date.now();
      const blockID = caretBlockID();
      store.set(s => ({
        lastKeyAt: now,
        marks: blockID != null ? marksAfterTyping(s.marks, blockID) : s.marks,
      }));
      if (blockID != null && now - (typingSentAt.current.get(blockID) ?? -Infinity) >= TYPING_THROTTLE_MS) {
        typingSentAt.current.set(blockID, now);
        postToHost(docTyping(blockID));
      }
      return false;
    }, COMMAND_PRIORITY_LOW);
    // A pasted or dropped image goes to Swift, which saves the file and answers
    // with an image block (applyBlock). Lexical inserts nothing.
    const unregisterPaste = editor.registerCommand(PASTE_COMMAND, event => {
      if (!sendImages(event?.clipboardData)) return false;
      event.preventDefault();
      return true;
    }, COMMAND_PRIORITY_HIGH);
    const unregisterDragOver = editor.registerCommand(DRAGOVER_COMMAND, event => {
      // Allows the drop; the web view would otherwise open the file.
      if (event.dataTransfer?.types?.includes("Files")) event.preventDefault();
      return false;
    }, COMMAND_PRIORITY_HIGH);
    const unregisterDrop = editor.registerCommand(DROP_COMMAND, event => {
      if (!sendImages(event.dataTransfer)) return false;
      event.preventDefault();
      return true;
    }, COMMAND_PRIORITY_HIGH);
    // Capture drops across the document, including its header and blank margins.
    const shell = editor.getRootElement()?.closest(".doc-shell");
    // The block handle follows the pointer: the block under it, by height,
    // so the gutter left of a block counts as that block.
    const body = editor.getRootElement()?.closest(".doc-body");
    const hover = event => {
      const blockID = editor.getEditorState().read(() => {
        for (const node of $getRoot().getChildren()) {
          const rect = editor.getElementByKey(node.getKey())?.getBoundingClientRect();
          if (rect && event.clientY >= rect.top && event.clientY < rect.bottom) return idForKey(node.getKey());
        }
        return undefined;
      });
      // Between blocks the handle stays where it is.
      if (blockID !== undefined && blockID !== store.get().hoverBlock) store.set({ hoverBlock: blockID });
    };
    const leave = () => store.set({ hoverBlock: null });
    // A click anywhere but the handle ends a block selection. The editor
    // may not get a selection change for it (a click in the same block).
    const pointerDown = event => {
      if (!event.target.closest?.(".doc-handle")) clearBlockSelection();
    };
    // Esc when the editor does not have keyboard focus.
    const keyDown = event => {
      if (event.key === "Escape" && !editor.getRootElement()?.contains(event.target)) clearBlockSelection();
    };
    body?.addEventListener("mousemove", hover);
    body?.addEventListener("mouseleave", leave);
    document.addEventListener("mousedown", pointerDown, true);
    document.addEventListener("keydown", keyDown);
    const dragOver = event => {
      if (event.dataTransfer?.types?.includes("Files")) {
        event.preventDefault();
        event.dataTransfer.dropEffect = "copy";
      }
    };
    const drop = event => {
      if (!sendImages(event.dataTransfer)) return;
      event.preventDefault();
      event.stopPropagation();
    };
    shell?.addEventListener("dragover", dragOver, true);
    shell?.addEventListener("drop", drop, true);
    return () => {
      body?.removeEventListener("mousemove", hover);
      body?.removeEventListener("mouseleave", leave);
      document.removeEventListener("mousedown", pointerDown, true);
      document.removeEventListener("keydown", keyDown);
      shell?.removeEventListener("dragover", dragOver, true);
      shell?.removeEventListener("drop", drop, true);
      unregisterPaste();
      unregisterDragOver();
      unregisterDrop();
      unregisterSelection();
      unregisterEscape();
      unregisterBlur();
      unregisterKeyDown();
    };
  }, [editor]);

  // Marks, writing focus, the selected block, and the Undo buttons' and
  // block handle's positions follow the editor's DOM.
  useEffect(() => {
    const sync = () => {
      const root = editor.getRootElement();
      if (!root) return;
      const { marks, focus, selectedBlock, hoverBlock, caretBlock } = store.get();
      const handleBlock = hoverBlock ?? selectedBlock ?? caretBlock;
      root.classList.toggle("doc-focus", focus.active);
      const buttons = [];
      let handle = null;
      editor.getEditorState().read(() => {
        for (const node of $getRoot().getChildren()) {
          const element = editor.getElementByKey(node.getKey());
          if (!element) continue;
          const id = keyToId.current.get(node.getKey());
          const marked = id != null && marks.has(id);
          element.classList.toggle("doc-marked", marked);
          element.classList.toggle("doc-focus-block", focus.active && id != null && id === focus.blockID);
          element.classList.toggle("doc-selected", id != null && id === selectedBlock);
          if (marked) buttons.push({ blockID: id, top: element.offsetTop });
          if (id != null && id === handleBlock) handle = { blockID: id, top: element.offsetTop };
        }
      });
      const now = store.get();
      if (!sameUndoButtons(buttons, now.undoButtons) || !samePlace(handle, now.handle)) {
        store.set({ undoButtons: buttons, handle });
      }
    };
    const unregisterUpdate = editor.registerUpdateListener(sync);
    const unsubscribe = store.subscribe(sync);
    window.addEventListener("resize", sync);
    sync();
    return () => {
      unregisterUpdate();
      unsubscribe();
      window.removeEventListener("resize", sync);
    };
  }, [editor, store]);

  return (
    <OnChangePlugin
      ignoreSelectionChange
      onChange={(_state, _editor, tags) => {
        // Undo and redo save at once; typing waits for a pause.
        if (tags.has("historic")) save("undo");
        // Grey words are left out of saves, so inserting them changes nothing to save.
        else if (!tags.has(PENDING_INSERT_TAG)) scheduleSave();
      }}
    />
  );
}

function App() {
  const [store] = useState(createChromeStore);
  const [dark, setDark] = useState(window.matchMedia?.("(prefers-color-scheme: dark)").matches ?? false);
  useEffect(() => {
    document.documentElement.dataset.theme = dark ? "dark" : "light";
  }, [dark]);
  const initialConfig = {
    namespace: "document-island",
    nodes: DOCUMENT_NODES,
    onError(error) {
      postToHost(debug(`lexical error: ${error?.message ?? error}`));
      console.error(error);
    },
    theme: {
      paragraph: "doc-paragraph",
      heading: { h1: "doc-h1", h2: "doc-h2", h3: "doc-h3" },
      list: { ul: "doc-ul", ol: "doc-ol", listitem: "doc-li" },
      table: "doc-table",
      tableCell: "doc-cell",
      tableCellHeader: "doc-cell-header",
      text: { bold: "doc-bold", italic: "doc-italic", code: "doc-code" },
    },
  };
  return (
    <div className="doc-shell">
      <Header store={store} onAction={id => window.dispatchEvent(new CustomEvent("canvas-document-action", { detail: id }))} />
      <Strip store={store} />
      <div className="doc-body">
        <LexicalComposer initialConfig={initialConfig}>
          <RichTextPlugin
            contentEditable={<ContentEditable className="doc-editor" />}
            ErrorBoundary={LexicalErrorBoundary}
          />
          <ListPlugin />
          <TablePlugin />
          <HistoryPlugin />
          <DocumentBridge onTheme={setDark} store={store} />
        </LexicalComposer>
        <BlockHandle
          store={store}
          onSelect={blockID => window.dispatchEvent(new CustomEvent("canvas-document-select", { detail: blockID }))}
        />
        <UndoButtons store={store} onUndo={blockID => postToHost(docUndoBlock(blockID))} />
      </div>
    </div>
  );
}

createRoot(document.getElementById("root")).render(<App />);
