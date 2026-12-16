/**
 * Read-along: while the voice says a sentence written on this island, the written words get a soft
 * tint.
 * The host matches the sentence to a block (`ReadAlongMatcher`) and calls `islandAPI.readAlong({
 * blockID, text })`. The page tints that range,
 * or the whole block when the range is not found or the CSS Custom Highlight API is missing.
 * `islandAPI.clearReadAlong()` removes it.
 * One at a time; sentence level only.
 */

/** The name of the CSS highlight (`::highlight(cm-read-along)` in index.css). */
export const READ_ALONG_HIGHLIGHT = "cm-read-along";
/** The class a whole block gets when the range cannot be marked. */
export const READ_ALONG_CLASS = "cm-read-along-block";

/** True for a letter or a digit in any script. */
function isWordChar(ch) {
  return /[\p{L}\p{N}]/u.test(ch);
}

/** Lower-case letters and digits only: the form both sides are compared in. */
export function compact(text) {
  let out = "";
  for (const ch of String(text ?? "").toLowerCase()) if (isWordChar(ch)) out += ch;
  return out;
}

/**
 * Finds `text` inside the text nodes of `root`, compared in `compact` form,
 * so markdown marks, punctuation and spacing do not matter. Returns
 * `{ startNode, startOffset, endNode, endOffset }` or null.
 * `textNodes` lists the text nodes of `root` in document order; it is a
 * parameter so a test without a DOM can pass plain `{ data }` objects.
 */
export function findCompactRange(textNodes, text) {
  const target = compact(text);
  if (!target) return null;
  let flat = "";
  const at = [];
  for (const node of textNodes) {
    const data = String(node?.data ?? "");
    let offset = 0;
    for (const ch of data) {
      const lower = ch.toLowerCase();
      for (const piece of lower) {
        if (isWordChar(piece)) {
          flat += piece;
          at.push({ node, offset });
        }
      }
      offset += ch.length;
    }
  }
  const index = flat.indexOf(target);
  if (index < 0) return null;
  const first = at[index];
  const last = at[index + target.length - 1];
  if (!first || !last) return null;
  const lastChar = String(last.node.data).codePointAt(last.offset) ?? 0;
  return {
    startNode: first.node,
    startOffset: first.offset,
    endNode: last.node,
    endOffset: last.offset + (lastChar > 0xffff ? 2 : 1),
  };
}

/**
 * @param {object} deps
 * @param {(blockID: string) => any} deps.findBlock  the rendered block, or null
 * @param {any} deps.doc  the document (for ranges and the tree walker)
 * @param {any} deps.win  the window (for `CSS.highlights` and `Highlight`)
 * @param {(text: string) => void} deps.log  one debug line to the host
 */
export function createReadAlong({ findBlock, doc, win, log }) {
  let litBlock = null;
  let usedHighlight = false;

  function textNodesOf(root) {
    const nodes = [];
    if (!doc?.createTreeWalker || !root) return nodes;
    const walker = doc.createTreeWalker(root, 4 /* NodeFilter.SHOW_TEXT */);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) nodes.push(node);
    return nodes;
  }

  function clear() {
    const had = Boolean(litBlock) || usedHighlight;
    if (usedHighlight) win?.CSS?.highlights?.delete?.(READ_ALONG_HIGHLIGHT);
    litBlock?.classList?.remove?.(READ_ALONG_CLASS);
    litBlock = null;
    usedHighlight = false;
    return had;
  }

  function bringIntoView(element) {
    const rect = element?.getBoundingClientRect?.();
    const height = win?.innerHeight || 0;
    if (!rect || !height) return;
    // Only when it is off screen: the person may be reading elsewhere, and
    // a tint already in view needs no scroll.
    if (rect.bottom > 0 && rect.top < height) return;
    const reduce = win?.matchMedia?.("(prefers-reduced-motion: reduce)").matches ?? false;
    element.scrollIntoView?.({ behavior: reduce ? "auto" : "smooth", block: "nearest" });
  }

  return {
    /** `{ blockID, text }`. True when something on the page got the tint. */
    highlight(request) {
      clear();
      const blockID = typeof request?.blockID === "string" ? request.blockID : "";
      const block = blockID ? findBlock(blockID) : null;
      if (!block) {
        log(`read-along page block=${blockID || "none"} found=false`);
        return false;
      }
      const highlights = win?.CSS?.highlights;
      const Highlight = win?.Highlight;
      const text = typeof request?.text === "string" ? request.text : "";
      if (text && highlights && typeof Highlight === "function" && doc?.createRange) {
        const found = findCompactRange(textNodesOf(block), text);
        if (found) {
          const range = doc.createRange();
          range.setStart(found.startNode, found.startOffset);
          range.setEnd(found.endNode, found.endOffset);
          highlights.set(READ_ALONG_HIGHLIGHT, new Highlight(range));
          usedHighlight = true;
          bringIntoView(found.startNode.parentElement ?? block);
          log(`read-along page block=${blockID} mark=range`);
          return true;
        }
      }
      block.classList?.add?.(READ_ALONG_CLASS);
      litBlock = block;
      bringIntoView(block);
      log(`read-along page block=${blockID} mark=block`);
      return true;
    },
    /** True when a tint was on the page. */
    clear() {
      const had = clear();
      if (had) log("read-along page cleared");
      return had;
    },
  };
}
