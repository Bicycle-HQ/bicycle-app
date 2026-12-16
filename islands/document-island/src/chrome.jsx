// The chrome around the editor: the header (status and action buttons), the
// strip above the editor, the per-block Undo buttons and the block handle. Its state lives in
// a small store outside React's editor tree, so a key press re-renders the
// chrome and not the Lexical composer.

import { useEffect, useState, useSyncExternalStore } from "react";
import { stripText, TYPING_IDLE_MS, TYPING_TEXT } from "./strip.js";

/** How often the strip re-checks whether "Typing" has gone idle. */
export const STRIP_TICK_MS = 500;

export function createChromeStore() {
  let state = {
    swiftStrip: null,
    lastKeyAt: null,
    status: null,
    actions: [],
    marks: new Set(),
    focus: { active: false, blockID: null },
    // [{blockID, top}]: one Undo button per marked block, `top` in px
    // within the editor body.
    undoButtons: [],
    // The block handle shows on the block under the pointer, else the
    // selected block, else the caret's block. handle is {blockID, top} or null.
    hoverBlock: null,
    caretBlock: null,
    selectedBlock: null,
    handle: null,
  };
  const listeners = new Set();
  return {
    get: () => state,
    set(patch) {
      state = { ...state, ...(typeof patch === "function" ? patch(state) : patch) };
      for (const listener of listeners) listener();
    },
    subscribe(listener) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
  };
}

function useChrome(store) {
  return useSyncExternalStore(store.subscribe, store.get);
}

export function Header({ store, onAction }) {
  const { status, actions } = useChrome(store);
  if (!status && actions.length === 0) return null;
  return (
    <div className="doc-header">
      <span className="doc-status">{status ?? ""}</span>
      <span className="doc-actions">
        {actions.map(action => (
          <button key={action.id} type="button" className="doc-action" onClick={() => onAction(action.id)}>
            {action.label}
          </button>
        ))}
      </span>
    </div>
  );
}

export function Strip({ store }) {
  const { swiftStrip, lastKeyAt } = useChrome(store);
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    if (lastKeyAt == null) return undefined;
    const timer = setInterval(() => {
      const t = Date.now();
      setNow(t);
      // Idle: drop lastKeyAt so the timer stops and Swift's text returns.
      if (t - lastKeyAt > TYPING_IDLE_MS) store.set({ lastKeyAt: null });
    }, STRIP_TICK_MS);
    return () => clearInterval(timer);
  }, [lastKeyAt, store]);
  // A key just pressed is newer than `now`; Math.max keeps it counted as recent.
  const text = stripText({ swiftText: swiftStrip, lastKeyAt, now: Math.max(now, lastKeyAt ?? 0) });
  if (text == null) return null;
  return <div className={text === TYPING_TEXT ? "doc-strip doc-strip-typing" : "doc-strip"}>{text}</div>;
}

export function BlockHandle({ store, onSelect }) {
  const { handle, selectedBlock } = useChrome(store);
  if (handle == null) return null;
  const selected = handle.blockID === selectedBlock;
  return (
    <button
      type="button"
      className={selected ? "doc-handle doc-handle-selected" : "doc-handle"}
      style={{ top: `${handle.top}px` }}
      title="Select block"
      aria-label="Select block"
      onMouseDown={event => event.preventDefault()}
      onClick={() => onSelect(handle.blockID)}
    >
      ⠿
    </button>
  );
}

export function UndoButtons({ store, onUndo }) {
  const { undoButtons } = useChrome(store);
  return undoButtons.map(({ blockID, top }) => (
    <button
      key={blockID}
      type="button"
      className="doc-undo"
      style={{ top: `${top}px` }}
      onMouseDown={event => event.preventDefault()}
      onClick={() => onUndo(blockID)}
    >
      Undo
    </button>
  ));
}
