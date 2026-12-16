import React from "react";
import { BuiltinActionType, defineComponent, useTriggerAction } from "@openuidev/react-lang";
import { z } from "zod/v4";
import { Flow } from "./Flow.js";
import { Sequence, SequenceFigure, parseDuration } from "./Sequence.js";
import { Loop, SET_FRAME_EVENT, HOLD_LOOP_EVENT, hostWalk, debugToHost } from "./Loop.js";
import { flattenOnce } from "./args.js";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;

/*
 * Variants: one figure under a switch, for the same thing done two to four ways (cache on/off,
 * three corpora).
 * Each state is a full figure written once as its own statement and named only in `figures`; the
 * author keeps the same ids across states, so the switch reads as one figure changing.
 * Two states show side by side when the Settings layout is unified; two Sequences then share one
 * time axis, so a wait one lacks shows as empty space.
 * No drawing code is forked: each state renders through its own component, and a Loop keeps its own
 * player.
 */

/** The three figure kinds a state may be; a string state is HTML. Anything else is a render error. */
export const VARIANT_KINDS = ["Flow", "Sequence", "Loop"];

/** The event the host's layout setting fires; `detail` is "split" or "unified". */
export const LAYOUT_EVENT = "cm-variants-layout";

/** The comparison layout chosen in Settings: "split" (tabs) or "unified" (side by side). */
export const variantsLayout = { current: "split" };

/** Stores the Settings layout and tells every mounted Variants. */
export function setVariantsLayout(layout) {
  variantsLayout.current = layout === "unified" ? "unified" : "split";
  if (typeof window !== "undefined") window.dispatchEvent(new CustomEvent(LAYOUT_EVENT, { detail: variantsLayout.current }));
}

/** How much vertical room the LARGEST total duration gets in a paired view. */
export const SHARED_SPAN_PX = 240;

/**
 * `"Flow" | "Sequence" | "Loop" | "html"`, or `null` for anything that is not a state. A plain
 * string state is an HTML mockup.
 */
export function figureKind(element) {
  if (typeof element === "string") return "html";
  if (!element || typeof element !== "object" || element.type !== "element") return null;
  return VARIANT_KINDS.includes(element.typeName) ? element.typeName : null;
}

/** Seconds a Sequence statement adds up to; unparseable waits count as zero. */
export function sequenceSeconds(element) {
  if (figureKind(element) !== "Sequence") return 0;
  return flattenOnce(element.props?.messages).items.reduce((total, message) => {
    const seconds = parseDuration(message?.props?.duration ?? "");
    return total + (seconds === null ? 0 : seconds);
  }, 0);
}

/**
 * The one vertical scale two side-by-side sequences share, so a wait one has costs real height
 * there and nothing in the other.
 * `pxPerSecond` is 0 when nothing states a duration; `layOutSequence` then uses its fixed band
 * height.
 */
export function sharedScale(figures) {
  const totals = (figures ?? []).map(sequenceSeconds);
  const max = totals.length ? Math.max(...totals) : 0;
  return { totals, max, pxPerSecond: max > 0 ? SHARED_SPAN_PX / max : 0 };
}

/**
 * Where the arrow keys move the switch. Wraps, per the WAI-ARIA tabs pattern; Home and End jump to
 * the ends. Any other key returns the index given, so the caller leaves the event alone.
 */
export function nextTab(index, key, count) {
  const n = Math.max(0, Math.floor(Number(count) || 0));
  if (n <= 0) return 0;
  const at = Math.min(Math.max(0, Math.floor(Number(index) || 0)), n - 1);
  switch (key) {
    case "ArrowRight":
    case "ArrowDown":
      return (at + 1) % n;
    case "ArrowLeft":
    case "ArrowUp":
      return (at + n - 1) % n;
    case "Home":
      return 0;
    case "End":
      return n - 1;
    default:
      return at;
  }
}

/**
 * Two to four states of one figure, under a switch. `figures` holds statement references like
 * `Loop.figure`; `names` labels them in order, and a count mismatch is a render error.
 */
