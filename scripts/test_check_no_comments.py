#!/usr/bin/env python3

import contextlib
import importlib.util
import io
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parent / "check-no-comments.py"
SPEC = importlib.util.spec_from_file_location("check_no_comments", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
CNC = importlib.util.module_from_spec(SPEC)
sys.modules["check_no_comments"] = CNC
SPEC.loader.exec_module(CNC)


def flagged(path: str, source: str) -> list[tuple[int, str]]:
    return [(c.line, c.text) for c in CNC.violations(path, source)]


class SwiftTests(unittest.TestCase):
    def test_flags_line_doc_block_and_trailing_comments(self) -> None:
        source = "/// Doc\nlet a = 1 // trailing\n/* block\n /* nested */ still */\n// MARK: - Section\nlet b = 2\n"
        self.assertEqual(
            flagged("A.swift", source),
            [
                (1, "/// Doc"),
                (2, "// trailing"),
                (3, "/* block\n /* nested */ still */"),
                (5, "// MARK: - Section"),
            ],
        )

    def test_ignores_comment_markers_inside_strings(self) -> None:
        source = (
            'let url = "https://example.com/*x*/"\n'
            'let raw = #"a "// b" c"#\n'
            'let multi = """\n  // not a comment\n  """\n'
            'let interp = "\\(f("//")) done"\n'
        )
        self.assertEqual(flagged("A.swift", source), [])

    def test_flags_comment_inside_string_interpolation(self) -> None:
        source = 'let s = "\\(value /* why */)"\n'
        self.assertEqual(flagged("A.swift", source), [(1, "/* why */")])

    def test_allows_tool_directives(self) -> None:
        source = (
            "// swiftlint:disable:next force_cast\n"
            "let a = b as! C\n"
            "let d = 1 // swiftlint:disable:this redundant_string_enum_value\n"
            "// swiftlint:disable unneeded_escaping async_without_await\n"
            "// swiftlint:enable unneeded_escaping async_without_await\n"
            "// mutation-exempt: log line, expires 2027-01-01, approved by @TrigrD3\n"
        )
        self.assertEqual(flagged("Sources/BarTune/A.swift", source), [])

    def test_flags_directives_with_extra_text(self) -> None:
        source = (
            "// swiftlint:disable:next force_cast - needed for the cast\n"
            "// mutation-exempt: untestable\n"
            "// mutation-exempt: log line, expires 2027-01-01, approved by @someone\n"
            "// mutation-exempt: log line, expires 2027-01-01, approved by @TrigrD3 because\n"
            f"// mutation-exempt: {'x' * 81}, expires 2027-01-01, approved by @TrigrD3\n"
            "// mutation-exempt: a, b, expires 2027-01-01, approved by @TrigrD3\n"
        )
        self.assertEqual([line for line, _ in flagged("Sources/BarTune/A.swift", source)], [1, 2, 3, 4, 5, 6])

    def test_directives_are_allowed_only_where_their_tool_reads_them(self) -> None:
        swiftlint = "// swiftlint:disable:next this is prose\n"
        exempt = "// mutation-exempt: log line, expires 2027-01-01, approved by @TrigrD3\n"
        self.assertEqual(flagged("Tests/BarTuneTests/A.swift", swiftlint), [])
        self.assertEqual(len(flagged(".agents/skills/verify-bartune/scripts/ax.swift", swiftlint)), 1)
        self.assertEqual(len(flagged("Package.swift", swiftlint)), 1)
        self.assertEqual(len(flagged("Tests/BarTuneTests/A.swift", exempt)), 1)

    def test_escaped_quote_does_not_end_a_string(self) -> None:
        self.assertEqual(flagged("A.swift", 'let s = "\\"// x"\n'), [])

    def test_quotes_inside_a_multiline_string_do_not_end_it(self) -> None:
        self.assertEqual(flagged("A.swift", 'let s = """\n"// x"\n"""\nlet t = 1 // y\n'), [(4, "// y")])

    def test_allows_swift_tools_version_only_atop_package_swift(self) -> None:
        source = "// swift-tools-version: 5.9\nimport PackageDescription\n"
        self.assertEqual(flagged("Package.swift", source), [])
        self.assertEqual(flagged("Other.swift", source), [(1, "// swift-tools-version: 5.9")])


class ScriptTests(unittest.TestCase):
    def test_shell_flags_comments_but_not_parameter_expansions_strings_or_heredocs(self) -> None:
        source = (
            "#!/usr/bin/env bash\n"
            "# usage\n"
            'echo "$# ${#items[@]} ${path#"$ROOT"/} # not" \'# no\'\n'
            "cat <<EOF\n# heredoc text\nEOF\n"
            "ls  # trailing\n"
        )
        self.assertEqual(flagged("run.sh", source), [(2, "# usage"), (7, "# trailing")])

    def test_python_flags_comments_but_not_hashes_in_strings(self) -> None:
        source = '#!/usr/bin/env python3\nx = "# no"  # trailing\n# own line\n'
        self.assertEqual(flagged("tool.py", source), [(2, "# trailing"), (3, "# own line")])

    def test_extensionless_scripts_are_checked_by_shebang(self) -> None:
        self.assertEqual(flagged("scripts/hooks/pre-commit", "#!/usr/bin/env bash\n# why\n"), [(2, "# why")])
        self.assertEqual(flagged("LICENSE", "# not code\n"), [])

    def test_shebang_is_allowed_only_on_the_first_line(self) -> None:
        self.assertEqual(flagged("run.sh", "echo hi\n#!/bin/bash\n"), [(2, "#!/bin/bash")])

    def test_shebang_names_only_an_interpreter(self) -> None:
        self.assertEqual(flagged("run.sh", "#!/usr/bin/env bash\n"), [])
        self.assertEqual(flagged("tool.py", "#!/usr/bin/env python3\n"), [])
        self.assertEqual(len(flagged("tool.py", "#!/usr/bin/env python3 this tool does X\n")), 1)
        self.assertEqual(len(flagged("run.sh", "#!/bin/bash -e why\n")), 1)

    def test_shell_single_quotes_hide_hashes(self) -> None:
        self.assertEqual(flagged("run.sh", "echo 'a # b'\n"), [])

    def test_shell_dollar_quotes_allow_escaped_quotes(self) -> None:
        self.assertEqual(flagged("run.sh", "echo $'it\\'s' # c\n"), [(1, "# c")])

    def test_shell_tab_stripped_heredoc_ends_at_indented_delimiter(self) -> None:
        source = "cat <<-EOF\n\t# body\n\tEOF\n# real\n"
        self.assertEqual(flagged("run.sh", source), [(4, "# real")])

    def test_python_flags_docstrings_but_not_other_strings(self) -> None:
        source = (
            '"""Module."""\n'
            'USAGE = """usage"""\n'
            "class A:\n    '''Class.'''\n    x = 1\n"
            'def f():\n    """Two\n    lines."""\n    return 1\n'
            "async def g():\n    'Async.'\n    'not a docstring'\n"
        )
        self.assertEqual(
            flagged("tool.py", source),
            [(1, '"""Module."""'), (4, "'''Class.'''"), (7, '"""Two\n    lines."""'), (11, "'Async.'")],
        )


class JavaScriptTests(unittest.TestCase):
    def test_flags_line_block_and_doc_comments(self) -> None:
        source = "/** Doc. */\nconst a = 1; // trailing\n/* block */\n"
        self.assertEqual(flagged("x.mjs", source), [(1, "/** Doc. */"), (2, "// trailing"), (3, "/* block */")])

    def test_ignores_comment_markers_in_strings_templates_and_regexes(self) -> None:
        source = (
            "#!/usr/bin/env node\n"
            "const a = 'it\\'s // no';\n"
            'const b = "/* no */";\n'
            "const c = `https://x/${repo + '//'}/${`//`}`;\n"
            "const d = /https?:\\/\\//i.test(a) && /[/]// no/.test(b);\n"
            "const e = (a) / 2 / 3;\n"
            "if (x) return /[//]/;\n"
        )
        self.assertEqual(flagged("x.mjs", source), [])

    def test_regex_on_the_line_after_a_shebang(self) -> None:
        self.assertEqual(flagged("x.mjs", "#!/usr/bin/env node\n/[//]/.test(x);\n"), [])

    def test_flags_comments_after_division_and_inside_template_code(self) -> None:
        source = "const a = b / c; // after\nconst t = `${x /* why */}`;\n"
        self.assertEqual(flagged("x.js", source), [(1, "// after"), (2, "/* why */")])


class RepositoryTests(unittest.TestCase):
    def run_check(self, root: str, *argv: str) -> tuple[int, str]:
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            status = CNC.main(list(argv), root=CNC.Path(root))
        return status, out.getvalue()

    def test_staged_checks_the_index_and_default_checks_the_working_tree(self) -> None:
        with tempfile.TemporaryDirectory() as root:
            git = ["git", "-C", root, "-c", "user.name=t", "-c", "user.email=t@example.com"]
            subprocess.run([*git, "init", "-q"], check=True)
            path = CNC.Path(root, "Sources", "A.swift")
            path.parent.mkdir()
            path.write_text("let a = 1 // staged\n")
            subprocess.run([*git, "add", "Sources/A.swift"], check=True)
            path.write_text("let a = 1\n")
            self.assertEqual(self.run_check(root, "--staged"), (1, "Sources/A.swift:1: // staged\n"))
            self.assertEqual(self.run_check(root), (0, ""))
            CNC.Path(root, "B.swift").symlink_to("Sources/A.swift")
            subprocess.run([*git, "add", "B.swift"], check=True)
            path.write_text("let a = 1 // working\n")
            self.assertEqual(self.run_check(root), (1, "Sources/A.swift:1: // working\n"))


if __name__ == "__main__":
    unittest.main()
