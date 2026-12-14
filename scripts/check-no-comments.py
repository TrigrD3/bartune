#!/usr/bin/env python3

from __future__ import annotations

import ast
import io
import re
import subprocess
import sys
import tokenize
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

SWIFTLINT_DIRECTIVE = re.compile(r"// swiftlint:(disable|enable)(:next|:this|:previous)?( [a-z_]+)+")
SWIFTLINT_CHECKED_DIRS = ("Sources/", "Tests/")
MUTATION_EXEMPT = re.compile(
    r"// mutation-exempt: [^,]{1,80}, expires \d{4}-\d{2}-\d{2}, approved by @TrigrD3"
)
MUTATION_CHECKED_DIR = "Sources/"
SWIFT_TOOLS_VERSION = re.compile(r"// swift-tools-version: ?\d+(\.\d+)*")
SHEBANG = re.compile(r"#!/usr/bin/env (bash|sh|python3|node)|#!/bin/(bash|sh)")
SCRIPT_SHEBANG = re.compile(r"#!.*\b(bash|sh|python3?)\b")


@dataclass(frozen=True)
class Comment:
    start: int
    end: int
    line: int
    text: str


def line_of(source: str, offset: int) -> int:
    return source.count("\n", 0, offset) + 1


def swift_comments(source: str) -> list[Comment]:
    comments: list[Comment] = []
    n = len(source)

    def block_end(i: int) -> int:
        depth = 0
        while i < n:
            if source.startswith("/*", i):
                depth += 1
                i += 2
            elif source.startswith("*/", i):
                depth -= 1
                i += 2
                if depth == 0:
                    return i
            else:
                i += 1
        return n

    def string_end(i: int) -> int:
        hashes = 0
        while source.startswith("#", i + hashes):
            hashes += 1
        quote = i + hashes
        multiline = source.startswith('"""', quote)
        closing = ('"""' if multiline else '"') + "#" * hashes
        escape = "\\" + "#" * hashes
        i = quote + (3 if multiline else 1)
        while i < n:
            if source.startswith(closing, i):
                return i + len(closing)
            if source.startswith(escape + "(", i):
                i = code_until_close(i + len(escape) + 1)
                continue
            if source.startswith(escape, i):
                i += len(escape) + 1
                continue
            i += 1
        return n

    def code_until_close(i: int) -> int:
        depth = 1
        while i < n:
            if source[i] == "(":
                depth += 1
            elif source[i] == ")":
                depth -= 1
                if depth == 0:
                    return i + 1
            i = code_step(i)
        return n

    def code_step(i: int) -> int:
        if source.startswith("//", i):
            end = source.find("\n", i)
            end = n if end < 0 else end
            comments.append(Comment(i, end, line_of(source, i), source[i:end]))
            return end
        if source.startswith("/*", i):
            end = block_end(i)
            comments.append(Comment(i, end, line_of(source, i), source[i:end]))
            return end
        if source[i] == '"' or re.match(r"#+\"", source[i : i + 8]):
            return string_end(i)
        return i + 1

    i = 0
    while i < n:
        i = code_step(i)
    comments.sort(key=lambda c: c.start)
    return comments


def python_comments(source: str) -> list[Comment]:
    starts = [0]
    for line in source.splitlines(keepends=True):
        starts.append(starts[-1] + len(line))
    comments = []
    for tok in tokenize.generate_tokens(io.StringIO(source).readline):
        if tok.type == tokenize.COMMENT:
            start = starts[tok.start[0] - 1] + tok.start[1]
            comments.append(Comment(start, start + len(tok.string), tok.start[0], tok.string))
    lines = source.splitlines(keepends=True)

    def offset(line: int, byte_col: int) -> int:
        return starts[line - 1] + len(lines[line - 1].encode("utf-8")[:byte_col].decode("utf-8"))

    for node in ast.walk(ast.parse(source)):
        if not isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)) or not node.body:
            continue
        first = node.body[0]
        if isinstance(first, ast.Expr) and isinstance(first.value, ast.Constant) and isinstance(first.value.value, str):
            start = offset(first.lineno, first.col_offset)
            end = offset(first.end_lineno or first.lineno, first.end_col_offset or 0)
            comments.append(Comment(start, end, first.lineno, source[start:end]))
    comments.sort(key=lambda c: c.start)
    return comments


REGEX_PRECEDING_WORDS = {"return", "typeof", "case", "do", "else", "in", "of", "new", "delete", "void", "throw", "yield", "await"}


