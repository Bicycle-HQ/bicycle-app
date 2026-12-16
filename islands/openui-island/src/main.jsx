// Browser host bridge (iframe + postMessage); a no-op inside the Mac WKWebView. Imported first.
import "../../shared/host-shim.js";
import React, { useState, useEffect } from "react";
import { createRoot } from "react-dom/client";
import { Renderer } from "@openuidev/react-lang";
import { ThemeProvider } from "@openuidev/react-ui";
import { canvasIslandLibrary } from "./library.js";
import "@openuidev/react-ui/styles/index.css";
import "./index.css";
import { createDocumentState, errorMessages } from "./document.js";
import { PendingStatement } from "./statement-gate.js";
import { resetScenarioDocument, setScenarioValues as restoreScenarioValues } from "./scenario-state.js";
import { selectionMessage, sameSelection } from "./selection.js";
import { createBlockShower, statementParents } from "./show.js";
import { showChangeMapPart, clearChangeMapFocus } from "./components/ChangeMap.js";
import { createDecisionStore } from "./decisions.js";
import { DecisionList } from "./components/Decision.js";
import { markCodeLine } from "./components/CodeLines.js";
import { installTooltips } from "./tooltip.js";
import { revealAnchor } from "./anchors.js";
import { createReadAlong } from "./read-along.js";
import { hostWalk, hostMarks, mountedLoops } from "./components/Loop.js";
import { setVariantsLayout } from "./components/Variants.js";
import { MARK_FRAME_EVENT, CLEAR_FRAME_MARKS_EVENT, normaliseMark, applyFrameMark } from "./frame-marks.js";

const state = createDocumentState();
let readySent = false;
// For 800 ms after a `show` scrolls, `setDocument` does not restore the old scroll position, so a
// replace just after a show cannot undo it.
const SHOW_SCROLL_MS = 800;
let showScrollUntil = 0;

/**
 * The island's theme overrides, passed to `ThemeProvider` because two things can only be set here:
 * 1. The typefaces: `ThemeProvider` writes font keys onto `body` every render, beating a stylesheet
 * override, and its default Inter is not bundled.
 * 2. The chart palettes: arrays read straight off the theme (`useChartPalette`), with no CSS var.
 * `getDistributedColors` only indexes them, so `var()` strings are safe and follow the theme.
 * One object serves both modes: `ThemeProvider` falls back to `lightTheme` for dark, and every
 * value is a font stack or a theme-derived `var()`.
 */
const SANS = '-apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif';
const MONO = 'ui-monospace, SFMono-Regular, Menlo, monospace';

// Five steps of one hue, defined in src/index.css. `getDistributedColors` takes the middle for one
// series and steps outward for more.
const CHART_RAMP = [
  "var(--cm-bar-1)",
  "var(--cm-bar-2)",
  "var(--cm-bar-3)",
  "var(--cm-bar-4)",
  "var(--cm-bar-5)",
];

const islandTheme = {
  fontBody: SANS,
  fontHeading: SANS,
  fontLabel: SANS,
  fontNumbers: SANS,
  fontCode: MONO,
  defaultChartPalette: CHART_RAMP,
  barChartPalette: CHART_RAMP,
  horizontalBarChartPalette: CHART_RAMP,
  lineChartPalette: CHART_RAMP,
  areaChartPalette: CHART_RAMP,
  pieChartPalette: CHART_RAMP,
  radarChartPalette: CHART_RAMP,
  radialChartPalette: CHART_RAMP,
};

/**
 * Posts to the native bridge (`window.webkit.messageHandlers.island`) when present, else
 * `console.log` for `npm run dev`.
 */
/**
 * The plain values of the Form a pressed button sits in, `{ name: value }`, or null outside a Form.
 * The store keeps each field as `{ value, componentType }`.
 */
function formValues(formState, formName) {
  if (!formName || !formState || typeof formState !== "object") return null;
  const raw = formState[formName];
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return {};
  const values = {};
  for (const [name, field] of Object.entries(raw)) {
    values[name] = field && typeof field === "object" && !Array.isArray(field) && "value" in field ? field.value : field;
  }
  return values;
}

