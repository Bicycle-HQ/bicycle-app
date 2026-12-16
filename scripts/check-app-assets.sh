#!/bin/sh
# Check that an app bundle carries every bundled asset.
#
# Usage: scripts/check-app-assets.sh PATH.app
#
# Prints each missing or empty file and exits 1 if there is one. Used by
# scripts/package-dmg.sh and scripts/release.sh before either writes a dmg.
set -eu

cd "$(dirname "$0")/.."

[ $# -eq 1 ] || { echo "usage: scripts/check-app-assets.sh PATH.app" >&2; exit 2; }
APP="${1%/}"
if [ ! -d "$APP" ]; then
  echo "error: $APP is not a directory" >&2
  exit 1
fi

# Required model files under Contents/Resources/Models/. KEEP IN SYNC with:
#   scripts/bundle.sh (Smart Turn and LocalVQE model names),
#   Sources/EmbeddingKit/GraniteEmbedder.swift (folder id and `files`),
#   Sources/EmbeddingKit/ColbertReranker.swift (folder id and `files`).
MODEL_FILES="
smart-turn-v3.2-cpu.onnx
localvqe-v1.4-aec-200K-f32.gguf
localvqe-v1.2-1.3M-f32.gguf
granite-embedding-97m-multilingual-r2/onnx/model_int8.onnx
granite-embedding-97m-multilingual-r2/tokenizer.json
granite-embedding-97m-multilingual-r2/tokenizer_config.json
granite-embedding-97m-multilingual-r2/special_tokens_map.json
granite-embedding-97m-multilingual-r2/config.json
mxbai-edge-colbert-v0-32m-onnx/model_int8.onnx
mxbai-edge-colbert-v0-32m-onnx/tokenizer.json
mxbai-edge-colbert-v0-32m-onnx/onnx_config.json
"

MISSING=""
note() { MISSING="$MISSING
  $1"; }

for F in "$APP/Contents/Info.plist" \
         "$APP/Contents/MacOS/CanvasMac" \
         "$APP/Contents/MacOS/CanvasVoiceNarrator" \
         "$APP/Contents/MacOS/CanvasGraph" \
         "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"; do
  [ -f "$F" ] || note "missing: $F"
done

# The island pages. Swift 6.4's build system makes the resource bundle a real
# bundle (its files under Contents/Resources); older SwiftPM made it flat.
RB="$APP/Contents/Resources/CanvasMac_CanvasMac.bundle"
for I in ExcalidrawIsland/index.html OpenUIIsland/index.html OpenUIIsland/system-prompt.txt \
         DocumentIsland/index.html; do
  [ -s "$RB/Contents/Resources/$I" ] || [ -s "$RB/$I" ] || note "missing: $RB/.../$I"
done

# The agent skills BundledSkillInstaller copies out at launch.
[ -s "$APP/Contents/Resources/PresentationSkills/general/SKILL.md" ] \
  || note "missing: $APP/Contents/Resources/PresentationSkills/general/SKILL.md"
[ -s "$APP/Contents/Resources/Skills/explainer-video/SKILL.md" ] \
  || note "missing: $APP/Contents/Resources/Skills/explainer-video/SKILL.md"
[ -s "$APP/Contents/Resources/Skills/explainer-video/references/script-loop.md" ] \
  || note "missing: $APP/Contents/Resources/Skills/explainer-video/references/script-loop.md"
[ -s "$APP/Contents/Resources/Skills/decision-log/SKILL.md" ] \
  || note "missing: $APP/Contents/Resources/Skills/decision-log/SKILL.md"
[ -s "$APP/Contents/Resources/PresentationSkills/agent-run/SKILL.md" ] \
  || note "missing: $APP/Contents/Resources/PresentationSkills/agent-run/SKILL.md"
[ -s "$APP/Contents/Resources/PresentationSkills/brainstorm/SKILL.md" ] \
  || note "missing: $APP/Contents/Resources/PresentationSkills/brainstorm/SKILL.md"
[ -s "$APP/Contents/Resources/PresentationSkills/decide/SKILL.md" ] \
  || note "missing: $APP/Contents/Resources/PresentationSkills/decide/SKILL.md"
[ -s "$APP/Contents/Resources/PresentationSkills/_layers/for-customer.md" ] \
  || note "missing: $APP/Contents/Resources/PresentationSkills/_layers/for-customer.md"
# The workspace template the first slide request installs from (SlidesWorkspace).
[ -s "$APP/Contents/Resources/SlidesWorkspace/package-lock.json" ] \
  || note "missing: $APP/Contents/Resources/SlidesWorkspace/package-lock.json"

for X in px0 entire-graph entire; do
  P="$APP/Contents/MacOS/$X"
  if [ ! -f "$P" ]; then
    note "missing: $P"
  elif [ ! -x "$P" ]; then
    note "not executable: $P"
  fi
done

if ! ls "$APP/Contents/Frameworks/"liblocalvqe*.dylib >/dev/null 2>&1; then
  note "missing: $APP/Contents/Frameworks/liblocalvqe*.dylib"
fi

for M in $MODEL_FILES; do
  P="$APP/Contents/Resources/Models/$M"
  if [ ! -e "$P" ]; then
    note "missing: $P"
  elif [ ! -s "$P" ]; then
    note "empty: $P"
  fi
done

# A signed app may hold nothing in its root but Contents.
for E in "$APP"/*; do
  [ "$(basename "$E")" = "Contents" ] || note "not allowed in the app root: $E"
done

if [ -n "$MISSING" ]; then
  echo "error: $APP is missing bundled assets:$MISSING" >&2
  exit 1
fi
echo "assets: $APP has every bundled asset"
