import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";
import { CHAR_W, TITLE_CHAR_W, LINE_H, fitTwoLines, wrapLines, toneOf } from "./diagram-text.js";
import { tipProps } from "../tooltip.js";
import { flattenOnce } from "./args.js";
import { labelChipBox } from "../frame-marks.js";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;

/** the gap between a marked node's box and the answer's ring around it. */
const MARK_RING_GAP = 4;

// Re-exported so the suite can assert the layout against the same metrics the
// layout used, rather than against a copy of them.
export { CHAR_W, TITLE_CHAR_W, LINE_H, fitTwoLines };

/*
 * A data-flow view. Structure stays on the whiteboard; this island draws time (`Sequence.js`) and
 * movement, here.
 * A flow edge says what moves along it, so `carries` is required; an unlabelled arrow belongs on
 * the whiteboard.
 * The schema has no coordinates: `layOutFlow` decides every position.
 * The figure renders at natural size (viewBox = width/height, scale 1); see `diagram-text.js`.
 * Nothing is truncated: titles wrap to two lines and gaps are at least as wide as their edge
 * labels, so a chip never lands on a box.
 * `detail`, `tone` and `title` are trailing and optional.
 */

/**
 * The shapes a node may take. A "decision" is a diamond whose outgoing edges are branch labels;
 * "start" and "end" are rounded terminals; "store" is a cylinder. Anything else is a box.
 */
export const NODE_SHAPES = ["box", "decision", "start", "end", "store"];
const SHAPES = new Set(NODE_SHAPES);
export const shapeOf = (value) => (SHAPES.has(value) ? value : "box");

/**
 * How a node or edge differs from another version of the figure (plan vs built, before vs after).
 * "same" draws plain; no mark means the figure is not a comparison.
 */
export const CHANGES = ["added", "removed", "changed", "same"];
const CHANGE_SET = new Set(CHANGES);
export const changeOf = (value) => (CHANGE_SET.has(value) ? value : "");
/** The glyph each change carries, so a change never rests on colour alone. */
export const CHANGE_GLYPH = { added: "+", removed: "\u2212", changed: "~" };

/** One box. `id` is what edges name; `label` is what a reader sees. */
export const FlowNode = defineComponent({
  name: "FlowNode",
  props: z.object({
    id: z.string(),
    label: z.string(),
    // Trailing and optional: a missing subtitle or tone misleads no one, unlike a missing duration,
    // so `FlowNode("mill", "Mill")` keeps parsing.
    detail: z.string().optional(),
    tone: z.enum(["neutral", "accent", "warning", "good"]).optional(),
    // Flowchart shapes. Trailing and optional.
    shape: z.enum(NODE_SHAPES).optional(),
    change: z.enum(CHANGES).optional(),
  }),
  description:
    'One place data rests or is transformed, or one step or question of a process. `id` is the handle edges refer to; `label` is what is drawn. `detail` is an optional muted second line — what this box is, in three or four words. `tone` is "neutral" (default), "accent", "warning" or "good": the node the change TOUCHED takes "accent", and only that one. `shape` is "box" (default), "decision" (a diamond: a question whose outgoing edges are its answers), "start" or "end" (a rounded terminal where a process begins or stops) or "store" (a cylinder: where data is kept). `change` is "added", "removed", "changed" or "same": how this node differs from another version of the same figure. Never used on its own — list it in Flow.',
  component: () => null,
});

/**
 * One edge, and what moves along it.
 *
 * `carries` is required, not optional, and it is the whole difference between
 * this and a structure sketch: an arrow that does not say what moves along it
 * is a connection, and connections belong on the whiteboard.
 */
export const FlowEdge = defineComponent({
  name: "FlowEdge",
  props: z.object({
    from: z.string(),
    to: z.string(),
    carries: z.string(),
    change: z.enum(CHANGES).optional(),
  }),
  description:
    'One movement between two FlowNode ids. `carries` is WHAT moves along it — "the raw upload", "one row per order" — never a connector name and never blank. On an edge out of a decision node, `carries` is the answer that takes this way ("yes", "no"), drawn as a branch label. `change` is "added", "removed", "changed" or "same", as on FlowNode. Never used on its own — list it in Flow.',
  component: () => null,
});

/**
 * A labelled region around some of a Flow's nodes (a service, process, machine or trust boundary).
 * `nodes` names FlowNode ids; the layout keeps them in one strip.
 */
export const GROUP_KINDS = ["boundary", "trust"];
export const FlowGroup = defineComponent({
  name: "FlowGroup",
  props: z.object({
    label: z.string(),
    nodes: z.array(z.string()),
    kind: z.enum(GROUP_KINDS).optional(),
  }),
  description:
    'A labelled region drawn around some of a Flow\'s nodes. `nodes` lists FlowNode ids; a node belongs to one group at most. `kind` is "boundary" (default: a part that runs on its own, such as one service, one process or one machine) or "trust" (a dashed red line where the level of trust changes; every edge that crosses it is a crossing to check). Never used on its own — list it in Flow.',
  component: () => null,
});

/** Nodes, then the movements between them, then what to call the group. */
export const Flow = defineComponent({
  name: "Flow",
  props: z.object({
    nodes: z.array(FlowNode.ref),
    edges: z.array(FlowEdge.ref),
    title: z.string().optional(),
    groups: z.array(FlowGroup.ref).optional(),
  }),
  description:
    "What moves where: boxes laid out left to right in dependency order, each arrow labelled with what travels along it. `title` is optional and draws a dashed frame around the whole figure with that name on it — use it when the boxes are one named stage of something larger. `groups` is optional: FlowGroup regions around the nodes that belong together, or on one side of a trust boundary. Use it for which parts exist and what moves between them, including the system's overall structure, and for a process with steps and choices.",
  component: ({ props, statementId }) => {
    const nodeItems = flattenOnce(props.nodes).items;
    const { nodes, edges, groups } = flowParts(props);
    if (!nodes.length) return null;
    // A node written as its own statement (`mic = FlowNode(...)`) can be shown on its own: its
    // group carries that statement id.
    const nodeStatements = new Map();
    for (const n of nodeItems) if (n?.statementId && n.props?.id != null) nodeStatements.set(String(n.props.id), n.statementId);
    return h(FlowFigure, { nodes, edges, groups, title: String(props.title ?? ""), blockId: statementId, nodeStatements });
  },
});

/**
 * A Flow statement's props as plain data: what Loop, World and the page's
 * own error check hand to `layOutFlow` and `FlowFigure`.
 */
export function flowParts(props) {
  const p = props ?? {};
  return {
    nodes: flattenOnce(p.nodes).items.map((n) => n?.props ?? {}),
    edges: flattenOnce(p.edges).items.map((e) => e?.props ?? {}),
    groups: flattenOnce(p.groups).items.map((g) => g?.props ?? {}),
  };
}