/**
 * `{name}` in a Form button's words becomes that field's value ("" when the
 * field was never filled). Words outside a Form are left as they are.
 */
function fillFormFields(message, form) {
  if (!form) return message;
  return message.replace(/\{([A-Za-z0-9_-]+)\}/g, (_, name) => {
    const value = form[name];
    return value == null ? "" : String(value).trim();
  });
}

/**
 * Typing in an agent run's answer box. Each question is a Form `agentrun-<question id>` with an
 * Input `own` (AgentRunIsland.swift).
 * Posts an `agentRunDraft` action (never a turn) once when a typing burst starts, so Bicycle stops
 * asking, and once when it settles, with the text.
 * `flushAgentRunDrafts` sends a pending settle before any press, so Go sees the latest text.
 */
const AGENT_RUN_FORM = "agentrun-";
const AGENT_RUN_FIELD = "own";
const DRAFT_SETTLE_MS = 700;
const draftBursts = new Map();

function postAgentRunDraft(formName, text) {
  postToHost({
    type: "action",
    actionType: "agentRunDraft",
    params: JSON.stringify({ question: formName.slice(AGENT_RUN_FORM.length), text }),
    message: "",
  });
}

function settleAgentRunDraft(formName) {
  const burst = draftBursts.get(formName);
  if (!burst) return;
  if (burst.timer) clearTimeout(burst.timer);
  burst.timer = 0;
  if (burst.latest === burst.posted) return;
  burst.posted = burst.latest;
  postAgentRunDraft(formName, burst.latest);
}

function noteAgentRunDrafts(snapshot) {
  if (!snapshot || typeof snapshot !== "object") return;
  for (const [formName, form] of Object.entries(snapshot)) {
    if (!formName.startsWith(AGENT_RUN_FORM) || formName.length === AGENT_RUN_FORM.length) continue;
    if (!form || typeof form !== "object" || Array.isArray(form)) continue;
    const field = form[AGENT_RUN_FIELD];
    const value = field && typeof field === "object" && !Array.isArray(field) && "value" in field ? field.value : field;
    const text = value == null ? "" : String(value);
    let burst = draftBursts.get(formName);
    if (!burst) {
      burst = { timer: 0, posted: "", latest: "" };
      draftBursts.set(formName, burst);
    }
    if (text === burst.latest) continue;
    burst.latest = text;
    if (burst.timer) {
      clearTimeout(burst.timer);
    } else if (text !== burst.posted) {
      // The first change of a burst goes at once.
      burst.posted = text;
      postAgentRunDraft(formName, text);
    }
    burst.timer = setTimeout(() => settleAgentRunDraft(formName), DRAFT_SETTLE_MS);
  }
}

function flushAgentRunDrafts() {
  for (const formName of draftBursts.keys()) settleAgentRunDraft(formName);
}

function postToHost(message) {
  const handler = window.webkit?.messageHandlers?.island;
  if (handler && typeof handler.postMessage === "function") handler.postMessage(message);
  else console.log("[openui-island]", message);
}

/**
 * The element that scrolls the page, for `setDocument`'s scroll preservation. `html`, `body` and
 * `#root` all overflow at `height: 100%`, so `#root` is the one that scrolls;
 * `document.scrollingElement` is the fallback.
 */
function scrollContainer() {
  if (typeof document === "undefined") return null;
  const root = document.getElementById("root");
  if (root && root.scrollHeight > root.clientHeight) return root;
  return document.scrollingElement || document.documentElement || document.body || null;
}

/**
 * Diagnostics for "show this block": every step is posted as a `debug` message starting `show `.
 */
function showDebug(text) {
  postToHost({ type: "debug", text: `show ${text}` });
}

/**
 * On a chat replay board the island is sized to its content. The page reports its visible box, its
 * content height at that width, and the widest unwrapped figure (`figureWidth`, 0 when nothing
 * wraps).
 * Posted only when a value changed, at most once a frame.
 */
