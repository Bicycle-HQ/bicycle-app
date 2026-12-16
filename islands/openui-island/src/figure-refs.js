// Local repair of figure references, before any model is asked: a Flow edge or Sequence message
// naming a node or lane the figure does not list.
//
// The rules, for each end of a Flow edge that names no node of its Flow:
//
//   1. Exactly one node has that id or that label, compared without case,
//      spaces or punctuation ("done" and "Done", "give up" and "giveup"):
//      the edge is pointed at that node.
//   2. The document has a FlowNode statement with that id that the Flow does
//      not list: the statement is added to the Flow's nodes.
//   3. The missing end is the edge's `to`: an `end` node with that label is
//      added, so the arrow ends somewhere instead of nowhere.
//   4. Otherwise the edge is taken out of the Flow's edges.
//
// A Sequence `from` or `to` matching one lane by rule 1 points at it; any other unknown name is
// added as a lane after the others.
// Textual, like `quoted-refs.js`, so the check and the drawing read one repaired document. Finished
// documents only.
// Each repair is returned as one line for the host log (`island local repair: …`). What cannot be
// placed exactly is left for the figure's own warning.

const norm = (s) =>
  String(s ?? "")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "");

/** The top-level brackets and commas of `text`, outside strings. */
function scanLine(text) {
  const marks = [];
  let i = 0;
  while (i < text.length) {
    const c = text[i];
    if (c === '"' || c === "'") {
      i++;
      while (i < text.length && text[i] !== c) i += text[i] === "\\" ? 2 : 1;
      i++;
      continue;
    }
    if ("()[]{},".includes(c)) marks.push({ c, at: i });
    i++;
  }
  return marks;
}

/** True when every bracket the line opens it also closes. */
function balanced(line) {
  let depth = 0;
  for (const { c } of scanLine(line)) {
    if (c === "(" || c === "[" || c === "{") depth++;
    else if (c === ")" || c === "]" || c === "}") depth--;
    if (depth < 0) return false;
  }
  return depth === 0;
}

/** The index of the last one-line statement that defines `name`, or -1. */
function definitionLine(lines, name) {
  const head = new RegExp(`^\\s*${name.replace(/[^A-Za-z0-9_]/g, "")}\\s*=`);
  for (let i = lines.length - 1; i >= 0; i--) {
    if (head.test(lines[i])) return balanced(lines[i]) ? i : -1;
  }
  return -1;
}

/**
 * The spans of the top-level items between the bracket at `open` and its
 * closer: `{ items: [{start, end}], close }`, or null when it never closes.
 */
function itemsIn(line, open) {
  const marks = scanLine(line).filter((m) => m.at >= open);
  const items = [];
  let depth = 0;
  let start = open + 1;
  for (const { c, at } of marks) {
    if (c === "(" || c === "[" || c === "{") {
      depth++;
      continue;
    }
    if (c === ")" || c === "]" || c === "}") {
      depth--;
      if (depth === 0) {
        if (line.slice(start, at).trim()) items.push({ start, end: at });
        return { items, close: at };
      }
      continue;
    }
    if (c === "," && depth === 1) {
      items.push({ start, end: at });
      start = at + 1;
    }
  }
  return null;
}

/** The arguments of the `callee(...)` call that is the value of the line. */
function callArgs(line, callee) {
  const m = new RegExp(`^\\s*[A-Za-z_][A-Za-z0-9_]*\\s*=\\s*${callee}\\s*\\(`).exec(line);
  if (!m) return null;
  return itemsIn(line, m.index + m[0].length - 1);
}

/**
 * Where a list argument of a call is written: on the call's own line when it
 * is inline, else on the last line defining the list it names. Returns
 * `{ line, open }` (the index of the line and of its `[`), or null.
 */
function listLocation(lines, callLine, callee, argIndex) {
  const args = callArgs(lines[callLine], callee);
  const arg = args?.items[argIndex];
  if (!arg) return null;
  const raw = lines[callLine].slice(arg.start, arg.end);
  const lead = raw.length - raw.trimStart().length;
  if (raw.trim().startsWith("[")) return { line: callLine, open: arg.start + lead };
  const name = raw.trim();
  if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(name)) return null;
  const at = definitionLine(lines, name);
  if (at < 0) return null;
  const m = new RegExp(`^\\s*${name}\\s*=\\s*\\[`).exec(lines[at]);
  return m ? { line: at, open: m.index + m[0].length - 1 } : null;
}