// ── Geometry ────────────────────────────────────────────────────────────────
//
// Real pixels, not ratios: every number below is what the reader gets.

const NODE_MIN_W = 96;
const NODE_TARGET_W = 156; // the width a title prefers before it wraps
const NODE_PAD_X = 12;
const NODE_PAD_Y = 9;
const GAP_MIN = 48; // never narrower than an arrowhead plus air
const CHIP_PAD_X = 7;
const CHIP_PAD_Y = 3;
const LABEL_TARGET_W = 148;
const LABEL_LIFT = 6; // the chip's own baseline, clear of the arrow
const V_GAP = 22;
const PAD = 12;
const FRAME_PAD = 15;
const EYEBROW_H = 18;
const EYEBROW_LINE_H = 12;
const EYEBROW_CHAR_W = 7; // 9.5 px heavy capitals with their tracking
const LANE_GAP = 14; // between the lowest box or chip and the first lane under the row
const BAND_GAP = 30; // between one row of a wrapped figure and the next, when no lane runs there

// A diamond holds its text in the middle: the text block fits inside when
// textW / W + textH / H <= 1. W is the text width times DIAMOND_STRETCH, and
// H is whatever that leaves room for, plus air.
const DIAMOND_TEXT_W = 116;
const DIAMOND_STRETCH = 1.7;
const DIAMOND_PAD_X = 26;
const DIAMOND_PAD_Y = 14;
const STORE_RY = 5; // the cylinder's cap: half the height of its ellipse
const STORE_CAP = 2 * STORE_RY;
// Groups: padding around nodes, room for the label above them, and extra gap where a region ends.
const GROUP_PAD = 9;
const GROUP_LABEL_H = 17;
const GROUP_GAP_PAD = 2 * (GROUP_PAD + 5);

const bend = (x1, x2) => Math.max(24, (x2 - x1) / 2);

/**
 * Draw two-way pairs once: `A → B` and `B → A` become one edge carrying both labels. The first edge
 * keeps its direction; `back` moves the other way.
 */
function mergeTwoWayPairs(resolved) {
  const merged = [];
  const byDirection = new Map();
  for (const edge of resolved) {
    const reverse = byDirection.get(`${edge.to}\u0000${edge.from}`);
    if (reverse && !reverse.twoWay && edge.from !== edge.to) {
      reverse.twoWay = true;
      reverse.back = edge.carries;
      continue;
    }
    const item = { from: edge.from, to: edge.to, carries: edge.carries, change: edge.change ?? "", twoWay: false, back: "" };
    merged.push(item);
    const key = `${edge.from}\u0000${edge.to}`;
    if (!byDirection.has(key)) byDirection.set(key, item);
  }
  return merged;
}

/**
 * Longest-path layering with back edges removed: a depth-first search in the author's order marks
 * an edge to a node still on the stack as a back edge.
 * What is left is acyclic, so one pass in reverse post-order settles every layer.
 */
function layerAcyclic(ids, edges) {
  const out = new Map(ids.map((id) => [id, []]));
  edges.forEach((edge, i) => out.get(edge.from).push(i));
  const state = new Map();
  const back = new Set();
  const postOrder = [];
  const visit = (id) => {
    state.set(id, 1);
    for (const i of out.get(id)) {
      const to = edges[i].to;
      const seen = state.get(to) ?? 0;
      if (seen === 1) back.add(i);
      else if (seen === 0) visit(to);
    }
    state.set(id, 2);
    postOrder.push(id);
  };
  for (const id of ids) if (!state.get(id)) visit(id);

  const layer = new Map(ids.map((id) => [id, 0]));
  for (let k = postOrder.length - 1; k >= 0; k -= 1) {
    const id = postOrder[k];
    for (const i of out.get(id)) {
      if (back.has(i)) continue;
      const want = layer.get(id) + 1;
      if (want > layer.get(edges[i].to)) layer.set(edges[i].to, want);
    }
  }
  return { layer, back };
}

/**
 * Which way a two-way pair points for layering. One-way edges are layered first; a node with only
 * two-way pairs sits after its partner;
 * a pair between placed nodes points from the lower layer to the higher one, in the author's order
 * on a tie.
 */
function orientPairs(ids, merged) {
  const oneWay = merged.filter((e) => !e.twoWay);
  const onPath = new Set();
  for (const edge of oneWay) {
    onPath.add(edge.from);
    onPath.add(edge.to);
  }
  const { layer } = layerAcyclic(ids, oneWay);
  for (const edge of merged) {
    if (!edge.twoWay) continue;
    const fromSatellite = !onPath.has(edge.from);
    const toSatellite = !onPath.has(edge.to);
    const flip = fromSatellite !== toSatellite ? fromSatellite : layer.get(edge.from) > layer.get(edge.to);
    if (flip) {
      [edge.from, edge.to] = [edge.to, edge.from];
      [edge.carries, edge.back] = [edge.back, edge.carries];
    }
  }
}

/** The arrowhead tipped at (x, y), pointing the way named. */
function headPath({ x, y, dir }) {
  switch (dir) {
    case "left":
      return `M ${x} ${y} l 8 -4 l 0 8 z`;
    case "up":
      return `M ${x} ${y} l -4 8 l 8 0 z`;
    case "down":
      return `M ${x} ${y} l -4 -8 l 8 0 z`;
    default:
      return `M ${x} ${y} l -8 -4 l 0 8 z`;
  }
}
export { headPath };

/**
 * Longest-path layering, then one column per layer: a node sits right of the longest chain reaching
 * it. No crossing minimisation; columns follow the author's node order.
 * Cycles: two-way pairs are merged (`mergeTwoWayPairs`), oriented to add no column (`orientPairs`),
 * and layering ignores back edges (`layerAcyclic`). A remaining back edge runs under the row.
 * Widths come from text: a column is as wide as its widest wrapped title, a gap as wide as its
 * widest edge chip, so a chip and a node box never share an x.
 * `src/contract.test.mjs` asserts it. Exported and tested directly, since this is where the
 * coordinates are made.
 */
