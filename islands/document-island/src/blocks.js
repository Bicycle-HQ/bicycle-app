// Pure helpers for the document's block list. A block is one top-level editor
// node: {id, kind, markdown}. Its markdown never holds a blank line.

export const BLOCK_KINDS = ["heading", "paragraph", "list", "table", "image"];

/** "b-" followed by 8 lowercase base-36 characters. */
export function newBlockId(random = Math.random) {
  let s = "";
  for (let i = 0; i < 8; i++) s += Math.floor(random() * 36).toString(36);
  return "b-" + s;
}

/** The block kind, read from the first line of its markdown. */
export function kindOfMarkdown(markdown) {
  const first = (markdown ?? "").trimStart().split("\n")[0];
  if (/^#{1,6}\s/.test(first)) return "heading";
  if (/^(\s*[-*+]\s|\s*\d+\.\s)/.test(first)) return "list";
  if (/^\|.*\|\s*$/.test(first)) return "table";
  if (/^!\[[^\]]*\]\(.+\)\s*$/.test(first)) return "image";
  return "paragraph";
}

/** Trims the markdown and collapses blank lines to single newlines. */
export function normaliseBlockMarkdown(markdown) {
  return (markdown ?? "").trim().replace(/\n\s*\n+/g, "\n");
}

/** The whole document as markdown: blocks joined by one blank line. */
export function documentMarkdown(blocks) {
  return blocks.map(b => b.markdown).join("\n\n");
}

/** Ids in `after` whose markdown or kind differ from `before`, plus ids added. */
export function changedIds(before, after) {
  const old = new Map(before.map(b => [b.id, b]));
  return after
    .filter(b => {
      const o = old.get(b.id);
      return !o || o.markdown !== b.markdown || o.kind !== b.kind;
    })
    .map(b => b.id);
}
