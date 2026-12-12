#!/usr/bin/env python3
"""Diff-scoped mutation check for Swift sources and XCTest suites.

For each guard, if, early return, or standalone call added under Sources/
between --base and --head (capped at --max-mutants), deletes that statement,
rebuilds tests incrementally, and runs the test methods added or changed in
the diff. Fails if any mutant survives or if a killing test fails to kill the
mutant consistently across --flaky-reruns isolated runs.
"""

from __future__ import annotations

import argparse
import datetime as dt
import os
import re
import signal
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Sequence

EXEMPT_PATTERN = re.compile(
    r"//\s*mutation-exempt:\s*(?P<reason>.+?)\s*(?:,|—|-)\s*expires\s+(?P<expires>\d{4}-\d{2}-\d{2})\s*,\s*approved by\s+(?P<approver>@[A-Za-z0-9_-]+)\s*$"
)
XCTEST_FAILED_PATTERN = re.compile(
    r"Test Case '-\[BarTuneTests\.(\w+) (\w+)\]' failed"
)
EXECUTED_TESTS_PATTERN = re.compile(r"Executed (\d+) tests?, with (\d+) failures?")

NON_CALL_START_KEYWORDS = frozenset(
    {
        "let",
        "var",
        "func",
        "init",
        "deinit",
        "subscript",
        "struct",
        "class",
        "enum",
        "protocol",
        "extension",
        "typealias",
        "associatedtype",
        "import",
        "if",
        "else",
        "guard",
        "switch",
        "case",
        "default",
        "for",
        "while",
        "repeat",
        "do",
        "catch",
        "return",
        "throw",
        "break",
        "continue",
        "fallthrough",
        "defer",
        "where",
        "static",
        "private",
        "fileprivate",
        "internal",
        "public",
        "open",
        "override",
        "final",
        "mutating",
        "nonmutating",
        "convenience",
        "required",
        "weak",
        "unowned",
        "lazy",
        "actor",
        "nonisolated",
        "precedencegroup",
        "operator",
        "indirect",
    }
)

CONTINUATION_OPERATORS = frozenset(
    {
        ".",
        ",",
        ":",
        "?",
        "??",
        "->",
        "=",
        "+",
        "-",
        "*",
        "/",
        "%",
        "&&",
        "||",
        "==",
        "!=",
        "<",
        ">",
        "<=",
        ">=",
        "&",
        "|",
        "^",
        "<<",
        ">>",
        "+=",
        "-=",
        "*=",
        "/=",
    }
)

TYPE_DECL_KEYWORDS = frozenset({"struct", "class", "enum", "protocol", "extension", "actor"})


@dataclass(frozen=True)
class Token:
    kind: str  # 'ident', 'punct', 'op', 'string', 'other'
    value: str
    start: int
    end: int
    line: int
    col: int


@dataclass(frozen=True)
class CandidateMutant:
    file: str
    kind: str  # 'guard', 'if', 'early_return', 'standalone_call'
    start_line: int
    end_line: int
    start_offset: int
    end_offset: int
    replacement: str
    statement_preview: str


@dataclass(frozen=True)
class ExemptionError:
    file: str
    line: int
    message: str


@dataclass(frozen=True)
class TestMethodInfo:
    class_name: str
    method_name: str
    start_line: int
    end_line: int


@dataclass(frozen=True)
class HelperMethodInfo:
    class_name: str
    name: str
    start_line: int
    end_line: int


@dataclass(frozen=True)
class ClassInfo:
    name: str
    start_line: int
    end_line: int
    is_test_case: bool


def tokenize_swift(source: str) -> list[Token]:
    """Tokenizes Swift code while skipping comments and string interiors."""
    tokens: list[Token] = []
    n = len(source)
    i = 0
    line = 1
    line_start = 0
    interp_stack: list[int] = []  # paren depth inside \(...) interpolations

    def advance_char(idx: int) -> tuple[int, int, int]:
        nonlocal line, line_start
        ch = source[idx]
        if ch == "\n":
            line += 1
            line_start = idx + 1
        return idx + 1, line, line_start

    def skip_line_comment(idx: int) -> int:
        while idx < n and source[idx] != "\n":
            idx += 1
        return idx

    def skip_block_comment(idx: int) -> int:
        depth = 1
        idx += 2
        while idx < n and depth > 0:
            if source.startswith("/*", idx):
                depth += 1
                idx += 2
            elif source.startswith("*/", idx):
                depth -= 1
                idx += 2
            else:
                idx, _, _ = advance_char(idx)
        return idx

    def skip_string(idx: int) -> int:
        nonlocal line, line_start
        hashes = 0
        while idx + hashes < n and source[idx + hashes] == "#":
            hashes += 1
        quote_idx = idx + hashes
        is_multiline = source.startswith('"""', quote_idx)
        delim = ('"""' if is_multiline else '"') + ("#" * hashes)
        idx = quote_idx + (3 if is_multiline else 1)
        escape_prefix = "\\" + ("#" * hashes)
        while idx < n:
            if source.startswith(delim, idx):
                return idx + len(delim)
            if source.startswith(escape_prefix + "(", idx):
                idx += len(escape_prefix) + 1
                interp_depth = 1
                while idx < n and interp_depth > 0:
                    if source[idx] == "(":
                        interp_depth += 1
                        idx += 1
                    elif source[idx] == ")":
                        interp_depth -= 1
                        idx += 1
                    elif source.startswith("//", idx):
                        idx = skip_line_comment(idx)
                    elif source.startswith("/*", idx):
                        idx = skip_block_comment(idx)
                    elif source[idx] == '"' or (
                        source[idx] == "#" and re.match(r'#+["]', source[idx:])
                    ):
                        idx = skip_string(idx)
                    else:
                        idx, _, _ = advance_char(idx)
                continue
            if source.startswith(escape_prefix, idx) and idx + len(escape_prefix) < n:
                idx += len(escape_prefix)
                idx, _, _ = advance_char(idx)
                continue
            if not is_multiline and source[idx] == "\n":
                return idx
            idx, _, _ = advance_char(idx)
        return idx

    while i < n:
        ch = source[i]
        if ch == "\n":
            i, _, _ = advance_char(i)
            continue
        if ch in (" ", "\t", "\r"):
            i += 1
            continue
        if source.startswith("//", i):
            i = skip_line_comment(i)
            continue
        if source.startswith("/*", i):
            i = skip_block_comment(i)
            continue
        if ch == '"' or (ch == "#" and re.match(r'^#+"', source[i:])):
            tok_line = line
            tok_col = i - line_start + 1
            start = i
            i = skip_string(i)
            tokens.append(Token("string", source[start:i], start, i, tok_line, tok_col))
            continue

        tok_line = line
        tok_col = i - line_start + 1

        if ch in "(){}[],;":
            tokens.append(Token("punct", ch, i, i + 1, tok_line, tok_col))
            i += 1
            continue

        if ch in ("#", "@") and i + 1 < n and (source[i + 1].isalpha() or source[i + 1] == "_"):
            j = i + 2
            while j < n and (source[j].isalnum() or source[j] == "_"):
                j += 1
            tokens.append(Token("directive", source[i:j], i, j, tok_line, tok_col))
            i = j
            continue

        if ch.isalpha() or ch == "_":
            j = i + 1
            while j < n and (source[j].isalnum() or source[j] == "_"):
                j += 1
            tokens.append(Token("ident", source[i:j], i, j, tok_line, tok_col))
            i = j
            continue

        if ch.isdigit():
            j = i + 1
            while j < n and (source[j].isalnum() or source[j] in "._"):
                j += 1
            tokens.append(Token("other", source[i:j], i, j, tok_line, tok_col))
            i = j
            continue

        # Multi-char operators
        matched_op = None
        for op in ("??", "->", "==", "!=", "<=", ">=", "&&", "||", "+=", "-=", "*=", "/=", "<<", ">>"):
            if source.startswith(op, i):
                matched_op = op
                break
        if matched_op:
            tokens.append(Token("op", matched_op, i, i + len(matched_op), tok_line, tok_col))
            i += len(matched_op)
            continue

        tokens.append(Token("op", ch, i, i + 1, tok_line, tok_col))
        i += 1

    return tokens