export function layOutFlow(nodes, edges, title = "", { maxWidth, groups: groupProps } = {}) {
  const ids = nodes.map((n) => String(n.id ?? ""));
  const known = new Set(ids);
  const warnings = [];
  const resolved = [];

  for (const edge of edges) {
    const from = String(edge.from ?? "");
    const to = String(edge.to ?? "");
    if (!known.has(from) || !known.has(to)) {
      const unknown = [known.has(from) ? null : from, known.has(to) ? null : to]
        .filter((n) => n !== null)
        .join(" and ");
      // Reported, never dropped: a picture missing an arrow reads like a complete one.
      warnings.push(`${edge.carries || "an edge"} — no node named ${unknown || "(blank)"}`);
      continue;
    }
    resolved.push({ from, to, carries: String(edge.carries ?? ""), change: changeOf(edge.change) });
  }

  const merged = mergeTwoWayPairs(resolved);
  orientPairs(ids, merged);
  const { layer, back } = layerAcyclic(ids, merged);

  // Column membership in the author's own order, which is the order they
  // thought in; a sweep would reorder it for a tidier picture and a worse one.
  const columns = [];
  for (const id of ids) {
    const l = layer.get(id);
    (columns[l] ??= []).push(id);
  }
  for (let i = 0; i < columns.length; i += 1) columns[i] ??= [];

  // Groups: each known id joins the first group that names it. An id no node
  // has, or a node named twice, is reported under the figure like an edge to
  // nowhere, never dropped in silence.
  const groups = [];
  const groupOf = new Map();
  for (const g of Array.isArray(groupProps) ? groupProps : []) {
    const label = String(g?.label ?? "");
    const kind = g?.kind === "trust" ? "trust" : "boundary";
    const members = [];
    for (const raw of Array.isArray(g?.nodes) ? g.nodes : []) {
      const id = String(raw ?? "");
      if (!known.has(id)) warnings.push(`${label || "a group"} — no node named ${id || "(blank)"}`);
      else if (groupOf.has(id)) warnings.push(`${label || "a group"} — ${id} is already in ${groups[groupOf.get(id)].label || "another group"}`);
      else {
        groupOf.set(id, groups.length);
        members.push(id);
      }
    }
    if (!members.length) continue;
    const layers = members.map((id) => layer.get(id));
    groups.push({ label, kind, members, first: Math.min(...layers), last: Math.max(...layers) });
  }

  // Every node's text, wrapped, before a single pixel is placed.
  const fitted = new Map();
  let maxLines = 1;
  for (const node of nodes) {
    const label = String(node.label ?? "");
    const shape = shapeOf(node.shape);
    // A diamond wraps narrower: its width grows faster than its text.
    const target = shape === "decision" ? DIAMOND_TEXT_W : NODE_TARGET_W - NODE_PAD_X * 2;
    const titleFit = fitTwoLines(label, TITLE_CHAR_W, target);
    const detailFit = fitTwoLines(node.detail, CHAR_W, target);
    const lineCount = Math.max(1, titleFit.lines.length) + detailFit.lines.length;
    if (shape !== "decision") maxLines = Math.max(maxLines, lineCount);
    fitted.set(String(node.id ?? ""), {
      label,
      detail: String(node.detail ?? ""),
      tone: toneOf(node.tone),
      shape,
      change: changeOf(node.change),
      titleLines: titleFit.lines.length ? titleFit.lines : [""],
      detailLines: detailFit.lines,
      textW: Math.max(titleFit.width, detailFit.width),
      lineCount,
    });
  }
  const nodeH = NODE_PAD_Y * 2 + maxLines * LINE_H;
  // Every box shares one height, so a row of boxes reads as a row. A diamond
  // and a cylinder need more room than a box, so each takes its own height
  // (never less than a box's) and a diamond its own width.
  for (const f of fitted.values()) {
    f.ownW = f.textW + NODE_PAD_X * 2;
    f.height = nodeH;
    if (f.shape === "decision") {
      const textH = f.lineCount * LINE_H;
      const w = Math.max(NODE_MIN_W, Math.ceil(f.textW * DIAMOND_STRETCH + DIAMOND_PAD_X));
      const room = Math.max(0.2, 1 - f.textW / w);
      f.ownW = w;
      f.height = Math.max(nodeH, Math.ceil(textH / room + DIAMOND_PAD_Y));
    } else if (f.shape === "store") {
      f.height = nodeH + STORE_CAP;
    }
  }
  const heightOf = (id) => fitted.get(id).height;
  const columnHeight = (column) =>
    column.reduce((sum, id) => sum + heightOf(id), 0) + Math.max(0, column.length - 1) * V_GAP;

  const columnWidths = columns.map((column) =>
    Math.max(NODE_MIN_W, ...column.map((id) => fitted.get(id).ownW)),
  );
  // A region one column wide is at least as wide as its own label.
  for (const g of groups) {
    g.labelW = String(g.label).length * 5.9 + 14;
    if (g.first === g.last) columnWidths[g.first] = Math.max(columnWidths[g.first], g.labelW - 2 * GROUP_PAD);
  }
  // A gap where a region starts or ends gets room for the region's edge on
  // both sides of the chip that may hang in it.
  const groupGap = (g) => (groups.some((r) => r.last === g || r.first === g + 1) ? GROUP_GAP_PAD : 0);

  // Each edge's label, and where it will live. A forward edge hangs its chip
  // in the gap immediately right of its SOURCE column, which is the property
  // the overlap test turns on. A back edge has no gap: it runs under the row.
  const gapCount = Math.max(0, columns.length - 1);
  const labelled = merged.map((edge, i) => {
    const fromLayer = layer.get(edge.from);
    const toLayer = layer.get(edge.to);
    const route = back.has(i) || toLayer <= fromLayer ? "below" : "forward";
    // A two-way chip states both directions, each with the arrow of the way
    // it moves on the page.
    const rightward = fromLayer <= toLayer;
    const fits = edge.twoWay
      ? [
          fitTwoLines(`${rightward ? "→" : "←"} ${edge.carries}`, CHAR_W, LABEL_TARGET_W),
          fitTwoLines(`${rightward ? "←" : "→"} ${edge.back}`, CHAR_W, LABEL_TARGET_W),
        ]
      : [fitTwoLines(CHANGE_GLYPH[edge.change] ? `${CHANGE_GLYPH[edge.change]} ${edge.carries}` : edge.carries, CHAR_W, LABEL_TARGET_W)];
    const lines = fits.flatMap((f) => f.lines);
    const textW = Math.max(0, ...fits.map((f) => f.width));
    return {
      ...edge,
      fromLayer,
      toLayer,
      route,
      lines,
      chipW: textW + CHIP_PAD_X * 2,
      chipH: Math.max(1, lines.length) * LINE_H + CHIP_PAD_Y * 2,
      gap: route === "forward" && gapCount ? Math.min(Math.max(fromLayer, 0), gapCount - 1) : -1,
    };
  });

  // A gap that holds a decision's answers is wide enough to show the arrow on
  // both sides of each answer, so a reader sees which way each one leaves.
  const chipRoom = (e) => e.chipW + (fitted.get(e.from)?.shape === "decision" ? 44 : 10);
  const gapWidths = Array.from({ length: gapCount }, (_, g) =>
    Math.max(GAP_MIN, ...labelled.filter((e) => e.gap === g).map(chipRoom)) + groupGap(g),
  );

  const originX = title ? FRAME_PAD : PAD;
  // The title wraps to the host's width instead of running past the frame.
  const titleLines = title ? wrapLines(String(title).toUpperCase(), EYEBROW_CHAR_W, maxWidth > 0 ? maxWidth - 2 * FRAME_PAD : Infinity) : [];
  const eyebrowH = EYEBROW_H + Math.max(0, titleLines.length - 1) * EYEBROW_LINE_H;
  const titleRight = titleLines.length ? 9 + Math.max(...titleLines.map((l) => l.length)) * EYEBROW_CHAR_W : 0;
  const originY = title ? FRAME_PAD + eyebrowH : PAD;
  const padRight = title ? FRAME_PAD : PAD;

  // Rows: columns fill one row while it fits the host's width, then the next column starts a new
  // row. With no width, or a figure that fits, there is one row.
  const inner = Number.isFinite(maxWidth) && maxWidth > 0 ? maxWidth - originX - padRight : Infinity;
  const bandOf = [];
  const bands = [];
  {
    let band = null;
    let running = 0;
    for (let c = 0; c < columns.length; c += 1) {
      const add = columnWidths[c] + (band ? gapWidths[c - 1] : 0);
      if (!band || running + add > inner) {
        band = { first: c, last: c };
        bands.push(band);
        running = columnWidths[c];
      } else {
        band.last = c;
        running += add;
      }
      bandOf[c] = bands.length - 1;
    }
  }

  // An edge whose ends fall in two different rows cannot hang its chip in a
  // gap: it turns through the space between the rows instead. Its gap is
  // freed, and a gap that ends a row is never drawn at all.
  for (const edge of labelled) {
    if (edge.route !== "forward") continue;
    if (bandOf[edge.fromLayer] !== bandOf[edge.toLayer]) {
      edge.route = "turn";
      edge.gap = -1;
    }
  }
  for (let g = 0; g < gapCount; g += 1) {
    const inRow = bandOf[g] === bandOf[g + 1];
    gapWidths[g] = inRow
      ? Math.max(GAP_MIN, ...labelled.filter((e) => e.gap === g).map(chipRoom)) + groupGap(g)
      : 0;
  }

  const columnX = [];
  let contentRight = originX;
  for (const band of bands) {
    let cursor = originX;
    for (let c = band.first; c <= band.last; c += 1) {
      columnX[c] = cursor;
      cursor += columnWidths[c] + (c < band.last ? gapWidths[c] : 0);
    }
    band.right = columnX[band.last] + columnWidths[band.last];
    contentRight = Math.max(contentRight, band.right);
  }

  // Each row is laid out as the single-row figure was, with its top at 0.
  const placed = new Map();
  const laidNodes = [];
  if (groups.length) placeInStrips();
  else placeInColumns();

  // No groups: each column is centred in its row.
  function placeInColumns() {
    for (const band of bands) {
      // With only boxes every column height is n boxes and n - 1 gaps, so this is the tallest
      // column.
      let tallest = nodeH;
      for (let c = band.first; c <= band.last; c += 1) tallest = Math.max(tallest, columnHeight(columns[c]));
      band.contentH = tallest;
      band.nodes = [];
      band.regions = [];
    }
    columns.forEach((column, l) => {
      const band = bands[bandOf[l]];
      let cursor = (band.contentH - columnHeight(column)) / 2;
      for (const id of column) cursor = place(id, l, band, cursor);
    });
  }

  /*
   * Groups: the row is cut into horizontal strips. A group takes one strip
   * across all the columns it spans, and an ungrouped node takes a strip in
   * its own column. Units whose columns do not overlap share a strip, so two
   * groups side by side sit side by side. A node outside a group therefore
   * never falls inside that group's region.
   */
  function placeInStrips() {
    const units = [];
    const seen = new Set();
    for (const id of ids) {
      if (seen.has(id)) continue;
      const g = groupOf.get(id);
      if (g !== undefined) {
        for (const m of groups[g].members) seen.add(m);
        units.push({ group: g, members: groups[g].members, first: groups[g].first, last: groups[g].last });
      } else {
        seen.add(id);
        units.push({ group: -1, members: [id], first: layer.get(id), last: layer.get(id) });
      }
    }
    const strips = [];
    for (const unit of units) {
      let strip = strips.find((st) => st.every((u) => unit.last < u.first || u.last < unit.first));
      if (!strip) strips.push((strip = []));
      strip.push(unit);
      unit.strip = strips.indexOf(strip);
    }
    for (const band of bands) {
      band.nodes = [];
      band.regions = [];
      let cursor = 0;
      strips.forEach((strip) => {
        const inBand = (c) => c >= band.first && c <= band.last;
        let content = 0;
        let hasGroup = false;
        for (let c = band.first; c <= band.last; c += 1) {
          const here = strip.flatMap((u) => u.members.filter((id) => layer.get(id) === c));
          if (here.length) content = Math.max(content, columnHeight(here));
        }
        if (!content) return;
        for (const u of strip) if (u.group >= 0 && u.members.some((id) => inBand(layer.get(id)))) hasGroup = true;
        if (cursor > 0) cursor += V_GAP;
        const padTop = hasGroup ? GROUP_LABEL_H + GROUP_PAD : 0;
        const padBottom = hasGroup ? GROUP_PAD : 0;
        const top = cursor;
        for (let c = band.first; c <= band.last; c += 1) {
          const here = strip.flatMap((u) => u.members.filter((id) => layer.get(id) === c));
          let y = top + padTop + (content - columnHeight(here)) / 2;
          for (const id of here) y = place(id, c, band, y);
        }
        for (const u of strip) {
          if (u.group < 0) continue;
          const a = Math.max(u.first, band.first);
          const b = Math.min(u.last, band.last);
          if (a > b) continue;
          const g = groups[u.group];
          band.regions.push({
            label: g.label,
            kind: g.kind,
            // A region cut across two rows names itself on both pieces.
            showLabel: true,
            x: columnX[a] - GROUP_PAD,
            y: top,
            width: columnX[b] + columnWidths[b] - columnX[a] + 2 * GROUP_PAD,
            height: padTop + content + padBottom,
          });
        }
        cursor = top + padTop + content + padBottom;
      });
      band.contentH = Math.max(nodeH, cursor);
    }
  }

  function place(id, l, band, cursor) {
    const f = fitted.get(id);
    // A diamond keeps its own width, centred in its column, so its left and
    // right corners are where the arrows meet it.
    const width = f.shape === "decision" ? f.ownW : columnWidths[l];
    const node = {
      id,
      ...f,
      layer: l,
      band: bandOf[l],
      group: groupOf.has(id) ? groupOf.get(id) : -1,
      x: columnX[l] + (columnWidths[l] - width) / 2,
      y: cursor,
      width,
      height: f.height,
    };
    placed.set(id, node);
    laidNodes.push(node);
    band.nodes.push(node);
    return cursor + f.height + V_GAP;
  }

  const laidEdges = labelled.map((edge) => ({
    from: edge.from,
    to: edge.to,
    carries: edge.carries,
    change: edge.change,
    back: edge.back,
    twoWay: edge.twoWay,
    route: edge.route,
    fromLayer: edge.fromLayer,
    toLayer: edge.toLayer,
    backward: edge.route === "below",
    // An edge out of a decision is one of its answers ("yes", "no", "retry").
    branch: fitted.get(edge.from)?.shape === "decision",
    label: null,
    src: edge,
  }));

  // Forward chips, in row-local coordinates.
  for (const edge of laidEdges) {
    if (edge.route !== "forward") continue;
    const { src } = edge;
    const a = placed.get(edge.from);
    const b = placed.get(edge.to);
    edge.x1 = a.x + a.width;
    edge.y1 = a.y + a.height / 2;
    edge.x2 = b.x;
    edge.y2 = b.y + b.height / 2;
    if (src.gap >= 0 && src.lines.length) {
      const gapStart = columnX[src.gap] + columnWidths[src.gap];
      const cx = gapStart + gapWidths[src.gap] / 2;
      // Where the arrow runs under the chip, taken linearly. The cubic bows
      // off that line, but the chip sits ABOVE the arrow either way and is
      // pinned inside the gap horizontally, which is the property that matters.
      const span = edge.x2 - edge.x1;
      const t = span === 0 ? 0.5 : Math.min(1, Math.max(0, (cx - edge.x1) / span));
      const yOn = edge.y1 + (edge.y2 - edge.y1) * t;
      edge.label = {
        text: edge.carries,
        lines: src.lines,
        gap: src.gap,
        x: cx - src.chipW / 2,
        y: yOn - LABEL_LIFT - src.chipH,
        width: src.chipW,
        height: src.chipH,
      };
    }
  }

  // Two chips in one gap would otherwise share a baseline. Push the lower one
  // down until it clears — still inside its gap, so still off every node box.
  for (let g = 0; g < gapCount; g += 1) {
    const chips = laidEdges
      .map((e) => e.label)
      .filter((l) => l && l.gap === g)
      .sort((p, q) => p.y - q.y);
    for (let i = 1; i < chips.length; i += 1) {
      const floor = chips[i - 1].y + chips[i - 1].height + 3;
      if (chips[i].y < floor) chips[i].y = floor;
    }
  }

  // A chip lifted above its row's first box would be drawn over whatever is
  // above it, so that row drops by however much it overhung.
  bands.forEach((band, i) => {
    const own = laidEdges.filter((e) => e.route === "forward" && bandOf[e.fromLayer] === i);
    const chips = own.filter((e) => e.label);
    const lift = chips.length ? Math.max(0, -Math.min(...chips.map((e) => e.label.y))) : 0;
    if (lift) {
      for (const node of band.nodes) node.y += lift;
      for (const region of band.regions) region.y += lift;
      for (const edge of own) {
        edge.y1 += lift;
        edge.y2 += lift;
        if (edge.label) edge.label.y += lift;
      }
    }
    const chipBottom = chips.reduce((low, e) => Math.max(low, e.label.y + e.label.height), 0);
    band.bottom = Math.max(band.contentH + lift, chipBottom);
  });

  // The lanes. A back edge runs in a lane under its own row; an edge that
  // turns from one row to a later one runs in a lane under the upper of the
  // two. Two runs share a lane only when they share no x.
  const channels = bands.map(() => []);
  for (const edge of laidEdges) {
    if (edge.route === "forward") continue;
    const { src } = edge;
    const a = placed.get(edge.from);
    const b = placed.get(edge.to);
    const channel = Math.min(a.band, b.band);
    const self = a === b;
    edge.x1 = self ? a.x + a.width * 0.35 : a.x + a.width / 2;
    edge.x2 = self ? b.x + b.width * 0.65 : b.x + b.width / 2;
    const mid = (edge.x1 + edge.x2) / 2;
    const chipX = Math.min(Math.max(originX, mid - src.chipW / 2), Math.max(originX, contentRight - src.chipW));
    const lo = Math.min(edge.x1, edge.x2, chipX) - 6;
    const hi = Math.max(edge.x1, edge.x2, chipX + src.chipW) + 6;
    const lanes = channels[channel];
    let lane = lanes.find((l) => l.runs.every(([p, q]) => hi <= p || q <= lo));
    if (!lane) {
      lane = { runs: [], edges: [], height: 0 };
      lanes.push(lane);
    }
    lane.runs.push([lo, hi]);
    lane.edges.push({ edge, chipX, channel });
    lane.height = Math.max(lane.height, src.chipH + 6);
  }

  // Stack the rows, each followed by its lanes.
  let y = originY;
  bands.forEach((band, i) => {
    band.top = y;
    for (const node of band.nodes) node.y += y;
    for (const region of band.regions) region.y += y;
    for (const edge of laidEdges) {
      if (edge.route === "forward" && bandOf[edge.fromLayer] === i) {
        edge.y1 += y;
        edge.y2 += y;
        if (edge.label) edge.label.y += y;
      }
    }
    y += band.bottom;
    const lanes = channels[i];
    if (lanes.length) y += LANE_GAP;
    for (const lane of lanes) {
      lane.y = y + lane.height / 2;
      y += lane.height;
    }
    if (i < bands.length - 1) y += lanes.length ? LANE_GAP : BAND_GAP;
  });
  const bottom = y;

  for (const lane of channels.flat()) {
    const ly = lane.y;
    for (const { edge, chipX, channel } of lane.edges) {
      const { src } = edge;
      const a = placed.get(edge.from);
      const b = placed.get(edge.to);
      // A box in the lane's own row or above it is entered from below; a box
      // in a later row, from above.
      const aBelow = a.band > channel;
      const bBelow = b.band > channel;
      edge.y1 = aBelow ? a.y : a.y + a.height;
      edge.y2 = bBelow ? b.y : b.y + b.height;
      const mx = chipX + src.chipW / 2;
      edge.d = `M ${edge.x1} ${edge.y1} C ${edge.x1} ${ly}, ${edge.x1} ${ly}, ${mx} ${ly} C ${edge.x2} ${ly}, ${edge.x2} ${ly}, ${edge.x2} ${edge.y2}`;
      edge.label = src.lines.length
        ? { text: edge.carries, lines: src.lines, gap: -1, x: chipX, y: ly - src.chipH / 2, width: src.chipW, height: src.chipH }
        : null;
      edge.heads = [{ x: edge.x2, y: edge.y2, dir: bBelow ? "down" : "up" }];
      if (edge.twoWay) edge.heads.push({ x: edge.x1, y: edge.y1, dir: aBelow ? "down" : "up" });
    }
  }

  for (const edge of laidEdges) {
    delete edge.src;
    if (edge.route !== "forward") continue;
    const reach = bend(edge.x1, edge.x2);
    edge.d = `M ${edge.x1} ${edge.y1} C ${edge.x1 + reach} ${edge.y1}, ${edge.x2 - reach} ${edge.y2}, ${edge.x2} ${edge.y2}`;
    edge.heads = [{ x: edge.x2, y: edge.y2, dir: "right" }];
    if (edge.twoWay) edge.heads.push({ x: edge.x1, y: edge.y1, dir: "left" });
  }

  const labelRight = laidEdges.reduce((r, e) => (e.label ? Math.max(r, e.label.x + e.label.width) : r), 0);
  const width = Math.max(contentRight, labelRight, titleRight) + padRight;
  const height = bottom + (title ? FRAME_PAD : PAD);

  const frame = title ? { x: 1, y: eyebrowH - 5, width: width - 2, height: height - (eyebrowH - 5) - 1 } : null;

  const laid = {
    width,
    height,
    nodes: laidNodes,
    edges: laidEdges,
    warnings,
    columns: columns.map((_, i) => ({ x: columnX[i], width: columnWidths[i] })),
    gaps: gapWidths,
    bands: bands.map(({ first, last, top, bottom: h, right }) => ({ first, last, top, height: h, right })),
    title: String(title ?? ""),
    titleLines,
    frame,
    regions: bands.flatMap((band) => band.regions),
    nodeWidth: Math.max(...columnWidths),
    layers: columns.length,
  };
  return laid;
}