let contentSizeObserver = null;
let contentSizeFrame = 0;
let lastContentSize = "";

function contentSizeMessage() {
  const root = document.getElementById("root");
  if (!root || root.clientWidth <= 0 || root.clientHeight <= 0) return null;
  let figureWidth = 0;
  for (const el of root.querySelectorAll(".cm-diagram[data-natural-width]")) {
    const natural = Number(el.getAttribute("data-natural-width"));
    if (!Number.isFinite(natural) || el.clientWidth <= 0 || natural <= el.clientWidth + 1) continue;
    figureWidth = Math.max(figureWidth, Math.ceil(natural + (root.clientWidth - el.clientWidth)));
  }
  return {
    type: "contentSize",
    width: root.clientWidth,
    height: root.clientHeight,
    contentHeight: root.scrollHeight,
    figureWidth,
  };
}

function reportContentSize() {
  if (contentSizeFrame) return;
  contentSizeFrame = requestAnimationFrame(() => {
    contentSizeFrame = 0;
    const message = contentSizeMessage();
    if (!message) return;
    const key = `${message.width}x${message.height}:${message.contentHeight}:${message.figureWidth}`;
    if (key === lastContentSize) return;
    lastContentSize = key;
    postToHost(message);
  });
}

function startContentSizeReports() {
  if (contentSizeObserver || typeof ResizeObserver === "undefined") return;
  const root = document.getElementById("root");
  if (!root) return;
  contentSizeObserver = new ResizeObserver(reportContentSize);
  contentSizeObserver.observe(root);
  // The content's own box changes as the document streams in; `#root`'s
  // does not, so its children are observed too, and new ones as they mount.
  for (const child of root.children) contentSizeObserver.observe(child);
  const mutations = new MutationObserver(() => {
    for (const child of root.children) contentSizeObserver?.observe(child);
    reportContentSize();
  });
  mutations.observe(root, { childList: true, subtree: true });
  contentSizeObserver.mutations = mutations;
  reportContentSize();
}

function stopContentSizeReports() {
  contentSizeObserver?.mutations?.disconnect();
  contentSizeObserver?.disconnect();
  contentSizeObserver = null;
  lastContentSize = "";
}

/** Up to the first 30 `data-block-id` values on the page, in DOM order. */
function pageBlockIDs() {
  if (typeof document === "undefined") return { count: 0, ids: [] };
  const all = Array.from(document.querySelectorAll("[data-block-id]"), (el) => el.getAttribute("data-block-id"));
  return { count: all.length, ids: all.slice(0, 30) };
}

/**
 * Whether `blockID` is a statement name in the current document text, and the
 * component it is a call of (`name = Component(` → "Component").
 */
function statementFor(blockID) {
  const text = state.getDocument() || "";
  const escaped = blockID.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const match = new RegExp(`^\\s*${escaped}\\s*=\\s*([A-Za-z_][A-Za-z0-9_]*)?`, "m").exec(text);
  return match ? { inDocument: true, component: match[1] || "?" } : { inDocument: false, component: null };
}

function describeContainer(el) {
  if (!el) return "none";
  if (el.id) return `#${el.id}`;
  return el.tagName ? el.tagName.toLowerCase() : "?";
}

function logShowStep(event, fields) {
  const head = `${event} block=${fields.blockID} emphasis=${fields.emphasis}`;
  if (event === "queued" || event === "dropped") {
    const { count, ids } = pageBlockIDs();
    const statement = statementFor(fields.blockID);
    const waited = event === "dropped" ? ` waitedMs=${fields.waitedMs}` : "";
    showDebug(
      `${head}${waited} inDocument=${statement.inDocument} component=${statement.component ?? "none"}`
        + ` docChars=${(state.getDocument() || "").length} pageBlockIDs=${count} [${ids.join(",")}]`,
    );
  } else if (event === "applied-later") {
    showDebug(`${head} waitedMs=${fields.waitedMs}`);
  } else if (event === "emphasis") {
    showDebug(`${head} class=${fields.className ?? "none"} added=${fields.added}`);
  } else {
    showDebug(head);
  }
}

