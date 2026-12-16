/**
 * Decision pieces on the openui island, state only (no DOM) so `node --test` can drive it.
 * `islandAPI.showDecision({id, question, options})` adds a piece; `islandAPI.closeDecision(id)`
 * marks it resolved elsewhere.
 * A press posts `{type: "action", actionType: "decision", params: "{\"id\":…,\"choice\":…}"}`
 * (`params` is a JSON string, read by `AppModel.answerConsentDecision`).
 * A piece is never removed: answered or closed, its buttons disable and it stays as a record.
 * A background agent's question may also set `typed` (a free-text field; options may be empty) and
 * `multiSelect` (several options as one answer).
 */

export const DEFAULT_OPTIONS = ["Yes", "No"];

/** Normalises a `showDecision` request; null when it has no usable id. */
export function normaliseDecision(request) {
  if (!request || typeof request !== "object") return null;
  const id = request.id == null ? "" : String(request.id);
  if (!id) return null;
  const question = request.question == null ? "" : String(request.question);
  const options = Array.isArray(request.options)
    ? request.options.map((option) => (option == null ? "" : String(option))).filter((option) => option.length > 0)
    : [];
  const typed = request.typed === true;
  const decision = { id, question, options: options.length || typed ? options : DEFAULT_OPTIONS.slice() };
  if (typed) decision.typed = true;
  if (request.multiSelect === true && options.length) decision.multiSelect = true;
  return decision;
}

/** Whether `choice` is an answer this decision takes. */
export function acceptsChoice(decision, choice) {
  if (typeof choice !== "string" || !choice.trim()) return false;
  if (decision.typed || decision.options.includes(choice)) return true;
  return Boolean(decision.multiSelect) && choice.split(", ").every((part) => decision.options.includes(part));
}

/** The message a press posts to the host. */
export function decisionActionMessage(id, choice) {
  return {
    type: "action",
    actionType: "decision",
    params: JSON.stringify({ id, choice }),
    message: choice,
  };
}

/**
 * `post` sends a message to the host. `onChange` is called with the current
 * list after every change (the React view subscribes through it).
 *
 * Each decision is `{id, question, options, status, choice}` where `status`
 * is "open", "answered" (pressed here; `choice` is the option) or "closed"
 * (resolved elsewhere; `choice` stays null).
 */
export function createDecisionStore({ post, onChange } = {}) {
  let decisions = [];

  const emit = () => {
    if (onChange) onChange(decisions);
  };

  return {
    list() {
      return decisions;
    },

    /**
     * Adds a decision, or replaces the one with the same id in place (it
     * keeps its position and is open again). Returns the stored decision,
     * or null when the request has no id.
     */
    show(request) {
      const next = normaliseDecision(request);
      if (!next) return null;
      const stored = { ...next, status: "open", choice: null };
      const index = decisions.findIndex((decision) => decision.id === stored.id);
      decisions = index === -1
        ? [...decisions, stored]
        : decisions.map((decision, i) => (i === index ? stored : decision));
      emit();
      return stored;
    },

    /**
     * A press on one of the buttons. Posts the action and records the
     * choice. Returns false (and posts nothing) when the decision is not
     * open or the choice is not one of its options, so a second press, or a
     * press after `close`, never sends a second answer.
     */
    choose(id, choice) {
      const target = decisions.find((decision) => decision.id === String(id));
      if (!target || target.status !== "open") return false;
      if (!acceptsChoice(target, choice)) return false;
      decisions = decisions.map((decision) =>
        decision === target ? { ...decision, status: "answered", choice } : decision,
      );
      if (post) post(decisionActionMessage(target.id, choice));
      emit();
      return true;
    },

    /**
     * Resolved elsewhere: disables the buttons and keeps the record. An
     * answered decision keeps its answer. Returns whether anything changed.
     */
    close(id) {
      const target = decisions.find((decision) => decision.id === String(id));
      if (!target || target.status !== "open") return false;
      decisions = decisions.map((decision) =>
        decision === target ? { ...decision, status: "closed" } : decision,
      );
      emit();
      return true;
    },
  };
}
