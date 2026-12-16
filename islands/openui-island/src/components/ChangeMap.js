import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";
import { parseHunk } from "./Diff.js";
import { headPath } from "./Flow.js";
import { flattenOnce } from "./args.js";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;

/*
 * A PR change map: changed functions, the unchanged functions they call or are called by, grouped
 * by file, and the calls between them.
 * Work writes the document from the code graph; library.js keeps these components out of the
 * prompt, because a model-drawn map would guess at calls.
 * The schema has no coordinates: `layOutChangeMap` places everything. Columns follow call depth
 * (callers left), tests take the leftmost column, and a closed file group is only its header.
 * The walk addresses a card by statement id (`c1`); `islandAPI.show({blockID: "c1"})` reaches
 * `showChangeMapPart`, which opens the group, pans and zooms to the card, and lights it and its
 * calls.
 */

/** One function: changed by the PR, or unchanged and on a call path of one that is. */
export const ChangeCard = defineComponent({
  name: "ChangeCard",
  props: z.object({
    function: z.string(),
    status: z.enum(["changed", "unchanged"]),
    path: z.string(),
    hunk: z.string(),
    line: z.number(),
  }),
  description:
    'One function on a PR change map. status is "changed" or "unchanged"; hunk is the unified diff from its @@ line, or "" for an unchanged function; line is the first new-file line. Written by Bicycle, never authored.',
  component: () => null,
});

/** One file's cards, in a frame that can be closed to its header. */
export const ChangeGroup = defineComponent({
  name: "ChangeGroup",
  props: z.object({
    path: z.string(),
    cards: z.array(ChangeCard.ref),
    open: z.boolean(),
  }),
  description: "One file on a PR change map: its path, its cards, and whether it starts open. Written by Bicycle, never authored.",
  component: () => null,
});

/** One call between two cards, named by their statement ids. */
export const ChangeEdge = defineComponent({
  name: "ChangeEdge",
  props: z.object({
    fromCardID: z.string(),
    toCardID: z.string(),
    label: z.string(),
    confidence: z.number(),
    callLine: z.number(),
  }),
  description:
    "One call on a PR change map, from the caller card's statement id to the callee's. confidence below 0.6 draws dashed as \"may call\". callLine is the call's line in the caller's file, 0 when unknown. Written by Bicycle, never authored.",
  component: () => null,
});

export const ChangeMap = defineComponent({
  name: "ChangeMap",
  props: z.object({
    pr: z.string(),
    title: z.string(),
    groups: z.array(ChangeGroup.ref),
    edges: z.array(ChangeEdge.ref),
    partial: z.boolean(),
  }),
  description:
    "A whole pull request as one map: file groups of function cards, laid out by call depth, with the calls between them. Written by Bicycle from the code graph, never authored.",
  component: ({ props, statementId }) => {
    const { groups, edges } = changeMapParts(props);
    return h(ChangeMapFigure, {
      pr: String(props.pr ?? ""),
      title: String(props.title ?? ""),
      partial: props.partial === true,
      groups,
      edges,
      blockId: statementId,
    });
  },
});

/** A ChangeMap statement's groups and edges as plain data, the shape `layOutChangeMap` takes. */
export function changeMapParts(props) {
  const groups = flattenOnce(props?.groups).items.map((g, gi) => {
    const p = g?.props ?? {};
    const cards = flattenOnce(p.cards).items.map((c, ci) => ({
      // The statement id is the walk's address; an inline card gets a stable stand-in.
      id: String(c?.statementId ?? `${g?.statementId ?? `g${gi}`}-card${ci}`),
      ...(c?.props ?? {}),
    }));
    return { id: String(g?.statementId ?? `group${gi}`), path: String(p.path ?? ""), open: p.open !== false, cards };
  });
  return { groups, edges: flattenOnce(props?.edges).items.map((e) => e?.props ?? {}) };
}

// ── Geometry ────────────────────────────────────────────────────────────────
//
// Every height below is also set in index.css (`.cm-cmap-*`), so the HTML the
// cards draw and the boxes the layout reserved are the same boxes. Widths come
// from character counts: the code font is monospaced, and a row longer than
// the card is clipped with an ellipsis rather than widening the column.

export const CM = {
  ROW_H: 17,
  CARD_HEAD_H: 46,
  CARD_EMPTY_H: 24,
  CARD_BODY_PAD: 4,
  CODE_CHAR_W: 6.9,
  GUTTER_W: 34, // one line-number column
  CARD_MIN_W: 300,
  CARD_MAX_W: 900,
  GROUP_HEAD_H: 32,
  GROUP_PAD: 10,
  CARD_GAP: 10,
  GROUP_GAP: 26,
  COL_GAP: 230,
  MARGIN: 28,
  CHIP_H: 18,
  CHIP_CHAR_W: 6,
  CHIP_PAD_X: 7,
  // A run of unchanged context longer than this is folded to "… N lines".
  CONTEXT_KEEP: 4,
};