export const Variants = defineComponent({
  name: "Variants",
  props: z.object({
    title: z.string(),
    names: z.array(z.string()),
    figures: z.array(z.union([Flow.ref, Sequence.ref, Loop.ref, z.string()])),
    choose: z.string().optional(),
    chosen: z.string().optional(),
    size: z.string().optional(),
  }),
  description:
    "Two to four versions of ONE figure under a switch: the same Flow, Sequence or Loop done another way, or with one part switched off. Each version is written once as its own statement and named in `figures`; `names` labels them in the same order. Use it when the answer is a comparison — with the cache and without it, across three corpora — rather than a single picture. Two versions may show side by side when the reader chose that in Settings. A state may instead be a string of HTML, drawn as a mockup in a sandboxed frame; its inline scripts run, nothing loads over the network. `choose` and `chosen` are set by Bicycle only for a question's options, and `size` only for a real screen; leave them off.",
  component: ({ props, statementId }) => {
    const trigger = useTriggerAction();
    const figures = flattenOnce(props.figures).items;
    if (!figures.length) return null;
    const words = props.choose ? String(props.choose) : "";
    return h(VariantsBlock, {
      title: String(props.title ?? ""),
      names: flattenOnce(props.names).items.map((n) => String(n ?? "")),
      figures,
      blockId: statementId,
      picked: props.chosen ? String(props.chosen) : "",
      natural: props.size === "natural",
      // The same action an agent run form's option button sends
      // (`@ToAssistant("Answer <qid>: <option>")`), so main.jsx and the host
      // read the press exactly as they read that button.
      onPick: words
        ? (label) =>
            trigger(chooseWords(words, label), undefined, { type: BuiltinActionType.ContinueConversation, params: {} })
        : null,
    });
  },
});

/** `choose` with `{label}` filled by the option's name. */
export function chooseWords(words, label) {
  return String(words ?? "").split("{label}").join(String(label ?? ""));
}

/**
 * A mockup state in its own document: a unique origin (`sandbox="allow-scripts"`,
 * never with `allow-same-origin`) and a policy that loads nothing over the
 * network. Inline styles and scripts, `data:` images and fonts only. The
 * injected script reports the page's size to the card and keeps links from
 * navigating the frame.
 */
export const MOCKUP_POLICY =
  "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:; connect-src 'none'; form-action 'none'";

export const MOCKUP_SANDBOX = "allow-scripts";

const MOCKUP_SCRIPT =
  "<script>(function(){var last='';function send(){var b=document.body,d=document.documentElement;if(!b)return;" +
  "var w=Math.ceil(Math.max(b.scrollWidth,d.scrollWidth)),h=Math.ceil(Math.max(b.scrollHeight,b.getBoundingClientRect().height));" +
  "var k=w+'x'+h;if(k===last)return;last=k;parent.postMessage({cmMockupSize:{width:w,height:h}},'*');}" +
  "document.addEventListener('DOMContentLoaded',function(){if(window.ResizeObserver)new ResizeObserver(send).observe(document.body);send();});" +
  "addEventListener('load',send);" +
  "document.addEventListener('click',function(e){var a=e.target&&e.target.closest&&e.target.closest('a[href]');" +
  "if(a&&(a.getAttribute('href')||'').charAt(0)!=='#')e.preventDefault();},true);})();</script>";

export function mockupDocument(html) {
  return (
    '<!doctype html><meta charset="utf-8">' +
    `<meta http-equiv="Content-Security-Policy" content="${MOCKUP_POLICY}">` +
    MOCKUP_SCRIPT +
    String(html ?? "")
  );
}

// ── The view ────────────────────────────────────────────────────────────────

/**
 * A state, drawn by its own component, inside this island's `Renderer`, so a Loop keeps its speaker
 * button and a press still reaches the host.
 */
function renderVariant(element, label, natural) {
  const kind = figureKind(element);
  if (!kind) return null;
  if (kind === "html" && natural) return h(NaturalMockup, { html: element, label });
  if (kind === "html") {
    return h("iframe", {
      className: "cm-variants-mockup",
      sandbox: MOCKUP_SANDBOX,
      referrerPolicy: "no-referrer",
      srcDoc: mockupDocument(element),
      title: label || "mockup",
    });
  }
  const forward = { props: element.props ?? {}, statementId: element.statementId };
  if (kind === "Flow") return h(Flow.component, forward);
  if (kind === "Sequence") return h(Sequence.component, forward);
  return h(Loop.component, forward);
}

/**
 * A real screen: the agent's HTML in its own document at natural size. The frame posts its size
 * whenever it changes; a screen wider than the card scrolls.
 */
