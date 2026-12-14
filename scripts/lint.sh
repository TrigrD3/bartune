#!/usr/bin/env bash
# Usage: lint.sh [--format-only | --lint-only | --repo-only [--staged] | --files [path ...]]
# --files lints only the given Swift files, or with no paths the ones changed since HEAD
# (staged, unstaged or untracked), with the same SwiftFormat and SwiftLint config.
# --repo-only runs the repository checks (CLAUDE.md map, minimum macOS, no microphone usage description), which need only bash and git;
# --staged checks what the next commit holds instead of the working tree.
# With no flags, also checks Swift compiler SendableClosureCaptures errors.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd -P)"

MODE="${1:-all}"

run_repo_checks() {
    # Run both even when the first fails, so one pass reports every problem.
    local status=0
    echo "==> Checking the CLAUDE.md project map..."
    bash "$SCRIPT_DIR/check-claude-map.sh" "$@" || status=1
    echo "==> Checking stated minimum macOS versions..."
    bash "$SCRIPT_DIR/check-min-macos.sh" "$@" || status=1
    echo "==> Checking that nothing asks for the microphone..."
    local grep_scope=()
    [[ "${1:-}" == "--staged" ]] && grep_scope=(--cached)
    # BarTune never uses a mic, so it never declares a microphone usage description.
    if git -C "$ROOT_DIR" grep -n ${grep_scope[@]+"${grep_scope[@]}"} NSMicrophoneUsageDescription -- ':!scripts/lint.sh' ':!CLAUDE.md'; then
        echo "lint.sh: BarTune never uses the microphone; remove NSMicrophoneUsageDescription." >&2
        status=1
    fi
    return "$status"
}

if [[ "$MODE" == "--repo-only" ]]; then
    shift
    run_repo_checks "$@"
    exit 0
fi

if [[ "$MODE" == "--files" ]]; then
    shift
    if [[ $# -eq 0 ]]; then
        while IFS= read -r -d '' path; do
            set -- "$@" "$ROOT_DIR/$path"
        done < <(
            git -C "$ROOT_DIR" diff -z --name-only --diff-filter=d HEAD -- '*.swift'
            git -C "$ROOT_DIR" ls-files -z --others --exclude-standard -- '*.swift'
        )
    fi
    # Keep what a full run lints: existing Swift files under Sources/ or Tests/.
    # Relative paths are resolved from the caller's directory.
    FILES=()
    for path in "$@"; do
        [[ "$path" == *.swift && -f "$path" ]] || continue
        path="$(cd "$(dirname "$path")" && pwd -P)/$(basename "$path")"
        case "${path#"$ROOT_DIR"/}" in
            Sources/* | Tests/*) FILES+=("${path#"$ROOT_DIR"/}") ;;
        esac
    done
    cd "$ROOT_DIR"
    if [[ ${#FILES[@]} -eq 0 ]]; then
        echo "==> No Swift files to lint."
        exit 0
    fi
    SWIFTLINT_ARGS=()
    if [[ -f "$ROOT_DIR/.swiftlint-baseline.json" ]]; then
        SWIFTLINT_ARGS+=(--baseline "$ROOT_DIR/.swiftlint-baseline.json")
    fi
    # Run both tools even when the first fails, so one pass reports every problem.
    STATUS=0
    echo "==> Checking SwiftFormat..."
    swiftformat "${FILES[@]}" --lint || STATUS=1
    echo "==> Running SwiftLint..."
    swiftlint lint ${SWIFTLINT_ARGS[@]+"${SWIFTLINT_ARGS[@]}"} "${FILES[@]}" || STATUS=1
    exit "$STATUS"
fi

cd "$ROOT_DIR"

if [[ "$MODE" == "--format-only" || "$MODE" == "all" ]]; then
    echo "==> Checking SwiftFormat..."
    swiftformat Sources Tests --lint
fi

if [[ "$MODE" == "--lint-only" || "$MODE" == "all" ]]; then
    SWIFTLINT_ARGS=()
    if [[ -f "$ROOT_DIR/.swiftlint-baseline.json" ]]; then
        SWIFTLINT_ARGS+=(--baseline "$ROOT_DIR/.swiftlint-baseline.json")
    fi
    echo "==> Running SwiftLint..."
    swiftlint lint ${SWIFTLINT_ARGS[@]+"${SWIFTLINT_ARGS[@]}"}
fi

if [[ "$MODE" == "all" ]]; then
    echo "==> Checking Swift compiler SendableClosureCaptures..."
    swift build --build-tests -Xswiftc -Werror -Xswiftc SendableClosureCaptures
    run_repo_checks
fi
