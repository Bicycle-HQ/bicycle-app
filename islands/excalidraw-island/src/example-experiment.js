// Reader-selected inputs run only in a disposable worker. This follows World's
// containment boundary: it is not a general-purpose untrusted-JavaScript sandbox.
export const EXPERIMENT_TIMEOUT_MS = 100;
const DEBOUNCE_MS = 80;
const HIDDEN_GLOBALS = ["window", "document", "fetch", "importScripts", "XMLHttpRequest",
  "WebSocket", "WebTransport", "EventSource", "Worker", "SharedWorker", "BroadcastChannel",
  "navigator", "caches", "indexedDB", "postMessage", "setTimeout", "setInterval"];
const plain = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
const clone = (value) => JSON.parse(JSON.stringify(value));
const finite = (value) => typeof value === "number" && Number.isFinite(value);
const scalar = (value) => typeof value === "string" || finite(value);

function inputValue(input, value) {
  if (input.kind === "choice") {
    return input.options.find((option) => option.value === value)?.value ?? input.value;
  }
  const parsed = typeof value === "string" && value.trim() ? Number(value) : value;
  const number = finite(parsed) ? parsed : input.value;
  const snapped = input.min + Math.round((number - input.min) / input.step) * input.step;
  return Number(Math.min(input.max, Math.max(input.min, snapped)).toPrecision(12));
}

/** Native may send the direct config or its versioned bridge envelope. */
export function exampleExperimentConfig(raw) {
  if (raw == null) return null;
  if (Object.hasOwn(raw, "configJSON")) raw = raw.configJSON == null ? null : JSON.parse(raw.configJSON);
  if (raw == null) return null;
  if (!plain(raw) || typeof raw.key !== "string" || !raw.key.trim()
      || typeof raw.compute !== "string" || !raw.compute.trim() || raw.compute.length > 64000
      || !plain(raw.form) || !Array.isArray(raw.form.steps) || !Array.isArray(raw.inputs)
      || raw.inputs.length > 12) throw new Error("These controls could not be loaded.");
  const ids = new Set();
  const inputs = raw.inputs.map((input) => {
    if (!plain(input) || typeof input.id !== "string" || !input.id || ids.has(input.id)) {
      throw new Error("These controls contain an invalid input.");
    }
    ids.add(input.id);
    if (input.kind === "number") {
      if (![input.min, input.max, input.step, input.value].every(finite)
          || input.max < input.min || input.step <= 0) throw new Error("A control has an invalid range.");
      const out = { id: input.id, label: String(input.label ?? input.id), kind: "number",
        min: input.min, max: input.max, step: input.step, value: input.value };
      out.value = inputValue(out, out.value);
      return out;
    }
    if (input.kind !== "choice" || !Array.isArray(input.options) || !input.options.length
        || input.options.length > 30 || !input.options.every((option) => plain(option) && scalar(option.value))) {
      throw new Error("A control has invalid choices.");
    }
    const options = input.options.map((option) => ({ value: option.value, label: String(option.label ?? option.value) }));
    return { id: input.id, label: String(input.label ?? input.id), kind: "choice", options,
      value: options.find((option) => option.value === input.value)?.value ?? options[0].value };
  });
  const values = Object.fromEntries(inputs.map((input) => [input.id, inputValue(input, raw.values?.[input.id])]));
  return { key: raw.key, title: String(raw.title ?? "Try it"), inputs, values,
    compute: raw.compute, form: clone(raw.form) };
}

export function experimentWorkerSource(body) {
  return `(() => {
    const send = self.postMessage.bind(self);
    const run = new Function("i", "base", ${HIDDEN_GLOBALS.map((name) => JSON.stringify(name)).join(",")},
      ${JSON.stringify('"use strict";\n' + String(body))});
    for (const name of ${JSON.stringify(HIDDEN_GLOBALS)}) {
      try { Object.defineProperty(self, name, { value: undefined, writable: false, configurable: false }); }
      catch (_) { try { self[name] = undefined; } catch (_) {} }
    }
    self.onmessage = (event) => {
      const request = event.data;
      try {
        const base = request.base;
        // Named parts are aliases to the canonical arrays, not copies. They
        // stay out of JSON so the native form retains one source of state.
        for (const collection of ["things", "holders", "tables", "plots"]) {
          for (const part of base[collection] ?? []) {
            if (part && typeof part.id === "string" && !(part.id in base)) {
              const id = part.id;
              Object.defineProperty(base, id, {
                get: () => base[collection].find(item => item.id === id),
                set: value => {
                  const index = base[collection].findIndex(item => item.id === id);
                  if (index >= 0) base[collection][index] = value;
                },
                enumerable: false,
              });
            }
          }
        }
        const form = run(request.values, base);
        if (!form || typeof form !== "object" || Array.isArray(form) || !Array.isArray(form.steps)) {
          throw new Error("The calculation did not return a complete example.");
        }
        const json = JSON.stringify(form);
        if (json.length > 500000) throw new Error("The calculated example is too large.");
        send({ id: request.id, ok: true, form: JSON.parse(json) });
      } catch (_) { send({ id: request.id, ok: false, message: "That setting could not be calculated. Try another value." }); }
    };
    send({ ready: true });
  })();`;
}

