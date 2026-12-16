// Native owns durable scenario values. This module only holds the values
// delivered for the current document so Worlds can read them on first render.
let documentText = "";
let documentRevision = 0;
let restored = new Map();
const restoreListeners = new Set();

export function resetScenarioDocument(text) {
  documentText = String(text ?? "");
  documentRevision += 1;
  restored = new Map();
  for (const listener of restoreListeners) listener();
  return documentRevision;
}

export function currentScenarioDocument() {
  return { documentText, revision: documentRevision };
}

export function setScenarioValues(states) {
  const next = new Map();
  for (const state of states ?? []) {
    const statementID = String(state?.statementID ?? "");
    const schemaKey = String(state?.schemaKey ?? "");
    if (!statementID || !schemaKey || !state?.values || typeof state.values !== "object") continue;
    next.set(`${statementID}\u0000${schemaKey}`, { ...state.values });
  }
  restored = next;
  for (const listener of restoreListeners) listener();
}

export function subscribeScenarioValues(listener) {
  restoreListeners.add(listener);
  return () => restoreListeners.delete(listener);
}

export function getScenarioValues(statementID, schemaKey) {
  return restored.get(`${String(statementID ?? "")}\u0000${String(schemaKey ?? "")}`) ?? null;
}

export function scenarioChangeMessage(statementID, schemaKey, values, revision = documentRevision) {
  if (revision !== documentRevision) return null;
  return {
    type: "scenarioChanged",
    statementID: String(statementID ?? ""),
    schemaKey: String(schemaKey ?? ""),
    values: { ...(values ?? {}) },
    documentText,
  };
}