const TEST_PATH = /(^|\/)(__tests__|tests?|spec)\/|[._-](test|spec)s?\.[A-Za-z0-9]+$|_test\.go$/i;

export function isTestPath(path) {
  return TEST_PATH.test(String(path ?? ""));
}

const basename = (path) => String(path ?? "").split("/").pop();

/**
 * The rows a card draws: the hunk's rows without its `@@` header (the line
 * numbers carry it), with long runs of unchanged context folded. A fold keeps
 * one line on each side of the run so the reader still sees where the change
 * sits; a run at either end of the hunk keeps only the side next to a change.
 */
export function cardRows(hunk) {
  // An unchanged card has no hunk; parseHunk would read "" as one blank line.
  if (!String(hunk ?? "").trim()) return [];
  const rows = parseHunk(hunk).filter((r) => !(r.kind === "meta" && r.text.startsWith("@@")));
  const out = [];
  let i = 0;
  while (i < rows.length) {
    if (rows[i].kind !== "ctx") {
      out.push(rows[i]);
      i += 1;
      continue;
    }
    let j = i;
    while (j < rows.length && rows[j].kind === "ctx") j += 1;
    const run = rows.slice(i, j);
    if (run.length <= CM.CONTEXT_KEEP) {
      out.push(...run);
    } else {
      const head = i === 0 ? 0 : 1;
      const tail = j === rows.length ? 0 : 1;
      out.push(...run.slice(0, head));
      out.push({ kind: "fold", old: "", new: "", text: `… ${run.length - head - tail} lines`, hidden: run.slice(head, run.length - tail) });
      out.push(...run.slice(run.length - tail));
    }
    i = j;
  }
  return out;
}

function measureCard(card) {
  const rows = cardRows(card.hunk);
  const longest = rows.reduce((n, r) => Math.max(n, r.text.length), 0);
  const nameW = (String(card.function ?? "").length + 12) * 7.2;
  const codeW = longest * CM.CODE_CHAR_W + CM.GUTTER_W * 2 + 16;
  const width = Math.round(Math.min(CM.CARD_MAX_W, Math.max(CM.CARD_MIN_W, codeW, nameW)));
  const bodyH = rows.length ? rows.length * CM.ROW_H + CM.CARD_BODY_PAD * 2 : CM.CARD_EMPTY_H;
  return { rows, width, height: CM.CARD_HEAD_H + bodyH };
}

/**
 * Longest-path layering with back edges removed: a depth-first search in the
 * writer's order marks an edge to a node still on the stack as a back edge,
 * and what remains is acyclic. Same method as Flow.js's `layerAcyclic`.
 */
function layer(ids, edges) {
  const out = new Map(ids.map((id) => [id, []]));
  for (const e of edges) out.get(e.from)?.push(e.to);
  const state = new Map();
  const back = new Set();
  const post = [];
  const visit = (id) => {
    state.set(id, 1);
    for (const to of out.get(id)) {
      const s = state.get(to) ?? 0;
      if (s === 1) back.add(`${id}\u0000${to}`);
      else if (s === 0) visit(to);
    }
    state.set(id, 2);
    post.push(id);
  };
  for (const id of ids) if (!state.get(id)) visit(id);
  const depth = new Map(ids.map((id) => [id, 0]));
  for (let k = post.length - 1; k >= 0; k -= 1) {
    const id = post[k];
    for (const to of out.get(id)) {
      if (back.has(`${id}\u0000${to}`)) continue;
      depth.set(to, Math.max(depth.get(to), depth.get(id) + 1));
    }
  }
  return depth;
}

/** Edge crossings between two adjacent columns, for the ordering sweep. */
function crossings(columns, links, pos) {
  let count = 0;
  for (let c = 0; c + 1 < columns.length; c += 1) {
    const between = links.filter((l) => (l.a.col === c && l.b.col === c + 1) || (l.b.col === c && l.a.col === c + 1));
    const pairs = between.map((l) => (l.a.col === c ? [pos.get(l.a.id), pos.get(l.b.id)] : [pos.get(l.b.id), pos.get(l.a.id)]));
    for (let i = 0; i < pairs.length; i += 1)
      for (let j = i + 1; j < pairs.length; j += 1)
        if ((pairs[i][0] - pairs[j][0]) * (pairs[i][1] - pairs[j][1]) < 0) count += 1;
  }
  return count;
}

