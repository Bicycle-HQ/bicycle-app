#!/bin/sh
# Package the built Canvas.app into a .dmg that carries every bundled asset.
#
# Usage: scripts/package-dmg.sh [debug|release] [--no-build] [--app PATH]
#
#   debug|release  build configuration passed to scripts/bundle.sh (default debug)
#   --no-build     package the existing Canvas.app without running bundle.sh
#   --app PATH     package the app at PATH instead; implies --no-build, and the
#                  dmg name uses "custom" in place of the configuration
#
# Output: dist/Canvas-<CFBundleShortVersionString>-<config>.dmg (replaced if present).
#
# Before anything is written, the app is checked for every bundled asset
# (scripts/check-app-assets.sh). Any missing or empty file is printed and the
# script exits 1 without creating a dmg.
#
# This dmg is NOT notarized and the app's signature is ad-hoc. The dmg is for
# testing on this Mac. scripts/release.sh makes the signed, notarized
# Bicycle dmg for other people.
set -eu

cd "$(dirname "$0")/.."

CONFIG="debug"
BUILD=1
APP=""
while [ $# -gt 0 ]; do
  case "$1" in
    debug|release) CONFIG="$1" ;;
    --no-build) BUILD=0 ;;
    --app)
      [ $# -ge 2 ] || { echo "error: --app needs a path" >&2; exit 2; }
      APP="$2"; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2
       echo "usage: scripts/package-dmg.sh [debug|release] [--no-build] [--app PATH]" >&2
       exit 2 ;;
  esac
  shift
done

if [ -n "$APP" ]; then
  LABEL="custom"
else
  APP="Canvas.app"
  LABEL="$CONFIG"
  if [ "$BUILD" -eq 1 ]; then
    ./scripts/bundle.sh "$CONFIG"
  fi
fi
APP="${APP%/}"

if [ ! -d "$APP" ]; then
  echo "error: $APP is not a directory" >&2
  exit 1
fi

# ---- asset check -----------------------------------------------------------
if ! ./scripts/check-app-assets.sh "$APP"; then
  echo "error: no dmg created" >&2
  exit 1
fi

# ---- dmg -------------------------------------------------------------------
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist" 2>/dev/null || true)
if [ -z "$VERSION" ]; then
  echo "error: no CFBundleShortVersionString in $APP/Contents/Info.plist" >&2
  exit 1
fi

mkdir -p dist
OUT="$PWD/dist/Canvas-$VERSION-$LABEL.dmg"

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/canvas-dmg.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT INT TERM

echo "==> staging $APP"
ditto "$APP" "$STAGE/Canvas.app"
ln -s /Applications "$STAGE/Applications"

rm -f "$OUT"
echo "==> creating $OUT"
hdiutil create -volname Canvas -srcfolder "$STAGE" -format UDZO -ov "$OUT" >/dev/null

# ---- report ----------------------------------------------------------------
BYTES=$(stat -f %z "$OUT")
MB=$(awk "BEGIN { printf \"%.1f\", $BYTES / 1048576 }")
size_of() { du -sh "$1" 2>/dev/null | awk '{print $1}'; }

echo
echo "dmg:         $OUT"
echo "dmg size:    $BYTES bytes ($MB MB)"
echo "app on disk: $(size_of "$APP")"
echo "  Models:     $(size_of "$APP/Contents/Resources/Models")"
echo "  px0:        $(size_of "$APP/Contents/MacOS/px0")"
echo "  entire:     $(size_of "$APP/Contents/MacOS/entire")"
echo "  Frameworks: $(size_of "$APP/Contents/Frameworks")"
echo "note: not notarized, ad-hoc signature; for testing on this Mac only."