def js_comments(source: str) -> list[Comment]:
    comments: list[Comment] = []
    n = len(source)

    def quoted_end(i: int, quote: str) -> int:
        i += 1
        while i < n and source[i] != quote:
            i += 2 if source[i] == "\\" else 1
        return i + 1

    def regex_end(i: int) -> int:
        i += 1
        in_class = False
        while i < n and source[i] != "\n":
            ch = source[i]
            if ch == "\\":
                i += 2
                continue
            if ch == "[":
                in_class = True
            elif ch == "]":
                in_class = False
            elif ch == "/" and not in_class:
                i += 1
                while i < n and source[i].isalpha():
                    i += 1
                return i
            i += 1
        return i

    def template_end(i: int) -> int:
        i += 1
        while i < n:
            if source[i] == "\\":
                i += 2
            elif source[i] == "`":
                return i + 1
            elif source.startswith("${", i):
                i = code(i + 2, "}")
            else:
                i += 1
        return n

    def code(i: int, closer: str | None) -> int:
        depth = 0
        previous = ""
        while i < n:
            ch = source[i]
            if source.startswith("//", i):
                end = source.find("\n", i)
                end = n if end < 0 else end
                comments.append(Comment(i, end, line_of(source, i), source[i:end]))
                i = end
                continue
            if source.startswith("/*", i):
                end = source.find("*/", i + 2)
                end = n if end < 0 else end + 2
                comments.append(Comment(i, end, line_of(source, i), source[i:end]))
                i = end
                continue
            if ch in "'\"":
                i = quoted_end(i, ch)
                previous = "value"
                continue
            if ch == "`":
                i = template_end(i)
                previous = "value"
                continue
            if ch == "/":
                if previous == "value":
                    i += 1
                    previous = "operator"
                else:
                    i = regex_end(i)
                    previous = "value"
                continue
            if ch.isalnum() or ch in "_$":
                j = i
                while j < n and (source[j].isalnum() or source[j] in "_$"):
                    j += 1
                previous = "operator" if source[i:j] in REGEX_PRECEDING_WORDS else "value"
                i = j
                continue
            if ch == "{":
                depth += 1
            elif ch == "}":
                if closer == "}" and depth == 0:
                    return i + 1
                depth -= 1
            if not ch.isspace():
                previous = "value" if ch in ")]}" else "operator"
            i += 1
        return n

    code(source.find("\n") + 1 if source.startswith("#!") else 0, None)
    comments.sort(key=lambda c: c.start)
    return comments


def shell_comments(source: str) -> list[Comment]:
    comments: list[Comment] = []
    n = len(source)
    i = 0
    heredocs: list[tuple[str, bool]] = []
    word_start = True
    while i < n:
        ch = source[i]
        if ch == "\n":
            i += 1
            for delimiter, strip_tabs in heredocs:
                while i < n:
                    end = source.find("\n", i)
                    end = n if end < 0 else end
                    body_line = source[i:end]
                    i = end + 1
                    if (body_line.lstrip("\t") if strip_tabs else body_line) == delimiter:
                        break
            heredocs = []
            word_start = True
            continue
        if ch == "\\":
            i += 2
            word_start = False
            continue
        if ch == "'":
            end = source.find("'", i + 1)
            i = n if end < 0 else end + 1
            word_start = False
            continue
        if ch == "$" and source.startswith("$'", i):
            j = i + 2
            while j < n and source[j] != "'":
                j += 2 if source[j] == "\\" else 1
            i = j + 1
            word_start = False
            continue
        if ch == '"':
            j = i + 1
            while j < n and source[j] != '"':
                j += 2 if source[j] == "\\" else 1
            i = j + 1
            word_start = False
            continue
        if ch == "#" and word_start:
            end = source.find("\n", i)
            end = n if end < 0 else end
            comments.append(Comment(i, end, line_of(source, i), source[i:end]))
            i = end
            continue
        heredoc = re.match(r"<<(-?)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2", source[i:])
        if heredoc and not source.startswith("<<<", i):
            heredocs.append((heredoc.group(3), heredoc.group(1) == "-"))
            i += heredoc.end()
            word_start = False
            continue
        word_start = ch in " \t;|&()"
        i += 1
    return comments


def kind_of(path: str, source: str) -> str | None:
    if path.endswith(".swift"):
        return "swift"
    if path.endswith(".py"):
        return "python"
    if path.endswith(".sh"):
        return "shell"
    if path.endswith((".js", ".mjs")):
        return "js"
    first_line = source.split("\n", 1)[0]
    if "." not in Path(path).name and SCRIPT_SHEBANG.match(first_line):
        return "python" if "python" in first_line else "shell"
    return None


def is_allowed(kind: str, path: str, comment: Comment) -> bool:
    text = comment.text.rstrip()
    if kind != "swift":
        return comment.start == 0 and SHEBANG.fullmatch(text) is not None
    if comment.start == 0 and Path(path).name == "Package.swift" and SWIFT_TOOLS_VERSION.fullmatch(text):
        return True
    if SWIFTLINT_DIRECTIVE.fullmatch(text):
        return path.startswith(SWIFTLINT_CHECKED_DIRS)
    return path.startswith(MUTATION_CHECKED_DIR) and MUTATION_EXEMPT.fullmatch(text) is not None


def comments_in(kind: str, source: str) -> list[Comment]:
    if kind == "js":
        return js_comments(source)
    if kind == "swift":
        return swift_comments(source)
    if kind == "python":
        return python_comments(source)
    return shell_comments(source)


def violations(path: str, source: str) -> list[Comment]:
    kind = kind_of(path, source)
    if kind is None:
        return []
    return [c for c in comments_in(kind, source) if not is_allowed(kind, path, c)]


def tracked_files(root: Path, staged: bool) -> list[tuple[str, str]]:
    listing = subprocess.run(
        ["git", "-C", str(root), "ls-files", "-z"], check=True, capture_output=True, text=True
    ).stdout
    files = []
    for path in filter(None, listing.split("\0")):
        if staged:
            result = subprocess.run(["git", "-C", str(root), "show", f":{path}"], capture_output=True)
            if result.returncode != 0:
                continue
            data = result.stdout
        else:
            file = root / path
            if not file.is_file() or file.is_symlink():
                continue
            data = file.read_bytes()
        try:
            files.append((path, data.decode("utf-8")))
        except UnicodeDecodeError:
            continue
    return files


def main(argv: list[str], root: Path = ROOT) -> int:
    staged = "--staged" in argv
    found = 0
    for path, source in tracked_files(root, staged):
        for comment in violations(path, source):
            found += 1
            print(f"{path}:{comment.line}: {comment.text.splitlines()[0].strip()}")
    if found:
        print(
            f"check-no-comments: {found} comment(s) found. BarTune code carries no comments; "
            "see 'No comments' in CLAUDE.md for the tool directives that are allowed.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