/**
 * Every position on the map.
 *
 * The unit of layout is the FILE GROUP: a group is a frame with its cards
 * stacked inside, so a card can never be drawn outside its file and a closed
 * group is simply a shorter box. Groups take columns by call depth over the
 * group graph (a call from a card in A to a card in B is an edge A→B); test
 * files take column 0 and everything else starts at column 1 when there are
 * tests. Inside a column, groups are ordered by a few barycentre sweeps,
 * keeping the order with the fewest crossings between adjacent columns.
 *
 * `openState` maps a group id to open/closed and overrides the document's
 * own `open`, which is only the initial state.
 */
export function layOutChangeMap(groups, edges, openState = new Map()) {
  const warnings = [];
  const cardById = new Map();
  const groupOf = new Map();
  const laidGroups = groups.map((g) => ({
    id: g.id,
    path: g.path,
    open: openState.has(g.id) ? openState.get(g.id) : g.open,
    test: isTestPath(g.path) || (g.cards.length > 0 && g.cards.every((c) => isTestPath(c.path))),
    cards: g.cards.map((c) => {
      const m = measureCard(c);
      const card = {
        id: c.id,
        function: String(c.function ?? ""),
        status: c.status === "unchanged" ? "unchanged" : "changed",
        path: String(c.path ?? g.path),
        file: basename(c.path || g.path),
        line: Number(c.line) || 0,
        ...m,
      };
      cardById.set(card.id, card);
      groupOf.set(card.id, g.id);
      return card;
    }),
  }));
  const groupById = new Map(laidGroups.map((g) => [g.id, g]));

  const resolved = [];
  for (const e of edges) {
    const from = String(e.fromCardID ?? "");
    const to = String(e.toCardID ?? "");
    if (!cardById.has(from) || !cardById.has(to)) {
      // Reported under the map, never dropped silently: a missing arrow reads
      // exactly like a call that is not there.
      const missing = [cardById.has(from) ? null : from, cardById.has(to) ? null : to].filter(Boolean).join(" and ");
      warnings.push(`${e.label || "a call"}: no card named ${missing || "(blank)"}`);
      continue;
    }
    const confidence = Number.isFinite(Number(e.confidence)) ? Number(e.confidence) : 1;
    const label = String(e.label ?? "");
    const weak = confidence < 0.6;
    resolved.push({
      from,
      to,
      label: weak ? (label.startsWith("calls ") ? `may call ${label.slice(6)}` : "may call") : label,
      confidence,
      weak,
      callLine: Number(e.callLine) || 0,
    });
  }

  // Cards inside a group: callers above callees, then by line.
  for (const g of laidGroups) {
    const ids = g.cards.map((c) => c.id);
    const inner = resolved.filter((e) => groupOf.get(e.from) === g.id && groupOf.get(e.to) === g.id && e.from !== e.to);
    const depth = layer(ids, inner);
    g.cards.sort((a, b) => depth.get(a.id) - depth.get(b.id) || a.line - b.line || ids.indexOf(a.id) - ids.indexOf(b.id));
  }

  // Columns by depth over the group graph.
  const gEdges = [];
  const seen = new Set();
  for (const e of resolved) {
    const a = groupOf.get(e.from);
    const b = groupOf.get(e.to);
    if (a === b || seen.has(`${a}\u0000${b}`)) continue;
    seen.add(`${a}\u0000${b}`);
    gEdges.push({ from: a, to: b });
  }
  const hasTests = laidGroups.some((g) => g.test);
  const plain = laidGroups.filter((g) => !g.test).map((g) => g.id);
  const plainSet = new Set(plain);
  const depth = layer(plain, gEdges.filter((e) => plainSet.has(e.from) && plainSet.has(e.to)));
  for (const g of laidGroups) g.col = g.test ? 0 : depth.get(g.id) + (hasTests ? 1 : 0);
  const colCount = laidGroups.reduce((n, g) => Math.max(n, g.col + 1), 0);
  let columns = Array.from({ length: colCount }, () => []);
  for (const g of laidGroups) columns[g.col].push(g.id);
  columns = columns.filter((c) => c.length);
  columns.forEach((c, i) => c.forEach((id) => (groupById.get(id).col = i)));

  // Ordering inside columns: barycentre sweeps, best of them kept.
  const links = gEdges.map((e) => ({ a: groupById.get(e.from), b: groupById.get(e.to) }));
  const positions = (cols) => new Map(cols.flatMap((c) => c.map((id, i) => [id, i])));
  let best = columns.map((c) => [...c]);
  let bestCross = crossings(best, links, positions(best));
  let order = best.map((c) => [...c]);
  for (let pass = 0; pass < 6 && bestCross > 0; pass += 1) {
    const forward = pass % 2 === 0;
    const pos = positions(order);
    const range = forward ? [...order.keys()].slice(1) : [...order.keys()].reverse().slice(1);
    for (const c of range) {
      const ref = forward ? c - 1 : c + 1;
      const bary = (id) => {
        const ns = links
          .filter((l) => (l.a.id === id && l.b.col === ref) || (l.b.id === id && l.a.col === ref))
          .map((l) => pos.get(l.a.id === id ? l.b.id : l.a.id));
        return ns.length ? ns.reduce((s, n) => s + n, 0) / ns.length : pos.get(id);
      };
      order[c] = [...order[c]].sort((p, q) => bary(p) - bary(q));
      order[c].forEach((id, i) => pos.set(id, i));
    }
    const cross = crossings(order, links, positions(order));
    if (cross < bestCross) {
      bestCross = cross;
      best = order.map((c) => [...c]);
    }
  }
  columns = best;

  // Sizes, then positions.
  for (const g of laidGroups) {
    const inner = g.cards.reduce((w, c) => Math.max(w, c.width), CM.CARD_MIN_W);
    g.width = inner + CM.GROUP_PAD * 2;
    g.height = g.open
      ? CM.GROUP_HEAD_H + g.cards.reduce((s, c) => s + c.height, 0) + Math.max(0, g.cards.length - 1) * CM.CARD_GAP + CM.GROUP_PAD
      : CM.GROUP_HEAD_H;
  }
  const colW = columns.map((c) => Math.max(...c.map((id) => groupById.get(id).width)));
  const colH = columns.map((c) => c.reduce((s, id) => s + groupById.get(id).height, 0) + (c.length - 1) * CM.GROUP_GAP);
  const tallest = Math.max(0, ...colH);
  let x = CM.MARGIN;
  columns.forEach((c, i) => {
    let y = CM.MARGIN + (tallest - colH[i]) / 2;
    for (const id of c) {
      const g = groupById.get(id);
      g.x = x + (colW[i] - g.width) / 2;
      g.y = y;
      let cy = g.y + CM.GROUP_HEAD_H;
      for (const card of g.cards) {
        card.x = g.x + CM.GROUP_PAD;
        card.y = cy;
        card.width = g.width - CM.GROUP_PAD * 2;
        card.visible = g.open;
        cy += card.height + CM.CARD_GAP;
      }
      y += g.height + CM.GROUP_GAP;
    }
    x += colW[i] + CM.COL_GAP;
  });
  const width = x - CM.COL_GAP + CM.MARGIN;
  const height = tallest + CM.MARGIN * 2;

  // Edges: from the caller's call line, or its right edge, to the callee's
  // left edge. A card in a closed group is its group's header.
  const laidEdges = resolved.map((e, i) => {
    const a = cardById.get(e.from);
    const b = cardById.get(e.to);
    const ga = groupById.get(groupOf.get(e.from));
    const gb = groupById.get(groupOf.get(e.to));
    let x1;
    let y1;
    if (!ga.open) {
      x1 = ga.x + ga.width;
      y1 = ga.y + CM.GROUP_HEAD_H / 2;
    } else {
      x1 = a.x + a.width;
      y1 = a.y + a.height / 2;
      if (e.callLine > 0) {
        const row = a.rows.findIndex(
          (r) => (r.kind !== "fold" && Number(r.new) === e.callLine) || (r.kind === "fold" && r.hidden.some((x) => Number(x.new) === e.callLine)),
        );
        if (row >= 0) y1 = a.y + CM.CARD_HEAD_H + CM.CARD_BODY_PAD + row * CM.ROW_H + CM.ROW_H / 2;
      }
    }
    const x2 = gb.open ? b.x : gb.x;
    const y2 = gb.open ? b.y + CM.CARD_HEAD_H / 2 : gb.y + CM.GROUP_HEAD_H / 2;
    let d;
    let head;
    if (x2 > x1 + 20) {
      const reach = Math.max(40, (x2 - x1) / 2);
      d = `M ${x1} ${y1} C ${x1 + reach} ${y1}, ${x2 - reach} ${y2}, ${x2} ${y2}`;
      head = { x: x2, y: y2, dir: "right" };
    } else if (ga === gb || Math.abs(x2 - ga.x) < 1 || x2 >= ga.x) {
      // Same column: out of the caller's right side, round, and into the
      // callee's right side, so the arrow never runs across a card.
      const tx = gb.open ? b.x + b.width : gb.x + gb.width;
      const bulge = Math.max(x1, tx) + 36 + (i % 3) * 10;
      d = `M ${x1} ${y1} C ${bulge} ${y1}, ${bulge} ${y2}, ${tx} ${y2}`;
      head = { x: tx, y: y2, dir: "left" };
    } else {
      // A call back to the left: an S that leaves rightwards and enters from the left.
      const reach = Math.max(80, (x1 - x2) / 2);
      d = `M ${x1} ${y1} C ${x1 + reach} ${y1}, ${x2 - reach} ${y2}, ${x2} ${y2}`;
      head = { x: x2, y: y2, dir: "right" };
    }
    // Where the chip sits. A rightward call puts it just past the caller's
    // edge, in the gap beside the caller's column, so a chip on a long edge
    // never lands on a card in a column it passes over. A loop puts it on
    // the loop's far side.
    const pts = d.match(/-?\d+(\.\d+)?/g).map(Number);
    const [p0x, p0y, c1x, c1y, c2x, c2y, p3x, p3y] = pts;
    const at = (t) => {
      const u = 1 - t;
      return [
        u * u * u * p0x + 3 * u * u * t * c1x + 3 * u * t * t * c2x + t * t * t * p3x,
        u * u * u * p0y + 3 * u * u * t * c1y + 3 * u * t * t * c2y + t * t * t * p3y,
      ];
    };
    const chipW = Math.round(e.label.length * CM.CHIP_CHAR_W + CM.CHIP_PAD_X * 2);
    let [mx, my] = at(0.5);
    if (head.dir === "right" && x2 > x1) {
      const want = x1 + Math.min(CM.COL_GAP / 2, 14 + chipW / 2);
      for (let k = 1; k <= 60; k += 1) {
        const [px, py] = at(k / 60);
        if (px >= want) {
          [mx, my] = [px, py];
          break;
        }
      }
    }
    return {
      ...e,
      index: i,
      d,
      head,
      chip: e.label ? { x: mx - chipW / 2, y: my - CM.CHIP_H / 2, width: chipW, height: CM.CHIP_H } : null,
    };
  });

  // Chips that would overlap move down until they clear.
  const chips = laidEdges.map((e) => e.chip).filter(Boolean).sort((p, q) => p.y - q.y || p.x - q.x);
  for (let i = 0; i < chips.length; i += 1) {
    for (let j = 0; j < i; j += 1) {
      const a = chips[j];
      const b = chips[i];
      if (a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height + 2 && b.y < a.y + a.height + 2) {
        b.y = a.y + a.height + 3;
        j = -1;
      }
    }
  }

  return { width, height, groups: laidGroups, edges: laidEdges, warnings, cardGroup: groupOf };
}