function editList(lines, where, edit) {
  const line = lines[where.line];
  const found = itemsIn(line, where.open);
  if (!found) return false;
  const items = found.items.map(({ start, end }) => line.slice(start, end).trim());
  const next = edit(items);
  if (!next) return false;
  lines[where.line] = `${line.slice(0, where.open)}[${next.join(", ")}]${line.slice(found.close + 1)}`;
  return true;
}

/** Points argument `argIndex` (a string literal) of a one-line call at `value`. */
function rewriteStringArg(lines, statement, callee, argIndex, value) {
  if (!statement) return false;
  const at = definitionLine(lines, statement);
  if (at < 0) return false;
  const args = callArgs(lines[at], callee);
  const arg = args?.items[argIndex];
  if (!arg) return false;
  const raw = lines[at].slice(arg.start, arg.end);
  if (!/^\s*"(?:[^"\\]|\\.)*"\s*$/.test(raw)) return false;
  const lead = raw.slice(0, raw.length - raw.trimStart().length);
  const trail = raw.slice(raw.trimEnd().length);
  lines[at] = `${lines[at].slice(0, arg.start)}${lead}${JSON.stringify(value)}${trail}${lines[at].slice(arg.end)}`;
  return true;
}

/** Every one-line `name = FlowNode("id", …)` statement, last definition winning. */
function flowNodeStatements(lines) {
  const byName = new Map();
  for (const line of lines) {
    const m = /^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*FlowNode\s*\(\s*("(?:[^"\\]|\\.)*")/.exec(line);
    if (!m || !balanced(line)) continue;
    try {
      byName.set(m[1], JSON.parse(m[2]));
    } catch {
      /* not a plain string id */
    }
  }
  return byName;
}

const labelOf = (ref) => {
  const words = String(ref).replace(/[_-]+/g, " ").trim();
  return words ? words[0].toUpperCase() + words.slice(1) : String(ref);
};

function freshName(lines, ref) {
  const taken = new Set(lines.map((l) => /^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=/.exec(l)?.[1]).filter(Boolean));
  const base = `${String(ref).replace(/[^A-Za-z0-9_]/g, "_").replace(/^([0-9])/, "_$1") || "node"}_end`;
  let name = base;
  for (let n = 2; taken.has(name); n++) name = `${base}${n}`;
  return name;
}

/** The Flow and Sequence elements of a parsed tree, outermost first. */
function figures(root) {
  const out = [];
  const walk = (node) => {
    if (!node || typeof node !== "object") return;
    if (Array.isArray(node)) return node.forEach(walk);
    if (node.type !== "element") return;
    if (node.typeName === "Flow" || node.typeName === "Sequence") out.push(node);
    walk(Object.values(node.props ?? {}));
  };
  walk(root);
  return out;
}

const items = (value) => (Array.isArray(value) ? value.flat() : []).filter((v) => v && typeof v === "object");

