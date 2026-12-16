// Quoted statement names in component slots: `root = Card(["header", "claim"])` would draw
// "headerclaim" as text.
// The island knows the schema, so a quoted string becomes a bare reference only when all of these
// hold:
//
//   - it is a whole element of a list, or the whole value, of a component
//     argument whose schema takes a component and does NOT take a string;
//   - its text is exactly the name of a statement in the same document;
//   - that name is not `root` and not the statement the string is in.
//
// So `Frame("…", ["run1"], …)` keeps its id strings. Textual, since the parser and the Renderer
// both read the text. Returns the repaired text and the count (`refsFixed=N` in the host log).

/** Tokens with their positions in the text, which lang-core's tokens lack. */
function scan(text) {
  const tokens = [];
  let i = 0;
  const n = text.length;
  const ident = (c) => (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || c === "_";
  const identPart = (c) => ident(c) || (c >= "0" && c <= "9");
  while (i < n) {
    const c = text[i];
    if (c === " " || c === "\t" || c === "\r") {
      i++;
    } else if (c === "\n") {
      tokens.push({ t: "nl", start: i, end: i + 1 });
      i++;
    } else if (c === '"' || c === "'") {
      const start = i;
      i++;
      let closed = false;
      while (i < n) {
        if (text[i] === "\\") i += 2;
        else if (text[i] === c) {
          i++;
          closed = true;
          break;
        } else i++;
      }
      i = Math.min(i, n);
      let value = null;
      if (closed && c === '"') {
        try {
          value = JSON.parse(text.slice(start, i));
        } catch {
          value = null;
        }
      } else if (closed) {
        value = text.slice(start + 1, i - 1);
      }
      tokens.push({ t: "str", v: value, closed, start, end: i });
    } else if ((c === "/" && text[i + 1] === "/") || c === "#") {
      while (i < n && text[i] !== "\n") i++;
    } else if (ident(c)) {
      const start = i;
      while (i < n && identPart(text[i])) i++;
      tokens.push({ t: "id", v: text.slice(start, i), start, end: i });
    } else if ("()[]{},=".includes(c)) {
      // `==` is an operator, not an assignment.
      if (c === "=" && text[i + 1] === "=") {
        tokens.push({ t: "op", start: i, end: i + 2 });
        i += 2;
      } else {
        tokens.push({ t: c, start: i, end: i + 1 });
        i++;
      }
    } else {
      tokens.push({ t: "op", start: i, end: i + 1 });
      i++;
    }
  }
  return tokens;
}

/** Statements: `name = …` runs of tokens split at newlines outside brackets. */
function statements(tokens) {
  const runs = [];
  let current = [];
  let depth = 0;
  for (const token of tokens) {
    if (token.t === "(" || token.t === "[" || token.t === "{") depth++;
    else if (token.t === ")" || token.t === "]" || token.t === "}") depth = Math.max(0, depth - 1);
    if (token.t === "nl") {
      if (depth === 0) {
        if (current.length) runs.push(current);
        current = [];
      }
      continue;
    }
    current.push(token);
  }
  if (current.length) runs.push(current);
  return runs
    .filter((run) => run.length >= 2 && run[0].t === "id" && run[1].t === "=")
    .map((run) => ({ name: run[0].v, tokens: run.slice(2) }));
}

/** What the parser's JSON schema says a slot takes. */
function schemaReader(schema) {
  const defs = schema?.$defs ?? {};
  const components = new Set(Object.keys(schema?.properties ?? {}));
  const componentRef = (s) => typeof s?.$ref === "string" && components.has(s.$ref.split("/").pop());
  const branches = (s) => [...(s?.anyOf ?? []), ...(s?.oneOf ?? [])];

  const takesComponent = (s) => Boolean(s) && (componentRef(s) || branches(s).some(takesComponent));
  const takesString = (s) => {
    if (!s || typeof s !== "object") return true;
    // An empty schema takes anything, a string included.
    if (!Object.keys(s).length) return true;
    if (s.type === "string" || (Array.isArray(s.type) && s.type.includes("string"))) return true;
    if (Array.isArray(s.enum) && s.enum.some((v) => typeof v === "string")) return true;
    if (typeof s.const === "string") return true;
    return branches(s).some(takesString);
  };
  // The items schema of the list a slot takes: the slot itself when it is a
  // list, else its one list-typed branch (the nested-list patch in library.js).
  const listItems = (s) => {
    if (!s) return null;
    if (s.type === "array") return s.items ?? null;
    for (const b of branches(s)) {
      const items = listItems(b);
      if (items) return items;
    }
    return null;
  };
  const params = (name) => (components.has(name) ? Object.values(defs[name]?.properties ?? {}) : null);
  return { takesComponent, takesString, listItems, params };
}

/**
 * Unquotes the statement names that stand where the schema wants a component.
 *
 * `schema` is the parser's schema (`library.toJSONSchema()`). Returns
 * `{ text, fixed }`; `text` is the input itself when nothing changed.
 */
export function repairQuotedRefs(text, schema) {
  if (!text || !text.includes('"')) return { text, fixed: 0 };
  const read = schemaReader(schema);
  const stmts = statements(scan(text));
  const names = new Set(stmts.map((s) => s.name).filter((name) => name !== "root"));
  const edits = [];

  // `slot` is the schema of the position the tokens fill, or null when unknown.
  // Each walker takes a token index and returns the index just past the value.
  const walk = (stmt) => {
    const tokens = stmt.tokens;
    const closers = { "(": ")", "[": "]", "{": "}" };

    const skipValue = (i) => {
      // One value: up to the next `,` or closing bracket at this depth.
      let depth = 0;
      while (i < tokens.length) {
        const t = tokens[i].t;
        if (t in closers) depth++;
        else if (t === ")" || t === "]" || t === "}") {
          if (depth === 0) return i;
          depth--;
        } else if (t === "," && depth === 0) return i;
        i++;
      }
      return i;
    };

    const consider = (token, slot) => {
      if (!slot || !token.closed || typeof token.v !== "string") return;
      if (!read.takesComponent(slot) || read.takesString(slot)) return;
      if (!names.has(token.v) || token.v === stmt.name) return;
      edits.push({ start: token.start, end: token.end, name: token.v });
    };

    const value = (i, slot) => {
      const token = tokens[i];
      if (!token) return i;
      const end = skipValue(i);
      // Only a value that is one token, or one call or list, is looked into.
      if (token.t === "str" && end === i + 1) {
        consider(token, slot);
        return end;
      }
      if (token.t === "[") {
        list(i, slot ? read.listItems(slot) : null);
        return end;
      }
      if (token.t === "id" && tokens[i + 1]?.t === "(") {
        call(i);
        return end;
      }
      // Anything else (an expression, an object) is left alone, but calls and
      // lists inside it are still walked, with no slot.
      for (let j = i; j < end; j++) {
        if (tokens[j].t === "id" && tokens[j + 1]?.t === "(") {
          j = call(j) - 1;
        }
      }
      return end;
    };

    const list = (i, itemSlot) => {
      // tokens[i] is `[`.
      let j = i + 1;
      while (j < tokens.length && tokens[j].t !== "]") {
        if (tokens[j].t === ",") {
          j++;
          continue;
        }
        const next = value(j, itemSlot);
        j = next > j ? next : j + 1;
      }
      return Math.min(j + 1, tokens.length);
    };

    const call = (i) => {
      // tokens[i] is the name, tokens[i + 1] is `(`.
      const params = read.params(tokens[i].v);
      let j = i + 2;
      let arg = 0;
      while (j < tokens.length && tokens[j].t !== ")") {
        if (tokens[j].t === ",") {
          arg++;
          j++;
          continue;
        }
        const next = value(j, params ? (params[arg] ?? null) : null);
        j = next > j ? next : j + 1;
      }
      return Math.min(j + 1, tokens.length);
    };

    value(0, null);
  };

  for (const stmt of stmts) walk(stmt);
  if (!edits.length) return { text, fixed: 0 };

  let out = "";
  let at = 0;
  for (const edit of edits.sort((a, b) => a.start - b.start)) {
    out += text.slice(at, edit.start) + edit.name;
    at = edit.end;
  }
  out += text.slice(at);
  return { text: out, fixed: edits.length };
}
