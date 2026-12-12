#!/usr/bin/env bash
# Claude Code hook, reading the hook's JSON on stdin. `edited` (PostToolUse) lints the Swift file
# Claude just wrote; `changed` (Stop) runs `lint.sh --repo-only` and lints every Swift file changed
# since HEAD. Exit 2 hands the problems to Claude. Silent when the files pass or when this checkout
# cannot lint them as CI would.
set -euo pipefail

INPUT="$(cat)"
field() { plutil -extract "$1" raw -o - - <<< "$INPUT" 2> /dev/null; }
# The git directory a checkout shares with its worktrees.
repo_id() { git -C "$1" rev-parse --path-format=absolute --git-common-dir 2> /dev/null; }

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$PWD}"
PROJECT_ID="$(repo_id "$PROJECT_DIR")" || exit 0

case "${1:-}" in
    edited)
        FILE="$(field tool_input.file_path)" || exit 0
        [[ "$FILE" == *.swift && -f "$FILE" ]] || exit 0
        DIR="$(dirname "$FILE")"
        ;;
    changed)
        [[ "$(field stop_hook_active)" == "true" ]] && exit 0
        FILE=""
        DIR="$(field cwd)" || DIR="$PROJECT_DIR"
        [[ "$(repo_id "$DIR")" == "$PROJECT_ID" ]] || DIR="$PROJECT_DIR"
        ;;
    *)
        echo "usage: $0 edited|changed" >&2
        exit 1
        ;;
esac

# Lint with the checkout the file is in (this project or one of its worktrees), never another repo.
[[ "$(repo_id "$DIR")" == "$PROJECT_ID" ]] || exit 0
ROOT_DIR="$(git -C "$DIR" rev-parse --show-toplevel)"
[[ -f "$ROOT_DIR/scripts/lint.sh" && -f "$ROOT_DIR/.swiftlint.yml" ]] || exit 0
# The repository checks need only bash and git, so they run before the Swift tool checks below.
if [[ -z "$FILE" ]] && ! OUTPUT="$(bash "$ROOT_DIR/scripts/lint.sh" --repo-only 2>&1)"; then
    echo "Repository checks failed; fix them before finishing:" >&2
    echo "$OUTPUT" >&2
    exit 2
fi
# Missing tools or another SwiftLint version are for the developer to fix (lint.sh and the pre-commit
# hook report them); blocking Claude on them would only loop.
command -v swiftformat > /dev/null && command -v swiftlint > /dev/null || exit 0
PINNED_VERSION="$(sed -n 's/^swiftlint_version:[[:space:]]*["'\'']\{0,1\}\([^"'\''#[:space:]]*\).*/\1/p' "$ROOT_DIR/.swiftlint.yml")"
[[ -n "$PINNED_VERSION" && "$(swiftlint version)" == "$PINNED_VERSION" ]] || exit 0

if ! OUTPUT="$(bash "$ROOT_DIR/scripts/lint.sh" --files ${FILE:+"$FILE"} 2>&1)"; then
    if [[ -n "$FILE" ]]; then
        echo "Lint problems in $FILE:" >&2
    else
        echo "Changed Swift files have lint problems; fix them before finishing:" >&2
    fi
    echo "$OUTPUT" >&2
    echo "swiftformat <file> fixes formatting. Recheck with: bash scripts/lint.sh --files" >&2
    exit 2
fi
