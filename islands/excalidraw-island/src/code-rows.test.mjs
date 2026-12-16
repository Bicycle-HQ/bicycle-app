// Run with: node --test src/code-rows.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { styleCodeRows, codeBandBox, CODE_FONT, CODE_PAD } from "./code-rows.js";

const row = (id, y, extra = {}) => ({ id, type: "rectangle", x: 100, y, width: 400, height: 30, customData: { role: "code-line", parent: "code" }, ...extra });
const text = (id, containerId, txt, extra = {}) => ({ id, type: "text", containerId, x: 280, y: 0, width: 40, height: 20, fontSize: 16, fontFamily: 5, textAlign: "center", verticalAlign: "top", text: txt, ...extra });

test("no code row: the same array comes back untouched", () => {
  const els = [{ id: "a", type: "rectangle" }, text("t", "a", "hi")];
  assert.equal(styleCodeRows(els), els);
});

test("a text bound to a code row becomes monospace, left-aligned at the row's left edge", () => {
  const els = [row("r1", 10), text("t1", "r1", "for i in xs:")];
  const [, t] = styleCodeRows(els);
  assert.equal(t.fontFamily, CODE_FONT);
  assert.equal(t.textAlign, "left");
  assert.equal(t.verticalAlign, "middle");
  assert.equal(t.x, 100 + CODE_PAD);
  assert.equal(t.y, 10 + (30 - 20) / 2);
  assert.equal(t.width, Math.ceil("for i in xs:".length * 16 * 0.6));
});

test("a text element with the role itself is styled; other text is left alone", () => {
  const els = [text("t1", null, "x = 1", { customData: { role: "code-line" } }), text("other", null, "note")];
  const out = styleCodeRows(els);
  assert.equal(out[0].fontFamily, CODE_FONT);
  assert.equal(out[0].textAlign, "left");
  assert.equal(out[1], els[1]);
});

test("a row already styled comes back as the same object", () => {
  const els = [row("r1", 10), text("t1", "r1", "ok", { fontFamily: CODE_FONT, textAlign: "left", verticalAlign: "middle", x: 100 + CODE_PAD, y: 15 })];
  const out = styleCodeRows(els);
  assert.equal(out[1], els[1]);
});

test("the band spans the whole code block, keeping the row's own height and place", () => {
  const rows = [row("r1", 0), row("r2", 30, { x: 100, width: 600 }), row("r3", 60)];
  // Row r1 is drawn at 2x zoom, 50px in from the window's left edge.
  const box = { left: 50, top: 0, width: 800, height: 60, id: "r1" };
  const band = codeBandBox(box, rows[0], rows);
  assert.equal(band.left, 50);
  assert.equal(band.width, 1200);
  assert.equal(band.top, 0);
  assert.equal(band.height, 60);
});

test("the band ignores other blocks and bound text, and returns the box when geometry is unusable", () => {
  const rows = [row("r1", 0), row("other", 0, { x: 900, customData: { role: "code-line", parent: "elsewhere" } }), text("t", "r1", "x")];
  const box = { left: 0, top: 0, width: 400, height: 30 };
  assert.equal(codeBandBox(box, rows[0], rows).width, 400);
  assert.equal(codeBandBox(box, { id: "plain" }, rows), box);
  assert.equal(codeBandBox({ left: 0, top: 0, width: 0, height: 0 }, rows[0], rows).width, 0);
});
