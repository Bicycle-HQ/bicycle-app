import { autoClose, createStreamingParser, split, tokenize } from "@openuidev/lang-core";
import { canvasIslandLibrary } from "./library.js";
import { layOutFlow, flowGeometryWarnings } from "./components/Flow.js";
import { figureIndex, litSets } from "./components/Loop.js";
import { figureKind } from "./components/Variants.js";
import { figureProps, figureTokens } from "./components/World.js";
import { flattenOnce } from "./components/args.js";
import { repairQuotedRefs } from "./quoted-refs.js";
import { repairFigureRefs } from "./figure-refs.js";

// The line a nested array earns itself. The author wrote `Flow([nodes], edges)`
// with an array name already inside brackets; the components unwrap one level
// so the island still draws, and this line is what tells the author it happened.
const nestedError = (name, field) => `${name}: ${field} was nested one level and has been flattened`;

// The parser validates against the library's JSON schema (@openuidev/lang-core@1.0.1):
//
//   declare function createStreamingParser(schema: LibraryJSONSchema, rootName?: string): StreamParser;
//   interface StreamParser { push(chunk, complete?): ParseResult; set(fullText, complete?): ParseResult; getResult(complete?): ParseResult; }
//
// `rootName` lets a document with no `root` statement enter at its first `Card`; the Renderer
// passes `library.root`, so this does too.
// The schema is `Library.toJSONSchema()`, not `.toSpec()` (a prompt spec). The library is ours
// (`src/library.js`); see CONTRACT.md section 8.
const schema = canvasIslandLibrary.toJSONSchema();

/**
 * The parser errors the host is told about. Warnings (`severity: "warning"`) are left out, since
 * those documents still render.
 * While a document streams, `no-root` is left out too: lang-core reports it for nearly every
 * partial text.
 */
export function errorMessages(errors, streaming = false) {
  return (errors ?? [])
    .filter((e) => e?.severity !== "warning" && !(streaming && e?.code === "no-root"))
    .map((e) => String(e?.message ?? e));
}

/**
 * The render errors a Flow finds in itself: an edge naming an unlisted node, and a box drawn
 * outside the figure. Laid out at the page's width.
 */
function flowErrors(root, maxWidth) {
  const errors = [];
  const walk = (node) => {
    if (!node || typeof node !== "object") return;
    if (Array.isArray(node)) return node.forEach(walk);
    if (node.type === "element" && node.typeName === "Flow") {
      const props = node.props ?? {};
      const flatNodes = flattenOnce(props.nodes);
      const flatEdges = flattenOnce(props.edges);
      const nodes = flatNodes.items.map((n) => n?.props ?? {});
      const edges = flatEdges.items.map((e) => e?.props ?? {});
      const flowName = node.statementId ?? "Flow";
      if (flatNodes.flattened) errors.push(nestedError(flowName, "nodes"));
      if (flatEdges.flattened) errors.push(nestedError(flowName, "edges"));
      if (nodes.length) {
        const groups = flattenOnce(props.groups).items.map((g) => g?.props ?? {});
        const laid = layOutFlow(nodes, edges, String(props.title ?? ""), { maxWidth, groups });
        for (const warning of [...laid.warnings, ...flowGeometryWarnings(laid)]) errors.push(`${flowName}: ${warning}`);
      }
      return;
    }
    if (node.type === "element") walk(Object.values(node.props ?? {}));
  };
  walk(root);
  return errors;
}

/**
 * The render errors a Loop finds in itself: a figure that is not exactly one Flow or Sequence,
 * fewer than two frames, and a frame lighting an unknown id.
 * The parser sees none of these. The lit-id check uses `litSets`, the player's own function.
 */
