#!/bin/sh
# Optional. `swift build` alone produces a runnable executable with Info.plist
# already embedded in its __TEXT,__info_plist section. This wraps that binary in
# a real Canvas.app so it can be double-clicked, and so future entitlements
# (microphone) have somewhere to live.
set -eu

cd "$(dirname "$0")/.."
CONFIG="${1:-debug}"

# The models and px0 the app ships with, pinned and checksummed in
# scripts/bundled-assets.txt. Fetched here, once, so a user's Mac downloads
# nothing. Files already present with the right checksum are kept.
./scripts/fetch-assets.sh

# Canvas ships its own Smart Turn model, and voice cannot start without it. Checked before the
# build. `-r` follows links, so a worktree that borrows Models still passes.
MODEL="Models/smart-turn-v3.2-cpu.onnx"
if [ ! -r "$MODEL" ]; then
  echo "error: $MODEL is not readable — the app would build, and Talk would fail." >&2
  if [ -L Models ]; then
    echo "  Models is a symbolic link to $(readlink Models), which does not resolve." >&2
  fi
  echo "  scripts/fetch-assets.sh should have fetched it; run scripts/fetch-assets.sh --check" >&2
  echo "  to see which bundled files are missing or wrong." >&2
  exit 1
fi

# VoxLock voice isolation ("Remove echo and other voices") ships its two
# models, fetched above. Without them the app runs, but that setting falls
# back to echo removal only, so a missing file stops the bundle here.
for VOXLOCK_MODEL in Models/voxlock-v2-enroll.onnx Models/voxlock-v2-chunk-int8.onnx; do
  if [ ! -r "$VOXLOCK_MODEL" ]; then
    echo "error: $VOXLOCK_MODEL is not readable; run scripts/fetch-assets.sh" >&2
    exit 1
  fi
done

# LocalVQE is part of the shipped app; a fresh worktree lacks its gitignored dylib and models, so
# prepare them before compiling.
VQE="third_party/LocalVQE/ggml/build/liblocalvqe.dylib"
VQE_ECHO_MODEL="Models/localvqe-v1.4-aec-200K-f32.gguf"
VQE_JOINT_MODEL="Models/localvqe-v1.2-1.3M-f32.gguf"
if [ ! -r "$VQE" ] || [ ! -r "$VQE_ECHO_MODEL" ] || [ ! -r "$VQE_JOINT_MODEL" ]; then
  echo "==> preparing bundled LocalVQE runtime and models"
  ./scripts/build-localvqe.sh
fi
for REQUIRED in "$VQE" "$VQE_ECHO_MODEL" "$VQE_JOINT_MODEL"; do
  if [ ! -r "$REQUIRED" ]; then
    echo "error: $REQUIRED is not readable after LocalVQE preparation" >&2
    exit 1
  fi
done

# SwiftPM's manifest sandbox is often unavailable here, so this matches the documented development
# build command.
# Four jobs at low priority (nice); taskpolicy -b confines the build to the efficiency cores and
# makes it very slow.
# The narrator first, the whole package last: a one-product build removes the other products,
# Sparkle.framework among them.
nice -n 10 swift build --disable-sandbox -j 4 -c "$CONFIG" --product CanvasVoiceNarrator
nice -n 10 swift build --disable-sandbox -j 4 -c "$CONFIG"
BIN="$(swift build --disable-sandbox -c "$CONFIG" --show-bin-path)/CanvasMac"
NARRATOR="$(dirname "$BIN")/CanvasVoiceNarrator"
# The knowledge base agent's `graph` tool and Claude bash gate (CanvasGraph),
# built by the whole-package build above.
GRAPH_TOOL="$(dirname "$BIN")/CanvasGraph"

