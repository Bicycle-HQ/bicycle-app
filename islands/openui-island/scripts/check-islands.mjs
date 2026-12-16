#!/usr/bin/env node
// Replays finished island documents through the page pipeline and reports what a person would see wrong.
//
//   node scripts/check-islands.mjs [--journal path] [--board id] [--island id] [--since ISO] [--latest]
//                                  [--json] [--keep dir] [file-or-dir…]
//
// With no files, documents come from the app's journal (read-only). Exit 0 always: this reports, it does not gate.
import { readFileSync, readdirSync, statSync, mkdirSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join, basename } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { checkDocument } from "../src/figure-checks.js";

const args = process.argv.slice(2);
const flag = (name) => args.includes(name);
const value = (name) => (args.includes(name) ? args[args.indexOf(name) + 1] : undefined);
const valued = new Set(["--journal", "--board", "--island", "--since", "--keep"]);
const paths = args.filter((a, i) => !a.startsWith("--") && !valued.has(args[i - 1]));

/** `{ label, board, island, revision, at, text }` for every input document. */
function fromFiles(list) {
  const files = list.flatMap((p) => (statSync(p).isDirectory()
    ? readdirSync(p).filter((f) => f.endsWith(".openui-lang")).map((f) => join(p, f))
    : [p]));
  return files.sort().map((file) => ({ label: basename(file), text: readFileSync(file, "utf8") }));
}

function fromJournal(path) {
  const db = new DatabaseSync(path, { readOnly: true });
  const since = value("--since") ? Date.parse(value("--since")) / 1000 - 978307200 : -Infinity;
  const board = value("--board")?.toUpperCase();
  const rows = db.prepare(
    "select id, at, boardID, cast(payload as text) as payload from events where kind = 'canvasObjectUpdated' order by id",
  ).all();
  const docs = [];
  for (const row of rows) {
    if (row.at < since || (board && row.boardID?.toUpperCase() !== board)) continue;
    let object;
    try {
      object = JSON.parse(JSON.parse(row.payload).canvasObjectUpdated._0.objectJSON);
    } catch {
      continue;
    }
    const text = object?.document?.text;
    if (object?.kind !== "island" || !text || object.document.status === "streaming") continue;
    if (value("--island") && !object.id.startsWith(value("--island"))) continue;
    docs.push({ label: `${object.id} rev ${object.revision}`, board: row.boardID, island: object.id, revision: object.revision, event: row.id, text });
  }
  db.close();
  if (!flag("--latest")) return docs;
  const last = new Map();
  for (const doc of docs) last.set(doc.island, doc);
  return [...last.values()];
}

const docs = paths.length
  ? fromFiles(paths)
  : fromJournal(value("--journal") ?? join(homedir(), ".canvas-mac", "journal.sqlite"));

const results = docs.map((doc) => {
  const { findings, repairs, components } = checkDocument(doc.text);
  const { text, ...rest } = doc;
  return { ...rest, components, repairs, findings };
});

if (value("--keep")) {
  mkdirSync(value("--keep"), { recursive: true });
  docs.forEach((doc, i) => {
    if (!results[i].findings.length) return;
    const name = doc.island ? `${doc.island}-rev${doc.revision}` : doc.label.replace(/\.openui-lang$/, "");
    writeFileSync(join(value("--keep"), `${name}.openui-lang`), doc.text);
  });
}

if (flag("--json")) {
  process.stdout.write(JSON.stringify(results, null, 2) + "\n");
} else {
  const counts = new Map();
  for (const r of results) {
    const deep = Object.entries(r.components).filter(([, k]) => k === "deep").map(([c]) => c);
    console.log(`${r.findings.length ? "✘" : "✔"} ${r.label}${deep.length ? `  deep: ${deep.join(", ")}` : "  render-only"}`);
    for (const line of r.repairs) console.log(`    repair  ${line}`);
    for (const f of r.findings) {
      console.log(`    ✘ ${f.check.padEnd(20)} ${f.figure}: ${f.message}`);
      counts.set(f.check, (counts.get(f.check) ?? 0) + 1);
    }
  }
  const failing = results.filter((r) => r.findings.length).length;
  console.log(`\n${results.length} documents, ${failing} with findings`);
  for (const [check, n] of [...counts].sort((a, b) => b[1] - a[1])) console.log(`  ${check}: ${n}`);
}