let showScrollBefore = null;

// The document text and streaming flag the page last committed, recorded
// the frame after each render (the `[text, streaming]` effect in App). When
// they match the current document, the page shows all of it, so a block
// still missing has no element of its own and `show` falls back to the
// statement it sits in (show.js).
let committedText = null;
let committedStreaming = true;

/** "Show this block": the logic lives in show.js; this is the DOM it runs against. */
/**
 * Read-along: the written words the voice is saying get a soft tint (read-along.js). One at a time;
 * the host clears it.
 */
const readAlong = createReadAlong({
  findBlock(blockID) {
    if (typeof document === "undefined") return null;
    const escaped = typeof CSS !== "undefined" && CSS.escape ? CSS.escape(blockID) : blockID.replace(/["\\]/g, "\\$&");
    return document.querySelector(`[data-block-id="${escaped}"]`);
  },
  doc: typeof document === "undefined" ? null : document,
  win: typeof window === "undefined" ? null : window,
  log(text) {
    postToHost({ type: "debug", text });
  },
});

const shower = createBlockShower({
  log(event, fields) {
    if (event === "fallback") showDebug(`fallback block=${fields.blockID} to=${fields.to} emphasis=${fields.emphasis}`);
    else logShowStep(event, fields);
  },
  parentsOf(blockID) {
    return statementParents(state.getDocument() || "", blockID);
  },
  isSettled() {
    return !committedStreaming && committedText === (state.getDocument() || "");
  },
  beforeScroll(element) {
    const container = scrollContainer();
    showScrollBefore = { container, top: container ? container.scrollTop : null };
  },
  findBlock(blockID) {
    if (typeof document === "undefined") return null;
    const escaped = typeof CSS !== "undefined" && CSS.escape ? CSS.escape(blockID) : blockID.replace(/["\\]/g, "\\$&");
    return document.querySelector(`[data-block-id="${escaped}"]`);
  },
  viewportHeight() {
    return scrollContainer()?.clientHeight || window.innerHeight || 0;
  },
  prefersReducedMotion() {
    return window.matchMedia?.("(prefers-reduced-motion: reduce)").matches ?? false;
  },
  onScroll(element) {
    showScrollUntil = performance.now() + SHOW_SCROLL_MS;
    const before = showScrollBefore;
    showScrollBefore = null;
    const container = scrollContainer();
    const blockID = element?.getAttribute?.("data-block-id") ?? "?";
    const report = (when) => {
      const now = scrollContainer();
      const rect = element?.getBoundingClientRect?.();
      showDebug(
        `scroll ${when} block=${blockID} container=${describeContainer(container)}`
          + `${now !== container ? ` containerNow=${describeContainer(now)}` : ""}`
          + ` scrollTopBefore=${before?.top ?? "?"} scrollTopAfter=${now ? Math.round(now.scrollTop) : "?"}`
          + ` scrollHeight=${now ? now.scrollHeight : "?"} clientHeight=${now ? now.clientHeight : "?"}`
          + ` offsetTop=${element?.offsetTop ?? "?"} height=${rect ? Math.round(rect.height) : "?"}`
          + ` rectTop=${rect ? Math.round(rect.top) : "?"} viewportHeight=${window.innerHeight}`
          + ` connected=${element?.isConnected ?? "?"}`,
      );
    };
    requestAnimationFrame(() => report("next-frame"));
    setTimeout(() => report("settled"), SHOW_SCROLL_MS);
  },
});

/**
 * Decision pieces, shown through `islandAPI.showDecision` and resolved here or by
 * `islandAPI.closeDecision`. Rendered outside the Renderer, so a document replace never removes
 * one.
 */
let setDecisionList = null;
const decisions = createDecisionStore({
  post: postToHost,
  onChange(list) {
    if (setDecisionList) setDecisionList(list);
  },
});

/** Brings a newly shown decision piece into view, after it has rendered. */
function revealDecision(id) {
  requestAnimationFrame(() => {
    const escaped = typeof CSS !== "undefined" && CSS.escape ? CSS.escape(id) : id.replace(/["\\]/g, "\\$&");
    const element = document.querySelector(`[data-decision-id="${escaped}"]`);
    if (!element) return;
    const reduce = window.matchMedia?.("(prefers-reduced-motion: reduce)").matches ?? false;
    element.scrollIntoView({ block: "nearest", behavior: reduce ? "auto" : "smooth" });
  });
}

function App() {
  const [text, setText] = useState("");
  const [decisionList, setDecisions] = useState(() => decisions.list());
  const [streaming, setStreaming] = useState(false);
  const [pending, setPending] = useState(null);
  const [dark, setDark] = useState(window.matchMedia?.("(prefers-color-scheme: dark)").matches ?? false);

  useEffect(() => {
    window.islandAPI = {
      setDocument(next, isStreaming) {
        const container = scrollContainer();
        const savedScrollTop = container ? container.scrollTop : 0;
        const root = document.getElementById("root");
        resetScenarioDocument(next);
        const meta = state.setDocument(next, Boolean(isStreaming), { maxWidth: root?.clientWidth || undefined });
        setText(meta.rendered);
        setStreaming(Boolean(isStreaming));
        setPending(meta.pending);
        if (meta.preserveScroll) {
          // The DOM this scrollTop was read from is about to be replaced by
          // the render this state update triggers; restore it next frame,
          // once that render has committed.
          requestAnimationFrame(() => {
            if (performance.now() < showScrollUntil) return;
            const target = scrollContainer();
            if (target) target.scrollTop = savedScrollTop;
          });
        }
        for (const repair of meta.localRepairs ?? []) postToHost({ type: "debug", text: `island local repair: ${repair}` });
        if (meta.errors.length) postToHost({ type: "documentError", errors: meta.errors });
        postToHost({
          type: "debug",
          text: `document ${next.length} chars, streaming=${Boolean(isStreaming)}, errors=${meta.errors.length}, skipped=${meta.skippedLines.length}, refsFixed=${meta.refsFixed}, pending=${meta.pending ?? "-"}`,
        });
      },
      setTheme(isDark) {
        setDark(Boolean(isDark));
      },
      // The Settings comparison layout for before-and-after figures: "split" or "unified".
      setVariantsLayout,
      // An island on a chat replay board: the run footer, source lines and related queries are
      // hidden under `cm-replay` (index.css).
      setReplay(isReplay) {
        document.documentElement.classList.toggle("cm-replay", Boolean(isReplay));
        // A replay island is sized to what it draws, so the page reports how much room its content
        // wants.
        if (isReplay) startContentSizeReports();
        else stopContentSizeReports();
      },
      // The host driving a loop's playback. The events go on `window` because the loop sits deep in
      // a rendered document with no path from here that avoids re-rendering the page.
      setFrame(statementID, index) {
        // A host frame means the walk moves again, so the answer's marks on this loop come off.
        hostMarks.delete(statementID);
        hostWalk.statementID = statementID;
        hostWalk.index = Math.max(0, Math.floor(Number(index) || 0));
        hostWalk.playing = true;
        postToHost({
          type: "debug",
          text: `walk frame statement=${statementID} frame=${hostWalk.index + 1} mounted=${mountedLoops.get(statementID) ?? 0}`,
        });
        window.dispatchEvent(
          new CustomEvent("cm-loop-setframe", { detail: { statementID, index: Number(index) } }),
        );
      },
      holdLoop(statementID) {
        if (hostWalk.statementID === statementID) hostWalk.playing = false;
        postToHost({ type: "debug", text: `walk hold statement=${statementID}` });
        window.dispatchEvent(new CustomEvent("cm-loop-hold", { detail: { statementID } }));
      },
      // Answer on the same picture: `{v, type:"markFrame", statementID, frame, nodes, edges,
      // readouts, carries, style, label, lifetime, adds}` rings parts of a paused Loop frame.
      // True when well formed; the Loop drops a mark for a frame it is not on (frame-marks.js).
      markFrame(request) {
        const mark = normaliseMark(request);
        if (!mark) {
          postToHost({ type: "debug", text: `mark refused statement=${request?.statementID ?? "none"} frame=${request?.frame}` });
          return false;
        }
        const id = mark.statementID;
        hostMarks.set(id, applyFrameMark(hostMarks.get(id) ?? null, request, { blockId: id, index: mark.frame }));
        postToHost({
          type: "debug",
          text: `mark frame statement=${id} frame=${mark.frame + 1} nodes=[${[...mark.nodes].join(",")}]`
            + ` edges=[${[...mark.edges].join(",")}] readouts=[${[...mark.readouts].join(",")}] carries=${mark.carries}`
            + ` label=${mark.label ? JSON.stringify(mark.label) : "none"} adds=${mark.adds} lifetime=${mark.lifetime}`
            + ` mounted=${mountedLoops.get(id) ?? 0}`,
        });
        window.dispatchEvent(new CustomEvent(MARK_FRAME_EVENT, { detail: request }));
        return true;
      },
      // `statementID` (a string, or `{statementID}`) clears that Loop's
      // marks; null or nothing clears every Loop's.
      clearFrameMarks(arg) {
        const raw = arg && typeof arg === "object" ? arg.statementID : arg;
        const statementID = typeof raw === "string" && raw ? raw : null;
        if (statementID) hostMarks.delete(statementID);
        else hostMarks.clear();
        postToHost({ type: "debug", text: `mark clear statement=${statementID ?? "all"}` });
        window.dispatchEvent(new CustomEvent(CLEAR_FRAME_MARKS_EVENT, { detail: { statementID } }));
      },
      // The explanation way: a whiteboard walk's step marks its pseudocode
      // line in this island's CodeBlock; null clears it (components/CodeLines.js).
      codeLine(line) {
        markCodeLine(window, line);
      },
      setScenarioValues(states) {
        restoreScenarioValues(states);
      },
      getDocument() {
        return state.getDocument();
      },
      // Eye scrolling: `dy` points, down when positive, sent in small steps many times a second.
      // True when the page moved.
      scrollBy(dy) {
        const container = scrollContainer();
        if (!container) return false;
        const before = container.scrollTop;
        container.scrollTop = before + Number(dy || 0);
        return container.scrollTop !== before;
      },
      // `{blockID, emphasis: "highlight" | "pulse" | "none"}`; true when the block was on the page,
      // false when held for a block not streamed in yet (show.js).
      show(request) {
        // A PR change map's card or group (`c3`, `g2`) is shown by the map itself, lit until the
        // next show or `clearShow`; the page then brings the map into view.
        const map = showChangeMapPart(request?.blockID, { emphasis: request?.emphasis });
        if (map) {
          showDebug(`changeMap block=${request.blockID} emphasis=${request?.emphasis ?? "none"}`);
          map.scrollIntoView?.({ behavior: "smooth", block: "nearest" });
          return true;
        }
        return shower.show(request);
      },
      // The host's "the reply that pointed at it is over": a change map's
      // lit part, and the kept glows of a flowchart walk (show.js).
      clearShow() {
        clearChangeMapFocus();
        shower.clear();
      },
      // Read-along: `{blockID, text}` tints `text` inside the block (or the whole block) while the
      // voice says it. True when the block was on the page.
      readAlong(request) {
        return readAlong.highlight(request);
      },
      clearReadAlong() {
        return readAlong.clear();
      },
      // Presentation skills. `id` is a Part's anchor. The Part scrolls into
      // view and is highlighted for 1.2 s. True when the Part is on the page;
      // an unknown id does nothing and posts one `debug` line.
      revealAnchor(id) {
        return revealAnchor(id, {
          doc: document,
          win: window,
          log: (text) => postToHost({ type: "debug", text }),
        });
      },
      // `{id, question, options}`; options default to Yes / No. A second call with the same id
      // replaces that piece.
      showDecision(request) {
        const shown = decisions.show(request);
        if (shown) revealDecision(shown.id);
        postToHost({ type: "debug", text: `decision show id=${shown?.id ?? "none"} options=${shown?.options.length ?? 0}` });
        return Boolean(shown);
      },
      // Resolved elsewhere (voice, the bell, a timeout): buttons disabled,
      // the piece stays as a record.
      closeDecision(id) {
        const closed = decisions.close(id);
        postToHost({ type: "debug", text: `decision close id=${id} changed=${closed}` });
        return closed;
      },
    };
    setDecisionList = setDecisions;
    if (!readySent) {
      readySent = true;
      postToHost({ type: "ready", v: 1 });
    }
    return () => {
      setDecisionList = null;
      delete window.islandAPI;
    };
  }, []);

  // Selection reporting: every rendered block carries `data-block-id`, and a `selection` message is
  // posted when the selection changes.
  // `selectionchange` is debounced 150ms; `mouseup` reports at once and cancels the debounce, so
  // the two never double-post.
  useEffect(() => {
    let lastPosted = null;
    let debounceHandle = null;

    const report = () => {
      const selection = typeof window.getSelection === "function" ? window.getSelection() : null;
      const text = selection ? selection.toString() : "";
      const anchorNode = selection ? selection.anchorNode : null;
      const message = selectionMessage(text, anchorNode);
      if (sameSelection(lastPosted, message)) return;
      lastPosted = message;
      postToHost(message);
    };

    const onSelectionChange = () => {
      if (debounceHandle) clearTimeout(debounceHandle);
      debounceHandle = setTimeout(report, 150);
    };

    const onMouseUp = () => {
      if (debounceHandle) {
        clearTimeout(debounceHandle);
        debounceHandle = null;
      }
      report();
    };

    document.addEventListener("selectionchange", onSelectionChange);
    document.addEventListener("mouseup", onMouseUp);
    return () => {
      document.removeEventListener("selectionchange", onSelectionChange);
      document.removeEventListener("mouseup", onMouseUp);
      if (debounceHandle) clearTimeout(debounceHandle);
    };
  }, []);

  // A held `show` waits for its block to render, and an active highlight follows its block
  // (show.js). The extra frame runs after `setDocument`'s scroll restore.
  useEffect(() => {
    const handle = requestAnimationFrame(() => {
      committedText = text;
      committedStreaming = streaming;
      shower.documentChanged();
    });
    return () => cancelAnimationFrame(handle);
  }, [text, streaming]);

  return (
    <ThemeProvider mode={dark ? "dark" : "light"} lightTheme={islandTheme}>
      <PendingStatement.Provider value={streaming ? pending : null}>
      <Renderer
        response={text || null}
        library={canvasIslandLibrary}
        isStreaming={streaming}
        onStateUpdate={noteAgentRunDrafts}
        onAction={(e) => {
          // Typed text not yet sent goes before the press (Go takes it).
          flushAgentRunDrafts();
          // A button inside a Form carries the form's values, and `{field}` in its words is filled
          // from them.
          const form = formValues(e.formState, e.formName);
          postToHost({
            type: "action",
            actionType: e.type,
            params: JSON.stringify(form ? { ...(e.params ?? {}), form } : (e.params ?? {})),
            message: fillFormFields(e.humanFriendlyMessage ?? "", form),
          });
        }}
        onError={(errs) =>
          postToHost({ type: "documentError", errors: errorMessages(errs) })
        }
      />
      </PendingStatement.Provider>
      <DecisionList decisions={decisionList} onChoose={(id, choice) => decisions.choose(id, choice)} />
    </ThemeProvider>
  );
}

// An image whose URL fails to load is removed, box and all. `error` does not bubble, so this
// listens in the capture phase.
document.addEventListener(
  "error",
  (event) => {
    const image = event.target;
    if (!(image instanceof HTMLImageElement)) return;
    const box = image.closest(".openui-gallery__image, .openui-image-block-wrapper, [data-radix-aspect-ratio-wrapper]");
    (box ?? image).style.display = "none";
  },
  true,
);

installTooltips(document, window);
createRoot(document.getElementById("root")).render(<App />);
