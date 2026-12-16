import React from "react";

const h = React.createElement;

/**
 * One decision piece: the question and one button per option. Open: buttons enabled, the first
 * primary. Answered: all disabled, the chosen one `aria-pressed="true"`. Closed: all disabled.
 * A `multiSelect` piece toggles options and sends them with Send; a `typed` piece adds a free-text
 * field.
 * Shown through `islandAPI.showDecision`, not the document text, so a document replace never
 * removes it. State lives in decisions.js.
 */
export function DecisionPiece({ decision, onChoose }) {
  const open = decision.status === "open";
  const [picked, setPicked] = React.useState([]);
  const [typed, setTyped] = React.useState("");
  const questionID = `cm-decision-q-${decision.id}`;
  const status = decision.status === "answered"
    ? `Answered: ${decision.choice}`
    : decision.status === "closed"
      ? "Resolved"
      : null;
  const chosen = decision.status === "answered" ? String(decision.choice).split(", ") : [];
  const press = (option) => {
    if (!decision.multiSelect) return onChoose(decision.id, option);
    setPicked((now) => (now.includes(option) ? now.filter((o) => o !== option) : [...now, option]));
  };
  const sendTyped = () => {
    const words = typed.trim();
    if (words) onChoose(decision.id, words);
  };
  return h(
    "section",
    {
      className: `cm-decision cm-decision-${decision.status}`,
      role: "group",
      "aria-labelledby": questionID,
      "data-decision-id": decision.id,
    },
    h("p", { className: "cm-decision-question", id: questionID }, decision.question),
    decision.options.length
      ? h(
        "div",
        { className: "cm-decision-options" },
        decision.options.map((option, index) =>
          h(
            "button",
            {
              key: option,
              type: "button",
              className: "cm-decision-option" + (index === 0 && !decision.multiSelect ? " cm-decision-primary" : ""),
              disabled: !open,
              "aria-pressed": decision.multiSelect && open ? String(picked.includes(option))
                : decision.status === "answered" ? String(chosen.includes(option)) : undefined,
              onClick: open ? () => press(option) : undefined,
            },
            option,
          ),
        ),
        decision.multiSelect && open
          ? h("button", {
            type: "button",
            className: "cm-decision-option cm-decision-primary",
            disabled: !picked.length,
            onClick: () => onChoose(decision.id, decision.options.filter((o) => picked.includes(o)).join(", ")),
          }, "Send")
          : null,
      )
      : null,
    decision.typed && open
      ? h(
        "form",
        {
          className: "cm-decision-typed",
          onSubmit: (event) => {
            event.preventDefault();
            sendTyped();
          },
        },
        h("input", {
          type: "text",
          className: "cm-decision-input",
          placeholder: decision.options.length ? "Or type your own answer" : "Type your answer",
          "aria-label": "Your answer",
          value: typed,
          onChange: (event) => setTyped(event.target.value),
        }),
        h("button", { type: "submit", className: "cm-decision-option", disabled: !typed.trim() }, "Send"),
      )
      : null,
    status ? h("p", { className: "cm-decision-status", role: "status" }, status) : null,
  );
}

/** Every decision piece, in the order they were first shown. */
export function DecisionList({ decisions, onChoose }) {
  if (!decisions.length) return null;
  return h(
    "div",
    { className: "cm-decisions" },
    decisions.map((decision) => h(DecisionPiece, { key: decision.id, decision, onChoose })),
  );
}