/**
 * Boxes that fall outside the figure's own width or height. A correct layout returns none; any
 * returned count as render errors.
 */
export function flowGeometryWarnings(laid) {
  const out = [];
  for (const node of laid.nodes) {
    const inside = node.x >= 0 && node.y >= 0 && node.x + node.width <= laid.width + 0.5 && node.y + node.height <= laid.height + 0.5;
    if (!inside) out.push(`${node.label || node.id} — drawn outside the figure`);
  }
  return out;
}

/**
 * Which nodes and edges stay at full ink while the pointer is somewhere. Hover is a reading aid:
 * touching an arrow's end raises it, its label and its boxes, and dims the rest to 40%.
 */
export function litByHover(laid, hover) {
  if (!hover) return null;
  const nodes = new Set();
  const edges = new Set();
  if (hover.kind === "node") {
    nodes.add(hover.key);
    laid.edges.forEach((edge, i) => {
      if (edge.from === hover.key || edge.to === hover.key) {
        edges.add(i);
        nodes.add(edge.from);
        nodes.add(edge.to);
      }
    });
  } else if (hover.kind === "edge") {
    const edge = laid.edges[hover.key];
    if (edge) {
      edges.add(hover.key);
      nodes.add(edge.from);
      nodes.add(edge.to);
    }
  }
  return { nodes, edges };
}

