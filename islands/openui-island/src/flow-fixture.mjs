import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import { createStreamingParser } from "@openuidev/lang-core";
import { canvasIslandLibrary } from "./library.js";

// The cyclic-flow fixture document and a reader for its Flow, shared by the flow tests. Not itself
// a test file.

const __dirname = dirname(fileURLToPath(import.meta.url));
export const CYCLIC_DOC = readFileSync(join(__dirname, "..", "fixtures", "voi133-cyclic-flow.openui-lang"), "utf8");

/** The first Flow in a document, as the plain props `layOutFlow` takes. */
export function flowOf(doc) {
  const parser = createStreamingParser(canvasIslandLibrary.toJSONSchema());
  const result = parser.set(doc);
  let found = null;
  const walk = (node) => {
    if (found || !node || typeof node !== "object") return;
    if (Array.isArray(node)) return node.forEach(walk);
    if (node.type === "element" && node.typeName === "Flow") {
      found = {
        nodes: node.props.nodes.map((n) => n.props),
        edges: node.props.edges.map((e) => e.props),
        title: node.props.title ?? "",
      };
      return;
    }
    Object.values(node.props ?? {}).forEach(walk);
  };
  walk(result.root);
  return found;
}
