import React from "react";
import { defineComponent, useTriggerAction } from "@openuidev/react-lang";
import { z } from "zod/v4";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;

/*
 * Evidence: the files and lines a block was read from, as one muted line of short names with the
 * full path in each tooltip.
 * A click posts the island action `open_evidence` with `{ path }`; the host resolves it against the
 * board's directory, refuses anything outside, and opens the file. It never becomes a turn.
 */

export const OPEN_EVIDENCE = "open_evidence";

/**
 * `Sources/App/Loader.swift:40-58` → `Loader.swift:40-58`: the last path
 * segment, keeping a `:line` or `:a-b` suffix.
 */
export function shortName(path) {
  const s = String(path ?? "").trim();
  if (!s) return "";
  if (/^https?:\/\//i.test(s)) {
    const web = webName(s);
    if (web) return web;
  }
  // A path with a line break has no match; keep the whole string then.
  const match = s.match(/^(.*?)(:\d+(?:-\d+)?)?$/);
  const base = (match ? match[1] : s).replace(/\/+$/, "");
  const segment = base.split("/").pop() || base;
  return segment + (match?.[2] ?? "");
}

/**
 * `https://linear.app/team/issue/VOI-284/glass-cards` → `linear.app · VOI-284`:
 * the host without `www.`, then the first ticket-like segment, else the
 * number after `pull` or `issues`, else the first three hyphen-words of the
 * last segment. The full URL stays the click target and the tooltip.
 */
function webName(s) {
  let url;
  try {
    url = new URL(s);
  } catch {
    return "";
  }
  const host = url.hostname.replace(/^www\./i, "");
  if (!host) return "";
  const segments = url.pathname.split("/").filter(Boolean).map((segment) => {
    try {
      return decodeURIComponent(segment);
    } catch {
      return segment;
    }
  });
  let id = "";
  for (const segment of segments) {
    const ticket = segment.match(/[A-Z]+-\d+/);
    if (ticket) {
      id = ticket[0];
      break;
    }
  }
  if (!id) {
    for (let i = 0; i + 1 < segments.length; i++) {
      if (/^(pull|pulls|issues)$/i.test(segments[i]) && /^#?\d+$/.test(segments[i + 1])) {
        id = "#" + segments[i + 1].replace(/^#/, "");
        break;
      }
    }
  }
  if (!id && segments.length) {
    id = segments[segments.length - 1].split("-").filter(Boolean).slice(0, 3).join("-");
  }
  return id ? `${host} · ${id}` : host;
}

/** One entry per distinct short name, first occurrence kept, blanks dropped. */
export function evidenceEntries(paths) {
  const seen = new Set();
  const entries = [];
  for (const raw of paths ?? []) {
    const path = String(raw ?? "").trim();
    const name = shortName(path);
    if (!name || seen.has(name)) continue;
    seen.add(name);
    entries.push({ name, path });
  }
  return entries;
}

/** Posts `open_evidence` for one path through openui's action trigger. */
export function openEvidence(trigger, path) {
  trigger("", undefined, { type: OPEN_EVIDENCE, params: { path } });
}

/** The line itself. No hooks, so a test can call it and press its buttons. */
export function EvidenceView({ paths, onOpen, blockId }) {
  const entries = evidenceEntries(paths);
  if (!entries.length) return null;
  const children = [];
  entries.forEach((entry, i) => {
    if (i) children.push(h("span", { key: `s-${i}`, className: "cm-evidence-sep", "aria-hidden": "true" }, " · "));
    children.push(
      h(
        "button",
        {
          key: `e-${i}`,
          type: "button",
          className: "cm-evidence-link",
          title: entry.path,
          onClick: (event) => {
            event?.preventDefault?.();
            onOpen?.(entry.path);
          },
        },
        entry.name,
      ),
    );
  });
  return h("p", { className: "cm-evidence", "data-block-id": blockId }, children);
}

export const Evidence = defineComponent({
  name: "Evidence",
  props: z.object({
    // Authors sometimes write a bare number (a PR or line number); it is
    // drawn as its text.
    paths: z.array(z.union([z.string(), z.number()])),
  }),
  description:
    "The files, lines and web sources a block was read from, as one quiet line of short names under that block. A web source is its full https:// URL. Click opens the file or the page. Never used for anything but evidence.",
  component: ({ props, statementId }) => {
    const trigger = useTriggerAction();
    return h(EvidenceView, {
      paths: props.paths,
      blockId: statementId,
      onOpen: (path) => openEvidence(trigger, path),
    });
  },
});
