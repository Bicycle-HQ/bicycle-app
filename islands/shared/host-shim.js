/**
 * The island page's end of the browser host: stands in for the Mac's WebKit bridge with
 * `postMessage`.
 * - page → host: defines `window.webkit.messageHandlers.island`; each message goes to the parent as
 *   `{src: "island", islandID, message}`.
 * - host → page: the parent posts `{target: "islandAPI", method, args, callID}`; the shim awaits
 *   `window.islandAPI[method](...args)` and answers `{src, callID, result | error}`.
 *   Calls before the page posts `ready` are held and run in order, since `islandAPI` is installed in a React effect.
 * Does nothing inside the Mac's WKWebView or in a top-level window.
 * The parent's origin comes from `hostOrigin`, else the referrer; other origins are ignored and the
 * shim posts only to that origin.
 * Imported first by each island's `main.jsx`.
 */

function originOf(url) {
  try {
    return url ? new URL(url).origin : "";
  } catch {
    return "";
  }
}

/** A copy of `value` that survives structured clone: JSON round-trip, NaN/Infinity → null. */
function cloneable(value) {
  try {
    return JSON.parse(JSON.stringify(value));
  } catch {
    return null;
  }
}

/**
 * Installs the bridge on `win`. Returns true when it installed, false when it
 * stood aside (Mac WKWebView, top-level window, unknown parent origin).
 */
export function installHostShim(win) {
  if (!win || typeof win !== "object") return false;
  if (win.webkit?.messageHandlers?.island) return false;
  if (!win.parent || win.parent === win) return false;
  if (win.__islandHostShim) return false;

  const params = new URLSearchParams(win.location?.search ?? "");
  const islandID = params.get("islandID") ?? "";
  const hostOrigin = originOf(params.get("hostOrigin")) || originOf(win.document?.referrer);
  if (!hostOrigin || hostOrigin === "null") return false;

  let ready = false;
  const held = [];

  function toParent(payload) {
    try {
      win.parent.postMessage(payload, hostOrigin);
    } catch {
      // Not structured-cloneable (a function or a DOM node buried in it): send what JSON keeps.
      win.parent.postMessage(cloneable(payload), hostOrigin);
    }
  }

  async function invoke(call) {
    const { method, args, callID } = call;
    let reply;
    try {
      const fn = win.islandAPI?.[method];
      if (typeof fn !== "function") throw new Error(`islandAPI.${method} is not a function`);
      const result = await fn.apply(win.islandAPI, Array.isArray(args) ? args : []);
      reply = { src: "island", callID, result: result === undefined ? null : cloneable(result) };
    } catch (e) {
      reply = { src: "island", callID, error: e instanceof Error ? e.message : String(e) };
    }
    if (callID !== undefined && callID !== null) toParent(reply);
  }

  function flush() {
    // In arrival order; each awaited call still starts in order.
    while (held.length > 0) void invoke(held.shift());
  }

  const handler = {
    postMessage(message) {
      toParent({ src: "island", islandID, message });
      if (!ready && message && typeof message === "object" && message.type === "ready") {
        ready = true;
        flush();
      }
    },
  };

  win.webkit = win.webkit ?? {};
  win.webkit.messageHandlers = win.webkit.messageHandlers ?? {};
  win.webkit.messageHandlers.island = handler;
  win.__islandHostShim = { islandID, hostOrigin };

  win.addEventListener("message", (event) => {
    if (event.source !== win.parent || event.origin !== hostOrigin) return;
    const data = event.data;
    if (!data || typeof data !== "object" || data.target !== "islandAPI" || typeof data.method !== "string") return;
    if (ready && win.islandAPI) void invoke(data);
    else held.push(data);
  });
  return true;
}

if (typeof window !== "undefined") installHostShim(window);
