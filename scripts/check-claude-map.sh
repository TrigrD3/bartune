#!/usr/bin/env bash
# Fails when CLAUDE.md's Project Structure map and the files disagree: every file under
# Sources/BarTune, scripts, .github/workflows and .github/scripts needs a map line, and every
# Sources/BarTune file the map names must exist.
# Usage: check-claude-map.sh [--staged]
# Default: the working tree, untracked files included. --staged: what the next commit holds.
set -euo pipefail

cd "$(dirname "$0")/.."
DIRS=(Sources/BarTune scripts .github/workflows .github/scripts)

if [[ "${1:-}" == "--staged" ]]; then
    MAP_SOURCE="$(git show :CLAUDE.md)"
    list_files() { git ls-files -- "${DIRS[@]}"; }
else
    MAP_SOURCE="$(cat CLAUDE.md)"
    list_files() {
        git ls-files --cached --others --exclude-standard -- "${DIRS[@]}" | while IFS= read -r path; do
            [[ -f "$path" ]] && echo "$path"
        done
    }
fi

MAP="$(awk '/^## Project Structure/{f=1; next} f && /^```/{c++; if (c == 2) exit; next} f && c == 1' <<< "$MAP_SOURCE")"
FILES="$(list_files | sort -u)"
STATUS=0

while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    # Test files are covered by the line of the script they test.
    [[ "$path" == *.test.mjs || "$path" == scripts/test_* ]] && continue
    base="$(sed 's/[][\.*^$+?(){}|]/\\&/g' <<< "${path##*/}")"
    if ! grep -qE "(^|[[:space:]/])${base}([[:space:]]|$)" <<< "$MAP"; then
        echo "CLAUDE.md: $path is not in the Project Structure map; add a one-line entry for it under its folder." >&2
        STATUS=1
    fi
done <<< "$FILES"

while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    if ! grep -qxF "Sources/BarTune/$name" <<< "$FILES"; then
        echo "CLAUDE.md: the Project Structure map lists Sources/BarTune/$name, which does not exist; remove or rename its line." >&2
        STATUS=1
    fi
done < <(awk '/^Sources\/BarTune\//{f=1; next} /^[^ ]/{f=0} f && $1 ~ /\.swift$/ {print $1}' <<< "$MAP")

exit "$STATUS"
