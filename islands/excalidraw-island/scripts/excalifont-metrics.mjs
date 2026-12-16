// Run with: node scripts/excalifont-metrics.mjs
//
// Writes Sources/Whiteboard/ExcalifontMetrics.swift: every character's advance width and kerning
// pairs, read from the woff2 files the island serves (public/fonts/Excalifont).
// ElementMapping sizes labels from that table, so the box the app reserves is the box Excalidraw
// draws in. Kerning matters: canvas `measureText` applies GPOS (EdgeLabelPlacementTests pins the
// widths).
// No dependencies: node:zlib decodes the woff2 brotli stream, and head, hhea, hmtx, cmap and GPOS
// are stored untransformed (the script throws otherwise).
import { readFileSync, readdirSync, writeFileSync } from "node:fs";
import { brotliDecompressSync } from "node:zlib";

const fontDir = new URL("../public/fonts/Excalifont/", import.meta.url);
const output = new URL("../../../Sources/Whiteboard/ExcalifontMetrics.swift", import.meta.url);

// WOFF2 §4.1 known-table tags, by flag index.
const TAGS = ["cmap", "head", "hhea", "hmtx", "maxp", "name", "OS/2", "post", "cvt ", "fpgm", "glyf", "loca", "prep",
  "CFF ", "VORG", "EBDT", "EBLC", "gasp", "hdmx", "kern", "LTSH", "PCLT", "VDMX", "vhea", "vmtx", "BASE", "GDEF",
  "GPOS", "GSUB", "EBSC", "JSTF", "MATH", "CBDT", "CBLC", "COLR", "CPAL", "SVG ", "sbix", "acnt", "avar", "bdat",
  "bloc", "bsln", "cvar", "fdsc", "feat", "fmtx", "fvar", "gvar", "hsty", "just", "lcar", "mort", "morx", "opbd",
  "prop", "trak", "Zapf", "Silf", "Glat", "Gloc", "Feat", "Sill"];

function uintBase128(bytes, cursor) {
  let value = 0;
  for (let i = 0; i < 5; i++) {
    const byte = bytes[cursor.at++];
    value = (value * 128) + (byte & 0x7f);
    if (!(byte & 0x80)) return value;
  }
  throw new Error("bad UIntBase128");
}

/** The sfnt tables of one woff2 file, as DataViews. */
function tablesOf(bytes) {
  const header = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const numTables = header.getUint16(12);
  const totalCompressedSize = header.getUint32(20);
  const cursor = { at: 48 };
  const directory = [];
  for (let i = 0; i < numTables; i++) {
    const flags = bytes[cursor.at++];
    const tag = (flags & 63) === 63
      ? String.fromCharCode(...bytes.subarray(cursor.at, (cursor.at += 4)))
      : TAGS[flags & 63];
    const transform = flags >> 6;
    let length = uintBase128(bytes, cursor);
    const transformed = (tag === "glyf" || tag === "loca") ? transform === 0 : transform !== 0;
    if (transformed) {
      if (["head", "hhea", "hmtx", "cmap", "GPOS"].includes(tag)) throw new Error(`${tag} is transformed`);
      length = uintBase128(bytes, cursor);
    }
    directory.push({ tag, length });
  }
  const data = brotliDecompressSync(bytes.subarray(cursor.at, cursor.at + totalCompressedSize));
  const tables = {};
  let offset = 0;
  for (const { tag, length } of directory) {
    tables[tag] = new DataView(data.buffer, data.byteOffset + offset, length);
    offset += length;
  }
  return tables;
}