def find_matching_brace(tokens: Sequence[Token], open_idx: int) -> int | None:
    depth = 0
    for idx in range(open_idx, len(tokens)):
        val = tokens[idx].value
        if val == "{":
            depth += 1
        elif val == "}":
            depth -= 1
            if depth == 0:
                return idx
    return None


def find_matching_paren(tokens: Sequence[Token], open_idx: int) -> int | None:
    depth = 0
    for idx in range(open_idx, len(tokens)):
        val = tokens[idx].value
        if val == "(":
            depth += 1
        elif val == ")":
            depth -= 1
            if depth == 0:
                return idx
    return None


def compute_token_depths(tokens: Sequence[Token]) -> list[tuple[int, int, int, bool]]:
    """Returns (brace_depth, paren_depth, bracket_depth, is_code_block) before each token."""
    depths: list[tuple[int, int, int, bool]] = []
    brace_stack: list[bool] = []  # True if code block, False if type/decl block
    paren = 0
    bracket = 0

    for idx, tok in enumerate(tokens):
        is_code = brace_stack[-1] if brace_stack else False
        depths.append((len(brace_stack), paren, bracket, is_code))
        if tok.value == "(":
            paren += 1
        elif tok.value == ")":
            paren = max(0, paren - 1)
        elif tok.value == "[":
            bracket += 1
        elif tok.value == "]":
            bracket = max(0, bracket - 1)
        elif tok.value == "{":
            # Determine if this '{' opens a type declaration (struct/class/enum/protocol/extension/actor)
            is_type_block = False
            lookback = idx - 1
            while lookback >= 0 and tokens[lookback].value not in ("{", "}", ";"):
                if tokens[lookback].kind == "ident" and tokens[lookback].value in TYPE_DECL_KEYWORDS:
                    is_type_block = True
                    break
                if tokens[lookback].kind == "ident" and tokens[lookback].value in (
                    "func",
                    "init",
                    "deinit",
                    "if",
                    "else",
                    "guard",
                    "for",
                    "while",
                    "repeat",
                    "do",
                    "catch",
                    "switch",
                    "defer",
                ):
                    break
                lookback -= 1
            brace_stack.append(not is_type_block)
        elif tok.value == "}":
            if brace_stack:
                brace_stack.pop()
    return depths


def check_exemption(
    lines: Sequence[str], start_line: int, file_path: str
) -> tuple[bool, ExemptionError | None]:
    """Checks same-line and immediately preceding comment lines for // mutation-exempt:."""
    candidate_lines: list[int] = [start_line]
    cursor = start_line - 1
    while cursor >= 1:
        stripped = lines[cursor - 1].strip()
        if stripped.startswith("//"):
            candidate_lines.append(cursor)
            cursor -= 1
        else:
            break

    for line_no in candidate_lines:
        text = lines[line_no - 1]
        if "mutation-exempt:" not in text:
            continue
        match = EXEMPT_PATTERN.search(text)
        if not match:
            return (
                False,
                ExemptionError(
                    file_path,
                    line_no,
                    f"{file_path}:{line_no}: malformed // mutation-exempt: comment; expected '// mutation-exempt: <reason>, expires YYYY-MM-DD, approved by @<handle>'",
                ),
            )
        reason = match.group("reason").strip()
        expires_str = match.group("expires")
        try:
            expires_date = dt.date.fromisoformat(expires_str)
        except ValueError:
            return (
                False,
                ExemptionError(
                    file_path,
                    line_no,
                    f"{file_path}:{line_no}: invalid expiry date '{expires_str}' in // mutation-exempt:",
                ),
            )
        if not reason:
            return (
                False,
                ExemptionError(
                    file_path,
                    line_no,
                    f"{file_path}:{line_no}: missing reason in // mutation-exempt:",
                ),
            )
        if expires_date < dt.date.today():
            return (
                False,
                ExemptionError(
                    file_path,
                    line_no,
                    f"{file_path}:{line_no}: // mutation-exempt: expired on {expires_str}",
                ),
            )
        return True, None
    return False, None


