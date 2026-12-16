#!/bin/bash
# Fetches the files Canvas.app ships with (scripts/bundled-assets.txt) into
# the repository: models under Models/, px0 under third_party/px0/. A file
# already present with the right SHA-256 is left alone. Each download goes to
# a .part file and moves into place only after its checksum matches.
#
# Every verified file is also kept in a cache shared by all checkouts and
# worktrees, named by its SHA-256. A checkout missing a file takes it from the
# cache as an APFS clone (no extra disk space) instead of downloading it again.
# BICYCLE_ASSET_CACHE overrides the cache directory.
#
#   scripts/fetch-assets.sh          fetch what is missing or wrong
#   scripts/fetch-assets.sh --check  verify only; download nothing
set -euo pipefail

cd "$(dirname "$0")/.."
MANIFEST="scripts/bundled-assets.txt"
CACHE="${BICYCLE_ASSET_CACHE:-$HOME/Library/Caches/Bicycle/assets}"

CHECK_ONLY=0
case "${1:-}" in
  "") ;;
  --check) CHECK_ONLY=1 ;;
  *) echo "usage: $0 [--check]" >&2; exit 2 ;;
esac

sha256() { shasum -a 256 "$1" | awk '{print $1}'; }
# Clone (APFS) or copy $1 to $2 through a temp file, so $2 is never partial.
# Steps are chained with && because set -e is off when the caller is in an ||
# list (remember), and a failed copy must not be moved into place.
place() {
  mkdir -p "$(dirname "$2")" &&
    { cp -c "$1" "$2.part" 2>/dev/null || cp "$1" "$2.part"; } &&
    mv -f "$2.part" "$2" ||
    { rm -f "$2.part"; return 1; }
}
# Keeps a verified file in the shared cache. Best effort: a read-only or
# missing cache never fails the fetch.
remember() { [ -f "$CACHE/$2" ] || place "$1" "$CACHE/$2" 2>/dev/null || true; }
# True when the cache holds a good copy of SHA-256 $1. A bad copy is removed so
# the next download replaces it.
cached() {
  [ -f "$CACHE/$1" ] || return 1
  [ "$(sha256 "$CACHE/$1")" = "$1" ] && return 0
  rm -f "$CACHE/$1"
  return 1
}

failed=0
while read -r name url sum dest extra; do
  case "$name" in ""|\#*) continue ;; esac
  if [ -z "$dest" ] || [ -n "${extra:-}" ]; then
    echo "error: $MANIFEST: malformed line for '$name'" >&2
    exit 1
  fi

  if [ -f "$dest" ] && [ "$(sha256 "$dest")" = "$sum" ]; then
    echo "ok       $name"
    [ "$CHECK_ONLY" = 1 ] || remember "$dest" "$sum"
  elif [ "$CHECK_ONLY" = 0 ] && cached "$sum"; then
    place "$CACHE/$sum" "$dest"
    echo "cached   $name"
  elif [ "$CHECK_ONLY" = 1 ]; then
    if [ -f "$dest" ]; then
      echo "MISMATCH $name: $dest does not have SHA-256 $sum" >&2
    else
      echo "MISSING  $name: $dest" >&2
    fi
    failed=1
  else
    echo "fetch    $name <- $url"
    mkdir -p "$(dirname "$dest")"
    part="$dest.part"
    rm -f "$part"
    if ! curl -fL --retry 3 --progress-bar -o "$part" "$url" </dev/null; then
      rm -f "$part"
      echo "error: download failed for $name ($url)" >&2
      exit 1
    fi
    got="$(sha256 "$part")"
    if [ "$got" != "$sum" ]; then
      rm -f "$part"
      echo "error: checksum mismatch for $name" >&2
      echo "  expected $sum" >&2
      echo "  got      $got" >&2
      exit 1
    fi
    mv -f "$part" "$dest"
    remember "$dest" "$sum"
    echo "ok       $name"
  fi

  if [ "$name" = "px0" ] && [ -f "$dest" ] && [ "$CHECK_ONLY" = 0 ]; then
    chmod +x "$dest"
  fi
done < "$MANIFEST"

if [ "$failed" = 1 ]; then
  echo "error: bundled assets are missing or wrong; run scripts/fetch-assets.sh" >&2
  exit 1
fi
