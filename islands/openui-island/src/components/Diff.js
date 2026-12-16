import React from "react";
import { defineComponent } from "@openuidev/react-lang";
import { z } from "zod/v4";
import { tipProps } from "../tooltip.js";
import { flattenOnce } from "./args.js";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite and by bare `node` alike.
const h = React.createElement;

const HUNK_HEADER = /^@@\s*-(\d+)(?:,\d+)?\s+\+(\d+)(?:,\d+)?\s*@@/;

/**
 * Split a unified-diff hunk into rows, carrying the two line counters seeded
 * by the `@@ -old,n +new,m @@` header. A hunk with no header still renders —
 * the gutters just stay blank rather than lying about line numbers.
 */
export function parseHunk(hunk) {
  const lines = String(hunk ?? "").split("\n");
  // A trailing newline is punctuation, not an empty context line.
  if (lines.length > 1 && lines[lines.length - 1] === "") lines.pop();

  let oldNo = null;
  let newNo = null;
  const rows = [];
  const num = (n) => (n == null ? "" : String(n));

  for (const text of lines) {
    if (text.startsWith("@@")) {
      const m = HUNK_HEADER.exec(text);
      oldNo = m ? Number(m[1]) : null;
      newNo = m ? Number(m[2]) : null;
      rows.push({ kind: "meta", old: "", new: "", text });
    } else if (text.startsWith("+")) {
      rows.push({ kind: "add", old: "", new: num(newNo), text });
      if (newNo != null) newNo += 1;
    } else if (text.startsWith("-")) {
      rows.push({ kind: "del", old: num(oldNo), new: "", text });
      if (oldNo != null) oldNo += 1;
    } else if (text.startsWith("\\")) {
      // "\ No newline at end of file" — a note about the hunk, not a line of it.
      rows.push({ kind: "meta", old: "", new: "", text });
    } else {
      rows.push({ kind: "ctx", old: num(oldNo), new: num(newNo), text });
      if (oldNo != null) oldNo += 1;
      if (newNo != null) newNo += 1;
    }
  }
  return rows;
}

/** The colour each severity takes: the same tones TaggedItem and FlowNode use. */
export const SEVERITY_TONE = { high: "warning", med: "accent", low: "neutral" };

/**
 * One review finding, pinned to a line of the hunk's new file.
 *
 * `line` is a new-file line number. `rung` is 1 to 5. `claim` is the short
 * text the chip shows on hover and focus. `failure` is a concrete scenario in
 * which the code fails, and `fix` says what to change. Both are shown in the
 * finding's detail under the hunk. A DiffFinding is never drawn on its own;
 * it is listed in Diff.
 */
export const DiffFinding = defineComponent({
  name: "DiffFinding",
  props: z.object({
    line: z.number(),
    severity: z.enum(["high", "med", "low"]),
    rung: z.number(),
    claim: z.string(),
    failure: z.string().optional(),
    fix: z.string().optional(),
  }),
  description:
    "One review finding on a Diff, at a new-file line number. severity is high, med or low; rung is 1-5; claim is the short text shown on the chip; failure is a concrete scenario where the code fails; fix says what to change. Never used on its own — list it in Diff's findings.",
  component: () => null,
});

/** A finding's props, cleaned: a whole line number, a known severity, a rung from 1 to 5. */
export function normaliseFinding(raw, i = 0) {
  const p = raw?.props ?? raw ?? {};
  const severity = SEVERITY_TONE[p.severity] ? p.severity : "low";
  const rung = Math.min(5, Math.max(1, Math.round(Number(p.rung) || 1)));
  return {
    key: `f${i + 1}`,
    line: Math.floor(Number(p.line) || 0),
    severity,
    tone: SEVERITY_TONE[severity],
    rung,
    claim: String(p.claim ?? ""),
    failure: String(p.failure ?? ""),
    fix: String(p.fix ?? ""),
  };
}