/**
 * Which nodes and edges a Loop's frame lights, in the same `{ nodes, edges }` shape as
 * `litByHover`.
 * `sets` holds what the author wrote (node ids, `"from>to"` pairs); resolving here lets a frame
 * light a merged two-way pair from either side.
 */
export function litByFrame(laid, sets) {
  const nodes = new Set();
  const edges = new Set();
  for (const node of laid.nodes) if (sets.nodes.has(node.id)) nodes.add(node.id);
  laid.edges.forEach((edge, i) => {
    if (sets.edges.has(`${edge.from}>${edge.to}`)) edges.add(i);
    else if (edge.twoWay && sets.edges.has(`${edge.to}>${edge.from}`)) edges.add(i);
  });
  return { nodes, edges };
}

const state = (lit, on) => (!lit ? "" : on ? " is-lit" : " is-dim");

/**
 * The answers of a decision a frame did not take: when a frame lights one edge out of a decision,
 * the other edges are drawn fainter than the dimmed figure.
 */
export function untakenBranches(laid, lit) {
  const out = new Set();
  if (!lit) return out;
  const byDecision = new Map();
  laid.edges.forEach((edge, i) => {
    if (!edge.branch) return;
    (byDecision.get(edge.from) ?? byDecision.set(edge.from, []).get(edge.from)).push(i);
  });
  for (const indices of byDecision.values()) {
    if (!indices.some((i) => lit.edges.has(i))) continue;
    for (const i of indices) if (!lit.edges.has(i)) out.add(i);
  }
  return out;
}

