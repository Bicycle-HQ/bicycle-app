#!/usr/bin/env bash
# Fails when portable code (every target of Packages/BicycleCore, built for
# WebAssembly) reaches for the host outside a guard (docs/web/plan.md §5.3):
#
# 1. An Apple-only module imported outside an `#if canImport(...)`,
#    `#if os(macOS)` or `#if !os(WASI)` block, checked as "the line before
#    the import opens such a block".
# 2. A host-only API used outside such a block: `DispatchQueue`, `Process(`,
#    `URLSession`, `Bundle.main`, `FileManager`. Blocks are tracked through
#    `#if`/`#elseif`/`#else`/`#endif` (the `#else` of `#if os(WASI)` counts
#    as guarded); comment lines are skipped. A use that is known to be safe
#    is listed in scripts/portable-api-allowlist.txt as
#    "<path> | <the line, trimmed>", with the reason in that file.
#
# Usage: scripts/check-portable-imports.sh [dir ...]
#   (default: the source folder of every target in Packages/BicycleCore/Sources)
set -euo pipefail

cd "$(dirname "$0")/.."
dirs=("$@")
if [ ${#dirs[@]} -eq 0 ]; then
    # Each entry there is a symlink to Sources/<Target>.
    for link in Packages/BicycleCore/Sources/*; do
        dirs+=("Sources/$(basename "$link")")
    done
fi

forbidden='CoreGraphics|CryptoKit|ImageIO|UniformTypeIdentifiers|Darwin|AppKit|SwiftUI|AVFoundation|SQLite3|Accelerate|Compression|Dispatch|Network|CoreServices|PDFKit|Observation|Vision|CoreML'

failures=$(find "${dirs[@]}" -name '*.swift' -print0 | xargs -0 awk -v forbidden="$forbidden" '
    FNR == 1 { previous = "" }
    {
        line = $0
        if (line ~ "^[[:space:]]*(@[A-Za-z_]+[[:space:]]+)*import[[:space:]]+(class |struct |enum |protocol |func |var |let |typealias )?(" forbidden ")([[:space:].]|$)") {
            if (previous !~ /^[[:space:]]*#(if|elseif)[[:space:]].*(canImport\(|os\(macOS\)|!os\(WASI\))/) {
                printf "%s:%d: %s\n", FILENAME, FNR, line
            }
        }
        if (line !~ /^[[:space:]]*$/) previous = line
    }
')

if [ -n "$failures" ]; then
    echo "Unguarded Apple-only imports in portable code:" >&2
    echo "$failures" >&2
    echo "Wrap each in #if canImport(<Module>) ... #endif (or #if os(macOS) / #if !os(WASI))." >&2
    exit 1
fi

allowlist=scripts/portable-api-allowlist.txt
[ -f "$allowlist" ] || allowlist=/dev/null
apis='DispatchQueue|(^|[^A-Za-z_.])Process\\(|URLSession|Bundle\\.main|FileManager'

uses=$(find "${dirs[@]}" -name '*.swift' -print0 | xargs -0 awk -v pattern="$apis" -v allowlist="$allowlist" '
    BEGIN {
        while ((getline entry < allowlist) > 0) {
            if (entry ~ /^[[:space:]]*(#|$)/) continue
            allowed[entry] = 1
        }
    }
    FNR == 1 { depth = 0; delete guarded; delete wasi }
    {
        line = $0
        stripped = line
        sub(/^[[:space:]]+/, "", stripped)
        sub(/[[:space:]]+$/, "", stripped)
        if (stripped ~ /^#(if|elseif)[[:space:]]/) {
            if (stripped ~ /^#if[[:space:]]/) depth++
            guarded[depth] = (stripped ~ /canImport\(|os\(macOS\)|os\(iOS\)|!os\(WASI\)|!arch\(wasm32\)/) ? 1 : 0
            wasi[depth] = (stripped ~ /os\(WASI\)|arch\(wasm32\)/ && stripped !~ /!os\(WASI\)|!arch\(wasm32\)/) ? 1 : 0
            next
        }
        if (stripped ~ /^#else/) {
            guarded[depth] = wasi[depth] ? 1 : 0
            wasi[depth] = 0
            next
        }
        if (stripped ~ /^#endif/) { if (depth > 0) depth--; next }
        if (stripped ~ /^(\/\/|\*)/) next
        code = line
        sub(/\/\/.*$/, "", code)
        if (code !~ pattern) next
        for (i = 1; i <= depth; i++) if (guarded[i]) next
        if ((FILENAME " | " stripped) in allowed) next
        printf "%s:%d: %s\n", FILENAME, FNR, stripped
    }
')

if [ -n "$uses" ]; then
    echo "Unguarded host-only API uses in portable code:" >&2
    echo "$uses" >&2
    echo "Guard each with #if !os(WASI) (or canImport), put it behind a port, or list it in" >&2
    echo "$allowlist with the reason it never runs in the browser." >&2
    exit 1
fi
echo "Portable imports and host APIs OK: ${dirs[*]}"