function NaturalMockup({ html, label }) {
  const [size, setSize] = React.useState(null);
  const frame = React.useRef(null);
  React.useEffect(() => {
    const onMessage = (event) => {
      const reported = event?.data?.cmMockupSize;
      if (!reported || !frame.current || event.source !== frame.current.contentWindow) return;
      const width = Math.ceil(Number(reported.width) || 0);
      const height = Math.ceil(Number(reported.height) || 0);
      if (width <= 0 || height <= 0) return;
      debugToHost(`variants mockup natural size=${width}x${height}`);
      setSize({ width, height });
    };
    window.addEventListener("message", onMessage);
    return () => window.removeEventListener("message", onMessage);
  }, []);
  return h(
    "div",
    { className: "cm-variants-mockup-scroll" },
    h("iframe", {
      ref: frame,
      className: "cm-variants-mockup cm-variants-mockup-natural",
      sandbox: MOCKUP_SANDBOX,
      referrerPolicy: "no-referrer",
      srcDoc: mockupDocument(html),
      title: label || "mockup",
      style: size ? { width: `${size.width}px`, height: `${size.height}px` } : undefined,
    }),
  );
}

/** One state of a pair, under its name unless its own title already says it; Sequences draw at the scale the pair shares. */
function pairedPane(element, name, pxPerSecond, natural, walking) {
  const figure =
    figureKind(element) === "Sequence"
      ? h(SequenceFigure, {
          participants: flattenOnce(element.props?.participants).items.map((p) => String(p ?? "")),
          messages: flattenOnce(element.props?.messages).items.map((m) => m?.props ?? {}),
          // Its own statement id, so a selection on a lane resolves to the Sequence the author wrote.
          blockId: element.statementId,
          scale: pxPerSecond,
        })
      : renderVariant(element, name, natural);
  const own = String(element?.props?.title ?? "").trim().toLowerCase();
  return h(
    "div",
    { className: walking ? "cm-variants-pane cm-variants-pane-walking" : "cm-variants-pane" },
    own === name.trim().toLowerCase() ? null : h("span", { className: "cm-variants-pane-name" }, name),
    figure,
  );
}

/**
 * The switch and the figure under it, with no state of its own, so `node --test` can press a tab.
 */
export function VariantsView({ title, names, figures, chosen, walking = -1, paired, onChoose, onKey, blockId, picked, onPick, natural }) {
  const list = figures ?? [];
  const count = list.length;
  const at = Math.min(Math.max(0, Math.floor(Number(chosen) || 0)), Math.max(0, count - 1));
  const labels = list.map((_, i) => String(names?.[i] ?? `Variant ${i + 1}`));
  const kind = figureKind(list[at]);
  // A question's options keep tabs: one state is shown so it can be chosen.
  const showPair = Boolean(paired) && count === 2 && !onPick && list.every((f) => figureKind(f) !== null);
  const scale = showPair ? sharedScale(list).pxPerSecond : 0;

  return h(
    "div",
    { className: "cm-variants", "data-block-id": blockId, "data-variant": labels[at] ?? "" },
    h(
      "div",
      { className: "cm-variants-frame" },
      title ? h("span", { className: "cm-variants-eyebrow" }, title) : null,
      showPair
        ? null
        : h(
            "div",
            { className: "cm-variants-bar" },
        h(
          "div",
          { className: "cm-variants-tabs", role: "tablist", "aria-label": title || "variants" },
          labels.map((label, i) =>
            h(
              "button",
              {
                key: `tab-${i}`,
                type: "button",
                role: "tab",
                className: "cm-variants-tab",
                id: `${blockId ?? "v"}-tab-${i}`,
                "aria-selected": i === at,
                // Roving tabindex: one stop for the whole switch, and the
                // arrow keys move within it. Tab past it, not through it.
                tabIndex: i === at ? 0 : -1,
                onClick: (event) => {
                  event?.preventDefault?.();
                  onChoose?.(i);
                },
                onKeyDown: (event) => onKey?.(event),
              },
              picked && label === picked ? `\u2713 ${label}` : label,
            ),
          ),
        ),
          ),
      showPair
        ? h(
            "div",
            { className: "cm-variants-pair" },
            list.map((figure, i) =>
              h(React.Fragment, { key: `pane-${i}` }, pairedPane(figure, labels[i], scale, natural, i === walking)),
            ),
          )
        : h(
            "div",
            { className: "cm-variants-body", role: "tabpanel", "aria-labelledby": `${blockId ?? "v"}-tab-${at}` },
            renderVariant(list[at], labels[at], natural),
          ),
      kind || showPair
        ? null
        : h("p", { className: "cm-diagram-warning" }, "this state is not a Flow, a Sequence, a Loop or HTML"),
      // With `choose` set, the shown state can be picked as the answer. The tabs stay for looking.
      onPick
        ? h(
            "button",
            {
              type: "button",
              className: "cm-variants-choose",
              disabled: labels[at] === picked,
              onClick: (event) => {
                event?.preventDefault?.();
                onPick(labels[at]);
              },
            },
            labels[at] === picked ? "Chosen" : `Choose ${labels[at]}`,
          )
        : null,
    ),
  );
}