/**
 * The hunk's rows paired for a side-by-side view. A context line sits on both
 * sides. A run of deleted lines followed by a run of added lines is paired
 * row by row, and the shorter run is padded with empty cells. A meta row
 * (`@@ …` or `\ No newline`) spans both sides.
 */
export function splitRows(rows) {
  const out = [];
  let dels = [];
  let adds = [];
  const flush = () => {
    const n = Math.max(dels.length, adds.length);
    for (let i = 0; i < n; i += 1) out.push({ kind: "pair", left: dels[i] ?? null, right: adds[i] ?? null });
    dels = [];
    adds = [];
  };
  for (const row of rows) {
    if (row.kind === "del") {
      if (adds.length) flush();
      dels.push(row);
    } else if (row.kind === "add") {
      adds.push(row);
    } else {
      flush();
      if (row.kind === "meta") out.push({ kind: "meta", text: row.text });
      else out.push({ kind: "pair", left: row, right: row });
    }
  }
  flush();
  return out;
}

const kindOf = (row) => (row ? row.kind : "empty");

const numberCell = (row, side, key) =>
  h("span", { key, className: `cm-diff-n cm-diff-${kindOf(row)}`, "aria-hidden": "true" }, row ? row[side] : "");

// A zero-width space keeps an empty line's tint band its full height.
const textCell = (row, key) =>
  h("span", { key, className: `cm-diff-t cm-diff-${kindOf(row)}` }, !row || row.text === "" ? "​" : row.text);

/** The gutter cell for one new-file line: one chip per finding at that line. */
function markCell(findingsAt, row, key, onChip) {
  const list = row && row.new !== "" ? findingsAt.get(Number(row.new)) ?? [] : [];
  return h(
    "span",
    { key, className: `cm-diff-mark cm-diff-${kindOf(row)}` },
    list.map((f) =>
      h(
        "button",
        {
          key: f.key,
          type: "button",
          className: `cm-diff-chip cm-diff-chip-${f.tone}`,
          "data-severity": f.severity,
          ...tipProps(f.claim),
          "aria-label": `${f.severity} severity, rung ${f.rung}, line ${f.line}: ${f.claim}`,
          onClick: (event) => {
            event?.preventDefault?.();
            onChip?.(f.key);
          },
        },
        `rung ${f.rung}`,
      ),
    ),
  );
}

