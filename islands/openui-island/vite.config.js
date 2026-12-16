import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
import { viteSingleFile } from "vite-plugin-singlefile";

// Loaded by a WKWebView from a `file://` URL: `base: "./"` keeps asset paths relative, and
// `vite-plugin-singlefile` inlines JS and CSS into `dist/index.html`.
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