def is_statement_start(tokens: Sequence[Token], depths: Sequence[tuple[int, int, int, bool]], idx: int) -> bool:
    brace, paren, bracket, is_code = depths[idx]
    if not is_code or brace == 0:
        return False
    tok = tokens[idx]
    if tok.value in (")", "]", "}", ",", ";", "else", "catch"):
        return False
    if idx == 0:
        return False
    prev = tokens[idx - 1]
    if prev.value in ("{", ";"):
        return True
    if prev.value == "}":
        # '}' closed a sub-block or statement; new statement unless continuation like .map / ) / ,
        return tok.value not in (".", "(", "[")
    # Must be on a new line at the block's own paren/bracket depth
    if tok.line == prev.line:
        return False
    if prev.value in ("(", "[", "{"):
        return False
    if prev.kind == "op" and prev.value in CONTINUATION_OPERATORS:
        return False
    if prev.value == ":" and _is_switch_case_colon(tokens, idx - 1):
        return True
    if prev.value in (":", ","):
        return False
    if tok.value == "." or (tok.kind == "op" and tok.value in ("&&", "||", "??", "?", ":")):
        return False
    # Check that current token is at the enclosing block's paren/bracket depth (same as the opening '{')
    for j in range(idx - 1, -1, -1):
        jb, jp, jbr, _ = depths[j]
        if tokens[j].value == "{" and jb == brace - 1:
            return paren == jp and bracket == jbr
    return paren == 0 and bracket == 0


def _is_switch_case_colon(tokens: Sequence[Token], colon_idx: int) -> bool:
    for j in range(colon_idx - 1, -1, -1):
        v = tokens[j].value
        if v in ("{", "}", ";"):
            return False
        if v in ("case", "default"):
            return True
    return False


def statement_end_index(
    tokens: Sequence[Token],
    depths: Sequence[tuple[int, int, int, bool]],
    start_idx: int,
) -> int:
    """Finds the inclusive last token index of a simple expression/return statement."""
    base_brace, base_paren, base_bracket, _ = depths[start_idx]
    idx = start_idx
    while idx + 1 < len(tokens):
        cur = tokens[idx]
        nxt = tokens[idx + 1]
        nxt_brace, nxt_paren, nxt_bracket, _ = depths[idx + 1]
        if nxt.value == ";" and nxt_brace == base_brace and nxt_paren == base_paren and nxt_bracket == base_bracket:
            return idx + 1
        if nxt.value == "}" and nxt_brace == base_brace and nxt_paren == base_paren and nxt_bracket == base_bracket:
            return idx
        # If next token is on a new line at the base depth and is not a continuation:
        if (
            nxt.line > cur.line
            and nxt_brace == base_brace
            and nxt_paren == base_paren
            and nxt_bracket == base_bracket
        ):
            if cur.kind == "op" and cur.value in CONTINUATION_OPERATORS:
                idx += 1
                continue
            if cur.value in ("(", "[", "{", ",", ":", "return"):
                # 'return' alone on a line ends if next token starts a statement at same indent/depth
                if cur.value == "return" and nxt.value in NON_CALL_START_KEYWORDS | {"}", "case", "default"}:
                    return idx
                if cur.value == "return" and nxt.line > cur.line:
                    return idx
                idx += 1
                continue
            if nxt.value in (".", "(", "[", "&&", "||", "??", "?", ":"):
                idx += 1
                continue
            if nxt.kind == "op" and nxt.value in CONTINUATION_OPERATORS:
                idx += 1
                continue
            return idx
        # Check same-line statement boundaries after '}'
        if cur.value == "}" and nxt_brace == base_brace and nxt_paren == base_paren and nxt_bracket == base_bracket:
            if nxt.value not in (".", "(", "[", "else", "catch", ")"):
                return idx
        idx += 1
    return idx


def find_guard_end_index(
    tokens: Sequence[Token],
    depths: Sequence[tuple[int, int, int, bool]],
    guard_idx: int,
) -> tuple[int, bool] | None:
    """Returns (end_token_idx, has_binding) for a guard statement."""
    base_brace, base_paren, base_bracket, _ = depths[guard_idx]
    has_binding = False
    idx = guard_idx + 1
    while idx < len(tokens):
        b, p, br, _ = depths[idx]
        tok = tokens[idx]
        if b == base_brace and p == base_paren and br == base_bracket:
            if tok.kind == "ident" and tok.value in ("let", "var", "case"):
                has_binding = True
            if tok.kind == "ident" and tok.value == "else":
                if idx + 1 < len(tokens) and tokens[idx + 1].value == "{":
                    close_idx = find_matching_brace(tokens, idx + 1)
                    if close_idx is not None:
                        return close_idx, has_binding
                return None
        idx += 1
    return None


def find_if_span(
    tokens: Sequence[Token],
    depths: Sequence[tuple[int, int, int, bool]],
    if_idx: int,
) -> tuple[int, int, int | None, bool, bool] | None:
    """Returns (open_brace_idx, close_brace_idx, else_idx_or_none, has_binding, is_availability)."""
    base_brace, base_paren, base_bracket, _ = depths[if_idx]
    has_binding = False
    is_availability = False
    idx = if_idx + 1
    last_open_brace: int | None = None
    last_close_brace: int | None = None

    while idx < len(tokens):
        b, p, br, _ = depths[idx]
        tok = tokens[idx]
        if b == base_brace and p == base_paren and br == base_bracket:
            if tok.kind == "directive" and tok.value in ("#available", "#unavailable"):
                is_availability = True
            if tok.kind == "ident" and tok.value in ("let", "var", "case"):
                has_binding = True
            if tok.value == "{":
                close_idx = find_matching_brace(tokens, idx)
                if close_idx is None:
                    return None
                last_open_brace = idx
                last_close_brace = close_idx
                # Look at token after close_idx to see if condition continued (e.g. trailing closure)
                after = close_idx + 1
                if after < len(tokens) and tokens[after].value == "else":
                    return last_open_brace, last_close_brace, after, has_binding, is_availability
                if after < len(tokens) and (
                    tokens[after].value in (".", "(", "[", ",", "&&", "||", "==", "!=", "<", ">", "{")
                ):
                    idx = close_idx + 1
                    continue
                return last_open_brace, last_close_brace, None, has_binding, is_availability
        idx += 1
    return None


