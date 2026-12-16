import React, { createContext, useContext } from "react";

const h = React.createElement;

/**
 * While an island streams, a resource URL arrives in pieces, and loading a partial URL fails and
 * hides the image box.
 * So a component that loads a resource waits until its statement is complete: `document.js` names
 * the streaming statement (`pendingStatement`),
 * `main.jsx` passes it through `PendingStatement`, and `withStatementGate` wraps every component.
 */

/** The statement still streaming, or null when every statement is complete. */
export const PendingStatement = createContext(null);

/** The statement an inline component is written in: its nearest named parent. */
const StatementScope = createContext(undefined);

/**
 * True when the props name a resource to load: a non-empty `src` string,
 * in the props or in their plain data (for example `images[].src`). A child
 * component is not searched. It goes through its own gate.
 */
export function loadsResource(value) {
  if (Array.isArray(value)) return value.some(loadsResource);
  if (!value || typeof value !== "object") return false;
  if (value.type === "element") return false;
  for (const [key, inner] of Object.entries(value)) {
    if (key === "src" && typeof inner === "string" && inner.trim()) return true;
    if (inner && typeof inner === "object" && loadsResource(inner)) return true;
  }
  return false;
}

/**
 * Wraps a component so it waits while its statement streams and it would
 * load a resource. A waiting component draws an empty box that carries its
 * block id, so `show` still finds the block. A named statement also tells
 * the inline components inside it which statement they belong to.
 */
export function withStatementGate(component) {
  const Inner = component.component;
  function StatementGate(renderProps) {
    const pending = useContext(PendingStatement);
    const scope = useContext(StatementScope);
    const statement = renderProps.statementId ?? scope;
    const waits = pending != null && statement === pending && loadsResource(renderProps.props);
    const body = waits
      ? h("div", { className: "cm-resource-wait", "data-block-id": renderProps.statementId })
      : h(Inner, renderProps);
    if (!renderProps.statementId) return body;
    return h(StatementScope.Provider, { value: renderProps.statementId }, body);
  }
  return { ...component, component: StatementGate };
}
