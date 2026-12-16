import test from "node:test";
import assert from "node:assert/strict";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { Renderer } from "@openuidev/react-lang";
import { canvasIslandLibrary } from "./library.js";
import { unmatchedTerms } from "./components/Prose.js";

// A Term whose text never appears in its paragraph must still be visible: Term("Island", …) over
// "islands", and a term that never occurs.

const term = (text, explanation, statementId) => ({ props: { text, explanation }, statementId });

const CLAIM =
  "Canvas is a voice-first Mac app: an on-device speech pipeline feeds a cloud voice model, which sends work to Claude Code or Codex agents and draws the results as interactive islands on a board, with every event kept in one append-only journal.";

test("a term the paragraph never says is unmatched; one it says is not", () => {
  const terms = [
    term("Island", "A small interactive web page on a board, running in WKWebView.", "termIsland"),
    term("Fork-session lookup", "An agent run that begins with the session's history under a new ID.", "termFork"),
    term("journal", "The append-only record of every event.", "termJournal"),
  ];
  assert.deepEqual(
    unmatchedTerms(CLAIM, terms).map((t) => t.text),
    ["Island", "Fork-session lookup"],
  );
});

test("a term that appears only inside code is unmatched, because code is never underlined", () => {
  const terms = [term("reranker", "Re-scores a shortlist.", "t1")];
  assert.deepEqual(unmatchedTerms("Run `reranker --fast` first.", terms).map((t) => t.text), ["reranker"]);
  assert.deepEqual(unmatchedTerms("The reranker runs last.", terms), []);
});

test("an unmatched term is shown under the paragraph, hoverable, with its explanation", () => {
  const doc = [
    "root = Card([claim])",
    `claim = Prose(${JSON.stringify(CLAIM)}, [termJournal, termFork])`,
    'termJournal = Term("journal", "The append-only record of every event.")',
    'termFork = Term("Fork-session lookup", "An agent run that begins with the session\'s history under a new ID.")',
  ].join("\n");
  const markup = renderToStaticMarkup(
    React.createElement(Renderer, { response: doc, library: canvasIslandLibrary, isStreaming: false }),
  );
  const line = markup.match(/<p class="cm-prose-terms">([\s\S]*?)<\/p>/);
  assert.ok(line, `expected a terms line under the paragraph — got:\n${markup}`);
  assert.match(line[1], /^Terms: /);
  assert.match(line[1], /<span[^>]*class="cm-term"[^>]*data-block-id="termFork"[^>]*tabindex="0"[^>]*>Fork-session lookup<\/span> — An agent run that begins with the session(&#x27;|')s history under a new ID\./);
  assert.ok(!line[1].includes("journal"), "a term the paragraph already underlines is not repeated");
});

test("a paragraph whose terms are all found draws no terms line", () => {
  const doc = [
    "root = Card([p])",
    'p = Prose("The reranker runs last.", [t1])',
    't1 = Term("reranker", "Re-scores an already-retrieved shortlist.")',
  ].join("\n");
  const markup = renderToStaticMarkup(
    React.createElement(Renderer, { response: doc, library: canvasIslandLibrary, isStreaming: false }),
  );
  assert.ok(!markup.includes("cm-prose-terms"));
});