APP="Canvas.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/CanvasMac"
cp "$NARRATOR" "$APP/Contents/MacOS/CanvasVoiceNarrator"
# CanvasGraphBinary looks beside the app's executable first. Signed on its
# own, like px0 below.
cp "$GRAPH_TOOL" "$APP/Contents/MacOS/CanvasGraph"
codesign --force --sign - "$APP/Contents/MacOS/CanvasGraph"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp design/brand/macos/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# -L: copy the files a link points at, so the app carries its model rather
# than an absolute path into somebody's checkout.
cp -RL Models "$APP/Contents/Resources/Models"
# Agent skills the app installs at launch for the agents it finds
# (BundledSkillInstaller). Finder files stay out. The skill runs
# Contents/MacOS/CanvasVoiceNarrator, copied above, for its voice and lint.
rsync -a --exclude .DS_Store Resources/Skills/ "$APP/Contents/Resources/Skills/"
# Presentation skills, read by PresentationSkillRegistry at launch.
rsync -a --exclude .DS_Store Resources/PresentationSkills/ "$APP/Contents/Resources/PresentationSkills/"
# The recorded voice samples the Settings pickers play (VoiceSampleAudition),
# made by scripts/make-voice-samples.sh.
rsync -a --exclude .DS_Store Resources/VoiceSamples/ "$APP/Contents/Resources/VoiceSamples/"
# The onboarding screens' spoken lines (OnboardingVoice), made by
# scripts/render-onboarding-voice.sh. Until they are recorded the folder is
# absent and onboarding shows its text only.
if [ -d Resources/Onboarding/voice ]; then
  rsync -a --delete --exclude .DS_Store Resources/Onboarding/voice/ "$APP/Contents/Resources/Onboarding/voice/"
fi
# px0 serves the code island (Px0Launch looks beside the app's executable
# first). Signed on its own, before the app, so its signature does not depend
# on the app-level codesign below, and its errors are not hidden.
cp third_party/px0/px0 "$APP/Contents/MacOS/px0"
chmod +x "$APP/Contents/MacOS/px0"
codesign --force --sign - "$APP/Contents/MacOS/px0"
# The open-slide workspace template. Its packages are installed on the
# person's Mac at the first slide request, with the Node already there.
rsync -a --delete --exclude .DS_Store --exclude node_modules Resources/SlidesWorkspace/ "$APP/Contents/Resources/SlidesWorkspace/"
# entire-graph builds the PR change map's call graph (ChangeMapBuilder looks beside the executable
# first).
# A release tarball with its MIT license, pinned and checksummed, kept under .build. Signed on its
# own, like px0.
GRAPH_VERSION="0.4.0"
GRAPH_SHA256="a808a76238881de6e4fa2ea4768de52a4bd3599d2eb35855d7db4cdf3ab23cfa"
GRAPH_DIR=".build/vendor/entire-graph-$GRAPH_VERSION"
if [ ! -x "$GRAPH_DIR/entire-graph" ] || [ ! -r "$GRAPH_DIR/LICENSE" ]; then
  echo "==> fetching entire-graph $GRAPH_VERSION"
  mkdir -p "$GRAPH_DIR"
  GRAPH_TGZ="$GRAPH_DIR.tar.gz.part"
  rm -f "$GRAPH_TGZ"
  curl -fL --retry 3 --progress-bar -o "$GRAPH_TGZ" \
    "https://github.com/entireio/entire-graph/releases/download/v$GRAPH_VERSION/entire-graph_${GRAPH_VERSION}_darwin_arm64.tar.gz" </dev/null
  GOT="$(shasum -a 256 "$GRAPH_TGZ" | awk '{print $1}')"
  if [ "$GOT" != "$GRAPH_SHA256" ]; then
    rm -f "$GRAPH_TGZ"
    echo "error: checksum mismatch for entire-graph: expected $GRAPH_SHA256, got $GOT" >&2
    exit 1
  fi
  tar -xzf "$GRAPH_TGZ" -C "$GRAPH_DIR" ./entire-graph ./LICENSE
  rm -f "$GRAPH_TGZ"
fi
cp "$GRAPH_DIR/entire-graph" "$APP/Contents/MacOS/entire-graph"
chmod +x "$APP/Contents/MacOS/entire-graph"
cp "$GRAPH_DIR/LICENSE" "$APP/Contents/Resources/entire-graph-LICENSE"
codesign --force --sign - "$APP/Contents/MacOS/entire-graph"
# The Entire CLI turns Entire on in the git folder a board opens on (EntireEnabler looks beside the
# executable first). Fetched, pinned, checksummed and signed like entire-graph; MIT licensed.
ENTIRE_VERSION="0.10.3"
ENTIRE_SHA256="2f9746c9a93a867498992c1f4656ce8b12185f4cdfb35c3a086057edcec0a66b"
ENTIRE_DIR=".build/vendor/entire-cli-$ENTIRE_VERSION"
if [ ! -x "$ENTIRE_DIR/entire" ] || [ ! -r "$ENTIRE_DIR/LICENSE" ]; then
  echo "==> fetching entire $ENTIRE_VERSION"
  mkdir -p "$ENTIRE_DIR"
  ENTIRE_TGZ="$ENTIRE_DIR.tar.gz.part"
  rm -f "$ENTIRE_TGZ"
  curl -fL --retry 3 --progress-bar -o "$ENTIRE_TGZ" \
    "https://github.com/entireio/cli/releases/download/v$ENTIRE_VERSION/entire_darwin_arm64.tar.gz" </dev/null
  GOT="$(shasum -a 256 "$ENTIRE_TGZ" | awk '{print $1}')"
  if [ "$GOT" != "$ENTIRE_SHA256" ]; then
    rm -f "$ENTIRE_TGZ"
    echo "error: checksum mismatch for entire: expected $ENTIRE_SHA256, got $GOT" >&2
    exit 1
  fi
  tar -xzf "$ENTIRE_TGZ" -C "$ENTIRE_DIR" entire LICENSE
  rm -f "$ENTIRE_TGZ"
