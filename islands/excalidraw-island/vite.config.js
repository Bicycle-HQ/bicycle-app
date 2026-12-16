import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
import { viteSingleFile } from "vite-plugin-singlefile";

// Loaded by a WKWebView from a `file://` URL: `base: "./"` keeps asset paths relative, and
// `vite-plugin-singlefile` inlines JS, CSS and small fonts into `dist/index.html`.
// The canvas fonts load at runtime through `window.EXCALIDRAW_ASSET_PATH`, so they are copied from
// `public/fonts` to `dist/fonts` and index.html sets that path to "./".
export default defineConfig({
  base: "./",
  plugins: [react(), viteSingleFile()],
  build: {
    outDir: "dist",
    emptyOutDir: true,
    // vite-plugin-singlefile's useRecommendedBuildConfig already raises assetsInlineLimit and
    // disables cssCodeSplit.
  },
});