def is_early_return(
    tokens: Sequence[Token],
    depths: Sequence[tuple[int, int, int, bool]],
    start_idx: int,
    end_idx: int,
    base_brace: int,
) -> bool:
    nxt = end_idx + 1
    if nxt >= len(tokens):
        return False
    nxt_tok = tokens[nxt]
    nxt_brace, _, _, _ = depths[nxt]
    if nxt_brace == base_brace and nxt_tok.value not in ("}", "case", "default"):
        return True
    # Also an early return if it ends a single-branch `if` block followed by more statements in the outer block.
    if nxt_tok.value == "}" and nxt_brace == base_brace:
        after = nxt + 1
        if after < len(tokens) and tokens[after].value != "else":
            after_brace, _, _, _ = depths[after]
            if after_brace == base_brace - 1 and tokens[after].value not in ("}", "case", "default"):
                # Confirm the enclosing block was an `if` (not a `func` or `else`)
                for j in range(start_idx - 1, -1, -1):
                    if tokens[j].value == "{" and depths[j][0] == base_brace - 1:
                        if j > 0 and tokens[j - 1].value == "else":
                            return False
                        for k in range(j - 1, max(-1, j - 30), -1):
                            if tokens[k].value in ("{", "}", ";"):
                                break
                            if tokens[k].kind == "ident" and tokens[k].value == "if":
                                return True
                            if tokens[k].kind == "ident" and tokens[k].value in ("func", "init", "for", "while"):
                                return False
                        break
    return False


def is_single_expr_function_body(
    tokens: Sequence[Token],
    depths: Sequence[tuple[int, int, int, bool]],
    start_idx: int,
    end_idx: int,
) -> bool:
    """True when statement is the sole expression in a non-void function or closure (possible implicit return)."""
    base_brace = depths[start_idx][0]
    prev_tok = tokens[start_idx - 1] if start_idx > 0 else None
    nxt_tok = tokens[end_idx + 1] if end_idx + 1 < len(tokens) else None
    if prev_tok and prev_tok.value == "in" and nxt_tok and nxt_tok.value == "}":
        return True
    if nxt_tok and nxt_tok.value == "}" and depths[end_idx + 1][0] == base_brace:
        for j in range(start_idx - 1, -1, -1):
            if tokens[j].value == "{" and depths[j][0] == base_brace - 1:
                if prev_tok and prev_tok.value == "{":
                    # Trailing closure `{ foo() }` (preceded by `)` or identifier on call, not `if`/`else`/`for`/`do`/`func`)
                    if j > 0 and tokens[j - 1].value not in ("else", "do") and tokens[j - 1].kind != "ident":
                        return True
                for k in range(j - 1, max(-1, j - 30), -1):
                    if tokens[k].value in ("{", "}", ";"):
                        break
                    if tokens[k].value == "->":
                        return True
                break
    return False


def line_span_offsets(source: str, start_line: int, end_line: int) -> tuple[int, int]:
    """Returns byte/char offsets [start, end) covering full lines start_line..end_line (1-based)."""
    line_starts = [0]
    for i, ch in enumerate(source):
        if ch == "\n":
            line_starts.append(i + 1)
    start_off = line_starts[start_line - 1]
    end_off = line_starts[end_line] if end_line < len(line_starts) else len(source)
    return start_off, end_off


def blank_lines_preserving_line_numbers(source: str, start_off: int, end_off: int) -> str:
    chunk = source[start_off:end_off]
    return "".join("\n" if ch == "\n" else "" for ch in chunk)