// ── The walk: "show card c3" ────────────────────────────────────────────────
//
// `islandAPI.show({blockID})` in main.jsx asks `showChangeMapPart` first. Each
// mounted map registers what it can show; the first map that has a card (or
// group) by that id opens, pans and lights it and hands back its own element
// so the page can bring the map into view. A request that arrives before the
// map has rendered is kept for three seconds, the same window show.js uses.

const maps = new Set();
let pending = null;
const PENDING_MS = 3000;

/** True when some mounted ChangeMap showed `blockID` (a card or group statement id). */
export function showChangeMapPart(blockID, { emphasis = "highlight" } = {}) {
  if (typeof blockID !== "string" || !blockID) return null;
  for (const map of maps) {
    if (map.knows(blockID)) {
      pending = null;
      map.show(blockID, emphasis);
      return map.element() ?? true;
    }
  }
  pending = { blockID, emphasis, at: Date.now() };
  return null;
}

/** Clears the lit card on every map (the host's `clearShow`). */
export function clearChangeMapFocus() {
  pending = null;
  for (const map of maps) map.clear();
}

function useRegistered(entry) {
  React.useEffect(() => {
    maps.add(entry);
    if (pending && Date.now() - pending.at < PENDING_MS && entry.knows(pending.blockID)) {
      const { blockID, emphasis } = pending;
      pending = null;
      entry.show(blockID, emphasis);
      entry.element()?.scrollIntoView?.({ block: "nearest" });
    }
    return () => maps.delete(entry);
  }, [entry]);
}

