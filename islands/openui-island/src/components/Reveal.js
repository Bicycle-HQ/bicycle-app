import React from "react";
import { defineComponent, useRenderNode, useTriggerAction } from "@openuidev/react-lang";
import { chatLibrary as openuiChatLibrary } from "../chat-library.js";
import { z } from "zod/v4";
import { Flow } from "./Flow.js";
import { Sequence } from "./Sequence.js";
import { Loop, speakLine, speakerIcon } from "./Loop.js";
import { Variants } from "./Variants.js";
import { Prose } from "./Prose.js";

// Plain JS rather than JSX for the reason spelled out at the top of Prose.js:
// one library, importable by Vite, by `node --test` and by generate-prompt.mjs.
const h = React.createElement;

/*
 * Reveal: asks the reader before showing the answer. For counter-intuitive answers (a base rate, a
 * tail latency) the reader first says their guess,
 * and the withheld figure then lands against it.
 * Choosing an answer is a turn: it posts `guess` (which choice, and whether right) and the host may
 * speak to it.
 * At most one Reveal per document (two is a quiz); `document.js` counts them.
 */

/** The host action a press posts. Bridged in `main.jsx` via `Renderer.onAction`. */
export const GUESS = "guess";

/** Posts `guess` for one reveal through openui's action trigger. */
export function postGuess(trigger, { statementId, choice, correct }) {
  trigger("", undefined, { type: GUESS, params: { statementId, choice, correct } });
}

/**
 * What the reader is told after they commit: what they said and what it is. No score. Trimmed on
 * both sides; an empty choice is never right.
 */
export function verdict(choice, answer) {
  const said = String(choice ?? "").trim();
  const right = String(answer ?? "").trim();
  const correct = said.length > 0 && said === right;
  return {
    correct,
    text: correct ? `You said ${said}. That is right.` : `You said ${said}. The answer is ${right}.`,
  };
}

/**
 * A question, the choices, and one statement held back until the reader answers. `gated` is a
 * one-element array, like `Loop.figure`.
 * `answer` is the right choice's text, so reordering `choices` cannot change it; an `answer` not
 * among the choices is a render error.
 */
export const Reveal = defineComponent({
  name: "Reveal",
  props: z.object({
    question: z.string(),
    choices: z.array(z.string()),
    answer: z.string(),
    why: z.string(),
    gated: z.array(
      z.union([
        Flow.ref,
        Sequence.ref,
        Loop.ref,
        Variants.ref,
        openuiChatLibrary.components.Table.ref,
        Prose.ref,
      ]),
    ),
  }),
  description:
    "Ask the reader first, then show. `question` is a question whose answer they are likely to have wrong; `choices` are two to four answers and `answer` is the text of the right one; `why` is the one line said after the reveal. `gated` is a one-element array holding the figure or table that stays hidden until they commit — written once as its own statement and never listed in root. At most one Reveal in a document.",
  component: ({ props, statementId }) => {
    const trigger = useTriggerAction();
    const renderNode = useRenderNode();
    const choices = (props.choices ?? []).map((c) => String(c ?? ""));
    const gated = (props.gated ?? [])[0] ?? null;
    if (!choices.length || !gated) return null;
    const answer = String(props.answer ?? "");
    return h(RevealBlock, {
      question: String(props.question ?? ""),
      choices,
      answer,
      why: String(props.why ?? ""),
      gated: renderNode(gated),
      blockId: statementId,
      onGuess: (choice) =>
        postGuess(trigger, { statementId, choice, correct: verdict(choice, answer).correct }),
      // The question is the line to say, and a Reveal has no frames to read it
      // off, so it is passed with the message.
      onSay: () => speakLine(trigger, statementId, [String(props.question ?? "")]),
    });
  },
});

// ── The view ────────────────────────────────────────────────────────────────

/**
 * The question, choices and withheld block, with no state of its own, so `node --test` can call it
 * and press a choice.
 * `chosen` is an index: two choices may read the same. `gated` arrives already rendered.
 */
export function RevealView({
  question,
  choices,
  answer,
  why,
  gated,
  chosen,
  showing,
  onChoose,
  onSay,
  onShow,
  blockId,
}) {
  const list = choices ?? [];
  const answered = Number.isInteger(chosen) && chosen >= 0 && chosen < list.length;
  const said = answered ? verdict(list[chosen], answer) : null;

  return h(
    "div",
    { className: "cm-reveal", "data-block-id": blockId, "data-answered": answered ? "true" : "false" },
    h("p", { className: "cm-reveal-question" }, String(question ?? "")),
    // Recall before recognition: the question stands alone until the reader asks for the choices,
    // so they cannot answer by elimination.
    h(
      "div",
      { className: "cm-reveal-ask" },
      h(
        "button",
        {
          type: "button",
          className: "cm-reveal-say",
          onClick: (event) => {
            event?.preventDefault?.();
            onSay?.();
          },
        },
        speakerIcon(),
        h("span", { className: "cm-loop-play-label" }, "Say it back"),
      ),
      h(
        "button",
        {
          type: "button",
          className: "cm-reveal-show",
          // Hidden rather than unmounted, the same as the gated block: once
          // the choices are out there is nothing left to ask for.
          hidden: Boolean(showing),
          onClick: (event) => {
            event?.preventDefault?.();
            onShow?.();
          },
        },
        "Show the choices",
      ),
    ),
    h(
      "div",
      { className: "cm-reveal-choices", role: "group", "aria-label": "choices", hidden: !showing },
      list.map((choice, i) =>
        h(
          "button",
          {
            key: `choice-${i}`,
            type: "button",
            className: `cm-reveal-choice${answered && i === chosen ? " is-chosen" : ""}`,
            "aria-pressed": answered && i === chosen,
            // One press, and the choices lock. A reveal that can be answered
            // twice is a reveal nobody has to commit to.
            disabled: answered,
            onClick: (event) => {
              event?.preventDefault?.();
              onChoose?.(i);
            },
          },
          String(choice ?? ""),
        ),
      ),
    ),
    said
      ? h("p", { className: `cm-reveal-verdict${said.correct ? " is-right" : " is-wrong"}` }, said.text)
      : null,
    said && why ? h("p", { className: "cm-reveal-why" }, String(why)) : null,
    // `hidden`, not unmounted: the gated statement stays in the DOM, so selection resolves to its
    // block and the error count covers the whole document.
    h("div", { className: "cm-reveal-gated", hidden: !answered }, gated),
  );
}

/** The state half: which choice was pressed, and the one post that follows it. */
export function RevealBlock({ question, choices, answer, why, gated, blockId, onGuess, onSay }) {
  const [chosen, setChosen] = React.useState(null);
  const [showing, setShowing] = React.useState(false);

  return h(RevealView, {
    question,
    choices,
    answer,
    why,
    gated,
    chosen,
    showing,
    blockId,
    onSay,
    onShow: () => setShowing(true),
    onChoose: (i) => {
      if (chosen !== null) return;
      setChosen(i);
      // The press is the turn, so it posts once.
      onGuess?.(choices[i]);
    },
  });
}