def extract_mutants_for_file(
    rel_path: str,
    source: str,
    added_lines: set[int],
) -> tuple[list[CandidateMutant], list[ExemptionError]]:
    """Extracts candidate mutants and exemption errors for a Swift source file."""
    lines = source.splitlines()
    tokens = tokenize_swift(source)
    depths = compute_token_depths(tokens)
    mutants: list[CandidateMutant] = []
    errors: list[ExemptionError] = []
    covered_ranges: list[tuple[int, int]] = []  # (start_line, end_line) already mutated as a block

    def is_inside_covered(line_no: int) -> bool:
        return any(s <= line_no <= e for s, e in covered_ranges)

    idx = 0
    while idx < len(tokens):
        tok = tokens[idx]
        if tok.line not in added_lines:
            idx += 1
            continue
        if not is_statement_start(tokens, depths, idx):
            idx += 1
            continue
        if is_inside_covered(tok.line):
            idx += 1
            continue

        base_brace, base_paren, base_bracket, _ = depths[idx]

        # 1. guard
        if tok.kind == "ident" and tok.value == "guard":
            res = find_guard_end_index(tokens, depths, idx)
            if res is None:
                idx += 1
                continue
            end_idx, has_binding = res
            if has_binding:
                idx = end_idx + 1
                continue
            end_line = tokens[end_idx].line
            exempt, err = check_exemption(lines, tok.line, rel_path)
            if err:
                errors.append(err)
            if not exempt and not err:
                start_off, end_off = line_span_offsets(source, tok.line, end_line)
                mutants.append(
                    CandidateMutant(
                        file=rel_path,
                        kind="guard",
                        start_line=tok.line,
                        end_line=end_line,
                        start_offset=start_off,
                        end_offset=end_off,
                        replacement=blank_lines_preserving_line_numbers(source, start_off, end_off),
                        statement_preview=lines[tok.line - 1].strip(),
                    )
                )
            covered_ranges.append((tok.line, end_line))
            idx = end_idx + 1
            continue

        # 2. if condition
        if tok.kind == "ident" and tok.value == "if":
            prev_tok = tokens[idx - 1] if idx > 0 else None
            if prev_tok and prev_tok.value in ("=", "return", "else", "(", ",", ":"):
                idx += 1
                continue
            if prev_tok and prev_tok.line == tok.line:
                idx += 1
                continue
            span = find_if_span(tokens, depths, idx)
            if span is None:
                idx += 1
                continue
            open_b, close_b, else_idx, has_binding, is_availability = span
            if is_availability:
                idx += 1
                continue
            end_line = tokens[close_b].line
            exempt, err = check_exemption(lines, tok.line, rel_path)
            if err:
                errors.append(err)
            if not exempt and not err:
                if else_idx is None:
                    start_off, end_off = line_span_offsets(source, tok.line, end_line)
                    mutants.append(
                        CandidateMutant(
                            file=rel_path,
                            kind="if",
                            start_line=tok.line,
                            end_line=end_line,
                            start_offset=start_off,
                            end_offset=end_off,
                            replacement=blank_lines_preserving_line_numbers(source, start_off, end_off),
                            statement_preview=lines[tok.line - 1].strip(),
                        )
                    )
                    # If the if-body only contains one return/call, cover it so we don't duplicate
                    if end_line - tok.line <= 3:
                        covered_ranges.append((tok.line, end_line))
                elif not has_binding:
                    # Replace condition between 'if' and '{' with 'false'
                    cond_start = tokens[idx + 1].start
                    cond_end = tokens[open_b].start
                    cond_chunk = source[cond_start:cond_end]
                    newlines = "\n" * cond_chunk.count("\n")
                    mutants.append(
                        CandidateMutant(
                            file=rel_path,
                            kind="if",
                            start_line=tok.line,
                            end_line=tokens[open_b].line,
                            start_offset=cond_start,
                            end_offset=cond_end,
                            replacement=f"false {newlines}",
                            statement_preview=lines[tok.line - 1].strip(),
                        )
                    )
            idx += 1
            continue

        # 3. early return
        if tok.kind == "ident" and tok.value == "return":
            end_idx = statement_end_index(tokens, depths, idx)
            if is_early_return(tokens, depths, idx, end_idx, base_brace):
                end_line = tokens[end_idx].line
                exempt, err = check_exemption(lines, tok.line, rel_path)
                if err:
                    errors.append(err)
                if not exempt and not err:
                    start_off, end_off = line_span_offsets(source, tok.line, end_line)
                    mutants.append(
                        CandidateMutant(
                            file=rel_path,
                            kind="early_return",
                            start_line=tok.line,
                            end_line=end_line,
                            start_offset=start_off,
                            end_offset=end_off,
                            replacement=blank_lines_preserving_line_numbers(source, start_off, end_off),
                            statement_preview=lines[tok.line - 1].strip(),
                        )
                    )
                covered_ranges.append((tok.line, end_line))
                idx = end_idx + 1
                continue
            idx = end_idx + 1
            continue

        # 4. standalone call
        if tok.kind == "directive" or (tok.kind == "ident" and tok.value in NON_CALL_START_KEYWORDS):
            idx += 1
            continue
        if tok.value in ("}", "case", "default"):
            idx += 1
            continue

        end_idx = statement_end_index(tokens, depths, idx)
        stmt_tokens = tokens[idx : end_idx + 1]
        has_top_assign = any(
            t.value == "=" and depths[idx + k] == depths[idx] for k, t in enumerate(stmt_tokens)
        )
        starts_discard = tok.value == "_" and len(stmt_tokens) >= 2 and stmt_tokens[1].value == "="
        has_call_paren = any(t.value == "(" for t in stmt_tokens)
        has_trailing_closure = any(t.value == "{" for t in stmt_tokens)

        if (
            (not has_top_assign or starts_discard)
            and (has_call_paren or has_trailing_closure)
            and not is_single_expr_function_body(tokens, depths, idx, end_idx)
        ):
            end_line = tokens[end_idx].line
            exempt, err = check_exemption(lines, tok.line, rel_path)
            if err:
                errors.append(err)
            if not exempt and not err:
                start_off, end_off = line_span_offsets(source, tok.line, end_line)
                mutants.append(
                    CandidateMutant(
                        file=rel_path,
                        kind="standalone_call",
                        start_line=tok.line,
                        end_line=end_line,
                        start_offset=start_off,
                        end_offset=end_off,
                        replacement=blank_lines_preserving_line_numbers(source, start_off, end_off),
                        statement_preview=lines[tok.line - 1].strip(),
                    )
                )
            covered_ranges.append((tok.line, end_line))
        idx = end_idx + 1

    return mutants, errors


def parse_diff_changed_lines(diff_text: str) -> dict[str, set[int]]:
    """Parses `git diff -U0` into {rel_path: set_of_head_line_numbers}."""
    changed: dict[str, set[int]] = {}
    current_file: str | None = None
    hunk_re = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@")

    for line in diff_text.splitlines():
        if line.startswith("+++ "):
            target = line[4:].strip()
            if target == "/dev/null":
                current_file = None
            elif target.startswith("b/"):
                current_file = target[2:]
            else:
                current_file = target
            continue
        if current_file is None:
            continue
        m = hunk_re.match(line)
        if m:
            start = int(m.group(1))
            count = int(m.group(2)) if m.group(2) is not None else 1
            if count == 0:
                # Deletion-only hunk: map to the line after deletion in head
                changed.setdefault(current_file, set()).add(max(1, start))
            else:
                changed.setdefault(current_file, set()).update(range(start, start + count))
    return changed


def parse_diff_added_lines(diff_text: str) -> dict[str, set[int]]:
    """Parses `git diff -U0` into {rel_path: set_of_added_line_numbers} (count > 0)."""
    added: dict[str, set[int]] = {}
    current_file: str | None = None
    hunk_re = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@")

    for line in diff_text.splitlines():
        if line.startswith("+++ "):
            target = line[4:].strip()
            if target == "/dev/null":
                current_file = None
            elif target.startswith("b/"):
                current_file = target[2:]
            else:
                current_file = target
            continue
        if current_file is None:
            continue
        m = hunk_re.match(line)
        if m:
            start = int(m.group(1))
            count = int(m.group(2)) if m.group(2) is not None else 1
            if count > 0:
                added.setdefault(current_file, set()).update(range(start, start + count))
    return added