function loopErrors(root) {
  const errors = [];
  const walk = (node) => {
    if (!node || typeof node !== "object") return;
    if (Array.isArray(node)) return node.forEach(walk);
    if (node.type !== "element") return;
    if (node.typeName === "Loop") {
      const name = node.statementId ?? "Loop";
      const flatFigure = flattenOnce(node.props?.figure);
      const flatFrames = flattenOnce(node.props?.frames);
      if (flatFigure.flattened) errors.push(nestedError(name, "figure"));
      if (flatFrames.flattened) errors.push(nestedError(name, "frames"));
      const figures = flatFigure.items;
      const frames = flatFrames.items.map((f) => f?.props ?? {});
      const index = figures.length === 1 ? figureIndex(figures[0]) : null;
      if (!index) {
        const got = figures.length === 1 ? `a ${figures[0]?.typeName ?? "reference"}` : `${figures.length}`;
        errors.push(`${name}: a loop plays exactly one Flow or Sequence — got ${got}`);
      } else {
        if (frames.length < 2) errors.push(`${name}: a loop needs at least two frames — got ${frames.length}`);
        frames.forEach((frame, i) => {
          for (const unknown of litSets(frame, index).unknown) errors.push(`${name}: frame ${i + 1} — ${unknown}`);
        });
      }
    }
    Object.values(node.props ?? {}).forEach(walk);
  };
  walk(root);
  return errors;
}

/**
 * The render errors a Variants finds in itself: fewer than two states, more than four, a missing
 * name, or states of different kinds.
 * A state that is not a figure is reported once and left out of the same-kind check.
 */
function variantsErrors(root) {
  const errors = [];
  const walk = (node) => {
    if (!node || typeof node !== "object") return;
    if (Array.isArray(node)) return node.forEach(walk);
    if (node.type !== "element") return;
    if (node.typeName === "Variants") {
      const name = node.statementId ?? "Variants";
      const flatFigures = flattenOnce(node.props?.figures);
      if (flatFigures.flattened) errors.push(nestedError(name, "figures"));
      const figures = flatFigures.items;
      const names = node.props?.names ?? [];
      if (figures.length < 2) errors.push(`${name}: a switch needs two to four states — got ${figures.length}`);
      else if (figures.length > 4) errors.push(`${name}: a switch holds at most four states — got ${figures.length}`);
      if (names.length !== figures.length) {
        errors.push(`${name}: one name per state — got ${names.length} names for ${figures.length} states`);
      }
      const kinds = [];
      for (const figure of figures) {
        const kind = figureKind(figure);
        if (!kind) errors.push(`${name}: a state is a Flow, a Sequence, a Loop or an HTML string — got a ${figure?.typeName ?? "reference"}`);
        else if (!kinds.includes(kind)) kinds.push(kind);
      }
      if (kinds.length > 1) errors.push(`${name}: every state is the same kind of figure — got ${kinds.join(" and ")}`);
    }
    Object.values(node.props ?? {}).forEach(walk);
  };
  walk(root);
  return errors;
}

/**
 * The render errors a Reveal finds in itself: one choice, more than five, an `answer` not among the
 * choices, a `gated` array not of exactly one statement,
 * and more than MAX_REVEALS in the document (a union cannot count).
 */
/** The most Reveals one island may carry (the quiz in presentation skills). */
export const MAX_REVEALS = 5;

function revealErrors(root) {
  const errors = [];
  const reveals = [];
  const walk = (node) => {
    if (!node || typeof node !== "object") return;
    if (Array.isArray(node)) return node.forEach(walk);
    if (node.type !== "element") return;
    if (node.typeName === "Reveal") reveals.push(node);
    Object.values(node.props ?? {}).forEach(walk);
  };
  walk(root);

  for (const reveal of reveals) {
    const name = reveal.statementId ?? "Reveal";
    const choices = (reveal.props?.choices ?? []).map((c) => String(c ?? ""));
    const answer = String(reveal.props?.answer ?? "");
    const gated = reveal.props?.gated ?? [];
    if (choices.length < 2) errors.push(`${name}: a reveal offers two to four choices — got ${choices.length}`);
    else if (choices.length > 4) errors.push(`${name}: a reveal offers at most four choices — got ${choices.length}`);
    if (!choices.some((choice) => choice.trim() === answer.trim())) {
      errors.push(`${name}: the answer must be one of the choices — nothing offered says ${answer}`);
    }
    if (gated.length !== 1) errors.push(`${name}: a reveal gates exactly one statement — got ${gated.length}`);
  }
  // Presentation skills: a quiz may ask up to five Reveals in one island.
  if (reveals.length > MAX_REVEALS) {
    const name = reveals[MAX_REVEALS].statementId ?? "Reveal";
    errors.push(`${name}: an island carries at most ${MAX_REVEALS} Reveals — got ${reveals.length}`);
  }
  return errors;
}