/**
 * The outline of a node's shape, grown by `grow` on every side: the box
 * itself at 0, the answer's ring around it at MARK_RING_GAP.
 */
export function shapeOutline(node, grow = 0) {
  const x = node.x - grow;
  const y = node.y - grow;
  const w = node.width + 2 * grow;
  const ht = node.height + 2 * grow;
  const cx = x + w / 2;
  const cy = y + ht / 2;
  switch (node.shape) {
    case "decision": {
      // Grown along the diagonals, so the ring stays the same distance off
      // every side of the diamond.
      const gx = grow * 0.6;
      const gy = grow * 0.6;
      return { kind: "path", d: `M ${x - gx} ${cy} L ${cx} ${y - gy} L ${x + w + gx} ${cy} L ${cx} ${y + ht + gy} Z` };
    }
    case "start":
    case "end":
      return { kind: "rect", x, y, width: w, height: ht, rx: ht / 2 };
    case "store": {
      const ry = STORE_RY + grow / 2;
      const rx = w / 2;
      return {
        kind: "path",
        d: `M ${x} ${y + ry} A ${rx} ${ry} 0 0 1 ${x + w} ${y + ry} V ${y + ht - ry} A ${rx} ${ry} 0 0 1 ${x} ${y + ht - ry} Z`,
      };
    }
    default:
      return { kind: "rect", x, y, width: w, height: ht, rx: 7 + grow };
  }
}

function drawOutline(outline, className) {
  if (outline.kind === "path") return h("path", { className, d: outline.d });
  return h("rect", { className, x: outline.x, y: outline.y, width: outline.width, height: outline.height, rx: outline.rx });
}

/** The vertical middle of the text block: a cylinder's cap takes room at the top. */
function textMiddle(node) {
  if (node.shape === "store") return node.y + (node.height + STORE_CAP) / 2;
  return node.y + node.height / 2;
}

/**
 * The box the answer's label chip sits beside, for a node id or `"from>to"` pair: the node's box or
 * the edge's label chip (its first arrowhead without a label). Null when absent.
 */
