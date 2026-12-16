// Loads @excalidraw/excalidraw far enough to call its pure helpers (`restoreElements`,
// `LinearElementEditor`) from `node --test`, so normalisation is tested against the real library.
// Not bundled.
// The package is browser-only in two ways:
// 1. Its module graph does not resolve under Node ESM (JSON without an import attribute,
// extensionless imports, a CommonJS dependency); a `registerHooks` resolver patches them.
// 2. It touches `window`, `navigator`, `document` and a 2d canvas at init; the inert stubs below
// are the minimum to evaluate it.
import { registerHooks } from "node:module";

registerHooks({
  resolve(specifier, context, next) {
    if (specifier === "@excalidraw/laser-pointer") {
      return {
        url: "data:text/javascript,export class LaserPointer{}",
        format: "module",
        shortCircuit: true,
      };
    }
    let resolved;
    try {
      resolved = next(specifier, context);
    } catch (error) {
      if (error.code !== "ERR_MODULE_NOT_FOUND") {
        throw error;
      }
      resolved = next(`${specifier}.js`, context);
    }
    if (resolved.url.endsWith(".json")) {
      return { ...resolved, importAttributes: { type: "json" }, format: "json" };
    }
    return resolved;
  },
});

const context2d = {
  measureText: () => ({ width: 0, actualBoundingBoxAscent: 0, actualBoundingBoxDescent: 0 }),
  save() {}, restore() {}, translate() {}, scale() {}, rotate() {},
  beginPath() {}, closePath() {}, moveTo() {}, lineTo() {},
  fillText() {}, strokeText() {}, fillRect() {}, clearRect() {},
  drawImage() {}, setTransform() {}, canvas: {},
};
const element = {
  className: "", dataset: {}, style: {},
  classList: { add() {}, remove() {} },
  appendChild() {}, removeChild() {}, addEventListener() {}, removeEventListener() {},
  setAttribute() {}, querySelectorAll: () => [], getPropertyValue: () => "",
  getContext: () => context2d,
};
const documentStub = {
  documentElement: element, body: element, head: element,
  createElement: () => ({ ...element, style: {} }),
  createElementNS: () => ({ ...element, style: {} }),
  addEventListener() {}, removeEventListener() {},
  querySelector: () => null, querySelectorAll: () => [],
  fonts: { add() {}, load: async () => [], addEventListener() {}, check: () => true },
};
const windowStub = {
  document: documentStub,
  devicePixelRatio: 1,
  navigator: { platform: "MacIntel", userAgent: "node", clipboard: {} },
  location: { origin: "http://localhost", href: "http://localhost/" },
  matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
  addEventListener() {}, removeEventListener() {},
  getComputedStyle: () => ({ getPropertyValue: () => "", overflowY: "visible" }),
  requestAnimationFrame: (fn) => setTimeout(fn, 0),
  cancelAnimationFrame: (handle) => clearTimeout(handle),
  ResizeObserver: class { observe() {} disconnect() {} },
  EXCALIDRAW_EXPORT_SOURCE: "http://localhost",
};
windowStub.window = windowStub;
windowStub.self = windowStub;
windowStub.top = windowStub;

for (const name of [
  "window", "self", "top", "document", "navigator", "devicePixelRatio",
  "matchMedia", "getComputedStyle", "requestAnimationFrame",
  "cancelAnimationFrame", "location", "ResizeObserver",
]) {
  if (!(name in globalThis)) {
    Object.defineProperty(globalThis, name, {
      value: windowStub[name],
      writable: true,
      configurable: true,
    });
  }
}
for (const name of [
  "HTMLElement", "HTMLBRElement", "HTMLInputElement", "HTMLTextAreaElement",
  "HTMLSelectElement", "HTMLCanvasElement", "HTMLImageElement", "HTMLDivElement",
  "Element", "Image", "FontFace", "CustomEvent", "Node",
]) {
  if (!(name in globalThis)) {
    globalThis[name] = class {};
  }
}

export const { restoreElements } = await import("@excalidraw/excalidraw");

// `LinearElementEditor` and the text-container rules are not exported, but the dev build's shared
// chunk exports them under a hashed name, so the chunk is found by its exports.
async function sharedChunk() {
  const { readdir, readFile } = await import("node:fs/promises");
  const dist = new URL("../node_modules/@excalidraw/excalidraw/dist/dev/", import.meta.url);
  for (const name of (await readdir(dist)).filter((file) => /^chunk-.*\.js$/.test(file)).sort()) {
    const source = await readFile(new URL(name, dist), "utf8");
    if (!/^export \{[^}]*\bLinearElementEditor\b/m.test(source)) {
      continue;
    }
    const chunk = await import(new URL(name, dist).href);
    if (chunk.LinearElementEditor) {
      return chunk;
    }
  }
  throw new Error("no @excalidraw/excalidraw dev chunk exports LinearElementEditor");
}
export const {
  LinearElementEditor, computeBoundTextPosition, getBoundTextMaxWidth, getBoundTextMaxHeight,
} = await sharedChunk();