export const Diff = defineComponent({
  name: "Diff",
  props: z.object({
    file: z.string(),
    note: z.string(),
    hunk: z.string(),
    open: z.boolean().optional(),
    findings: z.array(DiffFinding.ref).optional(),
    mode: z.enum(["unified", "split"]).optional(),
  }),
  description:
    'One unified-diff hunk (lines starting @@, +, - or a space) in a collapsible block, headed by the file name and one line saying why the hunk matters. Use it when reviewing a change instead of pasting the diff into a CodeBlock. findings (optional) is a list of DiffFinding statements; each is drawn as a chip in the gutter at its new-file line, and its failure and fix are listed under the hunk. mode (optional) is "unified" (the default) or "split" (old file left, new file right); split falls back to unified when the island is narrower than 640 px.',
  component: ({ props, statementId }) => {
    const rows = React.useMemo(() => parseHunk(props.hunk), [props.hunk]);
    const findings = React.useMemo(
      () => flattenOnce(props.findings).items.map((f, i) => normaliseFinding(f, i)),
      [props.findings],
    );
    const findingsAt = React.useMemo(() => {
      const map = new Map();
      for (const f of findings) map.set(f.line, [...(map.get(f.line) ?? []), f]);
      return map;
    }, [findings]);
    const [openFinding, setOpenFinding] = React.useState(null);
    const shownLines = new Set(rows.filter((r) => r.new !== "").map((r) => Number(r.new)));
    const split = props.mode === "split";
    const hasMarks = findings.length > 0;
    const idFor = (key) => `${statementId ?? "diff"}-${key}`;

    // A chip press opens that finding's detail under the hunk and brings it
    // into view.
    const onChip = (key) => {
      setOpenFinding(key);
      if (typeof document === "undefined") return;
      const el = document.getElementById(idFor(key));
      const reduce = window.matchMedia?.("(prefers-reduced-motion: reduce)").matches ?? false;
      el?.scrollIntoView?.({ block: "nearest", behavior: reduce ? "auto" : "smooth" });
    };

    const unified = h(
      "div",
      { className: `cm-diff-code${hasMarks ? " has-marks" : ""}${split ? " cm-diff-unified-fallback" : ""}` },
      rows.map((row, i) =>
        h(
          React.Fragment,
          { key: i },
          numberCell(row, "old", "o"),
          numberCell(row, "new", "n"),
          hasMarks ? markCell(findingsAt, row, "m", onChip) : null,
          textCell(row, "t"),
        ),
      ),
    );

    // Split mode draws both views. The stylesheet shows the side-by-side one
    // when `.cm-diff-body` is at least 640 px wide and the unified one when
    // it is narrower (a container query), so a narrow island stays readable.
    const sideBySide = split
      ? h(
          "div",
          { className: `cm-diff-split${hasMarks ? " has-marks" : ""}` },
          splitRows(rows).map((pair, i) =>
            pair.kind === "meta"
              ? h("span", { key: i, className: "cm-diff-t cm-diff-meta cm-diff-span" }, pair.text)
              : h(
                  React.Fragment,
                  { key: i },
                  numberCell(pair.left, "old", "lo"),
                  textCell(pair.left, "lt"),
                  hasMarks ? markCell(findingsAt, pair.right, "m", onChip) : null,
                  numberCell(pair.right, "new", "rn"),
                  textCell(pair.right, "rt"),
                ),
          ),
        )
      : null;

    const details = hasMarks
      ? h(
          "ol",
          { className: "cm-diff-findings" },
          findings.map((f) =>
            h(
              "li",
              { key: f.key, id: idFor(f.key), className: "cm-diff-finding" },
              h(
                "details",
                {
                  open: openFinding === f.key,
                  onToggle: (event) => {
                    const isOpen = event?.currentTarget?.open;
                    if (isOpen) setOpenFinding(f.key);
                    else if (openFinding === f.key) setOpenFinding(null);
                  },
                },
                h(
                  "summary",
                  { className: "cm-diff-finding-summary" },
                  h("span", { className: `cm-diff-chip cm-diff-chip-${f.tone}`, "aria-hidden": "true" }, `rung ${f.rung}`),
                  h(
                    "span",
                    { className: "cm-diff-finding-line" },
                    shownLines.has(f.line) ? `line ${f.line}` : `line ${f.line} (not in this hunk)`,
                  ),
                  h("span", { className: "cm-diff-finding-claim" }, f.claim),
                ),
                f.failure
                  ? h("p", { className: "cm-diff-finding-text" }, h("strong", null, "Fails when: "), f.failure)
                  : null,
                f.fix ? h("p", { className: "cm-diff-finding-text" }, h("strong", null, "Fix: "), f.fix) : null,
              ),
            ),
          ),
        )
      : null;

    // <details>/<summary> is the whole collapse mechanism: it is keyboard
    // operable, screen-reader labelled and correct while streaming.
    return h(
      "details",
      {
        className: `cm-diff${split ? " cm-diff-mode-split" : ""}`,
        open: props.open === true,
        "data-block-id": statementId,
      },
      h(
        "summary",
        { className: "cm-diff-summary" },
        h("span", { className: "cm-diff-file" }, String(props.file ?? "")),
        h("span", { className: "cm-diff-note" }, String(props.note ?? "")),
        hasMarks
          ? h("span", { className: "cm-diff-count" }, `${findings.length} finding${findings.length === 1 ? "" : "s"}`)
          : null,
      ),
      h("div", { className: "cm-diff-body" }, sideBySide, unified),
      details,
    );
  },
});
