import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { Renderer } from "@openuidev/react-lang";
import { canvasIslandLibrary } from "./library.js";
import { createDocumentState } from "./document.js";
import { layOutFlow } from "./components/Flow.js";
import { changeMapParts, layOutChangeMap } from "./components/ChangeMap.js";
import { flattenOnce } from "./components/args.js";

// Whether a finished island makes sense to a person, read from the page's own parse and repair.

/** Components a check looks inside; every other one is only parsed and rendered. */
const DEEP = new Set(["Flow", "Variants", "Sequence", "ChangeMap"]);

const items = (value) => flattenOnce(value).items;
const propsOf = (list) => items(list).map((x) => x?.props ?? {});

function elements(root) {
  const out = [];
  const seen = new Set();
  const walk = (node) => {
    if (!node || typeof node !== "object" || seen.has(node)) return;
    seen.add(node);
    if (Array.isArray(node)) return node.forEach(walk);
    if (node.type === "element") out.push(node);
    Object.values(node.props ?? {}).forEach(walk);
  };
  walk(root);
  return out;
}

const nameOf = (node) => node.statementId ?? node.typeName;

/** Connected pieces of a graph, ignoring arrow direction. */
function pieces(ids, edges) {
  const parent = new Map(ids.map((id) => [id, id]));
  const find = (id) => (parent.get(id) === id ? id : find(parent.get(id)));
  for (const { from, to } of edges) if (parent.has(from) && parent.has(to)) parent.set(find(from), find(to));
  const groups = new Map();
  for (const id of ids) groups.set(find(id), [...(groups.get(find(id)) ?? []), id]);
  return [...groups.values()];
}

function flowFindings(node, repairs, listedElsewhere) {
  const name = nameOf(node);
  const nodes = propsOf(node.props?.nodes);
  const edges = propsOf(node.props?.edges);
  const out = [];
  const laid = layOutFlow(nodes, edges);
  for (const warning of laid.warnings) out.push({ check: "flow-dangling", figure: name, message: warning });
  const parts = pieces(nodes.map((n) => String(n.id ?? "")), edges.map((e) => ({ from: String(e.from), to: String(e.to) })));
  // A Flow with no arrows is a list of parts, not a picture that came apart.
  if (edges.length && parts.length > 1) {
    out.push({ check: "flow-pieces", figure: name, message: `falls into ${parts.length} separate pieces: ${parts.map((p) => `[${p.join(", ")}]`).join(" and ")}` });
  }
  for (const line of repairs) {
    const adopted = line.match(/^(\S+): .*added the unlisted FlowNode statement (\S+) to the flow's nodes$/);
    if (adopted && adopted[1] === name && listedElsewhere(adopted[2], name)) {
      out.push({ check: "repair-borrowed", figure: name, message: `repair took ${adopted[2]}, a box another figure lists` });
    }
  }
  return out;
}

function variantsFindings(node) {
  const name = nameOf(node);
  const names = node.props?.names ?? [];
  const flows = items(node.props?.figures).map((f, i) => ({ f, label: names[i] ?? `state ${i + 1}` })).filter(({ f }) => f?.typeName === "Flow");
  if (flows.length < 2) return [];
  const out = [];
  const shapes = flows.map(({ f, label }) => {
    const nodes = propsOf(f.props?.nodes);
    const edges = propsOf(f.props?.edges);
    const column = new Map(layOutFlow(nodes, edges).nodes.map((n) => [n.id, n.layer]));
    const key = JSON.stringify([nodes.map((n) => [n.id, n.label, n.detail ?? ""]).sort(), edges.map((e) => [e.from, e.to, e.carries]).sort()]);
    return { label, column, key };
  });
  const [first, ...rest] = shapes;
  for (const other of rest) {
    if (other.key === first.key) out.push({ check: "variants-same", figure: name, message: `"${first.label}" and "${other.label}" draw the same figure` });
    // An added step only shifts boxes; two shared boxes that swap order mean switching tabs reshuffles the picture.
    const shared = [...first.column.keys()].filter((id) => other.column.has(id));
    for (const a of shared) {
      for (const b of shared) {
        if (first.column.get(a) < first.column.get(b) && other.column.get(a) > other.column.get(b)) {
          out.push({ check: "variants-misaligned", figure: name, message: `"${a}" comes before "${b}" in "${first.label}" but after it in "${other.label}"` });
        }
      }
    }
  }
  return out;
}

function sequenceFindings(node) {
  const name = nameOf(node);
  const lanes = items(node.props?.participants).map(String);
  const touched = new Set(propsOf(node.props?.messages).flatMap((m) => [String(m.from), String(m.to)]));
  return lanes.filter((lane) => !touched.has(lane))
    .map((lane) => ({ check: "sequence-unused-lane", figure: name, message: `lane "${lane}" has no message` }));
}

function changeMapFindings(node) {
  const { groups, edges } = changeMapParts(node.props);
  const laid = layOutChangeMap(groups, edges);
  return laid.warnings.map((message) => ({ check: "changemap-dangling", figure: nameOf(node), message }));
}

/**
 * Replays one finished document through the page pipeline and checks what it draws.
 * Returns `{ findings, repairs, components }`: findings are `{ check, figure, message }`;
 * components maps each component in the document to "deep" or "render-only".
 */
export function checkDocument(text) {
  const state = createDocumentState().setDocument(text, false);
  const repairs = state.localRepairs;
  const findings = state.errors.map((message) => {
    const named = message.match(/^(\w+): (.*)$/s);
    return { check: "render-error", figure: named?.[1] ?? "root", message: named?.[2] ?? message };
  });
  const missing = state.unresolved;
  if (missing.length) {
    const shown = missing.slice(0, 5).join(", ") + (missing.length > 5 ? ", …" : "");
    findings.push({ check: "parse", figure: "root", message: `${missing.length} name(s) used but never defined, so not drawn: ${shown}` });
  }

  const all = elements(state.root);
  const components = {};
  for (const node of all) components[node.typeName] = DEEP.has(node.typeName) ? "deep" : "render-only";

  const flows = all.filter((n) => n.typeName === "Flow");
  const listedElsewhere = (statement, flowName) => flows.some((f) => nameOf(f) !== flowName && items(f.props?.nodes).some((n) => n?.statementId === statement));
  for (const node of all) {
    if (node.typeName === "Flow") findings.push(...flowFindings(node, repairs, listedElsewhere));
    else if (node.typeName === "Variants") findings.push(...variantsFindings(node));
    else if (node.typeName === "Sequence") findings.push(...sequenceFindings(node));
    else if (node.typeName === "ChangeMap") findings.push(...changeMapFindings(node));
  }

  try {
    renderToStaticMarkup(React.createElement(Renderer, { response: state.rendered, library: canvasIslandLibrary, isStreaming: false }));
  } catch (error) {
    findings.push({ check: "render-crash", figure: "root", message: String(error?.message ?? error) });
  }
  return { findings, repairs, components };
}