def parse_test_file_structure(
    source: str,
) -> tuple[list[ClassInfo], list[TestMethodInfo], list[HelperMethodInfo]]:
    """Finds XCTestCase classes/extensions and their test/helper methods."""
    tokens = tokenize_swift(source)
    classes: list[ClassInfo] = []
    test_methods: list[TestMethodInfo] = []
    helper_methods: list[HelperMethodInfo] = []

    brace_depth = 0
    class_stack: list[tuple[ClassInfo, int]] = []  # (info, opening_brace_depth)

    i = 0
    n = len(tokens)
    while i < n:
        tok = tokens[i]
        while class_stack and brace_depth < class_stack[-1][1]:
            class_stack.pop()

        if tok.kind == "ident" and tok.value in ("class", "extension") and brace_depth == 0:
            if i + 1 < n and tokens[i + 1].kind == "ident":
                cls_name = tokens[i + 1].value
                # Find '{'
                j = i + 2
                is_test_case = tok.value == "extension"
                while j < n and tokens[j].value != "{":
                    if tokens[j].kind == "ident" and tokens[j].value == "XCTestCase":
                        is_test_case = True
                    j += 1
                if j < n and tokens[j].value == "{":
                    close_b = find_matching_brace(tokens, j)
                    if close_b is not None:
                        info = ClassInfo(cls_name, tok.line, tokens[close_b].line, is_test_case)
                        classes.append(info)
                        brace_depth += 1
                        class_stack.append((info, brace_depth))
                        i = j + 1
                        continue
        elif tok.kind == "ident" and tok.value == "func" and (
            (class_stack and brace_depth == class_stack[-1][1]) or brace_depth == 0
        ):
            if i + 1 < n and tokens[i + 1].kind == "ident":
                func_name = tokens[i + 1].value
                # Find opening '{' of func body (skipping '->' types)
                j = i + 2
                paren = 0
                bracket = 0
                while j < n:
                    v = tokens[j].value
                    if v == "(":
                        paren += 1
                    elif v == ")":
                        paren = max(0, paren - 1)
                    elif v == "[":
                        bracket += 1
                    elif v == "]":
                        bracket = max(0, bracket - 1)
                    elif v == "{" and paren == 0 and bracket == 0:
                        break
                    j += 1
                if j < n and tokens[j].value == "{":
                    close_b = find_matching_brace(tokens, j)
                    if close_b is not None:
                        cls_name = class_stack[-1][0].name if class_stack else ""
                        if class_stack and func_name.startswith("test") and paren == 0:
                            test_methods.append(TestMethodInfo(cls_name, func_name, tok.line, tokens[close_b].line))
                        else:
                            helper_methods.append(HelperMethodInfo(cls_name, func_name, tok.line, tokens[close_b].line))
                        # Jump past func body
                        i = close_b + 1
                        continue

        if tok.value == "{":
            brace_depth += 1
        elif tok.value == "}":
            brace_depth = max(0, brace_depth - 1)
        i += 1

    return classes, test_methods, helper_methods


def discover_target_tests(
    repo_root: Path,
    changed_test_lines: dict[str, set[int]],
) -> tuple[list[tuple[str, str]], list[tuple[str, str]], list[str]]:
    """Returns (direct_methods, extra_helper_caller_methods, whole_classes) for changed test files."""
    direct_methods: set[tuple[str, str]] = set()
    helper_callers: set[tuple[str, str]] = set()
    whole_classes: set[str] = set()

    for rel_path, line_nos in sorted(changed_test_lines.items()):
        if not rel_path.endswith(".swift"):
            continue
        full_path = repo_root / rel_path
        if not full_path.is_file():
            continue
        source = full_path.read_text(encoding="utf-8")
        file_lines = source.splitlines()
        classes, test_methods, helper_methods = parse_test_file_structure(source)
        test_classes = {c.name for c in classes if c.is_test_case}
        if not test_classes:
            continue

        file_direct: set[tuple[str, str]] = set()
        file_helper_callers: set[tuple[str, str]] = set()

        for line_no in line_nos:
            if 1 <= line_no <= len(file_lines):
                stripped = file_lines[line_no - 1].strip()
                if not stripped or stripped.startswith("//"):
                    continue
            matched_test = next(
                (
                    m
                    for m in test_methods
                    if m.class_name in test_classes and m.start_line <= line_no <= m.end_line
                ),
                None,
            )
            if matched_test:
                file_direct.add((matched_test.class_name, matched_test.method_name))
                continue

            matched_helper = next(
                (
                    h
                    for h in helper_methods
                    if (h.class_name in test_classes or h.class_name == "")
                    and h.start_line <= line_no <= h.end_line
                ),
                None,
            )
            if matched_helper:
                call_re = re.compile(rf"\b{re.escape(matched_helper.name)}\b")
                callers = [
                    (m.class_name, m.method_name)
                    for m in test_methods
                    if (not matched_helper.class_name or m.class_name == matched_helper.class_name)
                    and any(
                        call_re.search(file_lines[ln - 1])
                        for ln in range(m.start_line, min(m.end_line, len(file_lines)) + 1)
                    )
                ]
                if callers:
                    file_helper_callers.update(callers)
                elif matched_helper.class_name:
                    whole_classes.add(matched_helper.class_name)
                else:
                    whole_classes.update(test_classes)
                continue

            matched_class = next(
                (c for c in classes if c.is_test_case and c.start_line <= line_no <= c.end_line),
                None,
            )
            if matched_class:
                whole_classes.add(matched_class.name)

        direct_methods.update(file_direct)
        if file_direct:
            helper_callers.update(file_helper_callers - file_direct)
        else:
            direct_methods.update(file_helper_callers)

    filtered_direct = sorted(m for m in direct_methods if m[0] not in whole_classes)
    filtered_extra = sorted(m for m in helper_callers if m[0] not in whole_classes and m not in direct_methods)
    return filtered_direct, filtered_extra, sorted(whole_classes)


def build_test_filter(methods: Sequence[tuple[str, str]], whole_classes: Sequence[str]) -> str:
    parts: list[str] = []
    by_class: dict[str, list[str]] = {}
    for cls, meth in methods:
        by_class.setdefault(cls, []).append(meth)
    for cls in whole_classes:
        parts.append(rf"BarTuneTests\.{re.escape(cls)}/")
    for cls, meths in sorted(by_class.items()):
        joined = "|".join(re.escape(m) for m in sorted(meths))
        parts.append(rf"BarTuneTests\.{re.escape(cls)}/({joined})$")
    if not parts:
        return ""
    if len(parts) == 1:
        return f"^{parts[0]}"
    return "^(" + "|".join(parts) + ")"


def build_xctest_specs(methods: Sequence[tuple[str, str]], whole_classes: Sequence[str]) -> str:
    specs = [f"BarTuneTests.{cls}" for cls in whole_classes]
    specs.extend(f"BarTuneTests.{cls}/{meth}" for cls, meth in methods)
    return ",".join(specs)


def find_xctest_bundle(repo_root: Path) -> Path | None:
    bin_proc = run_cmd(["swift", "build", "--show-bin-path"], repo_root)
    if bin_proc.returncode != 0:
        return None
    bin_dir = Path(bin_proc.stdout.strip())
    bundle = bin_dir / "BarTuneTests.xctest"
    return bundle if bundle.is_dir() else None