/** The state half: which tab, and whether the Settings layout shows the pair at once. */
export function VariantsBlock({ title, names, figures, blockId, picked, onPick, natural }) {
  const ids = figures.map((f) => f?.statementId ?? "").join("|");
  // A redraw during a walk keeps the walk's tab; otherwise a redraw after an answer opens on the
  // chosen state.
  const walkedTab = () =>
    hostWalk.statementID
      ? Math.max(0, ids.split("|").indexOf(hostWalk.statementID))
      : picked
        ? Math.max(0, (names ?? []).indexOf(picked))
        : 0;
  const [chosen, setChosen] = React.useState(walkedTab);
  // The state Ada is walking; side by side, it is marked rather than switched to.
  const [walking, setWalking] = React.useState(() =>
    hostWalk.playing ? ids.split("|").indexOf(hostWalk.statementID ?? "") : -1,
  );
  const [paired, setPaired] = React.useState(variantsLayout.current === "unified");
  const count = figures.length;

  // When the host narrates a Loop that is one state here, a frame for a hidden state switches to
  // it.
  React.useEffect(() => {
    if (typeof window === "undefined") return undefined;
    const list = ids.split("|");
    debugToHost(`variants mount block=${blockId ?? "-"} states=${ids} tab=${walkedTab() + 1}`);
    const onFrame = (event) => {
      const at = list.indexOf(String(event?.detail?.statementID ?? ""));
      if (at < 0) return;
      setWalking(at);
      setChosen((was) => {
        if (was !== at) debugToHost(`variants tab block=${blockId ?? "-"} from=${was + 1} to=${at + 1} by=walk`);
        return at;
      });
    };
    // Every walk ends in a hold, so the mark comes off with it.
    const onHold = (event) => {
      if (list.includes(String(event?.detail?.statementID ?? ""))) setWalking(-1);
    };
    window.addEventListener(SET_FRAME_EVENT, onFrame);
    window.addEventListener(HOLD_LOOP_EVENT, onHold);
    return () => {
      window.removeEventListener(SET_FRAME_EVENT, onFrame);
      window.removeEventListener(HOLD_LOOP_EVENT, onHold);
    };
  }, [ids]);

  React.useEffect(() => {
    if (typeof window === "undefined") return undefined;
    const onLayout = (event) => setPaired(event?.detail === "unified");
    window.addEventListener(LAYOUT_EVENT, onLayout);
    return () => window.removeEventListener(LAYOUT_EVENT, onLayout);
  }, []);

  return h(VariantsView, {
    title,
    names,
    figures,
    chosen,
    walking,
    paired,
    blockId,
    picked,
    onPick,
    natural,
    onChoose: (i) => {
      debugToHost(`variants tab block=${blockId ?? "-"} from=${chosen + 1} to=${Number(i) + 1} by=reader`);
      setChosen(Math.min(Math.max(0, Math.floor(Number(i) || 0)), Math.max(0, count - 1)));
    },
    onKey: (event) => {
      const moved = nextTab(chosen, event?.key, count);
      if (moved === chosen) return;
      event?.preventDefault?.();
      debugToHost(`variants tab block=${blockId ?? "-"} from=${chosen + 1} to=${moved + 1} by=key`);
      setChosen(moved);
      // The tabs are a roving-tabindex group, so the key that moves the
      // selection moves the focus with it.
      event?.currentTarget?.parentElement?.children?.[moved]?.focus?.();
    },
  });
}