function cmapOf(table) {
  const map = new Map();
  for (let i = 0; i < table.getUint16(2); i++) {
    const at = table.getUint32(4 + 8 * i + 4);
    const format = table.getUint16(at);
    if (format === 4) {
      const segX2 = table.getUint16(at + 6);
      const ends = at + 14, starts = ends + segX2 + 2, deltas = starts + segX2, rangeOffsets = deltas + segX2;
      for (let s = 0; s < segX2 / 2; s++) {
        const end = table.getUint16(ends + 2 * s), start = table.getUint16(starts + 2 * s);
        const delta = table.getInt16(deltas + 2 * s), rangeOffset = table.getUint16(rangeOffsets + 2 * s);
        for (let cp = start; cp <= end && cp !== 0xffff; cp++) {
          let glyph = rangeOffset === 0
            ? (cp + delta) & 0xffff
            : table.getUint16(rangeOffsets + 2 * s + rangeOffset + 2 * (cp - start));
          if (rangeOffset !== 0 && glyph !== 0) glyph = (glyph + delta) & 0xffff;
          if (glyph !== 0 && !map.has(cp)) map.set(cp, glyph);
        }
      }
    } else if (format === 12) {
      for (let g = 0; g < table.getUint32(at + 12); g++) {
        const start = table.getUint32(at + 16 + 12 * g), end = table.getUint32(at + 20 + 12 * g);
        const glyph = table.getUint32(at + 24 + 12 * g);
        for (let cp = start; cp <= end; cp++) if (!map.has(cp)) map.set(cp, glyph + cp - start);
      }
    }
  }
  return map;
}

function coverageOf(table, at) {
  const glyphs = [];
  const count = table.getUint16(at + 2);
  if (table.getUint16(at) === 1) {
    for (let i = 0; i < count; i++) glyphs.push(table.getUint16(at + 4 + 2 * i));
  } else {
    for (let i = 0; i < count; i++) {
      const start = table.getUint16(at + 4 + 6 * i), end = table.getUint16(at + 6 + 6 * i);
      for (let g = start; g <= end; g++) glyphs.push(g);
    }
  }
  return glyphs;
}

function classDefOf(table, at) {
  const classes = new Map();
  if (table.getUint16(at) === 1) {
    const start = table.getUint16(at + 2);
    for (let i = 0; i < table.getUint16(at + 4); i++) classes.set(start + i, table.getUint16(at + 6 + 2 * i));
  } else {
    for (let i = 0; i < table.getUint16(at + 2); i++) {
      const start = table.getUint16(at + 4 + 6 * i), end = table.getUint16(at + 6 + 6 * i);
      for (let g = start; g <= end; g++) classes.set(g, table.getUint16(at + 8 + 6 * i));
    }
  }
  return classes;
}

const valueRecordSize = (format) => 2 * [...format.toString(2)].filter((bit) => bit === "1").length;
// XAdvance is bit 2; XPlacement (bit 0) and YPlacement (bit 1) come first.
const xAdvance = (table, at, format) =>
  format & 4 ? table.getInt16(at + (format & 1 ? 2 : 0) + (format & 2 ? 2 : 0)) : 0;

/** "glyph1,glyph2" → x-advance adjustment, in font units, from the `kern` feature. */
function kerningOf(table, glyphs) {
  const total = new Map();
  if (!table) return total;
  const featureList = table.getUint16(6), lookupList = table.getUint16(8);
  const lookups = new Set();
  for (let i = 0; i < table.getUint16(featureList); i++) {
    const record = featureList + 2 + 6 * i;
    const tag = String.fromCharCode(...[0, 1, 2, 3].map((k) => table.getUint8(record + k)));
    if (tag !== "kern") continue;
    const feature = featureList + table.getUint16(record + 4);
    for (let k = 0; k < table.getUint16(feature + 2); k++) lookups.add(table.getUint16(feature + 4 + 2 * k));
  }
  for (const index of [...lookups].sort((a, b) => a - b)) {
    const lookup = lookupList + table.getUint16(lookupList + 2 + 2 * index);
    // Within one lookup the first subtable that applies to a pair wins;
    // separate lookups add up.
    const applied = new Map();
    for (let s = 0; s < table.getUint16(lookup + 4); s++) {
      let subtable = lookup + table.getUint16(lookup + 6 + 2 * s);
      let type = table.getUint16(lookup);
      if (type === 9) {
        type = table.getUint16(subtable + 2);
        subtable += table.getUint32(subtable + 4);
      }
      if (type !== 2) continue;
      const format = table.getUint16(subtable);
      const covered = coverageOf(table, subtable + table.getUint16(subtable + 2));
      const format1 = table.getUint16(subtable + 4), format2 = table.getUint16(subtable + 6);
      const size1 = valueRecordSize(format1), size2 = valueRecordSize(format2);
      if (format === 1) {
        for (let i = 0; i < table.getUint16(subtable + 8); i++) {
          const set = subtable + table.getUint16(subtable + 10 + 2 * i);
          for (let k = 0; k < table.getUint16(set); k++) {
            const record = set + 2 + k * (2 + size1 + size2);
            const key = `${covered[i]},${table.getUint16(record)}`;
            if (!applied.has(key)) applied.set(key, xAdvance(table, record + 2, format1));
          }
        }
      } else if (format === 2) {
        const classes1 = classDefOf(table, subtable + table.getUint16(subtable + 8));
        const classes2 = classDefOf(table, subtable + table.getUint16(subtable + 10));
        const class2Count = table.getUint16(subtable + 14);
        for (const first of covered) {
          const class1 = classes1.get(first) ?? 0;
          for (const second of glyphs) {
            const key = `${first},${second}`;
            if (applied.has(key)) continue;
            const record = subtable + 16 + (class1 * class2Count + (classes2.get(second) ?? 0)) * (size1 + size2);
            applied.set(key, xAdvance(table, record, format1));
          }
        }
      }
    }
    for (const [key, value] of applied) total.set(key, (total.get(key) ?? 0) + value);
  }
  return total;
}