fi
cp "$ENTIRE_DIR/entire" "$APP/Contents/MacOS/entire"
chmod +x "$APP/Contents/MacOS/entire"
cp "$ENTIRE_DIR/LICENSE" "$APP/Contents/Resources/entire-LICENSE"
codesign --force --sign - "$APP/Contents/MacOS/entire"
# SwiftPM resource bundles (e.g. the Excalidraw island) ship in Contents/Resources only; a Developer
# ID signature rejects anything in the bundle root.
# The app's own bundle is found by `CanvasResources`, which falls back to `Bundle.module` only under
# `swift run` and tests.
# Dependencies' bundles (FluidAudio, GRDB, swift-crypto, Hub) use their own `Bundle.module`, but
# none is read on the paths Canvas uses.
BUNDLES=$(dirname "$BIN")
cp -R "$BUNDLES"/*.bundle "$APP/Contents/Resources/" 2>/dev/null || true
if [ ! -d "$APP/Contents/Resources/CanvasMac_CanvasMac.bundle" ]; then
  echo "error: CanvasMac_CanvasMac.bundle not found beside $BIN — the islands would not load" >&2
  exit 1
fi

# Sparkle 2, for "Check for Updates…" and the daily check. SwiftPM leaves the
# framework beside the binary, and the binary looks for it through its
# `@executable_path/../Frameworks` rpath. -R keeps the framework's symbolic
# links (Versions/Current and the top-level aliases), which its signature
# covers.
mkdir -p "$APP/Contents/Frameworks"
if [ ! -d "$BUNDLES/Sparkle.framework" ]; then
  echo "error: Sparkle.framework not found beside $BIN" >&2
  exit 1
fi
cp -R "$BUNDLES/Sparkle.framework" "$APP/Contents/Frameworks/"

# A development build never offers to replace itself with a release: the
# automatic daily check is off in Canvas.app. "Check for Updates…" still
# works. scripts/release.sh puts Resources/Info.plist back, with it on.
/usr/libexec/PlistBuddy -c "Set :SUEnableAutomaticChecks false" "$APP/Contents/Info.plist"

# The echo canceller. The binary links @rpath/liblocalvqe.0.dylib with an
# `@executable_path/../Frameworks` rpath, so this copy makes AEC work in a real .app.
# The preparation gate above guarantees the dylib and models are present.
cp -a third_party/LocalVQE/ggml/build/liblocalvqe*.dylib "$APP/Contents/Frameworks/"
# Apache-2.0 notices for the two voice models the app runs on device.
cp third_party/LocalVQE/LICENSE "$APP/Contents/Resources/localvqe-LICENSE"
cp third_party/voxlock/LICENSE "$APP/Contents/Resources/voxlock-LICENSE"
cp third_party/voxlock/NOTICE "$APP/Contents/Resources/voxlock-NOTICE"
# Sign with a stable identity when one is installed, so one "Always Allow" on the keychain prompt
# lasts across builds.
# Override with BUNDLE_SIGN_IDENTITY=- to force ad-hoc.
SIGN_ID="${BUNDLE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application|Apple Development/ {print $2; exit}')}"
codesign --force --deep --sign "${SIGN_ID:--}" "$APP" 2>/dev/null || codesign --force --sign - "$APP" 2>/dev/null || echo "note: codesign skipped"
echo "signed with: ${SIGN_ID:-ad-hoc}"

echo "built $PWD/$APP"
