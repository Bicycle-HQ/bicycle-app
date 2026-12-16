/**
 * Code rows on the whiteboard: one row element per line, `customData.role === "code-line"`. Makes
 * the rows read as code whatever font the host set,
 * and finds the full-width band of the current line. Pure; with no such role every function returns
 * its input.
 */

/** Excalidraw's `FONT_FAMILY.Cascadia`, the monospace face the island bundles (public/fonts/Cascadia). */
export const CODE_FONT = 3;
/** Space between a row's left edge and its text, in scene units. */
export const CODE_PAD = 8;
/**
 * Cascadia's advance width in em. At font size 20 a character is 12 px, matching
 * DrawPlanner.codeCharWidth; change them together.
 */
export const CODE_ADVANCE = 0.6;
/** The block frame's margin beyond its rows on each side, as the planner draws it (scene units). */
const BLOCK_MARGIN = 8;
/** A row's label is its number, two spaces, then the line (`DrawPlanner.codeRowLabel`). */
const NUMBERED = /^(\d+) {2}/;

export function isCodeLine(element) {
  return element?.customData?.role === "code-line";
}

/**
 * `elements` with every code row's text in the monospace face, aligned left at the container's left
 * edge plus `CODE_PAD`, resized to its longest line when its face changed.
 * Line numbers are right-aligned, so a block with two-digit numbers keeps its code in one column.
 * Long lines widen the block's rows and frame instead of clipping.
 * Unchanged elements come back as the same objects; with no code row the same array comes back.
 */
export function styleCodeRows(elements) {
  if (!Array.isArray(elements) || !elements.some(isCodeLine)) return elements;
  const byID = new Map(elements.map((el) => [el.id, el]));
  const blocks = measureBlocks(elements, byID);
  const styled = elements.map((el) => {
    if (el?.type !== "text") return el;
    const container = el.containerId ? byID.get(el.containerId) : null;
    if (!isCodeLine(el) && !isCodeLine(container)) return el;
    const patch = {};
    if (el.fontFamily !== CODE_FONT) {
      patch.fontFamily = CODE_FONT;
      const longest = Math.max(0, ...String(el.text ?? "").split("\n").map((line) => line.length));
      if (Number.isFinite(el.fontSize) && longest > 0) patch.width = Math.ceil(longest * el.fontSize * CODE_ADVANCE);
    }
    if (el.textAlign !== "left") patch.textAlign = "left";
    if (container) {
      if (el.verticalAlign !== "middle") patch.verticalAlign = "middle";
      const x = container.x + CODE_PAD + gutterShift(el, container, blocks);
      if (el.x !== x) patch.x = x;
      const y = container.y + (container.height - (patch.height ?? el.height)) / 2;
      if (Number.isFinite(y) && el.y !== y) patch.y = y;
    }
    return Object.keys(patch).length ? { ...el, ...patch } : el;
  });
  return growBlocks(styled, blocks);
}

/** The block a code row belongs to: its `customData.parent`, or "" when it names none. */
function blockOf(row) {
  const parent = row?.customData?.parent;
  return typeof parent === "string" ? parent : "";
}

/** The text of a code row's bound label (or of the row itself when it is the text). */
function labelsOf(elements, byID) {
  const labels = new Map();
  for (const el of elements) {
    if (el?.type !== "text") continue;
    const container = el.containerId ? byID.get(el.containerId) : null;
    if (isCodeLine(container)) labels.set(container.id, el);
    else if (isCodeLine(el)) labels.set(el.id, el);
  }
  return labels;
}

/**
 * Per code block: the widest line number (in digits) and the row width its
 * longest line needs. A text's advance is its `fontSize` times CODE_ADVANCE.
 */
function measureBlocks(elements, byID) {
  const blocks = new Map();
  const labels = labelsOf(elements, byID);
  for (const el of elements) {
    if (!isCodeLine(el) || el.type === "text" || el.containerId || el.isDeleted) continue;
    const label = labels.get(el.id);
    if (!label) continue;
    const key = blockOf(el);
    const block = blocks.get(key) ?? { digits: 0, rows: [] };
    const lines = String(label.text ?? "").split("\n");
    const longest = Math.max(0, ...lines.map((line) => line.length));
    const number = NUMBERED.exec(lines[0] ?? "");
    if (number) block.digits = Math.max(block.digits, number[1].length);
    block.rows.push({ row: el, label, longest, digits: number ? number[1].length : 0 });
    blocks.set(key, block);
  }
  for (const block of blocks.values()) {
    block.need = 0;
    for (const entry of block.rows) {
      const advance = (Number.isFinite(entry.label.fontSize) ? entry.label.fontSize : 20) * CODE_ADVANCE;
      entry.advance = advance;
      const shift = entry.digits ? (block.digits - entry.digits) * advance : 0;
      block.need = Math.max(block.need, CODE_PAD + shift + entry.longest * advance + CODE_PAD);
    }
  }
  return blocks;
}

/** How far right a one-digit row's text sits so its code lines up with the two-digit rows (scene units). */
function gutterShift(text, container, blocks) {
  const block = blocks.get(blockOf(container));
  const entry = block?.rows.find((r) => r.row.id === container.id);
  if (!entry || !entry.digits || entry.digits >= block.digits) return 0;
  return (block.digits - entry.digits) * entry.advance;
}

/**
 * Rows narrower than the line they hold are widened, all of a block's rows to
 * the same width, and the block's frame (the element named by the rows'
 * `customData.parent`) by the same amount. Nothing changes when every line fits.
 */
function growBlocks(elements, blocks) {
  const grow = new Map();
  for (const [key, block] of blocks) {
    const widest = Math.max(...block.rows.map((r) => r.row.width));
    const delta = Math.ceil(block.need - widest);
    if (delta > 0) grow.set(key, delta);
  }
  if (!grow.size) return elements;
  return elements.map((el) => {
    if (el?.isDeleted || el?.type === "text") return el;
    if (isCodeLine(el) && !el.containerId && grow.has(blockOf(el))) {
      const block = blocks.get(blockOf(el));
      const widest = Math.max(...block.rows.map((r) => r.row.width));
      return { ...el, width: Math.max(el.width, widest) + grow.get(blockOf(el)) };
    }
    const delta = grow.get(el?.customData?.id) ?? grow.get(el?.id);
    if (delta && el.customData?.role === "code-block") return { ...el, width: el.width + delta };
    return el;
  });
}

/**
 * The screen box of the current-line band: the row's own box, widened to the
 * full width of the code block it belongs to (every row rectangle that shares
 * its `customData.parent`, or all rows when none names one), so a short line
 * still lights the whole row. `box` is the row's `{ left, top, width, height }`
 * in window pixels, `row` the row's element (a bound text names its container
 * instead). Unusable geometry returns the box unchanged.
 */
export function codeBandBox(box, row, elements) {
  if (!isCodeLine(row) || !(row.width > 0) || !(box?.width > 0)) return box;
  const parent = row.customData?.parent ?? null;
  const rows = (elements ?? []).filter(
    (el) => isCodeLine(el) && !el.isDeleted && !el.containerId && el.type !== "text"
      && (el.customData?.parent ?? null) === parent,
  );
  if (!rows.length) return box;
  const scale = box.width / row.width;
  const minX = Math.min(row.x, ...rows.map((el) => el.x));
  const maxX = Math.max(row.x + row.width, ...rows.map((el) => el.x + el.width));
  const left = box.left + (minX - row.x) * scale;
  const width = (maxX - minX) * scale;
  return Number.isFinite(left) && Number.isFinite(width) ? { ...box, left, width } : box;
}
