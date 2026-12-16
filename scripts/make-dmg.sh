#!/bin/sh
# Make the installer dmg: a fixed-size Finder window, icon view, no toolbar or
# status bar, Bicycle.app on the left, an Applications link on the right, and
# Resources/dmg/background.tiff behind them with an arrow from one to the other.
#
# Usage: scripts/make-dmg.sh APP OUT.dmg [VOLUME-NAME]
#
#   APP          the .app to put in the dmg (copied in as Bicycle.app)
#   OUT.dmg      the compressed dmg to write (replaced if present)
#   VOLUME-NAME  default Bicycle
#
# Called by scripts/release.sh, which signs and notarizes the result. The
# layout is written by Finder itself, through AppleScript, into the volume's
# .DS_Store, so the first run asks for permission to control Finder. Finder
# finds the volume by name, so no other volume of that name may be mounted.
#
# The icon positions match scripts/make-dmg-background.swift, which draws the
# background; change both together.
set -eu

cd "$(dirname "$0")/.."
ROOT="$PWD"

fail() { echo "error: $*" >&2; exit 1; }

[ $# -ge 2 ] || fail "usage: scripts/make-dmg.sh APP OUT.dmg [VOLUME-NAME]"
APP="${1%/}"
OUT="$2"
VOLNAME="${3:-Bicycle}"
BACKGROUND="$ROOT/Resources/dmg/background.tiff"
ICON="$ROOT/design/brand/macos/AppIcon.icns"

[ -d "$APP" ] || fail "$APP is not a directory"
[ -f "$BACKGROUND" ] || fail "$BACKGROUND not found; run swift scripts/make-dmg-background.swift"
[ ! -e "/Volumes/$VOLNAME" ] || fail "a volume named $VOLNAME is already mounted; eject it first"

# The window's content is 660×440 points, the background's size. Finder's bounds include a 28-point
# title bar.
# macOS 26+ also shows a 40-point tab bar the .DS_Store cannot hide, so the background keeps
# everything in its top 400 points.
WIN_LEFT=200
WIN_TOP=120
WIN_RIGHT=$((WIN_LEFT + 660))
WIN_BOTTOM=$((WIN_TOP + 440 + 28))

WORK=$(mktemp -d "${TMPDIR:-/tmp}/bicycle-dmg.XXXXXX")
RW="$WORK/rw.dmg"
DEVICE=""
cleanup() {
  [ -n "$DEVICE" ] && hdiutil detach "$DEVICE" -force -quiet >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

# A read-write image first, with room for the .DS_Store and the background.
mkdir "$WORK/stage"
ditto "$APP" "$WORK/stage/Bicycle.app"
ln -s /Applications "$WORK/stage/Applications"
APP_MB=$(du -sm "$WORK/stage" | awk '{print $1}')
hdiutil create -volname "$VOLNAME" -srcfolder "$WORK/stage" -fs HFS+ \
  -format UDRW -size "$((APP_MB + APP_MB / 10 + 20))m" -ov "$RW" >/dev/null
rm -rf "$WORK/stage"

# Attached where Finder can see it (no -nobrowse), so Finder can lay it out.
ATTACH=$(hdiutil attach "$RW" -readwrite -noverify -noautoopen)
DEVICE=$(echo "$ATTACH" | awk '/Apple_HFS/ {print $1; exit}')
MOUNT="/Volumes/$VOLNAME"
[ -n "$DEVICE" ] && [ -d "$MOUNT" ] || fail "could not attach $RW at $MOUNT"

mkdir "$MOUNT/.background"
cp "$BACKGROUND" "$MOUNT/.background/background.tiff"

# Finder learns of a new volume a moment after hdiutil returns, so wait until Finder sees the disk,
# and try the layout three times.
for _ in $(seq 1 30); do
  osascript -e "tell application \"Finder\" to exists disk \"$VOLNAME\"" 2>/dev/null | grep -q true && break
  sleep 1
done

# Finder writes the layout into .DS_Store when the window closes. The second
# open and close makes sure the background and positions were saved.
layout() {
osascript <<EOF
tell application "Finder"
  tell disk "$VOLNAME"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    try
      set sidebar width of container window to 0
    end try
    set bounds of container window to {$WIN_LEFT, $WIN_TOP, $WIN_RIGHT, $WIN_BOTTOM}
    set viewOptions to the icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 128
    set text size of viewOptions to 13
    set background picture of viewOptions to file ".background:background.tiff"
    set position of item "Bicycle.app" of container window to {165, 190}
    set position of item "Applications" of container window to {495, 190}
    close
    open
    update without registering applications
    delay 2
    close
  end tell
end tell
EOF
}
LAID_OUT=""
for attempt in 1 2 3; do
  layout && LAID_OUT=1 && break
  echo "Finder layout attempt $attempt failed; retrying" >&2
  sleep 3
done
[ -n "$LAID_OUT" ] || fail "Finder could not lay out the dmg window (System Settings > Privacy & Security > Automation must allow this terminal to control Finder)"

# Finder can take a moment to write .DS_Store after the window closes.
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ -f "$MOUNT/.DS_Store" ] && break
  sleep 1
done
[ -f "$MOUNT/.DS_Store" ] || fail "Finder did not write $MOUNT/.DS_Store"
# The volume icon goes on after Finder is done: opening the window removes .VolumeIcon.icns and the
# custom-icon flag.
if [ -f "$ICON" ]; then
  cp "$ICON" "$MOUNT/.VolumeIcon.icns"
  SetFile -c icnC "$MOUNT/.VolumeIcon.icns" 2>/dev/null || true
  SetFile -a C "$MOUNT" 2>/dev/null || true
fi
chmod -Rf go-w "$MOUNT" 2>/dev/null || true
rm -rf "$MOUNT/.fseventsd"
sync

# Finder can hold the volume briefly; try a few times before forcing.
for _ in 1 2 3 4 5; do
  hdiutil detach "$DEVICE" -quiet && DEVICE="" && break
  sleep 2
done
[ -z "$DEVICE" ] || { hdiutil detach "$DEVICE" -force -quiet; DEVICE=""; }

rm -f "$OUT"
hdiutil convert "$RW" -format UDZO -imagekey zlib-level=9 -o "$OUT" >/dev/null
echo "wrote $OUT"