export function spawnExperimentWorker(body) {
  if (typeof Worker !== "function" || typeof Blob !== "function" || !globalThis.URL?.createObjectURL) return null;
  let url;
  try {
    url = URL.createObjectURL(new Blob([experimentWorkerSource(body)], { type: "text/javascript" }));
    const worker = new Worker(url);
    return {
      postMessage: (message) => worker.postMessage(message),
      onMessage: (receive) => {
        worker.onmessage = (event) => receive(event.data);
        worker.onerror = (event) => {
          event.preventDefault?.();
          receive({ ok: false, message: "That setting could not be calculated. Try another value." });
        };
      },
      terminate: () => { worker.terminate(); URL.revokeObjectURL(url); },
    };
  } catch (_) {
    if (url) URL.revokeObjectURL(url);
    return null;
  }
}

/** Owns coalescing, request generations and the exact native message schema. */
export function createExampleExperiment({ post, onChange = () => {}, spawn = spawnExperimentWorker,
  timeoutMs = EXPERIMENT_TIMEOUT_MS, debounceMs = DEBOUNCE_MS } = {}) {
  let config = null, values = {}, error = "", busy = false, disposed = false;
  let generation = 0, scheduled = null, active = null;
  const state = () => config ? { key: config.key, title: config.title, inputs: config.inputs,
    values: { ...values }, busy, error } : null;
  const emit = () => onChange(state());
  const cancel = () => {
    generation += 1;
    clearTimeout(scheduled); scheduled = null;
    if (active) { clearTimeout(active.timer); active.worker.terminate(); active = null; }
  };
  const compute = () => {
    scheduled = null;
    if (!config || disposed) return;
    const mine = generation, key = config.key, selected = { ...values };
    let worker;
    try { worker = spawn(config.compute); } catch (_) { worker = null; }
    if (!worker) {
      busy = false; error = "The calculation is unavailable in this window."; emit(); return;
    }
    const request = { worker, timer: null, ready: false };
    active = request;
    const finish = (message) => {
      if (active !== request || mine !== generation || config?.key !== key || disposed) return;
      if (message?.ready === true) {
        if (!request.ready) {
          request.ready = true;
          clearTimeout(request.timer);
          request.timer = setTimeout(() => finish({ ok: false,
            message: "That calculation took too long. Try another value." }), timeoutMs);
        }
        return;
      }
      if ((message?.ok || message?.id != null) && message.id !== mine) return;
      clearTimeout(request.timer); worker.terminate(); active = null; busy = false;
      if (message?.ok && plain(message.form) && Array.isArray(message.form.steps)) {
        try {
          const form = clone(message.form);
          if (JSON.stringify(form).length > 500000) throw new Error();
          error = "";
          post({ type: "exampleExperiment", key, values: selected, form });
        } catch (_) { error = "The calculation did not return a complete example."; }
      } else error = String(message?.message ?? "The calculation did not return a complete example.");
      emit();
    };
    // Loading the worker is not time spent running the calculation.
    request.timer = setTimeout(() => finish({ ok: false,
      message: "The calculation could not start. Try again." }), Math.max(2000, timeoutMs));
    worker.onMessage(finish);
    try { worker.postMessage({ id: mine, values: clone(selected), base: clone(config.form) }); }
    catch (_) { finish({ ok: false, message: "That setting could not be calculated. Try another value." }); }
  };
  const schedule = () => {
    cancel(); busy = true; error = ""; emit();
    scheduled = setTimeout(compute, debounceMs);
  };
  return {
    state,
    set(raw) {
      if (disposed) return;
      cancel();
      try { config = exampleExperimentConfig(raw); }
      catch (_) { config = null; post({ type: "debug", text: "Example controls could not be loaded." }); }
      values = config ? { ...config.values } : {}; error = ""; busy = false;
      // The initial form is already on the board. Installing controls never
      // calls compute or sends a replacement scene back to native.
      emit();
    },
    change(id, raw) {
      const input = config?.inputs.find((item) => item.id === id);
      if (!input || disposed) return;
      const next = inputValue(input, raw);
      if (values[id] === next) return;
      values = { ...values, [id]: next }; schedule();
    },
    action(action) {
      if (!config || disposed || !["step", "play", "reset"].includes(action)) return;
      if (action === "reset") {
        cancel(); values = Object.fromEntries(config.inputs.map((input) => [input.id, input.value]));
        post({ type: "exampleExperimentAction", key: config.key, action });
        schedule();
      } else if (!busy && !error) post({ type: "exampleExperimentAction", key: config.key, action });
    },
    dispose() { cancel(); disposed = true; config = null; },
  };
}