function markAnchor(laid, labelAt) {
  if (!labelAt) return null;
  if (labelAt.kind === "node") {
    const node = laid.nodes.find((n) => n.id === labelAt.id);
    return node ? { x: node.x, y: node.y, width: node.width, height: node.height } : null;
  }
  if (labelAt.kind === "edge") {
    const edge = laid.edges.find(
      (e) => `${e.from}>${e.to}` === labelAt.id || (e.twoWay && `${e.to}>${e.from}` === labelAt.id),
    );
    if (!edge) return null;
    if (edge.label) return { x: edge.label.x, y: edge.label.y, width: edge.label.width, height: edge.label.height };
    const head = edge.heads?.[0];
    return head ? { x: head.x, y: head.y, width: 1, height: 1 } : null;
  }
  return null;
}

/** The answer's label chip, drawn last so it sits above the figure. */
export function markLabelChip(anchor, label, style, width, height) {
  if (!anchor || !label) return null;
  const box = labelChipBox(anchor, label, width, height);
  return h(
    "g",
    { className: "cm-loop-mark-label", "data-mark-style": style },
    h("rect", { className: "cm-loop-mark-chip", x: box.x, y: box.y, width: box.width, height: box.height, rx: 4 }),
    h("text", { className: "cm-loop-mark-text", x: box.textX, y: box.textY }, label),
  );
}

/**
 * The width this figure may use: the `.cm-diagram` box's width, read before paint and on resize. A
 * test or host may pass `availableWidth` instead.
 */
function useAvailableWidth(ref, given) {
  const [measured, setMeasured] = React.useState(() =>
    typeof document !== "undefined" ? document.documentElement?.clientWidth || undefined : undefined,
  );
  React.useLayoutEffect(() => {
    if (given !== undefined) return undefined;
    const el = ref.current;
    if (!el) return undefined;
    const read = () => {
      const w = el.clientWidth;
      if (w > 0) setMeasured((prev) => (Math.abs((prev ?? 0) - w) < 1 ? prev : w));
    };
    read();
    if (typeof ResizeObserver === "undefined") return undefined;
    const observer = new ResizeObserver(read);
    observer.observe(el);
    return () => observer.disconnect();
  }, [ref, given]);
  return given ?? measured;
}

/**
 * `frameLit` is a Loop driving this figure: `{ nodes, edges }` the current frame lights, as the
 * author spelled them. While given, hover has no say.
 */
export function FlowFigure({ nodes, edges, groups, title, blockId, availableWidth, frameLit, frameMark, nodeStatements }) {
  const ref = React.useRef(null);
  const maxWidth = useAvailableWidth(ref, availableWidth);
  const laid = layOutFlow(nodes, edges, title, { maxWidth, groups });
  const warnings = [...laid.warnings, ...flowGeometryWarnings(laid)];
  // Rows wrap to the island's width; a single column wider than the island
  // (one long unbroken word) is the one case left, and it scales down to fit
  // rather than run past the island's edge.
  const scale = maxWidth > 0 && laid.width > maxWidth ? maxWidth / laid.width : 1;
  const drawnW = scale === 1 ? laid.width : Math.floor(laid.width * scale * 10) / 10;
  const drawnH = scale === 1 ? laid.height : Math.ceil(laid.height * scale * 10) / 10;
  // The width the figure takes on one row, unwrapped: a replay island is
  // widened to it when it can be (main.jsx, `contentSize`).
  const naturalWidth = laid.bands.length > 1 || scale < 1 ? layOutFlow(nodes, edges, title, { groups }).width : laid.width;
  const [hover, setHover] = React.useState(null);
  const lit = frameLit ? litByFrame(laid, frameLit) : litByHover(laid, hover);
  // what the answer points at, resolved the same way a frame's lit set is.
  const marked = frameMark ? litByFrame(laid, frameMark) : null;
  const untaken = frameLit ? untakenBranches(laid, lit) : new Set();
  const leave = () => setHover(null);

  return h(
    "div",
    { className: "cm-diagram", "data-block-id": blockId, "data-natural-width": Math.ceil(naturalWidth), ref },
    h(
      "div",
      { className: "cm-diagram-scroll" },
      h(
        "div",
        { className: "cm-diagram-canvas" },
        h(
          "svg",
          {
            className: "cm-flow",
            // Natural size: real pixels in `width`/`height` and the same viewBox, so the scale is
            // 1. A wider figure wraps its columns into rows; only one over-wide column scales down.
            width: drawnW,
            height: drawnH,
            viewBox: `0 0 ${laid.width} ${laid.height}`,
            role: "img",
            "aria-label": `Data flow${laid.title ? `, ${laid.title}` : ""}: ${laid.nodes
              .map((n) => n.label)
              .join(", ")}${laid.regions.length ? `. Regions: ${laid.regions.filter((r) => r.showLabel).map((r) => `${r.label}${r.kind === "trust" ? " (trust boundary)" : ""}`).join(", ")}` : ""}`,
          },
          laid.frame
            ? h(
                "g",
                { className: "cm-flow-group" },
                h("rect", {
                  className: "cm-flow-frame",
                  x: laid.frame.x,
                  y: laid.frame.y,
                  width: laid.frame.width,
                  height: laid.frame.height,
                  rx: 8,
                }),
                h(
                  "text",
                  { className: "cm-flow-eyebrow", x: laid.frame.x + 8, y: 11 },
                  laid.titleLines.map((line, i) =>
                    h("tspan", { key: i, x: laid.frame.x + 8, dy: i ? EYEBROW_LINE_H : 0 }, line),
                  ),
                ),
              )
            : null,
          // Regions under everything else: a region names where its nodes
          // run, and the arrows that cross its edge are what a reader checks.
          laid.regions.map((region, i) =>
            h(
              "g",
              { key: `r-${i}`, className: `cm-flow-region cm-flow-region-${region.kind}` },
              h("rect", {
                className: "cm-flow-region-box",
                x: region.x,
                y: region.y,
                width: region.width,
                height: region.height,
                rx: 9,
              }),
              region.showLabel && region.label
                ? h("text", { className: "cm-flow-region-label", x: region.x + 8, y: region.y + 12.5 }, region.label)
                : null,
            ),
          ),
          laid.edges.map((edge, i) =>
            h(Edge, {
              key: `e-${i}`,
              edge,
              marked: Boolean(marked?.edges.has(i)),
              className: `cm-flow-edge-g${edge.backward ? " cm-flow-edge-back" : ""}${edge.branch ? " cm-flow-branch" : ""}${state(
                lit,
                lit?.edges.has(i),
              )}${untaken.has(i) ? " is-untaken" : ""}${edge.change ? ` cm-flow-change-${edge.change}` : ""}${
                marked?.edges.has(i) ? " is-marked" : ""
              }`,
              onEnter: () => setHover({ kind: "edge", key: i }),
              onLeave: leave,
            }),
          ),
          laid.nodes.map((node) =>
            h(Node, {
              key: node.id,
              node,
              partId: nodeStatements?.get(String(node.id)),
              marked: Boolean(marked?.nodes.has(node.id)),
              className: `cm-flow-node-g cm-flow-node-${node.tone} cm-flow-shape-${node.shape ?? "box"}${
                node.change ? ` cm-flow-change-${node.change}` : ""
              }${state(lit, lit?.nodes.has(node.id))}${
                marked?.nodes.has(node.id) ? " is-marked" : ""
              }`,
              onEnter: () => setHover({ kind: "node", key: node.id }),
              onLeave: leave,
            }),
          ),
          frameMark
            ? markLabelChip(markAnchor(laid, frameMark.labelAt), frameMark.label, frameMark.style, laid.width, laid.height)
            : null,
        ),
      ),
    ),
    changeLegend(laid),
    // Under the figure: an edge naming no node has no position to be drawn at.
    warnings.map((warning, i) => h("p", { key: `w-${i}`, className: "cm-diagram-warning" }, warning)),
  );
}