/**
 * The render errors a World finds in itself: no inputs, no readouts, an empty `fn`, a `figure` not
 * of exactly one Flow or Sequence,
 * and a `{name}` token in the figure that no readout answers. The parser sees none of these.
 */
function worldErrors(root) {
  const errors = [];
  const walk = (node) => {
    if (!node || typeof node !== "object") return;
    if (Array.isArray(node)) return node.forEach(walk);
    if (node.type !== "element") return;
    if (node.typeName === "World") {
      const name = node.statementId ?? "World";
      const inputs = Array.isArray(node.props?.inputs) ? node.props.inputs : [];
      const readouts = Array.isArray(node.props?.readouts) ? node.props.readouts : [];
      const figures = Array.isArray(node.props?.figure) ? node.props.figure : [];
      const inputIDs = inputs.map((input) => String(input?.props?.id ?? ""));
      const readoutIDs = readouts.map((readout) => String(readout?.props?.id ?? ""));
      const duplicates = (ids) => ids.filter((id, index) => ids.indexOf(id) !== index);
      for (const id of new Set(duplicates(inputIDs))) errors.push(`${name}: duplicate input id ${id}`);
      for (const id of new Set(duplicates(readoutIDs))) errors.push(`${name}: duplicate readout id ${id}`);
      for (const id of inputIDs.filter((id) => !id)) errors.push(`${name}: an input needs a non-empty id`);
      for (const id of readoutIDs.filter((id) => !id)) errors.push(`${name}: a readout needs a non-empty id`);
      if (!inputs.length) errors.push(`${name}: a world needs at least one input — got ${inputs.length}`);
      if (!readouts.length) errors.push(`${name}: a world needs at least one readout — got ${readouts.length}`);
      if (!String(node.props?.fn ?? "").trim()) errors.push(`${name}: a world needs a function — its fn is empty`);
      const basis = String(node.props?.basis ?? "");
      const sources = (Array.isArray(node.props?.sources) ? node.props.sources : []).map((source) => String(source ?? "").trim()).filter(Boolean);
      const assumptions = (Array.isArray(node.props?.assumptions) ? node.props.assumptions : []).map((assumption) => String(assumption ?? "").trim()).filter(Boolean);
      const hasPhaseTwoMetadata = ["basis", "sources", "assumptions", "summary", "chart"].some((key) => node.props?.[key] !== undefined);
      if (hasPhaseTwoMetadata && !basis) errors.push(`${name}: phase-two World metadata requires a basis; omit all phase-two fields for a legacy World`);
      if (basis && !String(node.props?.summary ?? "").trim()) errors.push(`${name}: a phase-two World needs a non-empty summary`);
      if ((basis === "observed" || basis === "sourced") && !sources.length) errors.push(`${name}: basis ${basis} needs at least one source`);
      if (basis === "illustrative" && !assumptions.length) errors.push(`${name}: an illustrative scenario needs at least one assumption`);
      for (const input of inputs) {
        const props = input?.props ?? {};
        const id = String(props.id ?? "input");
        const numbers = [props.min, props.max, props.step, props.value];
        if (!numbers.every(Number.isFinite)) {
          errors.push(`${name}: input ${id} needs finite min, max, step, and value`);
        } else {
          if (props.min > props.max) errors.push(`${name}: input ${id} has min greater than max`);
          if (props.step <= 0) errors.push(`${name}: input ${id} needs a positive step`);
          if (props.value < props.min || props.value > props.max) {
            errors.push(`${name}: input ${id} has a default outside its range`);
          }
        }
      }
      if (figures.length) {
        const drawn = figures.length === 1 ? figureProps(figures[0], {}) : null;
        if (!drawn) {
          const got = figures.length === 1 ? `a ${figures[0]?.typeName ?? "reference"}` : `${figures.length}`;
          errors.push(`${name}: a world draws exactly one Flow or Sequence — got ${got}`);
        } else {
          const known = new Set(readouts.map((r) => String(r?.props?.id ?? "")));
          for (const token of figureTokens(figures[0])) {
            if (!known.has(token)) {
              errors.push(`${name}: the figure reads out {${token}}, which is not one of its readouts`);
            }
          }
        }
      }
      const chart = node.props?.chart;
      if (chart) {
        const chartProps = chart?.props ?? {};
        const inputID = String(chartProps.inputID ?? "");
        if (!inputIDs.includes(inputID)) errors.push(`${name}: chart input ${inputID || "(empty)"} is not one of its inputs`);
        const chartReadouts = (Array.isArray(chartProps.readoutIDs) ? chartProps.readoutIDs : []).map((id) => String(id ?? ""));
        if (!chartReadouts.length) errors.push(`${name}: a chart needs at least one readout`);
        for (const id of new Set(duplicates(chartReadouts))) errors.push(`${name}: duplicate chart readout id ${id}`);
        for (const id of chartReadouts) if (!readoutIDs.includes(id)) errors.push(`${name}: chart readout ${id} is not one of its readouts`);
      }
    }
    Object.values(node.props ?? {}).forEach(walk);
  };
  walk(root);
  return errors;
}