def run_selected_tests(
    repo_root: Path,
    xctest_bundle: Path | None,
    methods: Sequence[tuple[str, str]],
    whole_classes: Sequence[str],
) -> subprocess.CompletedProcess[str]:
    if xctest_bundle is not None:
        specs = build_xctest_specs(methods, whole_classes)
        if specs:
            return run_cmd(["xcrun", "xctest", "-XCTest", specs, str(xctest_bundle)], repo_root)
    flt = build_test_filter(methods, whole_classes)
    return run_cmd(["swift", "test", "--skip-build", "--filter", flt], repo_root)


def sample_mutants(mutants: list[CandidateMutant], max_mutants: int) -> list[CandidateMutant]:
    """Caps candidate mutants at max_mutants, prioritizing guard > if/early_return > standalone_call."""
    if len(mutants) <= max_mutants:
        return mutants

    def pick_evenly(items: list[CandidateMutant], limit: int) -> list[CandidateMutant]:
        if len(items) <= limit:
            return items
        step = len(items) / limit
        return [items[int(i * step)] for i in range(limit)]

    chosen: set[CandidateMutant] = set()
    buckets = [
        [m for m in mutants if m.kind == "guard"],
        [m for m in mutants if m.kind in ("if", "early_return")],
        [m for m in mutants if m.kind == "standalone_call"],
    ]
    for bucket in buckets:
        remaining = max_mutants - len(chosen)
        if remaining <= 0:
            break
        chosen.update(pick_evenly(bucket, remaining))
    return [m for m in mutants if m in chosen]


def run_cmd(cmd: list[str], cwd: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, check=False)


def parse_executed_count(output: str) -> int:
    matches = EXECUTED_TESTS_PATTERN.findall(output)
    return sum(int(count) for count, _ in matches)


def parse_killing_tests(output: str) -> list[tuple[str, str]]:
    seen: list[tuple[str, str]] = []
    for cls, meth in XCTEST_FAILED_PATTERN.findall(output):
        pair = (cls, meth)
        if pair not in seen:
            seen.append(pair)
    return seen


def git_diff(repo_root: Path, base: str, head: str | None, paths: Sequence[str]) -> str:
    target = head or "HEAD"
    merge_base_proc = run_cmd(["git", "merge-base", base, target], repo_root)
    if merge_base_proc.returncode != 0:
        raise RuntimeError(f"git merge-base {base} {target} failed: {merge_base_proc.stderr.strip()}")
    merge_base = merge_base_proc.stdout.strip()
    cmd = ["git", "diff", "-U0", merge_base]
    if head is not None:
        cmd.append(head)
    cmd.extend(["--", *paths])
    diff_proc = run_cmd(cmd, repo_root)
    if diff_proc.returncode != 0:
        raise RuntimeError(f"git diff failed: {diff_proc.stderr.strip()}")
    return diff_proc.stdout