/**
 * One line under a figure that marks changes, naming each mark it uses, so
 * the glyphs and the inks are read the same way on every island.
 */
function changeLegend(laid) {
  const used = new Set([...laid.nodes.map((n) => n.change), ...laid.edges.map((e) => e.change)]);
  const shown = ["added", "removed", "changed"].filter((c) => used.has(c));
  if (!shown.length) return null;
  return h(
    "p",
    { className: "cm-flow-legend" },
    shown.map((c) =>
      h(
        "span",
        { key: c, className: `cm-flow-legend-item cm-flow-change-${c}` },
        h("span", { className: "cm-flow-legend-glyph", "aria-hidden": "true" }, CHANGE_GLYPH[c]),
        c,
      ),
    ),
  );
}

/** Where a node's change badge sits: its top right corner, or the diamond's upper right side. */
function badgeAt(node) {
  if (node.shape === "decision") return { x: node.x + node.width * 0.75 + 4, y: node.y + node.height * 0.25 - 4 };
  if (node.shape === "start" || node.shape === "end") return { x: node.x + node.width - node.height * 0.3, y: node.y + 1 };
  return { x: node.x + node.width - 8, y: node.y + 1 };
}

function Node({ node, partId, className, marked = false, onEnter, onLeave }) {
  const lines = [
    ...node.titleLines.map((text) => ({ text, kind: "title" })),
    ...node.detailLines.map((text) => ({ text, kind: "detail" })),
  ];
  const first = textMiddle(node) - (lines.length * LINE_H) / 2 + LINE_H * 0.74;
  const cx = node.x + node.width / 2;
  const outline = shapeOutline(node);

  return h(
    "g",
    {
      className,
      onMouseEnter: onEnter,
      onMouseLeave: onLeave,
      // `data-block-part` keeps selection reporting the whole diagram (selection.js).
      ...(partId ? { "data-block-id": partId, "data-block-part": "" } : null),
      ...tipProps(`${node.detail ? `${node.label} — ${node.detail}` : node.label}${node.change && node.change !== "same" ? ` (${node.change})` : ""}`),
    },
    // the answer's ring, outside the box so the frame's own ink shows.
    marked ? drawOutline(shapeOutline(node, MARK_RING_GAP), "cm-loop-mark-ring") : null,
    drawOutline(outline, "cm-flow-node"),
    // The cylinder's front lip, and the end terminal's inner ring: strokes
    // only, in the node's own ink.
    node.shape === "store"
      ? h("path", {
          className: "cm-flow-node-cap",
          d: `M ${node.x} ${node.y + STORE_RY} A ${node.width / 2} ${STORE_RY} 0 0 0 ${node.x + node.width} ${node.y + STORE_RY}`,
        })
      : null,
    node.shape === "end"
      ? drawOutline(
          { kind: "rect", x: node.x + 3, y: node.y + 3, width: node.width - 6, height: node.height - 6, rx: (node.height - 6) / 2 },
          "cm-flow-node-cap",
        )
      : null,
    lines.map((line, i) =>
      h(
        "text",
        {
          key: `l-${i}`,
          className: line.kind === "title" ? "cm-flow-node-label" : "cm-flow-node-detail",
          x: cx,
          y: first + i * LINE_H,
          textAnchor: "middle",
        },
        line.text,
      ),
    ),
    CHANGE_GLYPH[node.change]
      ? h(
          "g",
          { className: "cm-flow-badge" },
          h("circle", { className: "cm-flow-badge-dot", cx: badgeAt(node).x, cy: badgeAt(node).y, r: 7 }),
          h(
            "text",
            { className: "cm-flow-badge-glyph", x: badgeAt(node).x, y: badgeAt(node).y + 3.6, textAnchor: "middle" },
            CHANGE_GLYPH[node.change],
          ),
        )
      : null,
  );
}

function Edge({ edge, className, marked = false, onEnter, onLeave }) {
  const label = edge.label;
  return h(
    "g",
    {
      className,
      onMouseEnter: onEnter,
      onMouseLeave: onLeave,
      ...tipProps(
        `${edge.twoWay ? `${edge.carries} / ${edge.back}` : edge.carries}${edge.change && edge.change !== "same" ? ` (${edge.change})` : ""}`,
      ),
    },
    // A 1.25 px stroke is not a hover target. The fat transparent twin is, and
    // `pointer-events: stroke` in the stylesheet is what makes it one without
    // it painting anything.
    h("path", { className: "cm-flow-hit", d: edge.d, fill: "none" }),
    // the answer's halo, under the line.
    marked ? h("path", { className: "cm-loop-mark-ring", d: edge.d, fill: "none" }) : null,
    h("path", { className: "cm-flow-edge", d: edge.d, fill: "none" }),
    // One head for a one-way edge, one at each end for a two-way pair.
    edge.heads.map((head, i) => h("path", { key: `h-${i}`, className: "cm-flow-head", d: headPath(head) })),
    label
      ? h(
          "g",
          { className: "cm-flow-edge-label-g" },
          // A chip behind the label so an edge crossing under it stays
          // readable; SVG text has no background of its own.
          h("rect", {
            className: "cm-flow-edge-chip",
            x: label.x,
            y: label.y,
            width: label.width,
            height: label.height,
            rx: edge.branch ? Math.min(8, label.height / 2) : 4,
          }),
          label.lines.map((line, i) =>
            h(
              "text",
              {
                key: `t-${i}`,
                className: "cm-flow-edge-label",
                x: label.x + label.width / 2,
                y: label.y + CHIP_PAD_Y + LINE_H * 0.74 + i * LINE_H,
                textAnchor: "middle",
              },
              line,
            ),
          ),
        )
      : null,
  );
}
