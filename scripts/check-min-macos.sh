#!/usr/bin/env bash
# Fails when a doc states a macOS version below the minimum Package.swift declares ("macOS 13+",
# "macOS 13.0 (Ventura)+", "macOS-13.0%2B", "macOS 13 or later"), or when build.sh's
# LSMinimumSystemVersion differs from it. A higher version passes, since features state their own
# minimums (on-device translation needs macOS 26+); so a too-high app requirement is not caught.
# Usage: check-min-macos.sh [--staged]
# Default: the working tree's copy of each tracked file. --staged: what the next commit holds.
set -euo pipefail

cd "$(dirname "$0")/.."

if [[ "${1:-}" == "--staged" ]]; then
    show() { git show ":$1"; }
    list_doc_files() { git ls-files -- '*.md' '*.html' '*.yml' '*.yaml' '*.mjs' ':!:Sources/**' ':!:Tests/**'; }
else
    show() { cat "$1"; }
    list_doc_files() {
        git ls-files --cached --others --exclude-standard -- '*.md' '*.html' '*.yml' '*.yaml' '*.mjs' ':!:Sources/**' ':!:Tests/**' | while IFS= read -r path; do
            [[ -f "$path" ]] && echo "$path"
        done
    }
fi

MIN="$(show Package.swift | sed -nE 's/.*\.macOS\(\.v([0-9]+)\).*/\1.0/p; s/.*\.macOS\("([0-9.]+)"\).*/\1/p' | head -1)"
if [[ -z "$MIN" ]]; then
    echo "check-min-macos.sh: found no .macOS(.vNN) or .macOS(\"NN.N\") platform in Package.swift." >&2
    exit 1
fi

with_minor() { [[ "$1" == *.* ]] && echo "$1" || echo "$1.0"; }
is_below_min() {
    local version min
    version="$(with_minor "$1")"
    min="$(with_minor "$MIN")"
    [[ "$version" != "$min" && "$(printf '%s\n%s\n' "$version" "$min" | sort -V | head -1)" == "$version" ]]
}

CLAIM='macOS[ -]([0-9]+(\.[0-9]+)?)( \([A-Za-z]+\))?(\+|%2B| or later)'
STATUS=0

while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    while IFS= read -r hit; do
        line="${hit%%:*}"
        while IFS= read -r version; do
            if is_below_min "$version"; then
                echo "$file:$line: states macOS $version, below the minimum Package.swift declares ($MIN); state $MIN or drop the version." >&2
                STATUS=1
            fi
        done < <(grep -oE "$CLAIM" <<< "${hit#*:}" | sed -E 's/^macOS[ -]([0-9]+(\.[0-9]+)?).*/\1/')
    done < <(show "$file" 2> /dev/null | grep -nE "$CLAIM" || true)
done < <(list_doc_files)

PLIST_MIN="$(show build.sh | awk '/<key>LSMinimumSystemVersion<\/key>/{getline; print}' | sed -nE 's/.*<string>([0-9.]+)<\/string>.*/\1/p')"
if [[ "$(with_minor "${PLIST_MIN:-none}")" != "$(with_minor "$MIN")" ]]; then
    echo "build.sh: LSMinimumSystemVersion is ${PLIST_MIN:-missing}, but Package.swift declares $MIN; make them match." >&2
    STATUS=1
fi

exit "$STATUS"