def collect_plan(
    repo_root: Path,
    base: str,
    head: str | None,
    max_mutants: int,
) -> tuple[list[CandidateMutant], list[ExemptionError], list[tuple[str, str]], list[tuple[str, str]], list[str]]:
    sources_diff = git_diff(repo_root, base, head, ["Sources/"])
    tests_diff = git_diff(repo_root, base, head, ["Tests/"])

    added_source_lines = parse_diff_added_lines(sources_diff)
    changed_test_lines = parse_diff_changed_lines(tests_diff)

    all_mutants: list[CandidateMutant] = []
    exemption_errors: list[ExemptionError] = []
    for rel_path, lines_set in sorted(added_source_lines.items()):
        if not rel_path.endswith(".swift"):
            continue
        full_path = repo_root / rel_path
        if not full_path.is_file():
            continue
        source = full_path.read_text(encoding="utf-8")
        mutants, errs = extract_mutants_for_file(rel_path, source, lines_set)
        all_mutants.extend(mutants)
        exemption_errors.extend(errs)

    direct_methods, extra_helper_methods, whole_classes = discover_target_tests(repo_root, changed_test_lines)
    return all_mutants, exemption_errors, direct_methods, extra_helper_methods, whole_classes


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run diff-scoped mutation check on added Swift lines.")
    parser.add_argument("--base", default="origin/main", help="Base git ref (default: origin/main)")
    parser.add_argument("--head", default="HEAD", help="Head git ref (default: HEAD)")
    parser.add_argument("--working-tree", action="store_true", help="Diff --base against working tree instead of --head")
    parser.add_argument("--max-mutants", type=int, default=15, help="Max compilable mutants to test (default: 15)")
    parser.add_argument("--flaky-reruns", type=int, default=3, help="Isolated reruns per killing test (default: 3)")
    parser.add_argument("--repo", type=Path, default=None, help="Repository root (default: git top-level)")
    parser.add_argument("--dry-run", action="store_true", help="Print plan without building or running tests")
    parser.add_argument(
        "--check-plan",
        action="store_true",
        help="Validate exemptions and print has_mutants=true/false for CI",
    )
    args = parser.parse_args(argv)

    start_time = time.monotonic()
    repo_root = args.repo
    if repo_root is None:
        top = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=False)
        if top.returncode != 0:
            print(f"error: not inside a git repository: {top.stderr.strip()}", file=sys.stderr)
            return 1
        repo_root = Path(top.stdout.strip())

    head_ref = None if args.working_tree else args.head
    all_mutants, exemption_errors, target_methods, extra_helper_methods, whole_classes = collect_plan(
        repo_root, args.base, head_ref, args.max_mutants
    )

    if exemption_errors:
        for err in exemption_errors:
            print(f"error: {err.message}", file=sys.stderr)
        return 1

    if args.check_plan:
        print(f"has_mutants={'true' if all_mutants else 'false'}")
        return 0

    if not all_mutants:
        print("==> No diff-scoped Source mutants to check.")
        return 0

    selected = sample_mutants(all_mutants, args.max_mutants)
    # Keep remaining candidates as backups if any selected mutant fails to compile.
    selected_set = set(selected)
    backups = [m for m in all_mutants if m not in selected_set]

    test_filter = build_test_filter(target_methods, whole_classes)
    target_desc = ", ".join(
        [f"{cls}/{m}" for cls, m in target_methods] + [f"{cls}/*" for cls in whole_classes]
    )

    if args.dry_run:
        print(f"Target tests ({len(target_methods)} methods, {len(whole_classes)} classes): {target_desc or '<none>'}")
        print(f"Selected {len(selected)}/{len(all_mutants)} mutants:")
        for m in selected:
            print(f"  - {m.file}:{m.start_line} [{m.kind}] {m.statement_preview}")
        return 0

    if not test_filter:
        first = selected[0]
        print(
            f"error: {first.file}:{first.start_line}: deleting \"{first.statement_preview}\" "
            f"has no added or changed tests to kill it; add a test that fails without it, "
            f"or mark the line // mutation-exempt: <reason>, expires YYYY-MM-DD, approved by @<handle>",
            file=sys.stderr,
        )
        return 1

    print(f"==> Building tests on unmutated {args.head}...")
    build_res = run_cmd(["swift", "build", "--build-tests"], repo_root)
    if build_res.returncode != 0:
        print(build_res.stdout + build_res.stderr, file=sys.stderr)
        print("error: baseline swift build --build-tests failed", file=sys.stderr)
        return 1

    xctest_bundle = find_xctest_bundle(repo_root)

    print(f"==> Running baseline target tests ({target_desc})...")
    base_test_res = run_selected_tests(repo_root, xctest_bundle, target_methods, whole_classes)
    base_output = base_test_res.stdout + base_test_res.stderr
    executed = parse_executed_count(base_output)
    if executed == 0 and target_methods:
        # Fallback to enclosing classes if method-level filter matched nothing
        whole_classes = sorted({cls for cls, _ in target_methods} | set(whole_classes))
        target_methods = []
        target_desc = ", ".join(f"{cls}/*" for cls in whole_classes)
        base_test_res = run_selected_tests(repo_root, xctest_bundle, target_methods, whole_classes)
        base_output = base_test_res.stdout + base_test_res.stderr
        executed = parse_executed_count(base_output)

    if base_test_res.returncode != 0 or executed == 0:
        print(base_output, file=sys.stderr)
        print(f"error: baseline target tests failed or executed 0 tests (executed={executed})", file=sys.stderr)
        return 1

    # Track active file restoration on signal / exception
    active_backup: tuple[Path, str] | None = None

    def restore_active() -> None:
        nonlocal active_backup
        if active_backup is not None:
            p, content = active_backup
            p.write_text(content, encoding="utf-8")
            active_backup = None

    def handle_sig(signum: int, _frame: object) -> None:
        restore_active()
        sys.exit(128 + signum)

    old_int = signal.signal(signal.SIGINT, handle_sig)
    old_term = signal.signal(signal.SIGTERM, handle_sig)

    survivors: list[str] = []
    flaky_kills: list[str] = []
    compilable_count = 0
    killed_count = 0
    queue = list(selected) + backups

    try:
        idx = 0
        while idx < len(queue) and compilable_count < args.max_mutants:
            mutant = queue[idx]
            idx += 1
            file_path = repo_root / mutant.file
            original = file_path.read_text(encoding="utf-8")
            mutated = original[: mutant.start_offset] + mutant.replacement + original[mutant.end_offset :]
            if mutated == original:
                continue

            active_backup = (file_path, original)
            file_path.write_text(mutated, encoding="utf-8")

            m_build = run_cmd(["swift", "build", "--build-tests"], repo_root)
            if m_build.returncode != 0:
                print(f"  [skip uncompilable] {mutant.file}:{mutant.start_line} [{mutant.kind}]")
                restore_active()
                continue

            compilable_count += 1
            m_test = run_selected_tests(repo_root, xctest_bundle, target_methods, whole_classes)
            m_output = m_test.stdout + m_test.stderr
            if m_test.returncode == 0 and extra_helper_methods:
                m_test = run_selected_tests(repo_root, xctest_bundle, extra_helper_methods, [])
                m_output = m_test.stdout + m_test.stderr
            if m_test.returncode == 0:
                msg = (
                    f'{mutant.file}:{mutant.start_line}: deleting "{mutant.statement_preview}" '
                    f"leaves {target_desc} green; make a test fail without it, or mark the line "
                    f"// mutation-exempt: <reason>, expires YYYY-MM-DD, approved by @<handle>"
                )
                print(f"  [SURVIVOR] {msg}")
                survivors.append(msg)
                restore_active()
                continue

            killers = parse_killing_tests(m_output)
            if not killers:
                killers = [(cls, m) for cls, m in target_methods[:1]]

            deterministic_killer = False
            mutant_flaky_msgs: list[str] = []
            for cls, meth in killers[:3]:
                alone_filter = rf"^BarTuneTests\.{re.escape(cls)}/{re.escape(meth)}$"
                fail_count = 0
                for _ in range(args.flaky_reruns):
                    r = run_cmd(["swift", "test", "--skip-build", "--filter", alone_filter], repo_root)
                    if r.returncode != 0:
                        fail_count += 1
                if fail_count == args.flaky_reruns:
                    deterministic_killer = True
                else:
                    mutant_flaky_msgs.append(
                        f"{mutant.file}:{mutant.start_line}: {cls}/{meth} kills this mutant only sometimes "
                        f"({fail_count}/{args.flaky_reruns} failed alone); the test depends on scheduling"
                    )

            restore_active()

            if mutant_flaky_msgs and not deterministic_killer:
                for fmsg in mutant_flaky_msgs:
                    print(f"  [FLAKY KILL] {fmsg}")
                    flaky_kills.append(fmsg)
            else:
                killed_count += 1
                killer_str = ", ".join(f"{c}/{m}" for c, m in killers)
                print(f"  [killed {compilable_count}/{args.max_mutants}] {mutant.file}:{mutant.start_line} by {killer_str}")
    finally:
        restore_active()
        signal.signal(signal.SIGINT, old_int)
        signal.signal(signal.SIGTERM, old_term)

    elapsed = time.monotonic() - start_time
    print(
        f"==> Mutation check finished in {elapsed:.1f}s: "
        f"{compilable_count} compilable, {killed_count} killed, "
        f"{len(survivors)} surviving, {len(flaky_kills)} flaky."
    )

    if survivors or flaky_kills:
        for err in survivors + flaky_kills:
            print(f"error: {err}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