function repairFlow(lines, flow, repairs, listedAnywhere) {
  const name = flow.statementId;
  if (!name) return;
  const flowLine = definitionLine(lines, name);
  if (flowLine < 0 || !callArgs(lines[flowLine], "Flow")) return;
  const nodes = items(flow.props?.nodes).map((n) => ({ id: String(n.props?.id ?? ""), label: String(n.props?.label ?? "") }));
  const known = new Set(nodes.map((n) => n.id));
  const listed = new Set(items(flow.props?.nodes).map((n) => n.statementId).filter(Boolean));
  const statements = flowNodeStatements(lines);

  const addNode = (statement, id) => {
    const where = listLocation(lines, definitionLine(lines, name), "Flow", 0);
    if (!where || !editList(lines, where, (list) => [...list, statement])) return false;
    listed.add(statement);
    known.add(id);
    nodes.push({ id, label: id });
    return true;
  };

  for (const edge of items(flow.props?.edges)) {
    const edgeName = edge.statementId;
    const tag = `${name}: edge ${edgeName ?? "(inline)"}`;
    for (const end of ["from", "to"]) {
      const ref = String(edge.props?.[end] ?? "");
      if (known.has(ref)) continue;
      // Rule 1: one node with that id or label, spelled loosely.
      const matches = nodes.filter((n) => norm(n.id) === norm(ref) || (norm(ref) && norm(n.label) === norm(ref)));
      if (matches.length === 1 && rewriteStringArg(lines, edgeName, "FlowEdge", end === "from" ? 0 : 1, matches[0].id)) {
        repairs.push(`${tag} ${end} "${ref}" -> node "${matches[0].id}" (matched by id or label)`);
        continue;
      }
      // Rule 2: the author's own FlowNode statement, left out of every list; a box another figure lists is not left out.
      const orphan = [...statements].find(([stmt, id]) => !listed.has(stmt) && !listedAnywhere.has(stmt) && norm(id) === norm(ref) && norm(ref));
      if (orphan) {
        const [stmt, id] = orphan;
        const pointed = id === ref || rewriteStringArg(lines, edgeName, "FlowEdge", end === "from" ? 0 : 1, id);
        if (pointed && addNode(stmt, id)) {
          repairs.push(`${tag} ${end} "${ref}" -> added the unlisted FlowNode statement ${stmt} to the flow's nodes`);
          continue;
        }
      }
      // Rule 3: an arrow to nowhere ends at a new end node.
      if (end === "to" && ref.trim()) {
        const stmt = freshName(lines, ref);
        lines.push(`${stmt} = FlowNode(${JSON.stringify(ref)}, ${JSON.stringify(labelOf(ref))}, "", null, "end")`);
        if (addNode(stmt, ref)) {
          statements.set(stmt, ref);
          repairs.push(`${tag} to "${ref}" -> added an end node ${stmt} labelled "${labelOf(ref)}"`);
          continue;
        }
        lines.pop();
      }
      // Rule 4: the edge leaves the figure.
      const where = edgeName ? listLocation(lines, definitionLine(lines, name), "Flow", 1) : null;
      if (where && editList(lines, where, (list) => (list.includes(edgeName) ? list.filter((e) => e !== edgeName) : null))) {
        repairs.push(`${tag} ${end} "${ref}" names no node -> edge dropped`);
      }
      break;
    }
  }
}

function repairSequence(lines, sequence, repairs) {
  const name = sequence.statementId;
  if (!name) return;
  if (definitionLine(lines, name) < 0 || !callArgs(lines[definitionLine(lines, name)], "Sequence")) return;
  const lanes = (Array.isArray(sequence.props?.participants) ? sequence.props.participants : []).map((p) => String(p ?? ""));
  const known = new Set(lanes);
  for (const message of items(sequence.props?.messages)) {
    const tag = `${name}: message ${message.statementId ?? "(inline)"}`;
    for (const [end, index] of [["from", 0], ["to", 1]]) {
      const ref = String(message.props?.[end] ?? "");
      if (known.has(ref) || !ref.trim()) continue;
      const matches = lanes.filter((lane) => norm(lane) === norm(ref));
      if (matches.length === 1 && rewriteStringArg(lines, message.statementId, "SequenceMessage", index, matches[0])) {
        repairs.push(`${tag} ${end} "${ref}" -> lane "${matches[0]}" (matched by name)`);
        continue;
      }
      const where = listLocation(lines, definitionLine(lines, name), "Sequence", 0);
      if (where && editList(lines, where, (list) => [...list, JSON.stringify(ref)])) {
        lanes.push(ref);
        known.add(ref);
        repairs.push(`${tag} ${end} "${ref}" -> added lane "${ref}" after the others`);
      }
    }
  }
}

/**
 * Repairs the Flow and Sequence references in a finished document.
 *
 * `root` is the parser's tree of `text`. Returns `{ text, repairs }`; `text`
 * is the input itself and `repairs` is empty when nothing needed a repair.
 */
export function repairFigureRefs(text, root) {
  const repairs = [];
  if (!text || !root) return { text, repairs };
  const lines = text.split("\n");
  const all = figures(root);
  const listedAnywhere = new Set(all.filter((f) => f.typeName === "Flow").flatMap((f) => items(f.props?.nodes).map((n) => n.statementId)).filter(Boolean));
  for (const figure of all) {
    if (figure.typeName === "Flow") repairFlow(lines, figure, repairs, listedAnywhere);
    else repairSequence(lines, figure, repairs);
  }
  return repairs.length ? { text: lines.join("\n"), repairs } : { text, repairs };
}