// ── Rendering ───────────────────────────────────────────────────────────────

const MIN_K = 0.12;
const MAX_K = 2;
const clampK = (k) => Math.min(MAX_K, Math.max(MIN_K, k));

function fitView(laid, vw, vh) {
  const k = clampK(Math.min(1, (vw - 16) / laid.width, (vh - 16) / laid.height));
  return { k, x: (vw - laid.width * k) / 2, y: (vh - laid.height * k) / 2 };
}

function ChangeMapFigure({ pr, title, partial, groups, edges, blockId }) {
  const rootRef = React.useRef(null);
  const viewportRef = React.useRef(null);
  const [openState, setOpenState] = React.useState(() => new Map());
  const laid = React.useMemo(() => layOutChangeMap(groups, edges, openState), [groups, edges, openState]);
  const [size, setSize] = React.useState({ w: 0, h: 0 });
  const [view, setView] = React.useState(null);
  const [animate, setAnimate] = React.useState(false);
  const [focus, setFocus] = React.useState(null);
  const touched = React.useRef(false);
  const latest = React.useRef({});
  latest.current = { laid, view, size, openState, groups, edges };

  // The viewport is as tall as the map at its fitted scale, within bounds: a
  // short map does not leave a tall empty island, a tall one does not run
  // past the window.
  const vh = Math.round(Math.min(Math.max(320, (typeof window !== "undefined" ? window.innerHeight : 800) * 0.78), Math.max(420, size.w ? laid.height * Math.min(1, (size.w - 16) / laid.width) + 16 : 480)));

  React.useLayoutEffect(() => {
    const el = viewportRef.current;
    if (!el) return undefined;
    const read = () => setSize((s) => (s.w === el.clientWidth && s.h === el.clientHeight ? s : { w: el.clientWidth, h: el.clientHeight }));
    read();
    if (typeof ResizeObserver === "undefined") return undefined;
    const ro = new ResizeObserver(read);
    ro.observe(el);
    return () => ro.disconnect();
  }, []);

  // Fit on first render, and again on a resize until the reader has moved the map.
  React.useLayoutEffect(() => {
    if (!size.w || !size.h) return;
    if (!view || !touched.current) setView(fitView(laid, size.w, size.h));
  }, [size.w, size.h, laid.width, laid.height]); // eslint-disable-line react-hooks/exhaustive-deps

  const glide = React.useCallback(() => {
    const reduce = typeof window !== "undefined" && window.matchMedia?.("(prefers-reduced-motion: reduce)").matches;
    if (reduce) return;
    setAnimate(true);
    setTimeout(() => setAnimate(false), 380);
  }, []);

  const toggle = React.useCallback((groupId) => {
    const { laid: before, openState: os, view: v, groups: gs, edges: es } = latest.current;
    const g = before.groups.find((x) => x.id === groupId);
    if (!g) return;
    const next = new Map(os);
    next.set(groupId, !g.open);
    // Keep the toggled header where it was on screen while the map reflows.
    const after = layOutChangeMap(gs, es, next).groups.find((x) => x.id === groupId);
    if (v && after) setView({ ...v, x: v.x + (g.x - after.x) * v.k, y: v.y + (g.y - after.y) * v.k });
    setOpenState(next);
  }, []);

  const centerOn = React.useCallback(
    (id) => {
      const { openState: os, size: s, groups: gs, edges: es } = latest.current;
      let next = os;
      const owner = gs.find((g) => g.id === id || g.cards.some((c) => c.id === id));
      if (!owner) return;
      const current = layOutChangeMap(gs, es, os).groups.find((g) => g.id === owner.id);
      if (current && !current.open && owner.id !== id) {
        next = new Map(os);
        next.set(owner.id, true);
        setOpenState(next);
      }
      const after = layOutChangeMap(gs, es, next);
      const g = after.groups.find((x) => x.id === owner.id);
      const box = owner.id === id ? g : g.cards.find((c) => c.id === id);
      if (!box || !s.w) return;
      const fit = fitView(after, s.w, s.h).k;
      const k = clampK(Math.max(fit, Math.min(1, (s.w - 80) / (box.width + 160), (s.h - 60) / (box.height + 60))));
      touched.current = true;
      glide();
      setView({ k, x: s.w / 2 - (box.x + box.width / 2) * k, y: s.h / 2 - (box.y + box.height / 2) * k });
    },
    [glide],
  );

  const entry = React.useMemo(
    () => ({
      knows: (id) => latest.current.groups.some((g) => g.id === id || g.cards.some((c) => c.id === id)),
      show: (id, emphasis) => {
        centerOn(id);
        setFocus(emphasis === "none" ? null : id);
      },
      clear: () => setFocus(null),
      element: () => rootRef.current,
    }),
    [centerOn],
  );
  useRegistered(entry);

  // Drag to pan; pinch (Safari gesture events, or ctrl+wheel) to zoom; a
  // plain two-finger scroll pans too, since the whole island is the map.
  React.useEffect(() => {
    const el = viewportRef.current;
    if (!el) return undefined;
    const zoomAt = (factor, cx, cy) => {
      setView((v) => {
        if (!v) return v;
        const k = clampK(v.k * factor);
        const f = k / v.k;
        return { k, x: cx - (cx - v.x) * f, y: cy - (cy - v.y) * f };
      });
    };
    const local = (e) => {
      const r = el.getBoundingClientRect();
      return [e.clientX - r.left, e.clientY - r.top];
    };
    const onWheel = (e) => {
      e.preventDefault();
      touched.current = true;
      if (e.ctrlKey || e.metaKey) {
        const [cx, cy] = local(e);
        zoomAt(Math.exp(-e.deltaY * 0.01), cx, cy);
      } else {
        setView((v) => (v ? { ...v, x: v.x - e.deltaX, y: v.y - e.deltaY } : v));
      }
    };
    let gestureK = 1;
    const onGestureStart = (e) => {
      e.preventDefault();
      gestureK = 1;
    };
    const onGestureChange = (e) => {
      e.preventDefault();
      touched.current = true;
      const [cx, cy] = local(e);
      zoomAt(e.scale / gestureK, cx, cy);
      gestureK = e.scale;
    };
    let drag = null;
    const onDown = (e) => {
      if (e.button !== 0 || e.target.closest?.("button")) return;
      drag = { id: e.pointerId, x: e.clientX, y: e.clientY, moved: false };
    };
    const onMove = (e) => {
      if (!drag || e.pointerId !== drag.id) return;
      const dx = e.clientX - drag.x;
      const dy = e.clientY - drag.y;
      if (!drag.moved && Math.hypot(dx, dy) < 3) return;
      if (!drag.moved) {
        drag.moved = true;
        el.setPointerCapture?.(e.pointerId);
        el.classList.add("is-dragging");
      }
      drag.x = e.clientX;
      drag.y = e.clientY;
      touched.current = true;
      setView((v) => (v ? { ...v, x: v.x + dx, y: v.y + dy } : v));
    };
    const onUp = (e) => {
      if (!drag || e.pointerId !== drag.id) return;
      el.classList.remove("is-dragging");
      drag = null;
    };
    el.addEventListener("wheel", onWheel, { passive: false });
    el.addEventListener("gesturestart", onGestureStart);
    el.addEventListener("gesturechange", onGestureChange);
    el.addEventListener("pointerdown", onDown);
    el.addEventListener("pointermove", onMove);
    el.addEventListener("pointerup", onUp);
    el.addEventListener("pointercancel", onUp);
    return () => {
      el.removeEventListener("wheel", onWheel);
      el.removeEventListener("gesturestart", onGestureStart);
      el.removeEventListener("gesturechange", onGestureChange);
      el.removeEventListener("pointerdown", onDown);
      el.removeEventListener("pointermove", onMove);
      el.removeEventListener("pointerup", onUp);
      el.removeEventListener("pointercancel", onUp);
    };
  }, []);

  const zoomBy = (factor) => {
    const { size: s } = latest.current;
    touched.current = true;
    glide();
    setView((v) => {
      if (!v) return v;
      const k = clampK(v.k * factor);
      const f = k / v.k;
      return { k, x: s.w / 2 - (s.w / 2 - v.x) * f, y: s.h / 2 - (s.h / 2 - v.y) * f };
    });
  };
  const fit = () => {
    const { laid: l, size: s } = latest.current;
    touched.current = false;
    glide();
    setView(fitView(l, s.w, s.h));
  };

  // What is lit: the focused card (or group) and the calls going out of it.
  const focusGroup = focus ? laid.groups.find((g) => g.id === focus || g.cards.some((c) => c.id === focus)) : null;
  const litEdges = new Set(
    focus ? laid.edges.filter((e) => e.from === focus || (focusGroup?.id === focus && laid.cardGroup.get(e.from) === focus)).map((e) => e.index) : [],
  );
  const changedCount = (g) => g.cards.filter((c) => c.status === "changed").length;
  const v = view ?? { k: 1, x: 0, y: 0 };

  return h(
    "div",
    { className: "cm-cmap", "data-block-id": blockId, ref: rootRef },
    h(
      "div",
      { className: "cm-cmap-header" },
      h("div", { className: "cm-cmap-pr" }, pr),
      h("div", { className: "cm-cmap-title" }, title),
      partial ? h("div", { className: "cm-cmap-partial" }, "Partial map: the graph stopped at the time limit.") : null,
    ),
    h(
      "div",
      { className: "cm-cmap-viewport", ref: viewportRef, style: { height: vh } },
      h(
        "div",
        {
          className: `cm-cmap-world${animate ? " is-gliding" : ""}${focus ? " has-focus" : ""}`,
          style: {
            width: laid.width,
            height: laid.height,
            transform: `translate(${v.x}px, ${v.y}px) scale(${v.k})`,
            visibility: view ? "visible" : "hidden",
          },
        },
        laid.groups.map((g) =>
          h(
            "div",
            {
              key: g.id,
              className: `cm-cmap-group${g.open ? " is-open" : " is-closed"}${focusGroup === g ? " is-focus-group" : ""}`,
              "data-change-group": g.id,
              style: { left: g.x, top: g.y, width: g.width, height: g.height },
            },
            h(
              "button",
              {
                type: "button",
                className: "cm-cmap-group-head",
                "aria-expanded": g.open,
                title: g.path,
                onClick: () => toggle(g.id),
              },
              h("span", { className: "cm-cmap-caret", "aria-hidden": "true" }),
              h("span", { className: "cm-cmap-group-path" }, g.path),
              h(
                "span",
                { className: "cm-cmap-group-count" },
                `${changedCount(g)} changed`,
              ),
            ),
          ),
        ),
        h(
          "svg",
          { className: "cm-cmap-edges", width: laid.width, height: laid.height, "aria-hidden": "true" },
          laid.edges.map((e) =>
            h(
              "g",
              {
                key: `e${e.index}`,
                className: `cm-cmap-edge${e.weak ? " is-weak" : ""}${focus ? (litEdges.has(e.index) ? " is-lit" : " is-dim") : ""}`,
              },
              h("path", { className: "cm-cmap-edge-line", d: e.d, fill: "none" }),
              h("path", { className: "cm-cmap-edge-head", d: headPath(e.head) }),
            ),
          ),
        ),
        laid.groups.flatMap((g) => (g.open ? g.cards.map((c) => h(CardBox, { key: c.id, card: c, lit: focus === c.id })) : [])),
        // Chips last, so a chip is never under a card it happens to cross.
        h(
          "svg",
          { className: "cm-cmap-chips", width: laid.width, height: laid.height, "aria-hidden": "true" },
          laid.edges.map((e) =>
            e.chip
              ? h(
                  "g",
                  {
                    key: `c${e.index}`,
                    className: `cm-cmap-chip${e.weak ? " is-weak" : ""}${focus ? (litEdges.has(e.index) ? " is-lit" : " is-dim") : ""}`,
                  },
                  h("rect", { x: e.chip.x, y: e.chip.y, width: e.chip.width, height: e.chip.height, rx: 4 }),
                  h("text", { x: e.chip.x + e.chip.width / 2, y: e.chip.y + 12.5, textAnchor: "middle" }, e.label),
                )
              : null,
          ),
        ),
      ),
      h(
        "div",
        { className: "cm-cmap-tools" },
        h("button", { type: "button", className: "cm-cmap-tool", "aria-label": "Zoom out", onClick: () => zoomBy(1 / 1.25) }, "−"),
        h("button", { type: "button", className: "cm-cmap-tool", "aria-label": "Zoom in", onClick: () => zoomBy(1.25) }, "+"),
        h("button", { type: "button", className: "cm-cmap-tool cm-cmap-fit", onClick: fit }, "Fit"),
      ),
    ),
    laid.warnings.map((w, i) => h("p", { key: `w${i}`, className: "cm-diagram-warning" }, w)),
  );
}