/**
 * The statement still streaming: the last statement while the stream runs, else null, by the
 * parser's own split. A resource-loading component waits on it (statement-gate.js).
 */
export function pendingStatement(text, streaming) {
  if (!streaming || !text.trim()) return null;
  try {
    const statements = split(tokenize(autoClose(text.trim()).text));
    return statements.at(-1)?.id ?? null;
  } catch {
    return null;
  }
}

// ParseResult.meta shape (lang-core dist/index.d.mts):
//   { incomplete: boolean, unresolved: string[], orphaned: string[],
//     statementCount: number, errors: ValidationError[] }
// ValidationError = { code, component, path, message, statementId? } — a
// human-readable string lives at `.message`, not the error object itself.
export function createDocumentState() {
  let text = "";
  const parser = createStreamingParser(schema, canvasIslandLibrary.root);

  return {
    // `preserveScroll`: true only for a non-streaming replace of a document that had content, so a
    // reader keeps their place; main.jsx does the `scrollTop` work.
    // `maxWidth` is the island's content width for the Flow checks, which run only on a finished
    // document.
    setDocument(next, streaming, { maxWidth } = {}) {
      const hadContent = text.length > 0;
      text = next;
      // `complete` once the stream has ended, as the Renderer passes it, so a
      // `$name` that is the last token of a finished document is declared.
      // Quoted statement names in component slots become references first
      // (quoted-refs.js). The Renderer is given the same repaired text
      // (`rendered`), so the check and the drawing read one document. A
      // journaled document comes through here like a streamed one.
      const repaired = repairQuotedRefs(text, schema);
      let result = parser.set(repaired.text, !streaming);
      // A Flow edge or Sequence message naming an unlisted node or lane is repaired here before any
      // model is asked (figure-refs.js). Finished documents only.
      let rendered = repaired.text;
      let localRepairs = [];
      if (!streaming) {
        const fixed = repairFigureRefs(rendered, result.root);
        if (fixed.repairs.length) {
          rendered = fixed.text;
          localRepairs = fixed.repairs;
          result = parser.set(rendered, true);
        }
      }
      const statementLike = /^[A-Za-z_][A-Za-z0-9_]*\s*=/;
      const skippedLines = text.split("\n").filter((l) => l.trim() && !statementLike.test(l));
      return {
        errors: [
          ...errorMessages(result.meta?.errors, streaming),
          ...(streaming
            ? []
            : [
                ...flowErrors(result.root, maxWidth),
                ...loopErrors(result.root),
                ...variantsErrors(result.root),
                ...revealErrors(result.root),
                ...worldErrors(result.root),
              ]),
        ],
        incomplete: Boolean(result.meta?.incomplete) || (streaming && !text.endsWith("\n") && !/\)\s*$/.test(text)),
        unresolved: result.meta?.unresolved ?? [],
        skippedLines,
        rendered,
        root: result.root,
        refsFixed: repaired.fixed,
        localRepairs,
        pending: pendingStatement(rendered, streaming),
        preserveScroll: !streaming && hadContent,
      };
    },
    getDocument() {
      return text;
    },
  };
}