// The font ships as unicode-range slices; a character is measured in the
// first slice (by file name) that maps it, and a kerning pair only within one
// slice — exactly as the browser shapes a run.
let unitsPerEm;
const advances = new Map();
const kerning = new Map();
for (const file of readdirSync(fontDir).filter((name) => name.endsWith(".woff2")).sort()) {
  const tables = tablesOf(readFileSync(new URL(file, fontDir)));
  const upem = tables.head.getUint16(18);
  if (unitsPerEm !== undefined && unitsPerEm !== upem) throw new Error(`${file}: unitsPerEm ${upem}`);
  unitsPerEm = upem;
  const metrics = tables.hhea.getUint16(34);
  const advanceOf = (glyph) => tables.hmtx.getUint16(4 * Math.min(glyph, metrics - 1));
  const cmap = cmapOf(tables.cmap);
  const owned = new Map();
  for (const [cp, glyph] of cmap) {
    if (advances.has(cp)) continue;
    advances.set(cp, advanceOf(glyph));
    if (!owned.has(glyph)) owned.set(glyph, []);
    owned.get(glyph).push(cp);
  }
  for (const [key, value] of kerningOf(tables.GPOS, [...owned.keys()])) {
    if (value === 0) continue;
    const [first, second] = key.split(",").map(Number);
    for (const a of owned.get(first) ?? []) {
      for (const b of owned.get(second) ?? []) kerning.set(`${a},${b}`, value);
    }
  }
}

const hex = (cp) => cp.toString(16);
const wrap = (entries) => {
  const lines = [];
  for (let i = 0; i < entries.length; i += 12) lines.push("    " + entries.slice(i, i + 12).join(" "));
  return lines.join("\n");
};
const advanceEntries = [...advances].sort(([a], [b]) => a - b).map(([cp, units]) => `${hex(cp)}:${units}`);
const kerningEntries = [...kerning]
  .map(([key, units]) => [...key.split(",").map(Number), units])
  .sort((x, y) => x[0] - y[0] || x[1] - y[1])
  .map(([a, b, units]) => `${hex(a)},${hex(b)}:${units}`);

writeFileSync(output, `// GENERATED by web/excalidraw-island/scripts/excalifont-metrics.mjs from the
// island's own Excalifont woff2 files. Do not edit; re-run the script.

/// Excalifont's horizontal metrics, in font units: \`advances\` is
/// "codepoint:advance" and \`kerning\` is "first,second:adjustment", both with
/// hex codepoints, space separated. \`ElementMapping.labelWidth\` reads them.
enum ExcalifontMetrics {
    static let unitsPerEm = ${unitsPerEm}

    static let advances = """
${wrap(advanceEntries)}
    """

    static let kerning = """
${wrap(kerningEntries)}
    """
}
`);
console.log(`wrote ${advances.size} advances and ${kerning.size} kerning pairs (unitsPerEm ${unitsPerEm})`);