function CardBox({ card, lit }) {
  return h(
    "div",
    {
      className: `cm-cmap-card cm-cmap-${card.status}${lit ? " is-lit" : ""}`,
      // Not `data-block-id`: show.js would scrollIntoView the card inside the
      // clipped viewport. The walk reaches it through showChangeMapPart.
      "data-change-card": card.id,
      style: { left: card.x, top: card.y, width: card.width, height: card.height },
    },
    h(
      "div",
      { className: "cm-cmap-card-head" },
      h(
        "div",
        { className: "cm-cmap-card-line" },
        h("span", { className: "cm-cmap-tag" }, card.status === "changed" ? "CHANGED" : "UNCHANGED"),
        h("span", { className: "cm-cmap-fn", title: card.function }, card.function),
      ),
      h("div", { className: "cm-cmap-file", title: card.line ? `${card.file}:${card.line}` : card.file },
        card.line ? `${card.file}:${card.line}` : card.file),
    ),
    card.rows.length
      ? h(
          "div",
          { className: "cm-cmap-code" },
          card.rows.map((row, i) =>
            h(
              "div",
              { key: i, className: `cm-cmap-row cm-cmap-${row.kind}`, title: row.text || undefined },
              h("span", { className: "cm-cmap-n" }, row.old),
              h("span", { className: "cm-cmap-n" }, row.new),
              h("span", { className: "cm-cmap-t" }, row.text === "" ? "​" : row.text),
            ),
          ),
        )
      : h("div", { className: "cm-cmap-empty" }, "unchanged"),
  );
}
